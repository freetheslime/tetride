// Entry point + game loop: terminal setup, timing, input dispatch, rendering.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

const game = @import("game.zig");
const render = @import("render.zig");
const term = @import("term.zig");
const js = @import("joystick.zig");

var saved_raw: ?term.RawMode = null;

const stdout = posix.STDOUT_FILENO;

fn writeRaw(s: []const u8) void {
    _ = posix.write(stdout, s) catch return;
}

// Async-signal-safe cleanup: restore termios + leave alt screen, then exit.
// Protects against SIGTERM/SIGHUP/SIGQUIT/SIGPIPE so a `kill` never bricks
// the user's tty (raw mode would otherwise persist on the controlling terminal).
fn signalCleanup(sig: c_int) callconv(.c) void {
    _ = sig;
    if (saved_raw) |r| r.restore();
    const cleanup = "\x1b[?25h\x1b[?1049l\x1b[0m\r\n";
    _ = posix.write(stdout, cleanup) catch {};
    posix.exit(0);
}

fn installSignalHandlers() void {
    const handler: posix.Sigaction.handler_fn = &signalCleanup;
    const sa = posix.Sigaction{
        .handler = .{ .handler = handler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.TERM, &sa, null);
    posix.sigaction(posix.SIG.HUP, &sa, null);
    posix.sigaction(posix.SIG.QUIT, &sa, null);
    posix.sigaction(posix.SIG.PIPE, &sa, null);
}

// ---- custom panic: restore the terminal before dying -----------------
pub fn panic(
    message: []const u8,
    error_return_trace: ?*std.builtin.StackTrace,
    ret_addr: ?usize,
) noreturn {
    _ = error_return_trace;
    _ = ret_addr;
    if (saved_raw) |r| r.restore();
    writeRaw("\x1b[?25h\x1b[?1049l\x1b[0m\r\n");
    writeRaw("tetride panicked: ");
    writeRaw(message);
    writeRaw("\r\n");
    posix.exit(1);
}

const GAMEOVER_DEBOUNCE_MS: i64 = 1500;

fn drainStdin(buf: []u8) void {
    while (true) {
        const n = posix.read(posix.STDIN_FILENO, buf) catch break;
        if (n == 0) break;
    }
}

fn gameoverCanRestart(now: i64, since: ?i64) bool {
    const t = since orelse return false;
    return now - t >= GAMEOVER_DEBOUNCE_MS;
}

fn pollTimeoutMs(g: game.Game, now: i64, gameover_since: ?i64) i32 {
    switch (g.state) {
        .playing => return 16,
        .paused => return -1,
        .gameover => {
            if (gameoverCanRestart(now, gameover_since)) return -1;
            const since = gameover_since orelse return 100;
            const remaining = GAMEOVER_DEBOUNCE_MS - (now - since);
            if (remaining <= 0) return -1;
            return @intCast(@min(remaining, 100));
        },
    }
}

fn parseLeveling() game.LevelingMode {
    var args = std.process.args();
    _ = args.skip(); // argv[0]
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--25")) return .psp;
    }
    return .classic;
}

