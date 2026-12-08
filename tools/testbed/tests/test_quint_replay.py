"""The fault model's Root against the Quint spec of Root (`specs/root`).

`packages.quint-root-lines` holds the spec's traces as lines, an input per
step followed by the decide, reply and observe lines the spec answered.
`RootModel` speaks only of the four drivers under one budget, so each trace is
projected. A driver fault becomes a settled `Fault`, and an accepted
RESTART_CHILD a settled `Restart`, the model's own reading of a want. Every
other step is skipped, and the projection ends where a committed spec first
changes the drivers' budget, which `RootModel` cannot express.

Laws, checked after every step rather than only at the end

- agreement, `expect` of a projected step is exactly the spec's outcome, `after`
  accepts it, and every driver's chart matches the spec's record
- sound projection, a skipped step leaves every driver's record as it was
- no vacuity, the manifest counts every trace read, and the corpus reaches each
  class of projected step and outcome. A trace about slots or the fence may
  project nothing, so reach is judged over the corpus, not per trace

This is differential agreement over a finite corpus, evidence and not a proof.

Each planted defect, on a copy of the tree, fails the tests named for the
reason given, out of 80 on the 78-trace corpus.

| Planted defect | Caught by | Failed |
|---|---|---|
| `has_budget` uses `<=` | agreement, a restart past the budget | 6 |
| `expect` counts `spent`, not `spent + 1` | agreement, the count | 48 |
| `expect` allows every outcome | agreement, exact equality | 48 |
| commanded restarts skipped | sound projection | 23 |
| the projection never stops at a changed budget | agreement, a give-up under the new budget | 42 |
"""

from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path
from typing import Final, Literal

import pytest
from pydantic import BaseModel, ConfigDict

from chryso_testbed.faults import (
    DRIVERS,
    Driver,
    Fault,
    Restart,
    RootModel,
    expect,
)
from chryso_testbed.outcomes import GaveUp, Outcome, Restarted, Status

HEADER: Final = "quint-root-lines 1"
# interfaces/system_abi.zig names the drivers children 0 to 3 in this order.
CHILD: Final[dict[int, Driver]] = dict(enumerate(DRIVERS))


class Image(BaseModel):
    """The `image` line, the constants a trace boots Root on."""

    model_config = ConfigDict(frozen=True, extra="ignore")

    drivers: str
    driver_budget: int
    hard_max: int


class Decide(BaseModel):
    model_config = ConfigDict(frozen=True, extra="forbid")

    child: int
    action: Literal[
        "resume", "giveup_budget", "giveup_no_entry", "ignore_gone", "hold", "quarantine"
    ]
    record: str
    spec: Literal["absent", "applied", "unchanged"]
    seq: int


@dataclass(frozen=True, slots=True)
class Observed:
    """An `observe` line, what the replay compares. Each record keeps only the
    state and lifetime, the two facts `RootModel` holds."""

    retained: int
    budgets: tuple[int, ...]
    records: dict[int, tuple[str, int]]


@dataclass(frozen=True, slots=True)
class Step:
    line: int
    kind: str
    decide: Decide | None
    after: Observed


def fields(line: str) -> dict[str, str]:
    return dict(token.split("=", 1) for token in line.split(" ")[1:])


def observed(line: str) -> Observed:
    f = fields(line)
    records: dict[int, tuple[str, int]] = {}
    for entry in f["records"].split(","):
        child, state, lifetime, *_ = entry.split(":")
        records[int(child)] = (state, int(lifetime))
    budgets = tuple(int(b) for b in f["budgets"].split(","))
    return Observed(int(f["retained"]), budgets, records)


@dataclass(frozen=True, slots=True)
class Trace:
    name: str
    image: Image
    boot: Observed
    steps: tuple[Step, ...]


def parse(path: Path) -> Trace:
    """One `.lines` file. A shape the converter never writes fails the read."""
    lines = path.read_text().splitlines()
    assert lines[0].startswith("image "), f"{path.name} has no image line"
    assert lines[1].startswith("observe "), f"{path.name} has no boot observation"
    assert lines[-1] == "end", f"{path.name} has no end line"
    image = Image.model_validate_strings(fields(lines[0]))
    steps: list[Step] = []
    at = 2
    while lines[at] != "end":
        start, head = at, lines[at]
        at += 1
        decide = None
        if lines[at].startswith("decide "):
            decide = Decide.model_validate_strings(fields(lines[at]))
            at += 1
        if lines[at].startswith("reply "):
            at += 1
        assert lines[at].startswith("observe "), f"{path.name}:{at + 1} expected observe"
        kind = head.split(" ", 1)[0]
        steps.append(Step(start + 1, kind, decide, observed(lines[at])))
        at += 1
    return Trace(path.name, image, observed(lines[1]), tuple(steps))


