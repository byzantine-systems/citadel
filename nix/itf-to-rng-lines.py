"""Turns the RNG spec's ITF traces into lines the C replay reads.

The C host suites have no JSON reader, so each trace becomes a `.lines` file.
A `policy` line comes from `Boot`, then every step gives its input and answer
on one line and the state after it on an `observe` line.

Usage: itf-to-rng-lines.py TRACES_DIR OUT_DIR
"""

import logging
import sys
from pathlib import Path

from itf import (
    Malformed,
    Value,
    Variant,
    at,
    boolean,
    integer,
    record,
    run,
    snake,
    states_of,
    variant,
)

log = logging.getLogger("itf-to-rng-lines")

POLICY = ("interval", "retry", "max_request", "charge", "min_seed", "capacity")
REPORTS = ("accepted", "overrun", "unhealthy", "empty", "short")
SOURCES = {"NoSource": "none", "Jitter": "jitter", "Fallback": "fallback"}


def source(raw: Value) -> str:
    return SOURCES[variant(raw).tag]


def observe_line(raw: Value) -> str:
    s = record(raw)
    reports = ",".join(str(integer(at(s, name))) for name in REPORTS)
    return (
        f"observe quality={snake(variant(at(s, 'quality')).tag)}"
        f" source={source(at(s, 'source'))} until={integer(at(s, 'until'))}"
        f" reports={reports} requests={integer(at(s, 'requests'))}"
        f" bytes={integer(at(s, 'bytes'))}"
    )


def step_line(last: Value) -> str:
    match last:
        case Variant(tag="Absorb", value=value):
            payload = record(value)
            report = record(at(payload, "report"))
            return (
                f"absorb source={source(at(report, 'source'))}"
                f" healthy={int(boolean(at(report, 'healthy')))}"
                f" len={integer(at(report, 'len'))}"
                f" verdict={snake(variant(at(payload, 'verdict')).tag)}"
            )
        case Variant(tag="Take", value=value):
            payload = record(value)
            return (
                f"take len={integer(at(payload, 'len'))}"
                f" result={snake(variant(at(payload, 'result')).tag)}"
                f" granted={integer(at(payload, 'granted'))}"
            )
        case Variant(tag="Restart"):
            return "restart"
        case _:
            raise Malformed(f"unknown event {last!r}")


def convert(trace: Path) -> list[str]:
    states = states_of(trace)
    boot = variant(states[0].get("last", False))
    if boot.tag != "Boot":
        raise Malformed("the first state is not Boot")
    policy = record(boot.value)
    lines = [
        "policy " + " ".join(f"{k}={integer(at(policy, k))}" for k in POLICY),
        observe_line(at(states[0], "rng")),
    ]
    for index, state in enumerate(states[1:], start=1):
        try:
            lines += [step_line(at(state, "last")), observe_line(at(state, "rng"))]
        except Malformed as exc:
            raise Malformed(f"step {index}: {exc}") from exc
    lines.append("end")
    return lines


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(name)s: %(message)s")
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    sys.exit(run(log, "quint-rng-lines", convert, Path(sys.argv[1]), Path(sys.argv[2])))
