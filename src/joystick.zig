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

const POLLIN: i16 = 0x001;
const AXIS_THRESHOLD: i16 = 16384; // ~half of full deflection; ignores jitter

pub const Joystick = struct {
    fd: posix.fd_t,
    dpad_x: i8 = 0, // -1 left, 0 center, +1 right
    dpad_y: i8 = 0, // -1 up,   0 center, +1 down
    pending: [16]term.Key = undefined,
    pending_count: usize = 0,

    /// Open the joystick. Returns null if absent / unreadable so the game can
    /// run keyboard-only. Drains the initial state burst the driver emits.
    pub fn open() ?Joystick {
        const fd = posix.open(
            "/dev/input/js0",
            .{ .ACCMODE = .RDONLY, .NONBLOCK = true },
            0,
        ) catch return null;
        var j = Joystick{ .fd = fd };
        j.drainAll(); // discard the init burst
        return j;
    }

    pub fn close(self: *Joystick) void {
        posix.close(self.fd);
    }

    fn drainAll(self: *Joystick) void {
        var ev: js_event = undefined;
        while (true) {
            _ = posix.read(self.fd, std.mem.asBytes(&ev)) catch return;
        }
    }

    fn push(self: *Joystick, key: term.Key) void {
        if (self.pending_count < self.pending.len) {
            self.pending[self.pending_count] = key;
            self.pending_count += 1;
        }
    }

    /// Read all currently-available events. Updates held d-pad state and queues
    /// edge actions (button presses / direction changes) into `pending`.
    pub fn drain(self: *Joystick) void {
        var ev: js_event = undefined;
        while (true) {
            const n = posix.read(self.fd, std.mem.asBytes(&ev)) catch return;
            if (n != @sizeOf(js_event)) continue;
            if ((ev.type & JS_EVENT_INIT) != 0) continue; // late init
            const t = ev.type & 0x7f;

            if (t == JS_EVENT_BUTTON) {
                if (ev.value == 0) continue; // ignore releases
                self.push(switch (ev.number) {
                    0, 2 => .x, // X / B → rotate CW
                    1, 3 => .z, // A / Y → rotate CCW
                    4, 5 => .c, // L / R → hold
                    9 => .pause, // Start → pause
                    8 => .restart, // Select → restart
                    else => continue,
                });
            } else if (t == JS_EVENT_AXIS) {
                switch (ev.number) {
                    0 => { // horizontal
                        const nx: i8 = if (ev.value > AXIS_THRESHOLD) 1
                            else if (ev.value < -AXIS_THRESHOLD) -1
                            else 0;
                        if (nx != 0 and nx != self.dpad_x) {
                            // New direction pressed — fire immediate edge move.
                            self.push(if (nx > 0) .right else .left);
                        }
                        self.dpad_x = nx;
                    },
                    1 => { // vertical
                        const ny: i8 = if (ev.value > AXIS_THRESHOLD) 1
                            else if (ev.value < -AXIS_THRESHOLD) -1
                            else 0;
                        if (ny != self.dpad_y) {
                            if (ny < 0) {
                                // UP press → hard drop (one-shot).
                                self.push(.space);
                            } else if (ny > 0) {
                                // DOWN press → immediate one-cell soft drop;
                                // continued holding is DAS-repeated in main.
                                self.push(.down);
                            }
                        }
                        self.dpad_y = ny;
                    },
                    else => {},
                }
            }
        }
    }

    pub fn downHeld(self: *const Joystick) bool {
        return self.dpad_y > 0;
    }

    /// Discard queued actions and any kernel-buffered events (e.g. after game over).
    pub fn flush(self: *Joystick) void {
        self.pending_count = 0;
        var ev: js_event = undefined;
        while (true) {
            const n = posix.read(self.fd, std.mem.asBytes(&ev)) catch break;
            if (n != @sizeOf(js_event)) break;
        }
    }

    /// Pop the next queued edge action, if any.
    pub fn nextKey(self: *Joystick) ?term.Key {
        if (self.pending_count == 0) return null;
        const k = self.pending[0];
        var i: usize = 1;
        while (i < self.pending_count) : (i += 1) self.pending[i - 1] = self.pending[i];
        self.pending_count -= 1;
        return k;
    }

    /// Add this joystick's fd to a pollfd array for combined input waiting.
    pub fn pollfd(self: *const Joystick) posix.pollfd {
        return .{ .fd = self.fd, .events = POLLIN, .revents = 0 };
    }
};
