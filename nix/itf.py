"""Reads the ITF traces Quint writes, for the converters beside this file.

`decode` turns one JSON value into Python by its ITF form, and the accessors
check the shape a converter expects, raising `Malformed` otherwise. `run` is
the converters' command line.
"""

import json
import logging
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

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


def states_of(trace: Path) -> list[Record]:
    """A trace's states, without Quint's own bookkeeping variables."""
    raw = json.loads(trace.read_text())
    states = [
        {k: decode(v) for k, v in s.items() if not k.startswith(("#", "mbt::"))}
        for s in raw["states"]
    ]
    if not states:
        raise Malformed("no states")
    return states


def run(
    log: logging.Logger,
    label: str,
    convert: Callable[[Path], list[str]],
    traces: Path,
    out: Path,
) -> int:
    """Converts every trace in `traces`, and writes a manifest naming `label`."""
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
    (out / "manifest.txt").write_text(f"{label} 1\ncount {len(files)}\n")
    log.info("converted %d traces", len(files))
    return 0
