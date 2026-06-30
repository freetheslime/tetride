// Linux joystick driver: reads /dev/input/js0 (struct js_event, 8 bytes each).
// Maintains held d-pad state and queues discrete (edge) actions for buttons.
//
// Controller mapping discovered via probe on a generic SNES-USB controller:
//   AXIS 0:  -32767 = LEFT,  +32767 = RIGHT
//   AXIS 1:  -32767 = UP,    +32767 = DOWN
//   BTN 0 = X     BTN 1 = A     BTN 2 = B     BTN 3 = Y
//   BTN 4 = L     BTN 5 = R     BTN 8 = Select   BTN 9 = Start
const std = @import("std");
const posix = std.posix;
const term = @import("term.zig");

const JS_EVENT_BUTTON: u8 = 0x01;
const JS_EVENT_AXIS: u8 = 0x02;
const JS_EVENT_INIT: u8 = 0x80;

// Matches Linux `struct js_event` from <linux/joystick.h>: 8 bytes, no padding.
const js_event = extern struct {
    time: u32,
    value: i16,
    type: u8,
    number: u8,
};

comptime {
    if (@sizeOf(js_event) != 8) @compileError("js_event must be 8 bytes");
}

const AXIS_THRESHOLD: i16 = 16384;

const ReadStatus = enum { ok, would_block, disconnected };

pub const Joystick = struct {
    fd: posix.fd_t,
    dpad_x: i8 = 0,
    dpad_y: i8 = 0,
    pending: [32]term.Key = undefined,
    pending_count: usize = 0,

    pub fn open() ?Joystick {
        const fd = posix.open(
            "/dev/input/js0",
            .{ .ACCMODE = .RDONLY, .NONBLOCK = true },
            0,
        ) catch return null;
        var j = Joystick{ .fd = fd };
        j.absorbInitBurst();
        return j;
    }

    pub fn close(self: *Joystick) void {
        posix.close(self.fd);
    }

    fn readEvent(self: *const Joystick, ev: *js_event) ReadStatus {
        while (true) {
            const n = posix.read(self.fd, std.mem.asBytes(ev)) catch |err| {
                if (err == error.WouldBlock) return .would_block;
                return .disconnected;
            };
            if (n == 0) return .disconnected;
            if (n != @sizeOf(js_event)) return .disconnected;
            return .ok;
        }
    }

    fn absorbInitBurst(self: *Joystick) void {
        var ev: js_event = undefined;
        while (self.readEvent(&ev) == .ok) {
            self.handleEvent(&ev, false);
        }
    }

    fn push(self: *Joystick, key: term.Key) void {
        if (self.pending_count < self.pending.len) {
            self.pending[self.pending_count] = key;
            self.pending_count += 1;
            return;
        }
        // Queue full: drop oldest, append newest.
        var i: usize = 1;
        while (i < self.pending_count) : (i += 1) self.pending[i - 1] = self.pending[i];
        self.pending[self.pending_count - 1] = key;
    }

    fn applyAxis(self: *Joystick, number: u8, value: i16, queue_edges: bool) void {
        switch (number) {
            0 => {
                const nx: i8 = if (value > AXIS_THRESHOLD) 1
                    else if (value < -AXIS_THRESHOLD) -1
                    else 0;
                if (queue_edges and nx != 0 and nx != self.dpad_x) {
                    self.push(if (nx > 0) .right else .left);
                }
                self.dpad_x = nx;
            },
            1 => {
                const ny: i8 = if (value > AXIS_THRESHOLD) 1
                    else if (value < -AXIS_THRESHOLD) -1
                    else 0;
                if (queue_edges and ny != self.dpad_y) {
                    if (ny < 0) {
                        self.push(.space);
                    } else if (ny > 0) {
                        self.push(.down);
                    }
                }
                self.dpad_y = ny;
            },
            else => {},
        }
    }

    fn handleEvent(self: *Joystick, ev: *const js_event, queue_edges: bool) void {
        const is_init = (ev.type & JS_EVENT_INIT) != 0;
        const t = ev.type & 0x7f;

        if (t == JS_EVENT_BUTTON) {
            if (is_init or ev.value == 0) return;
            self.push(switch (ev.number) {
                0, 2 => .x,
                1, 3 => .z,
                4, 5 => .c,
                9 => .pause,
                8 => .restart,
                else => return,
            });
        } else if (t == JS_EVENT_AXIS) {
            if (is_init) {
                self.applyAxis(ev.number, ev.value, false);
                return;
            }
            self.applyAxis(ev.number, ev.value, queue_edges);
        }
    }

    /// Read all currently-available events. Returns false only on disconnect.
    pub fn drain(self: *Joystick) bool {
        var ev: js_event = undefined;
        while (true) {
            switch (self.readEvent(&ev)) {
                .ok => self.handleEvent(&ev, true),
                .would_block => return true,
                .disconnected => return false,
            }
        }
    }

    pub fn heldX(self: *const Joystick) i8 {
        return self.dpad_x;
    }

    pub fn downHeld(self: *const Joystick) bool {
        return self.dpad_y > 0;
    }

    pub fn resetAxes(self: *Joystick) void {
        self.dpad_x = 0;
        self.dpad_y = 0;
    }

    pub fn flush(self: *Joystick) void {
        self.pending_count = 0;
        self.resetAxes();
        var ev: js_event = undefined;
        while (self.readEvent(&ev) == .ok) {}
    }

    pub fn nextKey(self: *Joystick) ?term.Key {
        if (self.pending_count == 0) return null;
        const k = self.pending[0];
        var i: usize = 1;
        while (i < self.pending_count) : (i += 1) self.pending[i - 1] = self.pending[i];
        self.pending_count -= 1;
        return k;
    }

    pub fn pollfd(self: *const Joystick) posix.pollfd {
        return .{ .fd = self.fd, .events = term.POLLIN, .revents = 0 };
    }
};