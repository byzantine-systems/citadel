"""Laws of `pool.LiveWindow`, one slot's liveness window, as a state machine.

After every input the window keeps `missed` and `unknown_run` within
`hang_rounds` and `grace` within `grace_rounds`, holds an open round exactly
while in one, never lowers a counter within a generation, and calls a slot
hung only at `hang_rounds` misses. `missed` is also held to the run of silent
closes since the last answer, which the machine counts itself.

| Planted defect | Killed by |
|---|---|
| a miss past `hang_rounds` still counts | bounded |
| an unknown run past `hang_rounds` still counts | bounded |
| an answer leaves `missed` as it was | counted |
"""

from __future__ import annotations

from collections import Counter
from dataclasses import dataclass
from typing import Any

from hypothesis import settings
from hypothesis import strategies as st
from hypothesis.stateful import (
    RuleBasedStateMachine,
    initialize,
    invariant,
    precondition,
    rule,
    run_state_machine_as_test,
)

from chryso_testbed.pool import LiveWindow

VERDICTS = frozenset({"unknown", "healthy", "busy", "hung"})
#: Small values, so rounds, echoes and ticks meet and miss each other often.
small = st.integers(0, 4)


@dataclass(slots=True)
class Heard:
    """What the machine knows of the open round, from its own inputs."""

    kind: str
    round: int = 0
    ticks: int = 0
    baseline: int | None = None
    best: int = 0  # 0 nothing, 1 silent, 2 moved, 3 answered


