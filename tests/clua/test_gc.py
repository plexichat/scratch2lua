#!/usr/bin/env python3
"""GC and stack stress test for slc.

Runs tests/clua/gc_stress.lua and checks it completes, prints the expected
marker, and stays within a generous peak-working-set budget. The RSS budget is
only enforced on Windows, where the child process handle can still be queried
after exit without tools outside the standard library.
"""
import ctypes
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
STRESS = Path(__file__).resolve().parent / "gc_stress.lua"
BUDGET_MB = 1536


def find_slc():
    for name in ("slc.exe", "slc"):
        p = ROOT / "c" / "bin" / name
        if p.exists():
            return p
    return None


if sys.platform == "win32":
    from ctypes import wintypes

    class PROCESS_MEMORY_COUNTERS(ctypes.Structure):
        _fields_ = [
            ("cb", wintypes.DWORD),
            ("PageFaultCount", wintypes.DWORD),
            ("PeakWorkingSetSize", ctypes.c_size_t),
            ("WorkingSetSize", ctypes.c_size_t),
            ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
            ("QuotaPagedPoolUsage", ctypes.c_size_t),
            ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
            ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
            ("PagefileUsage", ctypes.c_size_t),
            ("PeakPagefileUsage", ctypes.c_size_t),
        ]

    def peak_working_set_mb(handle):
        counters = PROCESS_MEMORY_COUNTERS()
        counters.cb = ctypes.sizeof(counters)
        if not ctypes.windll.psapi.GetProcessMemoryInfo(
            wintypes.HANDLE(handle), ctypes.byref(counters), counters.cb
        ):
            return None
        return counters.PeakWorkingSetSize / (1024 * 1024)
else:
    def peak_working_set_mb(handle):
        return None


def main():
    slc = find_slc()
    if slc is None:
        print("error: c/bin/slc not found; run c/build.bat or make -C c", file=sys.stderr)
        return 2
    proc = subprocess.Popen(
        [str(slc), "exec", str(STRESS)],
        cwd=str(ROOT),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    peak = None
    try:
        out, err = proc.communicate(timeout=120)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.communicate()
        print("FAIL gc_stress.lua timed out", file=sys.stderr)
        return 1
    if sys.platform == "win32":
        peak = peak_working_set_mb(proc._handle)
    if proc.returncode != 0:
        print(f"FAIL gc_stress.lua exit={proc.returncode}", file=sys.stderr)
        print(err.strip(), file=sys.stderr)
        return 1
    if out.replace("\r\n", "\n") != "gc ok\n":
        print(f"FAIL gc_stress.lua unexpected stdout: {out!r}", file=sys.stderr)
        return 1
    if peak is not None:
        print(f"peak working set: {peak:.1f} MB")
        if peak > BUDGET_MB:
            print(f"FAIL peak working set exceeds {BUDGET_MB} MB", file=sys.stderr)
            return 1
    print("ok   gc_stress.lua")
    return 0


if __name__ == "__main__":
    sys.exit(main())
