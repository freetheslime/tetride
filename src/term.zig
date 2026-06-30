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
    if (ioctl(posix.STDOUT_FILENO, TIOCGWINSZ, &ws) < 0) {
        return .{ .rows = 24, .cols = 80 };
    }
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
    raw.iflag.IGNBRK = false;
    raw.iflag.ICRNL = false;
    raw.iflag.INPCK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.IXON = false;
    raw.iflag.IGNCR = false;
    raw.iflag.INLCR = false;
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

/// Result of attempting to decode one key from the front of a byte buffer.
pub const DecodeStep = struct {
    key: Key,
    consumed: usize,
    /// True when more bytes are needed before dispatching (incomplete CSI/SS3).
    need_more: bool,
};

/// Decode a key from the front of `bytes`. Handles lone Esc and CSI/SS3 sequences.
pub fn decodeStep(bytes: []const u8) DecodeStep {
    if (bytes.len == 0) return .{ .key = .other, .consumed = 0, .need_more = false };
    const b0 = bytes[0];

    if (b0 == 0x1b) {
        if (bytes.len == 1) return .{ .key = .esc, .consumed = 0, .need_more = true };
        if (bytes[1] != '[' and bytes[1] != 'O') {
            return .{ .key = .esc, .consumed = 1, .need_more = false };
        }
        if (bytes.len < 3) return .{ .key = .other, .consumed = 0, .need_more = true };
        var i: usize = 2;
        while (i < bytes.len and (std.ascii.isDigit(bytes[i]) or bytes[i] == ';')) i += 1;
        if (i >= bytes.len) return .{ .key = .other, .consumed = 0, .need_more = true };
        return .{
            .key = decode(bytes[0 .. i + 1]),
            .consumed = i + 1,
            .need_more = false,
        };
    }

    return .{ .key = decode(bytes[0..1]), .consumed = 1, .need_more = false };
}

/// Accumulates stdin bytes across reads so CSI/SS3 sequences are not split.
pub const KeyDecoder = struct {
    buf: [32]u8 = undefined,
    len: usize = 0,
    keys: [16]Key = undefined,
    key_count: usize = 0,

    pub fn hasPending(self: *const KeyDecoder) bool {
        return self.len > 0;
    }

    pub fn feed(self: *KeyDecoder, chunk: []const u8) void {
        if (chunk.len == 0) return;
        const copy = @min(chunk.len, self.buf.len - self.len);
        if (copy == 0) {
            self.flushPending();
            const rest = @min(chunk.len, self.buf.len);
            @memcpy(self.buf[0..rest], chunk[0..rest]);
            self.len = rest;
            self.dispatchReady();
            return;
        }
        @memcpy(self.buf[self.len..][0..copy], chunk[0..copy]);
        self.len += copy;
        self.dispatchReady();
        if (copy < chunk.len) self.feed(chunk[copy..]);
    }

    /// Emit a lone buffered Esc when no follow-up byte arrives (call after poll timeout).
    pub fn flushPending(self: *KeyDecoder) void {
        if (self.len == 1 and self.buf[0] == 0x1b) {
            self.enqueue(.esc);
            self.len = 0;
            return;
        }
        if (self.len > 0) {
            self.dispatchReady();
            if (self.len > 0) {
                self.enqueue(.other);
                self.len = 0;
            }
        }
    }

    pub fn pop(self: *KeyDecoder) ?Key {
        if (self.key_count == 0) return null;
        const k = self.keys[0];
        var i: usize = 1;
        while (i < self.key_count) : (i += 1) self.keys[i - 1] = self.keys[i];
        self.key_count -= 1;
        return k;
    }

    fn enqueue(self: *KeyDecoder, key: Key) void {
        if (self.key_count < self.keys.len) {
            self.keys[self.key_count] = key;
            self.key_count += 1;
        }
    }

    fn dispatchReady(self: *KeyDecoder) void {
        while (self.len > 0) {
            const step = decodeStep(self.buf[0..self.len]);
            if (step.need_more) return;
            self.enqueue(step.key);
            const drop = step.consumed;
            if (drop >= self.len) {
                self.len = 0;
                return;
            }
            var i: usize = drop;
            while (i < self.len) : (i += 1) self.buf[i - drop] = self.buf[i];
            self.len -= drop;
        }
    }
};

/// Decode a chunk of input bytes into a key. Handles common arrow sequences.
pub fn decode(bytes: []const u8) Key {
    if (bytes.len == 0) return .other;
    const b0 = bytes[0];

    if (b0 == 0x1b) {
        if (bytes.len == 1) return .esc;
        if (bytes.len >= 3 and (bytes[1] == '[' or bytes[1] == 'O')) {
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
        0x03 => .quit,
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