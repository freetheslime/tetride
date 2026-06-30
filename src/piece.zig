// Tetromino definitions, SRS rotation states, and SRS wall-kick tables.
// Pure data — no platform / I/O dependencies. Fully portable.
const std = @import("std");

pub const Kind = enum(u8) { I, O, T, S, Z, J, L };

pub const RGB = struct { r: u8, g: u8, b: u8 };

/// Guideline-ish bright colors (rendered as 24-bit truecolor).
pub fn color(k: Kind) RGB {
    return switch (k) {
        .I => .{ .r = 64, .g = 218, .b = 240 }, // cyan
        .O => .{ .r = 245, .g = 212, .b = 50 }, // yellow
        .T => .{ .r = 176, .g = 72, .b = 232 }, // purple
        .S => .{ .r = 72, .g = 214, .b = 92 }, // green
        .Z => .{ .r = 228, .g = 64, .b = 78 }, // red
        .J => .{ .r = 66, .g = 112, .b = 232 }, // blue
        .L => .{ .r = 240, .g = 148, .b = 48 }, // orange
    };
}

/// 16-color palette index (0-7 DIM only) for terminals without truecolor,
/// e.g. the Linux VT console (TERM=linux). 
/// IMPORTANT: the Linux VGA console cannot render BRIGHT backgrounds
/// (codes 100-107 get dropped / show wrong), but DIM backgrounds (40-47)
/// work reliably. So we use the dim 0-7 range exclusively — which gives
/// exactly 7 distinct, fully-supported colors for the 7 pieces. The ghost
/// uses the same dim index as a FOREGROUND so solid + ghost always match.
///   0 black 1 red 2 green 3 yellow 4 blue 5 magenta 6 cyan 7 white
pub fn color16(k: Kind) u8 {
    return switch (k) {
        .I => 6, // cyan
        .O => 7, // white (no orange in dim palette; O is the odd one out)
        .T => 5, // magenta
        .S => 2, // green
        .Z => 1, // red
        .J => 4, // blue
        .L => 3, // yellow (renders orange on the Linux console — what we want)
    };
}

pub const Rot = u2; // 0 = spawn, 1 = R (CW), 2 = 180, 3 = L (CCW)

/// Cells per (kind, rotation): 4 absolute [row, col] offsets in the piece box.
/// Rows increase downward, cols increase rightward. Transcribed from SRS diagrams.
pub const SHAPES: [7][4][4][2]i8 = .{
    // I
    .{
        .{ .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 }, .{ 1, 3 } },
        .{ .{ 0, 2 }, .{ 1, 2 }, .{ 2, 2 }, .{ 3, 2 } },
        .{ .{ 2, 0 }, .{ 2, 1 }, .{ 2, 2 }, .{ 2, 3 } },
        .{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 3, 1 } },
    },
    // O (rotations are visually identical in SRS)
    .{
        .{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 1 }, .{ 1, 2 } },
        .{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 1 }, .{ 1, 2 } },
        .{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 1 }, .{ 1, 2 } },
        .{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 1 }, .{ 1, 2 } },
    },
    // T
    .{
        .{ .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 } },
        .{ .{ 0, 1 }, .{ 1, 1 }, .{ 1, 2 }, .{ 2, 1 } },
        .{ .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 }, .{ 2, 1 } },
        .{ .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 }, .{ 2, 1 } },
    },
    // S
    .{
        .{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 0 }, .{ 1, 1 } },
        .{ .{ 0, 1 }, .{ 1, 1 }, .{ 1, 2 }, .{ 2, 2 } },
        .{ .{ 1, 1 }, .{ 1, 2 }, .{ 2, 0 }, .{ 2, 1 } },
        .{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 2, 1 } },
    },
    // Z
    .{
        .{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 1, 2 } },
        .{ .{ 0, 2 }, .{ 1, 1 }, .{ 1, 2 }, .{ 2, 1 } },
        .{ .{ 1, 0 }, .{ 1, 1 }, .{ 2, 1 }, .{ 2, 2 } },
        .{ .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 }, .{ 2, 0 } },
    },
    // J
    .{
        .{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 } },
        .{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 1 }, .{ 2, 1 } },
        .{ .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 }, .{ 2, 2 } },
        .{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 0 }, .{ 2, 1 } },
    },
    // L
    .{
        .{ .{ 0, 2 }, .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 } },
        .{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 2, 2 } },
        .{ .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 }, .{ 2, 0 } },
        .{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 } },
    },
};

