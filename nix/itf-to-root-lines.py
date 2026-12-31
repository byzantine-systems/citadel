"""Turns the Quint spec's ITF traces into lines the C replay reads.

The C host suites have no JSON reader, so each trace becomes a `.lines` file
of `key=value` records. An `image` line comes from `Boot`, then every step
gives its input line and the outputs Root must produce, ending in `observe`.
A malformed trace fails the conversion, naming the file and the step.

Usage: itf-to-root-lines.py TRACES_DIR OUT_DIR
"""

import json
import logging
import sys
from dataclasses import dataclass
from pathlib import Path

log = logging.getLogger("itf-to-root-lines")

type Value = (
    int | bool | str | list[Value] | tuple[Value, ...] | Record | Mapping | Variant
)
type Record = dict[str, Value]
type Mapping = dict[int, Value]


class Malformed(Exception):
    """A trace outside the shapes the spec writes."""


@dataclass(frozen=True, slots=True)
class Variant:
    """A sum-type value, its tag and payload."""

    tag: str
    value: Value


def decode(raw: object) -> Value:
    """One ITF value, by its form."""
    if isinstance(raw, (bool, str)):
        return raw
    if isinstance(raw, list):
        return [decode(item) for item in raw]
    if not isinstance(raw, dict):
        raise Malformed(f"unknown value {raw!r}")
    match raw:
        case {"#bigint": str(digits)} if len(raw) == 1:
            if not digits.lstrip("-").isdigit():
                raise Malformed(f"bad #bigint {digits!r}")
            return int(digits)
        case {"#set": list(items)} if len(raw) == 1:
            # ITF sets are unordered, so their JSON text orders them.
            ordered = sorted(items, key=lambda item: json.dumps(item, sort_keys=True))
            return [decode(item) for item in ordered]
        case {"#tup": list(items)} if len(raw) == 1:
            return tuple(decode(item) for item in items)
        case {"#map": list(pairs)} if len(raw) == 1:
            return {integer(decode(key)): decode(value) for key, value in pairs}
        case {"tag": str(name), "value": value} if len(raw) == 2:
            return Variant(name, decode(value))
    if any(str(key).startswith("#") for key in raw):
        raise Malformed(f"unknown form {sorted(map(str, raw))}")
    return {str(key): decode(value) for key, value in raw.items()}


def integer(v: Value) -> int:
    if isinstance(v, bool) or not isinstance(v, int):
        raise Malformed(f"not an integer {v!r}")
    return v


def boolean(v: Value) -> bool:
    if not isinstance(v, bool):
        raise Malformed(f"not a boolean {v!r}")
    return v


def ints(v: Value) -> list[int]:
    if not isinstance(v, list):
        raise Malformed(f"not a list {v!r}")
    return [integer(item) for item in v]


def record(v: Value) -> Record:
    if not isinstance(v, dict) or any(not isinstance(k, str) for k in v):
        raise Malformed(f"not a record {v!r}")
    return {str(k): item for k, item in v.items()}


def mapping(v: Value) -> Mapping:
    if not isinstance(v, dict) or any(not isinstance(k, int) for k in v):
        raise Malformed(f"not a map {v!r}")
    return {integer(k): item for k, item in v.items()}


def variant(v: Value) -> Variant:
    if not isinstance(v, Variant):
        raise Malformed(f"not a variant {v!r}")
    return v


def at(r: Record, name: str) -> Value:
    if name not in r:
        raise Malformed(f"no field {name!r}")
    return r[name]


def snake(name: str) -> str:
    """A spec tag (`GiveupBudget`) as the C vocabulary spells it."""
    return "".join(f"_{c.lower()}" if c.isupper() else c for c in name).lstrip("_")


def words(values: list[int]) -> str:
    return ",".join(str(v) for v in values)


def record_fields(raw: Value) -> str:
    r = record(raw)
    return ":".join(
        [
            snake(variant(at(r, "state")).tag),
            str(integer(at(r, "lifetime"))),
            str(integer(at(r, "window"))),
            str(int(boolean(at(r, "charged")))),
            str(integer(at(r, "since"))),
            str(integer(at(r, "slot_generation"))),
        ]
    )


IMAGE_KEYS = (
    ("drivers", "drivers"),
    ("beam", "beam"),
    ("slots", "slots"),
    ("driver_budget", "driver_budget"),
    ("beam_budget", "beam_budget"),
    ("hard_max", "hard_max"),
    ("tokens", "tokens"),
    ("refill", "refill_ticks"),
    ("slot_faults", "slot_faults"),
    ("leak", "leak_ticks"),
    ("abi", "abi"),
    ("cntfrq", "cntfrq"),
    ("generation", "generation"),
    ("now", "boot_now"),
    ("seq", "boot_seq"),
)


