"""Laws of chryso_testbed.stateful on a simulated system, which answers each
step with any outcome the model allows (the nominal one half the time), so
histories leave the path steering simulates. fuzz/test_system_stateful.py
runs the same machine on QEMU.
https://hypothesis.readthedocs.io/en/latest/stateful.html

Planted defects (each on a copy of the tree, each killing its law):

| Defect | Law |
|---|---|
| a remove that reports ok and removes nothing (`Forgetful`, here) | judged |
| `take` judges nothing (the outcome check dropped) | judged, by its control |
| `steer.nominal` answers OK for a rename, whatever is allowed | nominal |
| `RootModel.expect` also allows a give-up while budget remains, which the chart refuses | closed |
| `_Chart.evolved` sends its event to the chart it was called on | kept (see below) |
| `requestable` offers serial and timer past their budget | kept |
| the `disarm` rule left out of `FaultMachine` | test_the_rules_are_the_offers |
| `offers` keeps `disarm` with nothing armed | test_offers_name_only_what_can_matter |
| the `aimed` precondition dropped | test_every_family_is_reached |
| a file chart that keeps its first seed | contents |
| a gone want spends Root's budget | gone (`Unsteered`) |
| a gone driver looks ready once wanted | gone |
| a want answered by a debug restart | counted (`Unsteered`) |
| an absorb that takes the path `ctl-restart` | counted |
| `Contents` ignores a remove | test_contents_follows_each_outcome (remove rows) |
| `Contents` leaves a renamed seed behind | test_contents_follows_each_outcome (rename rows) |
| `Contents` keeps a file a crash cut | test_contents_follows_each_outcome (crash-put-forgets) |

The judged law is killed in test_a_remove_that_removes_nothing_is_caught,
the nominal, closed and kept laws in TestSimulated. The persistent
invariant has no defect of its own yet: the one planted for it changes the
shared fresh driver chart, so every later model changes and the kept
invariant fires first (FINDINGS W18). A ping cannot show the closed law:
`NetModel.after` accepts any outcome, so there is nothing for it to refuse.
"""

from __future__ import annotations

from collections import Counter
from typing import Final

import pytest
from hypothesis import Phase, event, given, settings
from hypothesis import strategies as st
from hypothesis.stateful import initialize, invariant, rule, run_state_machine_as_test
from test_faults import BUDGET, disks, nth_answer, of_class, states, steps

from chryso_testbed.blkdebug import Expected
from chryso_testbed.faults import (
    CLEAN_DISK,
    Absorb,
    Arm,
    Corrupt,
    CrashPut,
    Driver,
    Fault,
    Get,
    Look,
    Model,
    Put,
    Remove,
    Rename,
    Reset,
    Restart,
    Step,
    Want,
    expect,
)
from chryso_testbed.outcomes import Condition, GaveUp, Outcome, Seed, Status, render
from chryso_testbed.stateful import PICK, Contents, FaultMachine
from chryso_testbed.steer import MAX_STEPS, OFFERS, nominal, offers, requestable


class Answering(FaultMachine):
    """The model as its own system: any outcome it allows, drawn."""

    def perform(self, step: Step, pick: int) -> Outcome:
        allowed = self.model.expect(step)
        assumed = nominal(self.model, step)
        if allowed.anything or pick == 0:
            return assumed
        # The nominal outcome half the time (pick 0, where shrinking ends), so
        # a history gets deep (a fault that finds its target, a write that
        # lands), and any allowed one the rest, so it also leaves the path
        # steering would simulate.
        others = sorted(allowed.values, key=render)
        return others[(pick - 1) % len(others)]

    def seen(self, step: Step, outcome: Outcome, before: Model) -> None:
        event(f"step {step.kind}")
        if outcome != nominal(before, step):
            event(f"off the nominal path at {step.kind}")
        if len(self.history) == MAX_STEPS:
            event("a history as long as a steered program")


class Simulated(Answering):
    """From any budget, on a clean disk or under any disk plan."""

    @initialize(budget=st.integers(1, 3), disk=st.just(CLEAN_DISK) | disks)
    def start(self, budget: int, disk: Expected) -> None:
        self.begin(Model.start(budget, disk))


Simulated.TestCase.settings = settings(max_examples=150, stateful_step_count=24, deadline=None)
TestSimulated = Simulated.TestCase


#: Every request a driver can get, from each class's own schema.
requests: Final = st.one_of(*[of_class(c) for c in (Fault, Restart, Want, Absorb)])