/// Canonical SRS wall-kick offsets, expressed as [x, y] with +y = UP
/// (the convention from the Tetris wiki). Converted to row/col at apply time.
/// Indexed by transition index (see `kickIndex`): 8 transitions total.
const JLSTZ_KICKS: [8][5][2]i8 = .{
    .{ .{ 0, 0 }, .{ -1, 0 }, .{ -1, 1 }, .{ 0, -2 }, .{ -1, -2 } }, // 0->R
    .{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, -1 }, .{ 0, 2 }, .{ 1, 2 } }, // R->0
    .{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, -1 }, .{ 0, 2 }, .{ 1, 2 } }, // R->2
    .{ .{ 0, 0 }, .{ -1, 0 }, .{ -1, 1 }, .{ 0, -2 }, .{ -1, -2 } }, // 2->R
    .{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, -2 }, .{ 1, -2 } }, // 2->L
    .{ .{ 0, 0 }, .{ -1, 0 }, .{ -1, -1 }, .{ 0, 2 }, .{ -1, 2 } }, // L->2
    .{ .{ 0, 0 }, .{ -1, 0 }, .{ -1, -1 }, .{ 0, 2 }, .{ -1, 2 } }, // L->0
    .{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, -2 }, .{ 1, -2 } }, // 0->L
};

const I_KICKS: [8][5][2]i8 = .{
    .{ .{ 0, 0 }, .{ -2, 0 }, .{ 1, 0 }, .{ -2, -1 }, .{ 1, 2 } }, // 0->R
    .{ .{ 0, 0 }, .{ 2, 0 }, .{ -1, 0 }, .{ 2, 1 }, .{ -1, -2 } }, // R->0
    .{ .{ 0, 0 }, .{ -1, 0 }, .{ 2, 0 }, .{ -1, 2 }, .{ 2, -1 } }, // R->2
    .{ .{ 0, 0 }, .{ 1, 0 }, .{ -2, 0 }, .{ 1, -2 }, .{ -2, 1 } }, // 2->R
    .{ .{ 0, 0 }, .{ 2, 0 }, .{ -1, 0 }, .{ 2, 1 }, .{ -1, -2 } }, // 2->L
    .{ .{ 0, 0 }, .{ -2, 0 }, .{ 1, 0 }, .{ -2, -1 }, .{ 1, 2 } }, // L->2
    .{ .{ 0, 0 }, .{ 1, 0 }, .{ -2, 0 }, .{ 1, -2 }, .{ -2, 1 } }, // L->0
    .{ .{ 0, 0 }, .{ -1, 0 }, .{ 2, 0 }, .{ -1, 2 }, .{ 2, -1 } }, // 0->L
};

/// Transition index 0..7 from (from, to) rotation states (to is always from±1).
pub fn kickIndex(from: Rot, to: Rot) u3 {
    const cw = @as(u4, from) +% 1;
    const ccw = @as(u4, from) +% 3;
    std.debug.assert(to == @as(Rot, @intCast(cw % 4)) or to == @as(Rot, @intCast(ccw % 4)));
    return switch (from) {
        0 => if (to == 1) 0 else 7,
        1 => if (to == 0) 1 else 2,
        2 => if (to == 1) 3 else 4,
        3 => if (to == 2) 5 else 6,
    };
}

pub fn kicks(k: Kind, idx: u3) [5][2]i8 {
    return switch (k) {
        .I => I_KICKS[idx],
        else => JLSTZ_KICKS[idx],
    };
}

test "SRS JLSTZ kick table 0->R" {
    const expected = [_][2]i8{ .{ 0, 0 }, .{ -1, 0 }, .{ -1, 1 }, .{ 0, -2 }, .{ -1, -2 } };
    const got = JLSTZ_KICKS[0];
    for (expected, got) |e, g| {
        try std.testing.expectEqual(e[0], g[0]);
        try std.testing.expectEqual(e[1], g[1]);
    }
}

test "kickIndex covers all CW/CCW transitions" {
    const froms = [_]Rot{ 0, 1, 2, 3 };
    for (froms) |from| {
        const cw: Rot = @intCast((@as(u4, from) + 1) % 4);
        const ccw: Rot = @intCast((@as(u4, from) + 3) % 4);
        _ = kickIndex(from, cw);
        _ = kickIndex(from, ccw);
    }
}

test "Kind enum order matches SHAPES rows" {
    try std.testing.expectEqual(@intFromEnum(Kind.I), 0);
    try std.testing.expectEqual(@intFromEnum(Kind.L), 6);
    try std.testing.expectEqual(SHAPES.len, 7);
}
