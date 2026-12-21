# Lua benchmark suite

Fourteen small Lua programs, each timed under two engines: the C engine in
this repository (`c/bin/slc.exe exec`) and a stock Lua 5.4 interpreter. The
driver runs every case under both engines, discards a warmup run, takes the
best and the median of the measured runs, checks that the two engines agree
on the checksum, and prints a ratio table.

The point is to see where the C engine spends its time relative to Lua 5.4,
not to win a single number: each case isolates one kind of work (calls,
hashing, closures, dispatch, formatting, sorting, and so on).

## Build

```sh
sh bench/lua/build.sh
```

That produces `bench/lua/bench.exe` (or `bench` on POSIX). The driver is
plain C11 with no dependencies beyond libc and libm.

The engine itself is built separately:

```sh
sh c/build.sh          # -> c/bin/slc.exe
```

## Run

```sh
./bench/lua/bench.exe \
  --ours "c/bin/slc.exe exec" \
  --ref "$HOME/.capy/work/ref/lua.exe" \
  --runs 3
```

`--ours` and `--ref` are command prefixes: the driver appends
`"<script dir>/<case>.lua" <scale>` to each one. The script directory
defaults to the directory holding `bench.exe`, so the suite runs from any
working directory.

### Options

| option | meaning |
| --- | --- |
| `--ours "<cmd>"` | command prefix for the engine under test (default `c/bin/slc.exe exec`) |
| `--ref "<cmd>"` | command prefix for the reference interpreter (default `lua`) |
| `--runs N` | measured runs per engine per case (default 3) |
| `--warmup N` | discarded warmup runs per engine per case (default 1; `0` disables) |
| `--filter REGEX` | only run cases whose name matches the regex |
| `--only a,b,c` | only run the named cases (exact names) |
| `--scale name=N` | override the scale for one case |
| `--json` | emit JSON lines instead of the table |
| `--quiet` | suppress the header block |
| `--verbose` | echo every command line before running it |
| `--dir DIR` | use `DIR` as the script directory |
| `--list` | print the case names and exit |

`--filter` takes a small POSIX-ish regex subset: literals, `.`, `*`, `+`,
`?`, `[...]` with ranges and `^` negation, `^`, `$`, `|`, `()` and backslash
escapes. It matches anywhere in the name unless anchored.

Examples:

```sh
# only the hash and sort cases, five runs each
./bench/lua/bench.exe --filter '^(hash|sort)$' --runs 5

# every case whose name starts with "s"
./bench/lua/bench.exe --filter '^s'

# JSON for a script
./bench/lua/bench.exe --json --runs 3 | jq -c 'select(.type=="case")'
```

## Output

Text mode prints a header with the machine, CPU model, driver compiler and
flags, and the exact command template for both engines, then one row per
case:

```
benchmark      ours(best)  ref(best)    ratio |  ours(med)   ref(med)    ratio | result
fib                 0.333      0.203    1.64x |      0.477      0.247    1.94x | ok
```

`ours` and `ref` are seconds of CPU time reported by the script itself
(`os.clock()`), so process startup is not included. `best` is the fastest of
the measured runs, `med` the median. The ratio is `ours / ref`, so lower is
better and `1.00x` means parity. `result` is `ok` when both engines printed
the same checksum, `MISMATCH` when they did not, and `FAILED` when an engine
exited nonzero or printed no `RESULT`.

The summary line is the geometric mean of the per-case ratios, plus counts of
cases within 1.5x and cases faster than the reference.

`--json` emits one object per line:

```json
{"type":"header","machine":"...","cpu":"...","driver":"...","driver_flags":"...","ours_cmd":"...","ref_cmd":"...","runs":3,"warmup":1,"filter":null}
{"type":"case","name":"fib","scale":"32","ours":0.333,"ref":0.203,"ratio":1.64,"ours_median":0.477,"ref_median":0.247,"ratio_median":1.94,"checksum":"2178309","checksum_match":true,"stable":true,"ok":true}
{"type":"summary","cases":14,"ok":12,"failed":2,"geomean_ratio":1.98,"within_1_5x":6,"faster":2}
```

A failed case emits `{"type":"case","name":...,"ok":false,"error":"..."}`.
The driver exits nonzero if any selected case failed or mismatched.

## Cases

Every script takes its scale from `arg[1]` and falls back to a default that
matches the driver's table, so running a script by hand gives the same
workload as running it through the driver.

