# sensing_color_collision

Generated from `sensing_color_collision.sb3` by scratch2lua 0.1.0 (`s2l decompile`).

Run the project:

    lua main.lua

`main.lua` locates `project.lua` and the runtime relative to its own path, so it
works from any working directory. Place the scratch2lua runtime at
`stdlib/scratch.lua` next to `main.lua`; the decompiler does not copy it.

Every loop iteration yields once so headless frame timing matches Scratch.
`--vectorize` may elide those yields in provably pure computation loops; that
changes timing and is off by default.

Environment variables:

- `S2L_FRAMES` — run exactly this many frames, then exit.
- `S2L_TRACE=1` — print one JSON trace line per frame.
- `S2L_SEED` — seed for the deterministic PRNG.

Optional `inputs.lua`, when present next to `main.lua`, supplies per-frame
harness inputs to `run` (frame number → `{ keys, mouse_x, mouse_y,
mouse_down, click }`).

Files:

- `project.lua` — assembles the project from the stage and sprite modules.
- `stage.lua` — the stage target.
- `sprites/<name>.lua` — one file per sprite.
- `sprites/<name>/` — script modules, when a sprite has more than 1000 lines.
- `data/` — list and string literals too large to read inside a script.
- `helpers.lua` — shared pure-Lua expression helpers, when a script uses them.
- `main.lua` — entry point.
- `assets/<target>/` — costume and sound assets, original bytes.
