#!/usr/bin/env python3
"""Differential test for the C .sb3 -> Lua decompiler.

Builds ``bin/s2l`` and compares its output, byte for byte, with the Python
oracle (``python -m s2l.sb3_to_lua``) for every fixture at -O0 and -O3.

The C binary is the only decompiler used to produce the compared files; Python
is used solely to produce the oracle outputs.  Pass ``--no-build`` to test an
already-built binary, or ``--s2l PATH`` to select one explicitly.
"""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
DEFAULT_FIXTURES = [
    REPO / "tests" / "sb3_to_lua" / "fixtures" / "min.sb3",
    HERE / "fixtures" / "blank.sb3",
]
GENERATED = REPO / "tests" / "fixtures" / "generated"
if GENERATED.is_dir():
    DEFAULT_FIXTURES.extend(sorted(GENERATED.glob("*.sb3")))


def find_make() -> str:
    for name in ("mingw32-make", "make", "gmake"):
        path = shutil.which(name)
        if path:
            return path
    raise SystemExit("verify: no make found; build bin/s2l and pass --no-build")


def find_binary() -> Path:
    for name in ("s2l.exe", "s2l"):
        path = REPO / "bin" / name
        if path.is_file():
            return path
    raise SystemExit("verify: bin/s2l not found; run make s2l first")


def snapshot(root: Path) -> dict[str, bytes]:
    return {
        path.relative_to(root).as_posix(): path.read_bytes()
        for path in sorted(root.rglob("*"))
        if path.is_file()
    }


def compare(oracle: Path, actual: Path) -> list[str]:
    expected = snapshot(oracle)
    got = snapshot(actual)
    problems = []
    for name in sorted(expected.keys() - got.keys()):
        problems.append(f"missing {name}")
    for name in sorted(got.keys() - expected.keys()):
        problems.append(f"unexpected {name}")
    for name in sorted(expected.keys() & got.keys()):
        if expected[name] != got[name]:
            problems.append(f"different {name}")
    return problems


def run_fixture(s2l: Path, fixture: Path, opt: int, root: Path) -> None:
    label = f"{fixture.stem} -O{opt}"
    oracle = root / f"oracle-{fixture.stem}-O{opt}"
    actual = root / f"c-{fixture.stem}-O{opt}"
    oracle.mkdir(parents=True)
    actual.mkdir(parents=True)

    subprocess.run(
        [
            sys.executable,
            "-m",
            "s2l.sb3_to_lua",
            str(fixture),
            "-o",
            str(oracle),
            "-O",
            str(opt),
        ],
        cwd=REPO,
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    subprocess.run(
        [str(s2l), "decompile", str(fixture), "-O", str(opt), "-o", str(actual)],
        cwd=REPO,
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )

    problems = compare(oracle, actual)
    if problems:
        raise SystemExit(f"verify: {label} mismatch:\n  " + "\n  ".join(problems))
    print(f"ok {label} ({len(snapshot(actual))} files)")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--fixture",
        action="append",
        type=Path,
        help="fixture .sb3 (default: min, blank, and generated fixtures)",
    )
    parser.add_argument(
        "--opt",
        action="append",
        type=int,
        choices=range(4),
        help="optimisation level (default: 0 and 3)",
    )
    parser.add_argument("--s2l", type=Path, help="existing s2l binary")
    parser.add_argument("--no-build", action="store_true", help="do not run make")
    args = parser.parse_args()

    if args.no_build:
        s2l = args.s2l or find_binary()
    else:
        make = find_make()
        subprocess.run([make, "s2l"], cwd=REPO, check=True)
        s2l = args.s2l or find_binary()

    fixtures = args.fixture or DEFAULT_FIXTURES
    for fixture in fixtures:
        if not fixture.is_file():
            raise SystemExit(f"verify: fixture not found: {fixture}")

    opts = args.opt or [0, 3]
    with tempfile.TemporaryDirectory(prefix="s2l-c-verify-") as tmp:
        root = Path(tmp)
        for fixture in fixtures:
            for opt in opts:
                run_fixture(s2l, fixture, opt, root)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
