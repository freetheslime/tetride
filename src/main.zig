// Entry point + game loop: terminal setup, timing, input dispatch, rendering.
const std = @import("std");
const posix = std.posix;

const game = @import("game.zig");
const render = @import("render.zig");
const term = @import("term.zig");
const js = @import("joystick.zig");

var saved_raw: ?term.RawMode = null;
var exit_requested: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);

const stdout = posix.STDOUT_FILENO;
const IDLE_POLL_MS: i32 = 250;

fn writeRaw(s: []const u8) void {
    var off: usize = 0;
    while (off < s.len) {
        const n = posix.write(stdout, s[off..]) catch return;
        if (n == 0) return;
        off += n;
    }
}

fn signalHandler(sig: c_int) callconv(.c) void {
    _ = sig;
    _ = exit_requested.store(1, .unordered);
}

fn installSignalHandlers() void {
    const handler: posix.Sigaction.handler_fn = &signalHandler;
    const sa = posix.Sigaction{
        .handler = .{ .handler = handler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.TERM, &sa, null);
    posix.sigaction(posix.SIG.HUP, &sa, null);
    posix.sigaction(posix.SIG.QUIT, &sa, null);
    posix.sigaction(posix.SIG.PIPE, &sa, null);
    posix.sigaction(posix.SIG.INT, &sa, null);

    const sa_ign = posix.Sigaction{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.TSTP, &sa_ign, null);
}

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
        .paused => return IDLE_POLL_MS,
        .gameover => {
            if (gameoverCanRestart(now, gameover_since)) return IDLE_POLL_MS;
            const since = gameover_since orelse return 100;
            const remaining = GAMEOVER_DEBOUNCE_MS - (now - since);
            if (remaining <= 0) return IDLE_POLL_MS;
            return @intCast(@min(remaining, 100));
        },
    }
}

fn parseLeveling() game.LevelingMode {
    var args = std.process.args();
    _ = args.skip();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--25")) return .psp;
    }
    return .classic;
}

fn resetControllerInputState(das_dir: *i8, das_timer: *i64, das_charged: *bool, down_timer: *i64) void {
    das_dir.* = 0;
    das_timer.* = 0;
    das_charged.* = false;
    down_timer.* = 0;
}

pub fn main() !void {
    const seed: u64 = @bitCast(std.time.milliTimestamp());
    const leveling = parseLeveling();
    var g = game.Game.init(seed, leveling);

    var raw = try term.enterRawMode();
    saved_raw = raw;
    installSignalHandlers();
    defer {
        raw.restore();
        writeRaw("\x1b[?25h\x1b[?1049l\x1b[0m\r\n");
    }

    writeRaw("\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H");

    var frame_buf: [65536]u8 = undefined;
    var input_buf: [64]u8 = undefined;
    var key_decoder = term.KeyDecoder{};

    var controller: ?js.Joystick = js.Joystick.open();
    defer if (controller) |*c| c.close();

    var last = std.time.milliTimestamp();
    var last_ws = term.getWinsize();
    var needs_draw = true;
    var gameover_since: ?i64 = null;
    var gameover_ready = false;
    var quit = false;

    const DAS_DELAY: i64 = 160;
    const DAS_REPEAT: i64 = 45;
    var das_dir: i8 = 0;
    var das_timer: i64 = 0;
    var das_charged: bool = false;

    const SOFT_DROP_REPEAT: i64 = 45;
    var down_timer: i64 = 0;

    while (!quit) {
        if (exit_requested.load(.unordered) != 0) {
            quit = true;
            break;
        }

        const now_for_poll = std.time.milliTimestamp();
        const poll_ms = pollTimeoutMs(g, now_for_poll, gameover_since);

        var pfds: [2]posix.pollfd = undefined;
        pfds[0] = .{ .fd = posix.STDIN_FILENO, .events = term.POLLIN, .revents = 0 };
        var nfd: usize = 1;
        var js_idx: ?usize = null;
        if (controller != null) {
            js_idx = nfd;
            pfds[nfd] = controller.?.pollfd();
            nfd += 1;
        }

        const poll_ok = posix.poll(pfds[0..nfd], poll_ms) catch |err| {
            if (err == error.Interrupted) continue;
            quit = true;
            break;
        };
        _ = poll_ok;

        const stdin_ready = (pfds[0].revents & term.POLLIN) != 0;
        if (!stdin_ready and key_decoder.hasPending()) {
            key_decoder.flushPending();
        }

        const now = std.time.milliTimestamp();
        const state_before = g.state;

        if (stdin_ready) {
            const got = term.readInput(&input_buf);
            if (got.len > 0) key_decoder.feed(got);
        }

        while (key_decoder.pop()) |key| handleKey(&g, key, &quit, now, gameover_since);

        if (controller) |*c| {
            if (js_idx) |idx| {
                if ((pfds[idx].revents & term.POLLIN) != 0) {
                    if (!c.drain()) {
                        c.close();
                        controller = null;
                        resetControllerInputState(&das_dir, &das_timer, &das_charged, &down_timer);
                    }
                }
            }
            if (controller) |*active| {
                while (active.nextKey()) |key| handleKey(&g, key, &quit, now, gameover_since);
            }
        }

        if (g.state == .playing) {
            var dt: i64 = now - last;
            last = now;
            if (dt < 0) dt = 0;
            if (dt > 100) dt = 100;

            const held_x: i8 = if (controller) |*c| c.heldX() else 0;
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
            last = now;
        }

        if (g.state != state_before) needs_draw = true;

        if (g.state == .gameover and state_before != .gameover) {
            gameover_since = now;
            gameover_ready = false;
            drainStdin(&input_buf);
            key_decoder = term.KeyDecoder{};
            if (controller) |*c| c.flush();
            resetControllerInputState(&das_dir, &das_timer, &das_charged, &down_timer);
        } else if (g.state != .gameover) {
            gameover_since = null;
            gameover_ready = false;
        }

        const ready_now = g.state != .gameover or gameoverCanRestart(now, gameover_since);
        if (ready_now != gameover_ready) needs_draw = true;
        gameover_ready = ready_now;

        const ws = term.getWinsize();
        if (ws.rows != last_ws.rows or ws.cols != last_ws.cols) {
            writeRaw("\x1b[2J\x1b[H");
            needs_draw = true;
            last_ws = ws;
        }

        if (needs_draw) {
            const frame = render.render(&frame_buf, &g, ws, gameover_ready) catch continue;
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