def corpus() -> Path:
    root = os.environ.get("CHRYSO_QUINT_LINES")
    if root is None:
        pytest.fail("CHRYSO_QUINT_LINES is not set")
    return Path(root)


FILES: Final = (
    sorted(Path(os.environ["CHRYSO_QUINT_LINES"]).glob("*.lines"))
    if "CHRYSO_QUINT_LINES" in os.environ
    else []
)

# --- the projection --------------------------------------------------------------


def outcome(kind: str, decide: Decide) -> Outcome:
    """The spec's decision as `RootModel` names it."""
    lifetime = int(decide.record.split(":")[1])
    match decide.action:
        case "resume":
            return Restarted("restart" if kind == "fault" else "debug-restart", lifetime)
        case "giveup_budget":
            return GaveUp("budget-exhausted")
        case "ignore_gone":
            return Status.GONE
        case other:
            raise AssertionError(f"a driver decision RootModel cannot name: {other}")


def budget(image: Image, seen: Observed, child: int) -> int:
    """A driver's budget as the spec's `specBudget` gives it. Budgets are
    columns by child id."""
    spec = seen.budgets[child]
    if seen.retained == 0 or spec == 0:
        return image.driver_budget
    return min(spec, image.hard_max)


def driver_step(step: Step) -> Fault | Restart | None:
    """`h`, or None for a step `RootModel` does not speak of."""
    if step.decide is None or step.decide.child not in CHILD:
        return None
    driver = CHILD[step.decide.child]
    if step.kind == "fault":
        return Fault(kind="fault", driver=driver, settle=True)
    if step.kind == "cmd":
        return Restart(kind="restart", driver=driver, settle=True)
    return None


def drivers_of(seen: Observed) -> dict[Driver, tuple[str, int]]:
    return {driver: seen.records[child] for child, driver in CHILD.items()}


def charts_of(model: RootModel) -> dict[Driver, tuple[str, int]]:
    names = {"running": "live", "gone": "gone"}
    return {
        d: (names.get(model.chart(d).at, model.chart(d).at), model.chart(d).model.spent)
        for d in DRIVERS
    }


@dataclass(frozen=True, slots=True)
class Replayed:
    projected: int
    classes: frozenset[tuple[str, str]]


def replay(trace: Trace) -> Replayed:
    """Every step through `RootModel` up to the first changed budget."""
    assert trace.image.drivers == ",".join(str(c) for c in CHILD), f"{trace.name}: drivers"
    model = RootModel(trace.image.driver_budget)
    assert charts_of(model) == drivers_of(trace.boot), f"{trace.name}: boot records"
    before = trace.boot
    projected = 0
    classes: set[tuple[str, str]] = set()
    for step in trace.steps:
        where = f"{trace.name}:{step.line}"
        if any(budget(trace.image, step.after, c) != trace.image.driver_budget for c in CHILD):
            break
        h = driver_step(step)
        if h is None:
            assert drivers_of(step.after) == drivers_of(before), (
                f"{where}: a skipped {step.kind} changed a driver's record"
            )
        else:
            assert step.decide is not None
            want = outcome(step.kind, step.decide)
            assert model.expect(h) == expect(want), f"{where}: {model.expect(h)} is not {want}"
            model = model.after(h, want)
            assert charts_of(model) == drivers_of(step.after), f"{where}: driver records"
            projected += 1
            classes.add(
                (step.kind, type(want).__name__ if not isinstance(want, Status) else want.name)
            )
        before = step.after
    return Replayed(projected, frozenset(classes))


# --- the laws ----------------------------------------------------------------------


@pytest.mark.parametrize("path", [pytest.param(p, id=p.stem) for p in FILES])
def test_the_fault_model_agrees_with_the_spec(path: Path) -> None:
    """A trace about slots or the fence projects nothing and checks only that
    its steps leave the drivers alone. Reach is the corpus law's to judge."""
    replay(parse(path))


def test_every_trace_was_read() -> None:
    header, count = (corpus() / "manifest.txt").read_text().splitlines()
    files = sorted(corpus().glob("*.lines"))
    assert header == HEADER
    assert count == f"count {len(files)}"


def test_the_corpus_reaches_every_class() -> None:
    reached: set[tuple[str, str]] = set()
    for path in sorted(corpus().glob("*.lines")):
        reached |= replay(parse(path)).classes
    assert reached >= {
        ("fault", "Restarted"),
        ("fault", "GaveUp"),
        ("fault", "GONE"),
        ("cmd", "Restarted"),
        ("cmd", "GaveUp"),
    }, sorted(reached)
