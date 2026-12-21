#!/bin/sh
# Incremental build for the C Lua engine: recompiles only changed sources.
set -e
cd "$(dirname "$0")/.."
mkdir -p c/bin c/obj
CC=${CC:-gcc}
CFLAGS=${CFLAGS:--std=c11 -O2 -Wall -Wextra}
OUT=${OUT:-c/bin/slc.exe}
OBJ=${OBJ:-c/obj}
mkdir -p "$OBJ"
objs=""
for src in c/src/*.c; do
  obj="$OBJ/$(basename "$src" .c).o"
  objs="$objs $obj"
  if [ ! -f "$obj" ] || [ "$src" -nt "$obj" ] || [ c/src/lua.h -nt "$obj" ]; then
    $CC $CFLAGS -c -o "$obj" "$src" &
  fi
done
wait
$CC -o "$OUT" $objs
echo "built $OUT"