pub fn main() !void {
    // Seed RNG from wall clock.
    const seed: u64 = @bitCast(std.time.milliTimestamp());
    const leveling = parseLeveling();
    var g = game.Game.init(seed, leveling);

    // Enter alternate screen, hide cursor, clear.
    writeRaw("\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H");
    var raw = try term.enterRawMode();
    saved_raw = raw;
    installSignalHandlers();
    defer {
        raw.restore();
        writeRaw("\x1b[?25h\x1b[?1049l");
    }

    var frame_buf: [65536]u8 = undefined;
    var input_buf: [64]u8 = undefined;

    // Open the SNES controller (keyboard still works if absent).
    var controller: ?js.Joystick = js.Joystick.open();
    defer if (controller) |*c| c.close();

    var last = std.time.milliTimestamp();
    var last_ws = term.getWinsize();
    var needs_draw = true;
    var gameover_since: ?i64 = null;
    var gameover_ready = false;
    var quit = false;

    // DAS (delayed auto-shift) state for held d-pad left/right.
    const DAS_DELAY: i64 = 160; // ms before auto-repeat begins
    const DAS_REPEAT: i64 = 45; // ms between repeats once charged
    var das_dir: i8 = 0;
    var das_timer: i64 = 0;
    var das_charged: bool = false;

    // Soft-drop repeat for held d-pad DOWN (one cell per tick, controllable).
    const SOFT_DROP_REPEAT: i64 = 45;
    var down_timer: i64 = 0;

    while (!quit) {
        const now_for_poll = std.time.milliTimestamp();
        const poll_ms = pollTimeoutMs(g, now_for_poll, gameover_since);

        var pfds: [2]posix.pollfd = undefined;
        pfds[0] = .{ .fd = posix.STDIN_FILENO, .events = 0x001, .revents = 0 };
        var nfd: usize = 1;
        var js_idx: ?usize = null;
        if (controller != null) {
            js_idx = nfd;
            pfds[nfd] = controller.?.pollfd();
            nfd += 1;
        }
        _ = posix.poll(pfds[0..nfd], poll_ms) catch 0;

        const now = std.time.milliTimestamp();
        const state_before = g.state;

        // Keyboard input.
        if ((pfds[0].revents & 0x001) != 0) {
            const got = term.readInput(&input_buf);
            if (got.len > 0) processInput(&g, got, &quit, now, gameover_since);
        }

        // Controller input: drain events + dispatch queued edge actions.
        if (controller) |*c| {
            if (js_idx) |idx| {
                if ((pfds[idx].revents & 0x001) != 0) c.drain();
            }
            while (c.nextKey()) |key| handleKey(&g, key, &quit, now, gameover_since);
        }

        if (g.state == .playing) {
            var dt: i64 = now - last;
            last = now;
            if (dt < 0) dt = 0;
            if (dt > 100) dt = 100; // clamp big stalls

            // DAS auto-repeat for held d-pad left / right (axes only fire on
            // change, so we generate repeats from the held state).
            const held_x: i8 = if (controller) |*c| c.dpad_x else 0;
            if (held_x != das_dir) {
                das_dir = held_x;
                das_timer = 0;
                das_charged = false;
            }
            if (das_dir != 0) {
                das_timer += dt;
                const threshold: i64 = if (das_charged) DAS_REPEAT else DAS_DELAY;
                if (das_timer >= threshold) {
                    das_timer = 0;
                    das_charged = true;
                    if (das_dir > 0) g.moveRight() else g.moveLeft();
                }
            }

            // Held d-pad DOWN = soft drop, one cell per repeat (matches keyboard feel).
            const held_down = if (controller) |*c| c.downHeld() else false;
            if (held_down) {
                down_timer += dt;
                if (down_timer >= SOFT_DROP_REPEAT) {
                    down_timer = 0;
                    _ = g.softDrop();
                }
            } else {
                down_timer = 0;
            }

            g.tick(dt, false);
            needs_draw = true;
        } else {
            // Don't let idle pause/game-over time accumulate into a gravity burst.
            last = now;
        }

        if (g.state != state_before) needs_draw = true;

        if (g.state == .gameover and state_before != .gameover) {
            gameover_since = now;
            gameover_ready = false;
            drainStdin(&input_buf);
            if (controller) |*c| c.flush();
        } else if (g.state != .gameover) {
            gameover_since = null;
            gameover_ready = false;
        }

        const ready_now = g.state != .gameover or gameoverCanRestart(now, gameover_since);
        if (ready_now != gameover_ready) needs_draw = true;
        gameover_ready = ready_now;

        const ws = term.getWinsize();
        if (ws.rows != last_ws.rows or ws.cols != last_ws.cols) {
            needs_draw = true;
            last_ws = ws;
        }

        if (needs_draw) {
            const frame = render.render(&frame_buf, &g, ws, gameover_ready);
            writeRaw(frame);
            needs_draw = false;
        }

        if (quit) break;
    }
}

fn restart(g: *game.Game) void {
    const seed: u64 = @bitCast(std.time.milliTimestamp());
    g.* = game.Game.init(seed, g.leveling);
}

fn processInput(g: *game.Game, bytes: []const u8, quit: *bool, now: i64, gameover_since: ?i64) void {
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        var key: term.Key = .other;
        var consumed: usize = 1;

        if (b == 0x1b) {
            // Escape: sequence or lone Esc.
            if (i + 1 < bytes.len and (bytes[i + 1] == '[' or bytes[i + 1] == 'O')) {
                var j: usize = i + 2;
                while (j < bytes.len and (std.ascii.isDigit(bytes[j]) or bytes[j] == ';')) j += 1;
                if (j < bytes.len) {
                    key = term.decode(bytes[i .. j + 1]);
                    consumed = (j + 1) - i;
                } else {
                    key = .esc; // incomplete sequence
                    consumed = 1;
                }
            } else {
                key = .esc;
                consumed = 1;
            }
        } else {
            key = term.decode(bytes[i .. i + 1]);
            consumed = 1;
        }

        handleKey(g, key, quit, now, gameover_since);
        i += consumed;
    }
}

fn handleKey(g: *game.Game, key: term.Key, quit: *bool, now: i64, gameover_since: ?i64) void {
    switch (g.state) {
        .gameover => {
            switch (key) {
                .quit, .esc => quit.* = true,
                else => {
                    if (gameoverCanRestart(now, gameover_since)) restart(g);
                },
            }
        },
        .paused => {
            switch (key) {
                .pause, .esc => g.togglePause(),
                .quit => quit.* = true,
                else => {},
            }
        },
        .playing => {
            switch (key) {
                .left => g.moveLeft(),
                .right => g.moveRight(),
                .up, .x => g.rotate(true),
                .z => g.rotate(false),
                .down => {
                    _ = g.softDrop();
                },
                .space => g.hardDrop(),
                .c => g.hold(),
                .pause, .esc => g.togglePause(),
                .quit => quit.* = true,
                .restart => restart(g),
                else => {},
            }
        },
    }
}
