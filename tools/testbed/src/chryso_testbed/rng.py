"""Laws over the RNG's boot line and `/dev/chrysorng` record.

Each returns the violations it found:

- `clean_boot`: the first jitter report seeds a healthy generator.
- `degraded_boot`: a refused jitter report leaves it degraded on the fallback.
- `recovered`: one reseed makes it healthy, and every drained byte is counted.
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Final

from chryso_testbed.frames import Frame

#: What a degraded key may give before it must seek entropy (rng_drbg.h).
RETRY: Final = 1 << 16
BOOT_LINE: Final = r"RNG\|quality=(\w+)\|source=(\w+)\|health=(\w+)"

QUALITY: Final = ("unseeded", "degraded", "healthy")
SOURCE: Final = ("none", "jitter", "fallback")


@dataclass(frozen=True, slots=True)
class Boot:
    quality: str
    source: str
    health: str

    @classmethod
    def parse(cls, line: str) -> Boot:
        match = re.search(BOOT_LINE, line)
        if match is None:
            raise ValueError(f"no RNG boot line in {line!r}")
        return cls(*match.groups())


@dataclass(frozen=True, slots=True)
class Status:
    quality: str
    source: str
    incarnation: int
    accepted: int
    overrun: int
    unhealthy: int
    empty: int
    short: int
    bytes: int
    until_reseed: int

    @classmethod
    def of(cls, frame: Frame) -> Status:
        def number(key: str) -> int:
            return int(frame.get(key))

        return cls(
            QUALITY[number("quality")],
            SOURCE[number("source")],
            number("incarnation"),
            number("accepted"),
            number("overrun"),
            number("unhealthy"),
            number("empty"),
            number("short"),
            number("bytes"),
            number("until_reseed"),
        )

    @property
    def rejected(self) -> tuple[int, int, int, int]:
        return (self.overrun, self.unhealthy, self.empty, self.short)


def _differ(what: str, got: object, wanted: object) -> list[str]:
    return [] if got == wanted else [f"{what} is {got}, wanted {wanted}"]


def clean_boot(boot: Boot, status: Status) -> list[str]:
    return [
        *_differ("boot line", boot, Boot("healthy", "jitter", "ok")),
        *_differ("quality", (status.quality, status.source), ("healthy", "jitter")),
        *_differ("rejected reports", status.rejected, (0, 0, 0, 0)),
    ]


def degraded_boot(boot: Boot, status: Status) -> list[str]:
    out = [
        *_differ("boot line", boot, Boot("degraded", "fallback", "stuck")),
        *_differ("quality", (status.quality, status.source), ("degraded", "fallback")),
        *_differ("accepted reports", status.accepted, 1),
        *_differ("rejected reports", status.rejected, (0, 1, 0, 0)),
    ]
    if status.until_reseed > RETRY:
        out.append(f"a degraded key may give {status.until_reseed} bytes, over {RETRY}")
    return out


def recovered(before: Status, after: Status, drained: int) -> list[str]:
    out = [
        *_differ("quality", (after.quality, after.source), ("healthy", "jitter")),
        *_differ("accepted reports", after.accepted, before.accepted + 1),
        *_differ("rejected reports", after.rejected, before.rejected),
        *_differ("incarnation", after.incarnation, before.incarnation),
    ]
    if after.bytes - before.bytes < drained:
        out.append(f"{after.bytes - before.bytes} bytes counted for {drained} drained")
    return out