class Window(RuleBasedStateMachine):
    """Inputs as `chryso_heartbeat` receives them, each drawn near the
    window's current state. Beside the window the machine keeps its own
    account of the contract, from the inputs alone: what each round heard,
    the grace left and the run of silent closes."""

    window: LiveWindow
    silent: int
    grace: int
    progress: int | None
    heard: Heard | None

    @initialize(hang=st.integers(1, 4), grace=st.integers(0, 3))
    def unstarted(self, hang: int, grace: int) -> None:
        self.window = LiveWindow(hang, grace, grace=grace)
        self.begin()

    def begin(self) -> None:
        self.silent, self.grace = 0, self.window.grace_rounds
        self.progress, self.heard = None, None

    def feed(self, item: dict[str, Any]) -> None:
        before, self.window = self.window, self.window.step(item)
        after = self.window
        if after.generation != before.generation:
            self.begin()
            return
        for counter in ("issued", "lost", "refused"):
            assert getattr(after, counter) >= getattr(before, counter), counter
        match item:
            case {"kind": "issued" | "lost" | "refused" as kind} if after.open and not before.open:
                self.heard = Heard(kind, item.get("round", 0), item.get("ticks", 0), self.progress)
            case {"kind": "answer", "facts": {"generation": g} as facts} if g == after.generation:
                self.hear(facts)
            case {"kind": "close"} if self.heard is not None:
                self.judge(self.heard)
                self.heard = None

    def hear(self, facts: dict[str, int]) -> None:
        p = facts["progress"]
        if (h := self.heard) is not None:
            if (
                h.kind == "issued"
                and facts["round_echo"] >= h.round
                and facts["heartbeat_ticks"] >= h.ticks
            ):
                h.best = max(h.best, 3)
            elif h.baseline is not None and p > h.baseline:
                h.best = max(h.best, 2)
            else:
                h.best = max(h.best, 1)
        self.progress = p if self.progress is None else max(p, self.progress)

    def judge(self, h: Heard) -> None:
        if h.kind != "issued" or h.best == 0:
            return  # an unknown round counts no miss and spends no grace
        if h.best >= 2:
            self.silent, self.grace = 0, max(0, self.grace - 1)
        elif self.grace > 0:
            self.grace -= 1
        else:
            self.silent += 1

    @rule(generation=st.integers(1, 3))
    def start(self, generation: int) -> None:
        self.feed({"kind": "start", "generation": generation})

    @rule(
        bump=st.runner().flatmap(
            lambda self: st.tuples(st.integers(self.window.round - 1, self.window.round + 2), small)
        )
    )
    def issued(self, bump: tuple[int, int]) -> None:
        round_, ticks = bump
        self.feed({"kind": "issued", "round": round_, "ticks": ticks})

    @rule()
    def lost(self) -> None:
        self.feed({"kind": "lost"})

    @rule(why=st.sampled_from(["busy", "stopped"]))
    def refused(self, why: str) -> None:
        self.feed({"kind": "refused", "why": why})

    @rule(
        facts=st.runner().flatmap(
            lambda self: (
                st.none()
                | st.fixed_dictionaries(
                    {
                        "generation": st.sampled_from([self.window.generation, 9]),
                        "round_echo": small,
                        "progress": small,
                        "heartbeat_ticks": small,
                    }
                )
            )
        )
    )
    def answer(self, facts: dict[str, int] | None) -> None:
        self.feed({"kind": "answer", "facts": facts})

    @rule()
    def close(self) -> None:
        self.feed({"kind": "close"})

    def between_rounds(self) -> bool:
        return self.window.phase() == "between_rounds"

    @precondition(between_rounds)
    @rule(ticks=small)
    def a_round_nobody_answers(self, ticks: int) -> None:
        """Issue, hear an echo of an older round with no new progress, close."""
        r = self.window.round + 1
        p = self.progress or 0
        self.feed({"kind": "issued", "round": r, "ticks": ticks})
        facts = {"generation": self.window.generation, "round_echo": r - 1, "progress": p}
        self.feed({"kind": "answer", "facts": facts | {"heartbeat_ticks": ticks}})
        self.feed({"kind": "close"})

    @precondition(between_rounds)
    @rule(ticks=small)
    def a_round_that_is_answered(self, ticks: int) -> None:
        """Issue, hear the round echoed with its ticks, close."""
        r = self.window.round + 1
        self.feed({"kind": "issued", "round": r, "ticks": ticks})
        facts = {"generation": self.window.generation, "round_echo": r, "progress": 0}
        self.feed({"kind": "answer", "facts": facts | {"heartbeat_ticks": ticks}})
        self.feed({"kind": "close"})

    @invariant()
    def bounded(self) -> None:
        w = self.window
        assert 0 <= w.missed <= w.hang_rounds
        assert 0 <= w.unknown_run <= w.hang_rounds
        assert 0 <= w.grace <= w.grace_rounds

    @invariant()
    def a_round_is_open_exactly_in_one(self) -> None:
        assert (self.window.open is not None) == (self.window.phase() == "in_round")

    @invariant()
    def hung_only_at_the_limit(self) -> None:
        w = self.window
        assert w.verdict in VERDICTS
        if w.verdict == "hung":
            assert w.missed == w.hang_rounds

    @invariant()
    def counted(self) -> None:
        """`missed` is the run of silent closes past grace, capped."""
        assert self.window.missed == min(self.silent, self.window.hang_rounds)
        assert self.window.grace == self.grace


Window.TestCase.settings = settings(max_examples=300, stateful_step_count=40, deadline=None)
TestWindow = Window.TestCase


def test_runs_reach_a_hang_and_go_past_it() -> None:
    """Coverage for `Window`: a good share of runs call a slot hung and then
    miss again, which is where the caps and the reset are judged."""
    reached: Counter[str] = Counter()

    class Counting(Window):
        def feed(self, item: dict[str, Any]) -> None:
            hung = self.window.verdict == "hung"
            super().feed(item)
            if hung and item["kind"] == "close":
                reached["past a hang"] += 1
            reached["hung"] += self.window.verdict == "hung"

    run_state_machine_as_test(  # type: ignore[no-untyped-call]
        Counting, settings=settings(max_examples=200, stateful_step_count=40, deadline=None)
    )
    assert reached["hung"] > 0, reached
    assert reached["past a hang"] > 0, reached
