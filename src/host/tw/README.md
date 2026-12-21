# `src/host/tw` — TurboWarp-compatible runtime features

TurboWarp is the reference implementation this host is measured against. This
directory holds the features TurboWarp adds on top of vanilla Scratch, kept
apart from the host spine so the spine stays a plain Scratch runtime and every
extra can be switched off.

`tw_settings.h` is the single source of truth for what is enabled. Defaults are
TurboWarp's packager defaults, so a run with no settings file behaves exactly
like a host without this directory.

## Modules

| File | Role |
|---|---|
| `tw_settings.[ch]` | the option set, TurboWarp defaults, validation, JSON/CLI loading |
| `tw_mouse.[ch]` | pointer-lock mouse model: delta accumulation, per-step recentre |
| `tw_win32_lock.[ch]` | Win32 pointer lock (cursor capture and recentring) |
| `tw_username.[ch]` | `sensing_username` value, `#` placeholder expansion |
| `tw_config.[ch]` | settings file, CLI overrides, build-time defaults for a packaged `.exe` |
| `tw_debug.[ch]` | debugger model: pause, step, breakpoints, watchers, per-thread pause |
| `tw_debug_ui.[ch]` | debugger panel drawn over the stage |
| `tw_limits.[ch]` | fencing, clone limit, `miscLimits` clamps, stage size |
| `tw_interpolate.[ch]` | render-time position/effect interpolation between steps |

## Rules

- **Off means off.** With `tw_settings_is_baseline()` true, nothing here may
  change a frame, a trace line or a pixel. Every feature is gated on its
  setting at the call site.
- **No wall clock in the simulation.** Interpolation is the only module allowed
  to read time, and only to pick a blend factor for drawing; it must never feed
  back into the frame the engine produced.
- **Reference first.** Each module documents the TurboWarp file it mirrors and
  the behaviour it deliberately does not copy.