class Unsteered(Answering):
    """Any step the schema has, offered or not, such as requests to a driver Root
    gave up on, wants past the budget and halts. The machine counts each driver's
    requests and give-ups itself, from the outcomes.

    A driver's requests are answered by restarts numbered 1 to the budget,
    then one give-up, then gone, each on the path its request names (counted).
    A want of a driver given up on asks nothing and leaves Root as it was, and
    a look shows it gone, until a reset (gone)."""

    def __init__(self) -> None:
        super().__init__()
        self.requests: Counter[Driver] = Counter()
        self.given_up: set[Driver] = set()

    @initialize(disk=st.just(CLEAN_DISK) | disks)
    def start(self, disk: Expected) -> None:
        self.begin(Model.start(BUDGET, disk))

    @rule(step=steps, pick=PICK)
    def any_step(self, step: Step, pick: int) -> None:
        self.take(step, pick)

    @rule(step=requests, pick=PICK)
    def any_request(self, step: Step, pick: int) -> None:
        """Often enough on one driver to reach its give-up and go past it."""
        self.take(step, pick)

    def the_console_and_the_clock_are_kept(self) -> None:
        """Not an invariant here, since an unoffered step may spend serial or timer."""

    def seen(self, step: Step, outcome: Outcome, before: Model) -> None:
        match step:
            case Reset() | CrashPut():
                self.requests.clear()
                self.given_up.clear()
            case Fault() | Restart() | Want() | Absorb():
                want = nth_answer(step, self.requests[step.driver])
                if outcome != want:
                    raise AssertionError(f"{step!r}: {render(outcome)}, expected {render(want)}")
                self.requests[step.driver] += 1
                if isinstance(outcome, GaveUp):
                    self.given_up.add(step.driver)
                    event(f"gave up {step.driver}")

    @invariant()
    def a_driver_given_up_on_stays_gone(self) -> None:
        for driver in sorted(self.given_up):
            want = Want(kind="want", driver=driver)
            if self.model.expect(want) != expect(Status.UNASKED):
                raise AssertionError(f"a want of {driver}, which is gone, is sent to Root")
            settled = self.model.root.settled(self.requests)
            if self.model.after(want, Status.UNASKED).root.key() != settled.key():
                raise AssertionError(f"a want of {driver}, which is gone, changed Root")
            if self.model.expect(Look(kind="look", driver=driver)) != expect(
                Condition("gone", "gave_up")
            ):
                raise AssertionError(f"{driver} was given up on and does not look gone")


Unsteered.TestCase.settings = settings(max_examples=150, stateful_step_count=30, deadline=None)
TestUnsteered = Unsteered.TestCase


def test_unsteered_runs_reach_gone_drivers() -> None:
    """Coverage for `Unsteered`. Its invariant judges a driver given up on,
    and steps that follow a give-up, in a good share of runs."""
    reached: Counter[str] = Counter()

    class Counting(Unsteered):
        def seen(self, step: Step, outcome: Outcome, before: Model) -> None:
            if isinstance(step, Fault | Restart | Want | Absorb) and step.driver in self.given_up:
                reached[f"{step.kind} of a gone driver"] += 1
            if self.given_up:
                reached["steps after a give-up"] += 1
            super().seen(step, outcome, before)

    run = settings(
        max_examples=300,
        stateful_step_count=30,
        deadline=None,
        derandomize=True,
        database=None,
        phases=[Phase.generate],
    )
    run_state_machine_as_test(Counting, settings=run)  # type: ignore[no-untyped-call]
    wanted = {f"{kind} of a gone driver" for kind in ("fault", "restart", "want", "absorb")}
    assert reached.keys() >= wanted, sorted(reached.items())
    assert reached["steps after a give-up"] > 300, sorted(reached.items())


class Forgetful(Answering):
    """A system whose remove reports ok and removes nothing: a read of that
    file gives back what was last put there. Honest otherwise."""

    def __init__(self) -> None:
        super().__init__()
        self.content: dict[int, int] = {}
        self.removed: dict[int, int] = {}

    @initialize()
    def clean(self) -> None:
        self.begin(Model.start(3, CLEAN_DISK))

    def begin(self, model: Model) -> None:
        """Only the three families the defect needs, so a run reaches it."""
        super().begin(model)
        self.offers = {name: self.offers[name] for name in ("put", "remove", "get")}

    def perform(self, step: Step, pick: int) -> Outcome:
        honest = super().perform(step, pick)
        match step:
            case Get(file=f) if f in self.removed:
                return Seed(self.removed[f])
            case Put(file=f, seed=s):
                self.removed.pop(f, None)
                self.content.pop(f, None)
                if honest is Status.OK:
                    self.content[f] = s
            case Remove(file=f) if honest is Status.OK and f in self.content:
                self.removed[f] = self.content.pop(f)  # the defect: still readable
            case _:
                pass
        return honest


def test_a_remove_that_removes_nothing_is_caught() -> None:
    """The judged law can fail: the read after the remove is reported, as a
    content the model does not allow."""
    # No shrinking: only the defect can fail this machine, so the first
    # failure is already the predicted one.
    run = settings(
        max_examples=100,
        deadline=None,
        derandomize=True,
        database=None,
        phases=[Phase.generate],
    )
    with pytest.raises(AssertionError, match=r"Get\(.*got seed:\d+, allowed \["):
        run_state_machine_as_test(Forgetful, settings=run)  # type: ignore[no-untyped-call]


KINDS: Final = frozenset(OFFERS) - {"request"} | {"fault", "restart"}


