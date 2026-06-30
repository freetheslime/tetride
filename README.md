# tetride

A Tetris TUI written in Zig. Cross-compiles to a fully-static 32-bit ARM Linux
binary from macOS, runs on a Raspberry Pi (and anywhere else). Plays with
keyboard **or** an SNES-style USB controller via `/dev/input/js0`.

- **Language:** Zig (LLVM-based) — one toolchain, native + cross.
- **Target:** `arm-linux-musleabihf`, statically linked, ~270 KB stripped, zero
  dynamic dependencies.
- **No ncurses.** Terminal driven directly via `termios` + ANSI escape codes.
  Same bytes render identically on macOS and Linux.
- **TTY-aware colors.** Detects `TERM=linux` (the VT console) and falls back
  to a 16-color palette so pieces stay distinct where truecolor isn't available.

## Build

```bash
./build.sh arm      # cross-compile to arm-linux-musleabihf (static) → build/tetride-arm
./build.sh mac      # native macOS build (host)                   → build/tetride-mac
```

Ship to the Pi and run:

```bash
scp build/tetride-arm <user>@<host>:~/tetride
ssh <user>@<host> './tetride'
```

If a joystick is present at `/dev/input/js0` it's auto-detected at startup
(keyboard still works alongside it). The user needs read access to the device
(`pi` is in the `input` group on Raspberry Pi OS by default).

## Controls

### Keyboard

| Key            | Action                |
|----------------|-----------------------|
| `←` `→` / `A` `D` | Move left / right    |
| `↓` / `S`      | Soft drop             |
| `↑` / `X` / `W`| Rotate clockwise      |
| `Z`            | Rotate counter-CW     |
| `Space`        | Hard drop             |
| `C`            | Hold / swap           |
| `P` / `Esc`    | Pause                 |
| `R`            | Restart               |
| `Q` / `Ctrl-C` | Quit                  |

### Controller (SNES-USB)

Auto-detected from `/dev/input/js0`:

| Button          | Action                |
|-----------------|-----------------------|
| D-pad ← / →     | Move (tap + hold with DAS auto-repeat) |
| D-pad ↓         | Soft drop (held)      |
| D-pad ↑         | Hard drop             |
| X / B           | Rotate clockwise      |
| A / Y           | Rotate counter-CW     |
| L / R shoulder  | Hold / swap           |
| Start           | Pause                 |
| Select          | Restart               |
| Any button      | Restart (on game over) |

DAS (delayed auto-shift) feels like the real thing: tap moves one cell; holding
fires one cell immediately, then repeats every 45 ms after a 160 ms charge.

## Colors

On terminals with truecolor (`COLORTERM=truecolor`, or anything that's not the
Linux console), each piece uses its full 24-bit color:

| Piece | Color   |
|-------|---------|
| I     | cyan    |
| O     | yellow  |
| T     | purple  |
| S     | green   |
| Z     | red     |
| J     | blue    |
| L     | orange  |

On the Linux VT console (`TERM=linux`) truecolor gets silently quantized to 16
colors and similar hues collapse, so tetride switches to an explicit dim-palette
mapping with one distinct color per piece (L→yellow which renders as orange on
the console; O→white since the dim palette has no orange). The ghost piece uses
the same color as a `▒▒` glyph so solid + ghost always match.

Force a mode manually if auto-detection guesses wrong:

```bash
TETRIDE_COLOR=16       ./tetride   # force 16-color
TETRIDE_COLOR=truecolor ./tetride  # force truecolor
```

## Features

- **SRS rotation** with full wall-kick tables (incl. I-piece kicks).
- **7-bag** randomizer (no piece droughts).
- **Hold** slot, **5-piece next** queue.
- **Ghost piece**, **lock delay** with move/rotate resets.
- **Scoring:** single/double/triple/tetris, combos, back-to-back tetris bonus.
- **Levels:** gravity speeds up every 10 lines (Tetris-guideline curve).
- **PSP 25th Anniversary mode:** `./tetride --25` — per-level goal is
  `5 × current level` lines (overflow carries into the next level).
- **Controller:** SNES-USB via `/dev/input/js0`, with DAS auto-shift.
- **Robust terminal handling:** raw mode via `termios`, win-size detection,
  signal-safe exit (SIGINT/SIGTERM/SIGHUP/SIGQUIT request a clean shutdown from
  the main loop), custom panic handler, alternate-screen buffer.

## Terminal size

The UI is **56 columns × 22 rows**. Terminals smaller than that show a
`terminal too small` message instead of a broken layout. Resize is polled
periodically (including while paused); the screen is cleared on dimension
changes so stale characters do not linger.

## Layout

```
┌──────────────┐ ┌──────────────────────┐ ┌──────────────┐
│ HOLD         │ │                      │ │ NEXT         │
│   [ piece ]  │ │                      │ │   [ piece ]  │
│              │ │     playfield        │ │              │
│ SCORE        │ │     10 × 20          │ │   [ piece ]  │
│ LINES        │ │                      │ │      ...     │
│ LEVEL        │ │                      │ │              │
│ ...          │ │                      │ │              │
└──────────────┘ └──────────────────────┘ └──────────────┘
```

## Source

- `src/piece.zig`  — tetromino shapes, SRS rotations, wall-kick tables, color mappings (pure data).
- `src/game.zig`   — engine: board, 7-bag, gravity, lock delay, scoring (pure logic).
- `src/term.zig`   — terminal layer: raw mode, win-size, non-blocking input, key decode.
- `src/joystick.zig`— `/dev/input/js0` driver: event reading, d-pad state, DAS-friendly edges.
- `src/render.zig` — frame renderer: truecolor + 16-color cells, panels, ghost, overlays.
- `src/main.zig`   — entry: game loop, timing, input dispatch (keyboard + controller), DAS, signal/panic cleanup.
