"""Laws of the entropy judges (chryso_testbed.rng).

A nominal observation has no violation, and changing any one judged field is
reported. Planted defects, each run on a copy of the tree:

| Defect | Caught by |
|---|---|
| `degraded_boot` skips the boot line | test_any_changed_boot_field_is_reported |
| `recovered` skips the accepted count | test_any_changed_field_after_a_drain_is_reported |
| `recovered` ignores the byte count | test_uncounted_bytes_are_reported |
| `degraded_boot` skips the retry bound | test_a_degraded_key_is_bounded |
"""

from __future__ import annotations

from dataclasses import replace

import pytest
from hypothesis import given
from hypothesis import strategies as st

from chryso_testbed import rng
from chryso_testbed.frames import Frame

DEGRADED = rng.Boot("degraded", "fallback", "stuck")
counts = st.integers(0, 2**32)


@st.composite
def degraded(draw: st.DrawFn) -> rng.Status:
    return rng.Status(
        "degraded", "fallback", draw(st.integers(1, 64)), 1, 0, 1, 0, 0,
        draw(counts), draw(st.integers(0, rng.RETRY)),
    )  # fmt: skip


@st.composite
def drains(draw: st.DrawFn) -> tuple[rng.Status, rng.Status, int]:
    before = draw(degraded())
    drained = draw(st.integers(1, 2**20))
    after = replace(
        before,
        quality="healthy",
        source="jitter",
        accepted=before.accepted + 1,
        bytes=before.bytes + drained + draw(st.integers(0, 4096)),
    )
    return before, after, drained


@given(degraded())
def test_a_degraded_boot_is_accepted(status: rng.Status) -> None:
    assert rng.degraded_boot(DEGRADED, status) == []


@pytest.mark.parametrize(
    "boot",
    [
        rng.Boot("healthy", "jitter", "ok"),
        replace(DEGRADED, quality="healthy"),
        replace(DEGRADED, source="jitter"),
        replace(DEGRADED, health="ok"),
    ],
)
@given(status=degraded())
def test_any_changed_boot_field_is_reported(boot: rng.Boot, status: rng.Status) -> None:
    assert rng.degraded_boot(boot, status)[0].startswith("boot line is")


@given(degraded(), st.integers(1, 2**20))
def test_a_degraded_key_is_bounded(status: rng.Status, over: int) -> None:
    assert rng.degraded_boot(DEGRADED, replace(status, until_reseed=rng.RETRY + over))


@given(drains())
def test_a_recovery_is_accepted(drain: tuple[rng.Status, rng.Status, int]) -> None:
    assert rng.recovered(*drain) == []


@given(
    drains(),
    st.sampled_from(["accepted", "overrun", "unhealthy", "empty", "short", "incarnation"]),
    st.integers(1, 100),
)
def test_any_changed_field_after_a_drain_is_reported(
    drain: tuple[rng.Status, rng.Status, int], name: str, by: int
) -> None:
    before, after, drained = drain
    changed = replace(after, **{name: getattr(after, name) + by})
    assert len(rng.recovered(before, changed, drained)) == 1


@given(drains())
def test_uncounted_bytes_are_reported(drain: tuple[rng.Status, rng.Status, int]) -> None:
    before, after, drained = drain
    short = replace(after, bytes=before.bytes + drained - 1)
    assert len(rng.recovered(before, short, drained)) == 1


@given(drains())
def test_a_key_that_stayed_degraded_is_reported(
    drain: tuple[rng.Status, rng.Status, int],
) -> None:
    before, after, drained = drain
    assert rng.recovered(before, replace(after, quality="degraded"), drained)


def test_a_clean_boot_has_no_rejected_report() -> None:
    boot = rng.Boot.parse("x RNG|quality=healthy|source=jitter|health=ok")
    good = rng.Status("healthy", "jitter", 1, 1, 0, 0, 0, 0, 0, 0)
    assert rng.clean_boot(boot, good) == []
    assert rng.clean_boot(DEGRADED, good)
    assert rng.clean_boot(boot, replace(good, unhealthy=1))


def test_the_record_is_read_by_name() -> None:
    names = ("quality", "source", "health", "incarnation", "accepted", "overrun",
             "unhealthy", "empty", "short", "requests", "bytes", "until_reseed")  # fmt: skip
    values = (2, 1, 0, 3, 4, 5, 6, 7, 8, 9, 10, 11)
    fields = tuple((n, str(v)) for n, v in zip(names, values, strict=True))
    frame = Frame("RNG_STATUS.X", 0, "status", fields)
    assert rng.Status.of(frame) == rng.Status("healthy", "jitter", 3, 4, 5, 6, 7, 8, 10, 11)
