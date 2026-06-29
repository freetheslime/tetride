// Terminal platform layer: raw mode via termios, win-size detection,
// non-blocking input with ANSI escape-sequence decoding.
// Uses libc-backed posix.system uniformly (zig bundles musl for the ARM target).
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const Winsize = struct { rows: u16, cols: u16 };

const WinSizeC = extern struct {
    ws_row: u16,
    ws_col: u16,
    ws_xpixel: u16,
    ws_ypixel: u16,
};

// TIOCGWINSZ request numbers differ by platform. Hardcoded for the two targets.
const TIOCGWINSZ: c_uint = switch (builtin.os.tag) {
    .linux => 0x5413,
    .macos => 0x40087468,
    else => @compileError("unsupported OS for winsize detection"),
};

extern "c" fn ioctl(fd: c_int, request: c_uint, ...) c_int;

pub fn getWinsize() Winsize {
    var ws: WinSizeC = std.mem.zeroes(WinSizeC);
    _ = ioctl(posix.STDOUT_FILENO, TIOCGWINSZ, &ws);
    if (ws.ws_col != 0 and ws.ws_row != 0) {
        return .{ .rows = ws.ws_row, .cols = ws.ws_col };
    }
    return .{ .rows = 24, .cols = 80 };
}

pub const RawMode = struct {
    original: posix.termios,

    pub fn restore(self: RawMode) void {
        posix.tcsetattr(posix.STDIN_FILENO, .NOW, self.original) catch {};
    }
};

pub fn enterRawMode() !RawMode {
    const original = try posix.tcgetattr(posix.STDIN_FILENO);
    var raw = original;
    raw.iflag.BRKINT = false;
    raw.iflag.ICRNL = false;
    raw.iflag.INPCK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.IXON = false;
    raw.oflag.OPOST = false;
    raw.cflag.CSIZE = .CS8;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.IEXTEN = false;
    raw.lflag.ISIG = false;
    raw.cc[@intFromEnum(posix.V.MIN)] = 0;
    raw.cc[@intFromEnum(posix.V.TIME)] = 0;
    try posix.tcsetattr(posix.STDIN_FILENO, .NOW, raw);
    return .{ .original = original };
}

pub const POLLIN: i16 = 0x001;

/// Block up to `timeout_ms` for input. Returns true if stdin has data.
pub fn hasInput(timeout_ms: i32) bool {
    var fds = [_]posix.pollfd{.{
        .fd = posix.STDIN_FILENO,
        .events = POLLIN,
        .revents = 0,
    }};
    const n = posix.poll(&fds, timeout_ms) catch return false;
    return n > 0 and (fds[0].revents & POLLIN) != 0;
}

/// Non-blocking read of available input bytes into `buf`. Returns slice read.
pub fn readInput(buf: []u8) []u8 {
    const n = posix.read(posix.STDIN_FILENO, buf) catch return buf[0..0];
    return buf[0..n];
}

// ---- key decoding ------------------------------------------------------
pub const Key = enum {
    left,
    right,
    up,
    down,
    space,
    z,
    x,
    c,
    enter,
    esc,
    quit, // q / Q / Ctrl-C
    pause, // p / P
    restart, // r / R
    other,
};

/// Decode a chunk of input bytes into a key. Handles common arrow sequences.
pub fn decode(bytes: []const u8) Key {
    if (bytes.len == 0) return .other;
    const b0 = bytes[0];

    if (b0 == 0x1b) {
        // Escape sequence or lone Esc.
        if (bytes.len == 1) return .esc;
        if (bytes.len >= 3 and (bytes[1] == '[' or bytes[1] == 'O')) {
            // Skip optional parameter bytes like "1;" (e.g. CSI 1 ; 5 C = Ctrl-Right).
            var i: usize = 2;
            while (i < bytes.len and (std.ascii.isDigit(bytes[i]) or bytes[i] == ';')) i += 1;
            if (i < bytes.len) {
                return switch (bytes[i]) {
                    'A' => .up,
                    'B' => .down,
                    'C' => .right,
                    'D' => .left,
                    'H' => .up,
                    'F' => .down,
                    else => .other,
                };
            }
        }
        return .other;
    }

    return switch (b0) {
        ' ' => .space,
        '\r', '\n' => .enter,
        0x03 => .quit, // Ctrl-C
        'a', 'A' => .left,
        'd', 'D' => .right,
        'w', 'W' => .up,
        's', 'S' => .down,
        'z', 'Z' => .z,
        'x', 'X' => .x,
        'c', 'C' => .c,
        'q', 'Q' => .quit,
        'p', 'P' => .pause,
        'r', 'R' => .restart,
        else => .other,
    };
}
