"""Laws of `chryso_testbed.freeze`. Dumps are rendered from drawn values in
QEMU 11.1.2's layout, so the drawn values are the oracle. The anchor is a dump
of a live, idle guest.

| Planted defect | Killed by |
|---|---|
| X00 read for the program counter | test_a_register_dump_reads_back |
| the exception level ignored in `doing` | test_idle_is_one_kernel_address |
| the first sample alone deciding `doing` | test_idle_is_one_kernel_address |
| the dump's address read as a word | test_a_memory_dump_reads_back |
"""

from __future__ import annotations

import pytest
from hypothesis import event, example, given
from hypothesis import strategies as st

from chryso_testbed.freeze import Sample, doing, sample, words

ADDRESS = st.integers(0, 2**64 - 1)
#: Few places, so that repeats are common.
SAMPLE = st.builds(Sample, st.sampled_from([0x80600113F8, 0x200000]), st.integers(0, 2))


def registers(s: Sample, x0: int) -> str:
    return (
        f"\r\nCPU#0\r\n PC={s.pc:016x} X00={x0:016x} X01={0:016x}\r\n"
        f"X29={0:016x} X30={0:016x}  SP={0:016x}\r\n"
        f"PSTATE={0x49:016x} ---- EL{s.el}h     FPCR=00000000 FPSR=00000010\r\n"
    )


@given(st.builds(Sample, ADDRESS, st.integers(0, 3)), ADDRESS)
@example(Sample(0x80600113F8, 2), 0).via("an idle guest on QEMU 11.1.2")
def test_a_register_dump_reads_back(s: Sample, x0: int) -> None:
    assert sample(registers(s, x0)) == s


def test_anything_else_is_refused() -> None:
    with pytest.raises(ValueError, match="not an aarch64 register dump"):
        sample("")


@given(st.lists(st.integers(0, 2**32 - 1), max_size=8), st.integers(0, 2**28 - 1))
def test_a_memory_dump_reads_back(values: list[int], at: int) -> None:
    lines = [
        f"{at * 16 + 4 * i:08x}: " + " ".join(f"0x{w:08x}" for w in values[i : i + 4])
        for i in range(0, len(values), 4)
    ]
    assert words("\r\n".join(lines) + "\r\n") == values


@given(st.lists(SAMPLE, min_size=1, max_size=6))
def test_idle_is_one_kernel_address(samples: list[Sample]) -> None:
    stuck = all(s.pc == samples[0].pc and s.el == samples[0].el for s in samples)
    want = "idle" if stuck and samples[0].el in {1, 2, 3} else "busy"
    event(want)
    assert doing(samples) == want
