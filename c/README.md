# slc — C Lua 5.4 interpreter

`slc` is a self-contained, tree-walking Lua 5.4 interpreter written in C11. It is
the differential oracle for the Scratch ↔ Lua toolchain and is also usable as a
normal Lua command-line interpreter. It does not link or embed liblua.

## Build

Windows (MinGW GCC):

```bat
cd c
build.bat
```

Linux/macOS:

```sh
make -C c
```

The binary is `c/bin/slc` (`c/bin/slc.exe` on Windows). The build enables
`-Wall -Wextra` and is warning-clean with the default GCC.

## Usage

```text
slc exec file.lua [args...]     run a Lua file (arg[0] = file)
slc run  file.lua [--frames N]  run a project's main.lua
slc check file.lua              parse/compile only
slc repl                        interactive prompt
slc version                     print the version
slc -I dir exec file.lua        prepend a module search directory
```

`LUA_PATH` is honoured by `require`. `slc run file.sb3` is an optional host
command that decompiles the project and runs the generated `main.lua`. The
decompiler wiring is still being ported to C, so until that lands use
`s2l decompile file.sb3 -o DIR` and `slc run DIR/main.lua`. It is not needed for
the C embedding API.

## Tests

```sh
LUA_REF=/path/to/lua5.4 SLC=c/bin/slc lua tests/clua/run_conformance.lua tests/clua/conformance/*.lua
FILTER=012 LUA_REF=/path/to/lua5.4 SLC=c/bin/slc lua tests/clua/run_conformance.lua tests/clua/conformance/*.lua
SLC=c/bin/slc lua tests/clua/gc.lua
```

The conformance suite compares stdout and exit status against the reference Lua
5.4 binary named by `LUA_REF`. The last full run passed 50/50. The two
real-stdlib examples (`examples/native_counter.lua` and
`examples/native_walk.lua`) were compared against the reference with empty
`diff`.

## Supported Lua

- Full lexer/parser for the Lua 5.4 grammar used by the project, including long
  strings/comments, numeric literals, varargs, multiple returns and closures.
- Values, integer/float arithmetic, bitwise operators, comparisons, string
  coercion rules, tables with array/hash parts, metatables and `__index`,
  `__newindex`, arithmetic/comparison/call/length/`__tostring` metamethods.
- `if/elseif/else`, numeric and generic `for`, `while`, `repeat`, `break`,
  function/method calls, proper tail-call-free recursion up to the stack size.
- Coroutines (`create`, `resume`, `yield`, `wrap`, `status`, `running`,
  `isyieldable`, `close`) backed by Windows fibers or POSIX `ucontext`.
- Incremental mark-sweep GC with conservative C-stack scanning and a 64 MB main
  stack / 8 MB coroutine stacks.
- `base`, `string` (patterns, `format`, `gsub`, `gmatch`, `find`, `match`),
  `table`, `math`, `os`, `io`, `coroutine`, `package`/`require`.

## Known limitations

- The C API is internal; an embeddable stepping API is being added separately.
- No `utf8` or `debug` library. `string.dump`, `string.pack`, `string.unpack`
  and `string.packsize` raise an error.
- No binary chunk loading; `load` accepts text only.
- `os.execute`, `os.exit` process-control details and some `io` corner cases are
  simplified.
- GC finalizers for userdata are supported, but there is no weak-table support.

## Deviations

- `arg[0]` is the script path and arguments start at `arg[1]`, matching stock
  `lua`. The embedded host API exposes its own argument contract.

## License

Same repository license; this directory adds only original C sources.
