"""Gate for a Quint spec under specs/ (Root's in specs/root, the pool's in
specs/pool).

Every module typechecks, every `run` test passes, the laws in `safety` show
no counterexample over the sampled walks while every witness is reached, and
each law kills its planted defect (plants.json) in a copy of the spec.
`quint typecheck` exits 0 when an imported module fails to parse, so its
output is read too.

Negative controls, run on copies of the spec (recorded here): an added
witness no step reaches fails the walk naming it, and a law missing from
plants.json fails before anything runs.

A spec imports shared libraries from specs/vendor, so a plant's copy takes
the spec directory and, when there is one, the vendor directory beside it.

Usage: check-quint-spec.py QUINT SPEC_DIR SPEC MAIN_FILE MAIN TEST_FILE SAMPLES STEPS SEED
SPEC holds `val safety`, the witnesses and the planted text, MAIN_FILE and
MAIN name the module the walks run, TEST_FILE the run tests (its module is
its file name).
"""

import json
import logging
from dataclasses import dataclass
import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

log = logging.getLogger("check-quint-spec")

WITNESSED = re.compile(r"^(\w+) was witnessed in (\d+) trace\(s\)", re.MULTILINE)


@dataclass(frozen=True, slots=True)
class Spec:
    binary: str
    spec: str
    main_file: str
    main: str
    test_file: str


def modules(spec_dir: Path) -> list[str]:
    return sorted(p.name for p in spec_dir.glob("*.qnt"))


def quint(binary: str, cwd: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [binary, *args], cwd=cwd, capture_output=True, text=True, check=False
    )


def laws_of(spec: str) -> list[str]:
    """The conjuncts of `val safety`, in order."""
    body = re.search(r"val safety: bool = and \{(.*?)\}", spec, re.DOTALL)
    if body is None:
        raise SystemExit("the spec has no `val safety` conjunction")
    return [name.strip() for name in body.group(1).split(",") if name.strip()]


def witnesses_of(spec: str) -> list[str]:
    return re.findall(r"^  val (w[A-Z]\w*): bool", spec, re.MULTILINE)


def typecheck(binary: str, spec_dir: Path) -> bool:
    ok = True
    for module in modules(spec_dir):
        out = quint(binary, spec_dir, "typecheck", module)
        text = out.stdout + out.stderr
        if out.returncode != 0 or "Error [QNT" in text or "error:" in text:
            log.error("%s does not typecheck\n%s", module, text)
            ok = False
    return ok


def tests(s: Spec, spec_dir: Path) -> bool:
    out = quint(s.binary, spec_dir, "test", s.test_file, "--main", Path(s.test_file).stem)
    text = out.stdout + out.stderr
    if out.returncode != 0 or "passing" not in text or "failing" in text:
        log.error("quint test failed\n%s", text)
        return False
    return True


def walk(
    s: Spec, spec_dir: Path, run: tuple[str, ...], laws: list[str], seen: list[str]
) -> bool:
    out = quint(
        s.binary,
        spec_dir,
        "run",
        s.main_file,
        "--main",
        s.main,
        "--invariants",
        *laws,
        "--witnesses",
        *seen,
        *run,
    )
    text = out.stdout + out.stderr
    if out.returncode != 0 or "[ok]" not in text:
        log.error("a law has a counterexample\n%s", text)
        return False
    counts = {name: int(n) for name, n in WITNESSED.findall(text)}
    dead = [name for name in seen if counts.get(name, 0) == 0]
    if dead:
        log.error("witnesses reached in no trace: %s\n%s", ", ".join(dead), text)
        return False
    log.info("witnesses %s", ", ".join(f"{n}={counts[n]}" for n in seen))
    return True


def kills(
    s: Spec, spec_dir: Path, run: tuple[str, ...], law: str, plant: dict[str, str]
) -> str | None:
    """None when `law` reports the planted defect, else why not."""
    with tempfile.TemporaryDirectory(prefix=f"plant-{law}-") as tmp:
        copy = Path(tmp) / spec_dir.resolve().name
        shutil.copytree(spec_dir, copy)
        vendor = spec_dir.resolve().parent / "vendor"
        if vendor.is_dir():
            shutil.copytree(vendor, Path(tmp) / "vendor")
        text = (copy / s.spec).read_text()
        if text.count(plant["from"]) != 1:
            return f"its text occurs {text.count(plant['from'])} times in {s.spec}"
        (copy / s.spec).write_text(text.replace(plant["from"], plant["to"]))
        out = quint(
            s.binary,
            copy,
            "run",
            s.main_file,
            "--main",
            s.main,
            "--invariant",
            law,
            *run,
        )
        text = out.stdout + out.stderr
        # Only `law` is checked, so a violation is that law's.
        if out.returncode != 0 and "[violation]" in text:
            return None
        return f"survived\n{text[-600:]}"


def main(s: Spec, spec_dir: Path, samples: str, steps: str, seed: str) -> int:
    run = ("--max-samples", samples, "--max-steps", steps, "--seed", seed)
    spec = (spec_dir / s.spec).read_text()
    laws = laws_of(spec)
    seen = witnesses_of(spec)
    plants: dict[str, dict[str, str]] = json.loads(
        (spec_dir / "plants.json").read_text()
    )
    if set(plants) != set(laws):
        log.error(
            "plants.json and `safety` differ: unplanted %s, unknown %s",
            sorted(set(laws) - set(plants)),
            sorted(set(plants) - set(laws)),
        )
        return 1
    if not (typecheck(s.binary, spec_dir) and tests(s, spec_dir)):
        return 1
    if not walk(s, spec_dir, run, laws, seen):
        return 1
    with ThreadPoolExecutor() as pool:
        verdicts = dict(
            zip(
                laws,
                pool.map(
                    lambda law: kills(s, spec_dir, run, law, plants[law]), laws
                ),
                strict=True,
            )
        )
    for law, why in verdicts.items():
        if why is not None:
            log.error("planted defect for %s %s", law, why)
    if any(why is not None for why in verdicts.values()):
        return 1
    log.info(
        "%d laws, %d witnesses, %d plants killed", len(laws), len(seen), len(plants)
    )
    return 0


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(name)s: %(message)s")
    if len(sys.argv) != 10:
        raise SystemExit(__doc__)
    binary, spec_dir, spec, main_file, main_module, test_file = sys.argv[1:7]
    sys.exit(
        main(
            Spec(binary, spec, main_file, main_module, test_file),
            Path(spec_dir),
            *sys.argv[7:10],
        )
    )
