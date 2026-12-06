"""What a guest that stopped answering was doing, read through QMP before it
is killed.

The reads go from the outside in. QEMU that does not answer QMP is itself
stuck, so the guest is not the cause. Otherwise the program counter, sampled
with the guest paused, tells an idle guest (waiting for something that never
comes) from a busy one (looping, or starving the rest). The UART and the
interrupt controller then show whether the console path still owes the guest
an interrupt.

Only registers that can be read without effect are read: not the UART's data
register, which takes a byte, and not the interrupt controller's acknowledge
register.

Laws (`tests/test_freeze.py`): `sample` reads back the program counter and
exception level of any register dump, `words` every word of any memory dump,
and `doing` is `idle` exactly when every sample is the same kernel address.
"""

from __future__ import annotations

import re
from collections.abc import Sequence
from dataclasses import dataclass
from typing import Final, Literal

#: Address and word count of each register bank, on QEMU's `virt`. The UART's
#: interrupt is 33, so it is bit 1 of the second word of each GIC bank.
REGISTERS: Final = {
    "uart_fr": (0x09000018, 1),
    "uart_imsc_ris_mis": (0x09000038, 3),
    "gic_enabled": (0x08000104, 1),
    "gic_pending": (0x08000204, 1),
    "gic_active": (0x08000304, 1),
}

#: The RAM seL4 uses on this board, for a full dump.
RAM: Final = (0x60000000, 0x60000000)

#: Traced for a moment while a character is typed.
TRACES: Final = ("pl011_*", "gic_*")

_PC = re.compile(r"\bPC=([0-9a-f]{16})")
_EL = re.compile(r"\bPSTATE=.*?\bEL([0-3])")
_WORD = re.compile(r"\b0x([0-9a-f]{8})\b")

Doing = Literal["idle", "busy"]


@dataclass(frozen=True, slots=True)
class Sample:
    """Where the CPU was, as its program counter and exception level."""

    pc: int
    el: int


def sample(registers: str) -> Sample:
    """The sample in HMP `info registers`, or ValueError if it holds none."""
    pc, el = _PC.search(registers), _EL.search(registers)
    if pc is None or el is None:
        raise ValueError(f"not an aarch64 register dump: {registers[:80]!r}")
    return Sample(int(pc[1], 16), int(el[1]))


def words(dump: str) -> list[int]:
    """The words of an HMP `xp /Nwx` dump, in order."""
    return [int(w, 16) for w in _WORD.findall(dump)]


def doing(samples: Sequence[Sample]) -> Doing:
    """`idle` if the CPU never left one kernel address (seL4's idle thread
    waits for an interrupt there), else `busy`."""
    places = set(samples)
    return "idle" if len(places) == 1 and all(s.el > 0 for s in places) else "busy"