def test_every_family_is_reached() -> None:
    """Coverage: one derandomized run takes a step of every kind, and its
    aimed faults mostly find their target. A rule whose precondition never
    holds would otherwise pass unnoticed.

    1000 examples, not fewer: Hypothesis enables a random subset of rules in
    each test case (swarm testing), and `disarm` needs `put`, `arm` and
    itself enabled together. At 300 examples two seeds of ten never reached
    it; at 1000 each of six seeds reached it 20 to 63 times (W22)."""
    reached: Counter[str] = Counter()

    class Counting(Simulated):
        def seen(self, step: Step, outcome: Outcome, before: Model) -> None:
            reached[step.kind] += 1
            if isinstance(step, Arm):
                reached[f"arm {render(outcome)}"] += 1
            if isinstance(step, Get) and step.file in self.contents.known:
                reached["known content read"] += 1

    run = settings(
        max_examples=1000,
        stateful_step_count=24,
        deadline=None,
        derandomize=True,
        database=None,
        phases=[Phase.generate],
    )
    run_state_machine_as_test(Counting, settings=run)  # type: ignore[no-untyped-call]
    assert reached.keys() >= KINDS, sorted(reached.items())
    assert reached["arm present"] > reached["arm absent"], sorted(reached.items())
    assert reached["known content read"] > 100, sorted(reached.items())


def test_the_rules_are_the_offers() -> None:
    """One rule per family steering can offer, and no other: a family added
    to `steer.offers` without a rule would never run here."""
    rules = {r.function.__name__ for r in Simulated().rules}
    assert rules == {name.replace("-", "_") for name in OFFERS}


@given(model=states())
def test_offers_name_only_what_can_matter(model: Model) -> None:
    """Every offered family is a known one, the workload is always offered,
    and the conditional families appear exactly when their condition holds
    (the preconditions of the machine's rules)."""
    found = set(offers(model))
    assert found <= set(OFFERS)
    assert {"put", "get", "overwrite", "remove", "rename", "arm", "corrupt", "look"} <= found
    assert ("disarm" in found) == (model.storage.armed is not None)
    assert ("request" in found) == bool(requestable(model))
    assert ("reset" in found) == ("crash-put" in found) == (not model.storage.damaged)
    assert ("rewant" in found) == bool(model.orch.wanted)
    event(f"offered {len(found)} of {len(OFFERS)}")


def put(file: int, seed: int) -> tuple[Step, Outcome]:
    return Put(kind="put", file=file, seed=seed), Status.OK


def remove(file: int, seen: Outcome = Status.OK) -> tuple[Step, Outcome]:
    return Remove(kind="remove", file=file), seen


def rename(src: int, dst: int, seen: Outcome = Status.OK) -> tuple[Step, Outcome]:
    return Rename(kind="rename", src=src, dst=dst), seen


def accepts(history: list[tuple[Step, Outcome]], file: int, read: Outcome) -> bool:
    """Whether `Contents`, taught `history`, lets a get of `file` read `read`."""
    contents = Contents()
    for step, seen in history:
        contents.check(step, seen)
        contents.learn(step, seen)
    get = Get(kind="get", file=file)
    try:
        contents.check(get, read)
    except AssertionError:
        return False
    return True


@pytest.mark.parametrize(
    ("history", "file", "read", "accepted"),
    [
        pytest.param([put(0, 7)], 0, Seed(7), True, id="put-reads-its-seed"),
        pytest.param([put(0, 7)], 0, Seed(8), False, id="put-refuses-another-seed"),
        pytest.param([put(0, 7), remove(0)], 0, Status.ENOENT, True, id="remove-reads-absent"),
        pytest.param([put(0, 7), remove(0)], 0, Seed(7), False, id="remove-refuses-old-seed"),
        pytest.param(
            [put(0, 7), remove(0, Status.EIO)], 0, Seed(9), True, id="failed-remove-forgets"
        ),
        pytest.param([put(0, 7), rename(0, 1)], 1, Seed(7), True, id="rename-moves-seed"),
        pytest.param([put(0, 7), rename(0, 1)], 1, Status.ENOENT, False, id="rename-target-held"),
        pytest.param([put(0, 7), rename(0, 1)], 0, Seed(7), False, id="rename-source-absent"),
        pytest.param(
            [put(0, 7), put(1, 8), rename(0, 1, Status.EEXIST)],
            1,
            Seed(7),
            False,
            id="refused-rename-moves-nothing",
        ),
        pytest.param(
            [put(0, 7), (CrashPut(kind="crash-put", file=0, seed=9, after_ms=0), Status.OK)],
            0,
            Status.DIFFERS,
            True,
            id="crash-put-forgets",
        ),
        pytest.param(
            [put(0, 7), put(1, 8), (Corrupt(kind="corrupt", region="fat", file=1), Status.PRESENT)],
            0,
            Seed(3),
            True,
            id="corrupt-metadata-forgets-every-file",
        ),
        pytest.param([put(0, 7)], 0, Status.EIO, True, id="an-error-is-no-content"),
    ],
)
def test_contents_follows_each_outcome(
    history: list[tuple[Step, Outcome]], file: int, read: Outcome, accepted: bool
) -> None:
    """`Contents`, row by row: what a reported outcome teaches the table, and
    which later reads it then refuses."""
    assert accepts(history, file, read) is accepted
