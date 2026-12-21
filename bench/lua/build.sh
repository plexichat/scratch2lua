#!/bin/sh
# Build the benchmark driver. Run from anywhere; the binary lands next to
# this script as bench.exe (bench on POSIX).
set -e
cd "$(dirname "$0")"
CC=${CC:-gcc}
CFLAGS=${CFLAGS:--std=c11 -O2 -Wall -Wextra}
OUT=${OUT:-bench.exe}
$CC $CFLAGS -DBENCH_CFLAGS="\"$CFLAGS\"" -o "$OUT" bench.c
echo "built $OUT"
