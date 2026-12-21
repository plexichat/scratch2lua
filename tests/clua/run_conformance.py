#!/usr/bin/env python3
"""Run the C interpreter conformance suite against stock Lua 5.4."""
import os
import sys
import subprocess
import difflib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CONF = Path(__file__).resolve().parent / "conformance"


def find_ref():
    env = os.environ.get("LUA_REF")
    if env:
        p = Path(env)
        if p.exists():
            return p
    home = Path(os.environ.get("HOME", str(Path.home())))
    for cand in ("lua.exe", "lua", "lua5.4"):
        p = home / ".capy" / "work" / "ref" / cand
        if p.exists():
            return p
    return None


def find_slc():
    for name in ("slc.exe", "slc"):
        p = ROOT / "c" / "bin" / name
        if p.exists():
            return p
    return None


def run(cmd):
    try:
        r = subprocess.run(
            cmd,
            cwd=str(ROOT),
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=120,
            env={**os.environ, "CLUA_TEST_ENV": "visible"},
        )
        return r.returncode, r.stdout.replace("\r\n", "\n"), r.stderr.replace("\r\n", "\n")
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"


def main(argv):
    verbose = "--verbose" in argv or "-v" in argv
    filt = None
    for i, a in enumerate(argv):
        if a == "--filter" and i + 1 < len(argv):
            filt = argv[i + 1]
    ref = find_ref()
    slc = find_slc()
    if ref is None:
        print("error: reference lua 5.4 not found (set LUA_REF)", file=sys.stderr)
        return 2
    if slc is None:
        print("error: c/bin/slc not found; run c/build.bat or make -C c", file=sys.stderr)
        return 2
    scripts = sorted(CONF.glob("*.lua"))
    if filt:
        scripts = [s for s in scripts if filt in s.name]
    failures = []
    for script in scripts:
        rel = script.relative_to(ROOT).as_posix()
        rc1, out1, err1 = run([str(ref), rel])
        rc2, out2, err2 = run([str(slc), "exec", rel])
        if rc1 != rc2 or out1 != out2:
            failures.append((script.name, rc1, rc2, out1, out2, err1, err2))
            print(f"FAIL {script.name} (ref={rc1}, slc={rc2})")
            if verbose or True:
                diff = list(difflib.unified_diff(
                    out1.splitlines(True), out2.splitlines(True),
                    fromfile="ref", tofile="slc"))
                sys.stdout.writelines(diff[:80])
                if rc1 != rc2:
                    print("ref stderr:", err1.strip()[:400])
                    print("slc stderr:", err2.strip()[:400])
        else:
            print(f"ok   {script.name}")
    print(f"\n{len(scripts) - len(failures)}/{len(scripts)} conformance scripts passed")
    if failures:
        print("failures:", ", ".join(f[0] for f in failures))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