| name | file | what it measures |
| --- | --- | --- |
| `fib` | `fib.lua` | recursive calls, integer arithmetic, comparison |
| `nbody` | `nbody.lua` | float math, field access, table iteration |
| `spectral-norm` | `spectral_norm.lua` | float math, nested loops, `math.sqrt` |
| `binary-trees` | `binary_trees.lua` | allocation rate, GC pressure, table construction |
| `mandelbrot` | `mandelbrot.lua` | tight float loops, `while`, multiple assignment |
| `strings` | `strings.lua` | concat, `format`, `gsub`, `find`/`sub`, `table.concat` |
| `tables` | `tables.lua` | array insert/remove, hash insert/lookup/delete, `pairs`, sort |
| `coroutines` | `coroutines.lua` | coroutine switching, producer/consumer, generators |
| `hash` | `hash.lua` | string-keyed hash insert/lookup/delete, rehash, misses |
| `closures` | `closures.lua` | closure creation, upvalue open/close, calls through closures |
| `methods` | `methods.lua` | metatable `__index` dispatch, table and function forms |
| `varargs` | `varargs.lua` | vararg pass-through, `select('#')`, packing, `select(i, ...)` |
| `format` | `format.lua` | `string.format` conversions and the temporary strings they allocate |
| `sort` | `sort.lua` | `table.sort` default order, Lua comparator, strings, sorted input |

Scales are chosen so stock Lua 5.4 spends roughly 0.3-1.0 s in each case on a
current desktop CPU. The scale is the loop count or problem size the script
uses; see the first line of each script for what it means.

The `hash` case builds its keys before the timer starts, so it measures table
work rather than string concatenation. The `sort` case sorts the same array
four times (random, descending with a comparator, already sorted twice) plus
a string array, so it covers both the cheap and the expensive input shapes.

## Adding a case

1. Write `bench/lua/<name>.lua`. It must:
   - read the scale from `arg[1]` with a default,
   - time only the workload with `os.clock()`,
   - print `TIME <seconds>` and `RESULT <checksum>`.

   ```lua
   local N = tonumber(arg and arg[1]) or 100000

   local t0 = os.clock()
   local acc = 0
   for i = 1, N do acc = acc + i end
   local dt = os.clock() - t0

   print(string.format("TIME %.6f", dt))
   print("RESULT " .. acc)
   ```

2. Add an entry to `benches[]` in `bench.c`:

   ```c
   { "name", "file.lua", "100000" },
   ```

3. Rebuild with `sh bench/lua/build.sh`.

4. Calibrate the scale so stock Lua 5.4 takes 0.3-1.0 s:

   ```sh
   "$HOME/.capy/work/ref/lua.exe" bench/lua/name.lua <scale>
   ```

5. Check that both engines print the same `RESULT`:

   ```sh
   ./bench/lua/bench.exe --filter '^name$' --runs 1
   ```

Keep the checksum cheap to compute and sensitive to the work done: a sum of
results, a length, or a count. Do not print inside the timed region, and do
not let the checksum itself dominate the run.

## Measurement notes

- **The machine is shared.** Other agents and processes run on the same box,
  so timings are noisy. The driver interleaves the two engines run by run and
  reports the best and the median; use `--runs 5` when a number matters, and
  treat differences under about 10% as noise.
- **Warmup is discarded.** The first run of a case pays for cold caches and
  page faults, so it is thrown away. `--warmup 0` disables that when you want
  to see the cold cost.
- **CPU time, not wall time.** `os.clock()` measures process CPU time, so
  process startup and scheduling delays do not enter the numbers.
- **Best vs median.** Best-of-N is the least noisy estimator of the engine's
  own cost; the median shows what a typical run looks like when the machine
  is busy. If they disagree a lot, the machine was loaded.
- **Checksums must match.** A ratio is only meaningful when both engines did
  the same work. The driver reports `MISMATCH` and exits nonzero otherwise.

## Known engine issues

Two cases currently fail against the C engine. They are real engine bugs, not
benchmark bugs, and the cases are left in place so the suite reports them
until they are fixed:

- `closures` segfaults once a program creates a few tens of thousands of
  closures. Minimal repro:

  ```lua
  local function make(x) return function() return x end end
  for i = 1, 40000 do make(i) end
  ```

  The crash is in the GC mark phase (`gc.c`, `process_marks`, the
  `GC_LCLOSURE` case): a closure that was already freed is marked again and
  its `proto` is null.

- `varargs` prints a different checksum. `select(i, ...)` returns the wrong
  values inside a vararg function:

  ```lua
  local function f(...)
    for i = 1, select('#', ...) do print(i, (select(i, ...))) end
  end
  f(1, 2, 3, 4, 5)   -- prints 4, 5, 3, 4, 5 instead of 1, 2, 3, 4, 5
  ```

  `(...)` in a single-value context is also nil: it compiles to an
  `OP_VARARG` that copies zero values, so `local n = tonumber((...)) or 32`
  always takes the default. The scripts read their scale from `arg[1]`
  instead, which is the standard interpreter interface and works on both
  engines.