def image_line(image: Record) -> str:
    parts = []
    for out, name in IMAGE_KEYS:
        v = at(image, name)
        parts.append(f"{out}={words(ints(v)) if isinstance(v, list) else integer(v)}")
    return "image " + " ".join(parts)


def decide_line(raw: Value) -> str:
    d = record(raw)
    return (
        f"decide child={integer(at(d, 'child'))}"
        f" action={snake(variant(at(d, 'decision')).tag)}"
        f" record={record_fields(at(d, 'record'))}"
        f" spec={snake(variant(at(d, 'spec')).tag)} seq={integer(at(d, 'seq'))}"
    )


def budget_words(raw: Value, children: list[int]) -> str:
    budgets = mapping(raw)
    return words([integer(budgets.get(c, 0)) for c in children])


def observe_line(raw: Value, children: list[int]) -> str:
    root = record(raw)
    records = mapping(at(root, "records"))
    retained = record(at(root, "retained"))
    tallies = record(at(root, "tallies"))
    counts = [integer(at(tallies, k)) for k in ("accepted", "rate_limited", "rejected")]
    return " ".join(
        [
            f"observe seq={integer(at(root, 'seq'))}",
            f"incarnation={integer(at(root, 'incarnation'))}",
            f"tallies={words(counts)}",
            f"tokens={integer(at(record(at(root, 'bucket')), 'tokens'))}",
            f"retained={integer(at(retained, 'generation'))}",
            f"budgets={budget_words(at(retained, 'budgets'), children)}",
            "records="
            + ",".join(f"{c}:{record_fields(records[c])}" for c in sorted(records)),
        ]
    )


def command_lines(raw: Value) -> list[str]:
    payload = record(raw)
    cmd = record(at(payload, "cmd"))
    reply = record(at(payload, "reply"))
    decided = at(payload, "decided")
    if not isinstance(decided, list):
        raise Malformed(f"decided is not a list {decided!r}")
    tokens = integer(at(reply, "tokens")) if boolean(at(reply, "framed")) else "none"
    op = integer(at(cmd, "op"))
    count = integer(at(cmd, "count"))
    args = words(ints(at(cmd, "args")))
    result = snake(variant(at(reply, "result")).tag)
    values = words(ints(at(reply, "values")))
    return [
        f"cmd op={op} count={count} args={args}",
        *(decide_line(d) for d in decided),
        f"reply result={result} values={values} tokens={tokens}",
    ]


def step_lines(last: Value, children: list[int]) -> list[str]:
    """The input line and the outputs Root must produce for one step."""
    match last:
        case Variant(tag="Tick", value=ticks):
            return [f"tick d={integer(ticks)}"]
        case Variant(tag="Commit", value=policy):
            p = record(policy)
            gen = integer(at(p, "generation"))
            return [
                f"commit gen={gen} budgets={budget_words(at(p, 'budgets'), children)}"
            ]
        case Variant(tag="Fault", value=decided):
            return [
                f"fault child={integer(at(record(decided), 'child'))}",
                decide_line(decided),
            ]
        case Variant(tag="Command", value=payload):
            return command_lines(payload)
        case _:
            raise Malformed(f"unknown event {last!r}")


def convert(trace: Path) -> list[str]:
    raw = json.loads(trace.read_text())
    states = [
        {k: decode(v) for k, v in s.items() if not k.startswith(("#", "mbt::"))}
        for s in raw["states"]
    ]
    if not states:
        raise Malformed("no states")
    boot = variant(states[0].get("last", False))
    if boot.tag != "Boot":
        raise Malformed("the first state is not Boot")
    image = record(boot.value)
    present = (
        ints(at(image, "drivers"))
        + [integer(at(image, "beam"))]
        + ints(at(image, "slots"))
    )
    children = list(range(max(present) + 1))
    lines = [image_line(image), observe_line(at(states[0], "root"), children)]
    for index, state in enumerate(states[1:], start=1):
        try:
            lines += step_lines(at(state, "last"), children)
            lines.append(observe_line(at(state, "root"), children))
        except Malformed as exc:
            raise Malformed(f"step {index}: {exc}") from exc
    lines.append("end")
    return lines


def main(traces: Path, out: Path) -> int:
    files = sorted(traces.glob("*.itf.json"))
    if not files:
        log.error("no traces in %s", traces)
        return 1
    out.mkdir(parents=True, exist_ok=True)
    for trace in files:
        try:
            lines = convert(trace)
        except (Malformed, json.JSONDecodeError) as exc:
            log.error("%s: %s", trace.name, exc)
            return 1
        (out / trace.name.replace(".itf.json", ".lines")).write_text(
            "\n".join(lines) + "\n"
        )
    (out / "manifest.txt").write_text(f"quint-root-lines 1\ncount {len(files)}\n")
    log.info("converted %d traces", len(files))
    return 0


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(name)s: %(message)s")
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    sys.exit(main(Path(sys.argv[1]), Path(sys.argv[2])))
