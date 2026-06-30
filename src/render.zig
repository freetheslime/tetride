// Frame renderer: truecolor ANSI, bordered panels, ghost piece, overlays.
// Writes a complete frame into a buffer (double-buffered draw, low flicker).
const std = @import("std");
const piece = @import("piece.zig");
const game = @import("game.zig");
const term = @import("term.zig");

const Kind = piece.Kind;
const Game = game.Game;

// Layout constants.
pub const PANEL_INNER: usize = 14;
const PANEL_W: usize = PANEL_INNER + 2;
const CELL_W: usize = 2;
const BOARD_INNER: usize = game.COLS * CELL_W;
const BOARD_W: usize = BOARD_INNER + 2;
const GAP: usize = 1;
pub const TOTAL_W: usize = PANEL_W + GAP + BOARD_W + GAP + PANEL_W;
pub const TOTAL_H: usize = game.ROWS + 2;

// Colors (24-bit).
const C_BRIGHT = [3]u8{ 224, 226, 236 };
const C_DIM = [3]u8{ 108, 112, 134 };
const C_ACCENT = [3]u8{ 138, 184, 255 };
const C_GOOD = [3]u8{ 120, 220, 150 };
const C_WARN = [3]u8{ 236, 104, 110 };
const C_BORDER = [3]u8{ 86, 92, 120 };

// 16-color UI indices (dim palette 0-7).
const UI_BORDER: u8 = 7;
const UI_DIM: u8 = 7;
const UI_BRIGHT: u8 = 7;
const UI_ACCENT: u8 = 6;
const UI_GOOD: u8 = 2;
const UI_WARN: u8 = 1;

const RT = union(enum) { empty, fill: Kind, ghost: Kind };

fn clampU8(v: f32) u8 {
    if (v <= 0) return 0;
    if (v >= 255) return 255;
    return @intFromFloat(v);
}

fn scaled(k: Kind, s: f32) [3]u8 {
    const c = piece.color(k);
    return .{
        clampU8(@as(f32, @floatFromInt(c.r)) * s),
        clampU8(@as(f32, @floatFromInt(c.g)) * s),
        clampU8(@as(f32, @floatFromInt(c.b)) * s),
    };
}

fn bg(w: anytype, c: [3]u8) !void {
    try w.print("\x1b[48;2;{d};{d};{d}m", .{ c[0], c[1], c[2] });
}
fn fg(w: anytype, c: [3]u8) !void {
    try w.print("\x1b[38;2;{d};{d};{d}m", .{ c[0], c[1], c[2] });
}
fn reset(w: anytype) !void {
    try w.writeAll("\x1b[0m");
}

pub const ColorMode = enum { truecolor, c16 };

var detected_mode: ?ColorMode = null;

fn envStartsWith(name: []const u8, prefix: []const u8) bool {
    const v = std.posix.getenv(name) orelse return false;
    return std.mem.startsWith(u8, v, prefix);
}

fn envEqualsIgnoreCase(name: []const u8, lower_val: []const u8) bool {
    const v = std.posix.getenv(name) orelse return false;
    if (v.len != lower_val.len) return false;
    for (v, lower_val) |c1, c2| {
        if (std.ascii.toLower(c1) != c2) return false;
    }
    return true;
}

fn detectMode() ColorMode {
    if (envEqualsIgnoreCase("COLORTERM", "truecolor")) return .truecolor;
    if (envEqualsIgnoreCase("COLORTERM", "24bit")) return .truecolor;
    if (envEqualsIgnoreCase("TETRIDE_COLOR", "16")) return .c16;
    if (envEqualsIgnoreCase("TETRIDE_COLOR", "truecolor")) return .truecolor;
    if (envStartsWith("TERM", "linux")) return .c16;
    return .truecolor;
}

fn mode() ColorMode {
    if (detected_mode) |m| return m;
    const m = detectMode();
    detected_mode = m;
    return m;
}

fn bg16(w: anytype, index: u8) !void {
    const code: u8 = if (index < 8) 40 + index else 100 + (index - 8);
    try w.print("\x1b[{d}m", .{code});
}
fn fg16(w: anytype, index: u8) !void {
    const code: u8 = if (index < 8) 30 + index else 90 + (index - 8);
    try w.print("\x1b[{d}m", .{code});
}

fn fgUi(w: anytype, tc: [3]u8, c16_idx: u8) !void {
    switch (mode()) {
        .truecolor => try fg(w, tc),
        .c16 => try fg16(w, c16_idx),
    }
}

fn bgUi(w: anytype, tc: [3]u8, c16_idx: u8) !void {
    switch (mode()) {
        .truecolor => try bg(w, tc),
        .c16 => try bg16(w, c16_idx),
    }
}

/// Render a full frame into `out`.
pub fn render(out: []u8, g: *const Game, ws: term.Winsize, gameover_ready: bool) ![]const u8 {
    var fbs = std.io.fixedBufferStream(out);
    const w = fbs.writer();
    try writeFrame(w, g, ws, gameover_ready);
    return fbs.getWritten();
}

fn move_(w: anytype, row1: usize, col1: usize) !void {
    try w.print("\x1b[{d};{d}H", .{ row1, col1 });
}

fn fillRepeat(w: anytype, s: []const u8, n: usize) !void {
    var i: usize = 0;
    while (i < n) : (i += 1) try w.writeAll(s);
}

fn writeTooSmall(w: anytype, ws: term.Winsize) !void {
    try move_(w, 1, 1);
    try reset(w);
    try w.print("terminal too small ({d}x{d}, need {d}x{d})", .{
        ws.cols, ws.rows, TOTAL_W, TOTAL_H,
    });
    try move_(w, 2, 1);
    try w.writeAll("\x1b[0J");
}

fn writeFrame(w: anytype, g: *const Game, ws: term.Winsize, gameover_ready: bool) !void {
    if (ws.cols < TOTAL_W or ws.rows < TOTAL_H) {
        try writeTooSmall(w, ws);
        return;
    }

    const total_w: usize = TOTAL_W;
    const total_h: usize = TOTAL_H;
    const oy: usize = (ws.rows - total_h) / 2;
    const ox: usize = (ws.cols - total_w) / 2;

    const left_x = ox + 1;
    const board_x = ox + PANEL_W + GAP + 1;
    const right_x = ox + PANEL_W + GAP + BOARD_W + GAP + 1;
    const content_top = oy + 2;

    var grid: [game.ROWS][game.COLS]RT = [_][game.COLS]RT{[_]RT{.empty} ** game.COLS} ** game.ROWS;
    for (0..game.ROWS) |r| {
        for (0..game.COLS) |c| {
            if (g.board[r][c]) |k| grid[r][c] = .{ .fill = k };
        }
    }

    const show_piece = g.state == .playing or g.state == .paused or g.state == .gameover;

    if (show_piece) {
        var gp = g.current;
        gp.row = g.ghost_row;
        for (Game.cells(gp)) |cl| {
            if (cl.r >= 0 and cl.r < game.ROWS and cl.c >= 0 and cl.c < game.COLS) {
                if (grid[@intCast(cl.r)][@intCast(cl.c)] == .empty)
                    grid[@intCast(cl.r)][@intCast(cl.c)] = .{ .ghost = g.current.kind };
            }
        }
    }
    if (show_piece) {
        for (Game.cells(g.current)) |cl| {
            if (cl.r >= 0 and cl.r < game.ROWS and cl.c >= 0 and cl.c < game.COLS) {
                grid[@intCast(cl.r)][@intCast(cl.c)] = .{ .fill = g.current.kind };
            }
        }
    }

    try move_(w, oy + 1, left_x);
    try borderRow(w, true);

    var i: usize = 0;
    while (i < game.ROWS) : (i += 1) {
        const row1 = content_top + i;
        try move_(w, row1, left_x);
        try leftLine(w, g, i);
        try move_(w, row1, board_x);
        try boardRow(w, grid[i]);
        try move_(w, row1, right_x);
        try rightLine(w, g, i);
    }

    try move_(w, oy + game.ROWS + 2, left_x);
    try borderRow(w, false);

    if (g.state == .gameover) {
        const hint = if (gameover_ready) "press any key" else "...";
        try banner(w, oy, board_x, "GAME OVER", hint, C_WARN, UI_WARN);
    } else if (g.state == .paused) {
        try banner(w, oy, board_x, "PAUSED", "press P to resume", C_ACCENT, UI_ACCENT);
    }

    try move_(w, oy + TOTAL_H + 1, 1);
    try w.writeAll("\x1b[0J");
}

fn borderRow(w: anytype, top: bool) !void {
    const l: []const u8 = if (top) "┌" else "└";
    const r: []const u8 = if (top) "┐" else "┘";
    try fgUi(w, C_BORDER, UI_BORDER);
    try w.writeAll(l);
    try fillRepeat(w, "─", PANEL_INNER);
    try w.writeAll(r);
    try w.writeAll(" ");
    try w.writeAll(l);
    try fillRepeat(w, "─", BOARD_INNER);
    try w.writeAll(r);
    try w.writeAll(" ");
    try w.writeAll(l);
    try fillRepeat(w, "─", PANEL_INNER);
    try w.writeAll(r);
    try reset(w);
}

fn boardRow(w: anytype, row: [game.COLS]RT) !void {
    const m = mode();
    try fgUi(w, C_BORDER, UI_BORDER);
    try w.writeAll("│");
    try reset(w);
    for (row) |cell| {
        switch (cell) {
            .empty => try w.writeAll("\x1b[0m  "),
            .fill => |k| {
                switch (m) {
                    .truecolor => try bg(w, scaled(k, 1.0)),
                    .c16 => try bg16(w, piece.color16(k)),
                }
                try w.writeAll("  ");
            },
            .ghost => |k| {
                switch (m) {
                    .truecolor => {
                        try bg(w, scaled(k, 0.22));
                        try w.writeAll("  ");
                    },
                    .c16 => {
                        try reset(w);
                        try fg16(w, piece.color16(k));
                        try w.writeAll("▒▒");
                    },
                }
            },
        }
    }
    try reset(w);
    try fgUi(w, C_BORDER, UI_BORDER);
    try w.writeAll("│");
    try reset(w);
}

fn panelOpen(w: anytype) !void {
    try fgUi(w, C_BORDER, UI_BORDER);
    try w.writeAll("│");
    try reset(w);
}
fn panelClose(w: anytype) !void {
    try fgUi(w, C_BORDER, UI_BORDER);
    try w.writeAll("│");
    try reset(w);
}

fn padRight(w: anytype, written: usize) !void {
    if (written < PANEL_INNER) {
        var n: usize = PANEL_INNER - written;
        while (n > 0) : (n -= 1) try w.writeByte(' ');
    }
}

fn labelText(w: anytype, tc: [3]u8, c16_idx: u8, text: []const u8) !void {
    try fgUi(w, tc, c16_idx);
    try w.writeByte(' ');
    try w.writeAll(text);
    try w.writeByte(' ');
    try padRight(w, text.len + 2);
    try reset(w);
}

fn truncatePanelText(s: []const u8, max_visible: usize) []const u8 {
    if (s.len <= max_visible) return s;
    return s[0..max_visible];
}

fn valueText(w: anytype, buf: []u8, comptime fmt: []const u8, args: anytype) !void {
    const raw = std.fmt.bufPrint(buf, fmt, args) catch "...";
    const s = truncatePanelText(raw, PANEL_INNER - 1);
    try fgUi(w, C_BRIGHT, UI_BRIGHT);
    try w.writeByte(' ');
    try w.writeAll(s);
    try padRight(w, s.len + 1);
    try reset(w);
}

fn blankLine(w: anytype) !void {
    try fillRepeat(w, " ", PANEL_INNER);
}

fn previewShape(kind: Kind) [2][4]bool {
    var s: [2][4]bool = [_][4]bool{[_]bool{false} ** 4} ** 2;
    for (piece.SHAPES[@intFromEnum(kind)][0]) |cell| {
        const r: i32 = cell[0];
        const c: i32 = cell[1];
        if (r >= 0 and r < 2 and c >= 0 and c < 4) s[@intCast(r)][@intCast(c)] = true;
    }
    return s;
}

fn previewRow(w: anytype, maybe_kind: ?Kind, local_row: usize, scale: f32) !void {
    const m = mode();
    const pad: usize = (PANEL_INNER - 4 * CELL_W) / 2;
    try fillRepeat(w, " ", pad);
    if (maybe_kind) |k| {
        const sh = previewShape(k);
        for (0..4) |c| {
            if (sh[local_row][c]) {
                switch (m) {
                    .truecolor => try bg(w, scaled(k, scale)),
                    .c16 => try bg16(w, piece.color16(k)),
                }
                try w.writeAll("  ");
            } else {
                try w.writeAll("\x1b[0m  ");
            }
        }
        try reset(w);
    } else {
        try fillRepeat(w, " ", 4 * CELL_W);
    }
    try fillRepeat(w, " ", pad);
}

fn leftLine(w: anytype, g: *const Game, i: usize) !void {
    var numbuf: [32]u8 = undefined;
    try panelOpen(w);
    switch (i) {
        0 => try labelText(w, C_ACCENT, UI_ACCENT, "HOLD"),
        1 => try previewRow(w, g.held, 0, 1.0),
        2 => try previewRow(w, g.held, 1, 1.0),
        3 => try blankLine(w),
        4 => try labelText(w, C_DIM, UI_DIM, "SCORE"),
        5 => try valueText(w, &numbuf, "{d}", .{g.score}),
        6 => try blankLine(w),
        7 => try labelText(w, C_DIM, UI_DIM, if (g.leveling == .psp) "GOAL" else "LINES"),
        8 => if (g.leveling == .psp)
            try valueText(w, &numbuf, "{d}/{d}", .{ g.level_lines, g.levelGoal() })
        else
            try valueText(w, &numbuf, "{d}", .{g.lines}),
        9 => try blankLine(w),
        10 => try labelText(w, C_DIM, UI_DIM, "LEVEL"),
        11 => try valueText(w, &numbuf, "{d}", .{g.level}),
        12 => try blankLine(w),
        13 => {
            if (g.combo > 0) {
                try labelText(w, C_GOOD, UI_GOOD, "COMBO");
            } else if (g.back_to_back) {
                try labelText(w, C_GOOD, UI_GOOD, "B2B");
            } else {
                try labelText(w, C_DIM, UI_DIM, "PIECES");
            }
        },
        14 => {
            if (g.combo > 0) {
                try valueText(w, &numbuf, "x{d}", .{g.combo});
            } else if (g.back_to_back) {
                try valueText(w, &numbuf, "TETRIS", .{});
            } else {
                try valueText(w, &numbuf, "{d}", .{g.pieces});
            }
        },
        15 => try blankLine(w),
        16 => try labelText(w, C_DIM, UI_DIM, "move  <- ->"),
        17 => try labelText(w, C_DIM, UI_DIM, "rot   z / x"),
        18 => try labelText(w, C_DIM, UI_DIM, "drop  spc"),
        19 => try labelText(w, C_DIM, UI_DIM, "hold c  q"),
        else => try blankLine(w),
    }
    try panelClose(w);
}

fn rightLine(w: anytype, g: *const Game, i: usize) !void {
    try panelOpen(w);
    if (i == 0) {
        try labelText(w, C_ACCENT, UI_ACCENT, "NEXT");
    } else {
        const slot = (i - 1) / 3;
        const sub = (i - 1) % 3;
        if (slot < game.NEXT_COUNT) {
            const scale: f32 = switch (slot) {
                0 => 1.0,
                1 => 0.92,
                else => 0.8,
            };
            switch (sub) {
                0 => try previewRow(w, g.next_queue[slot], 0, scale),
                1 => try previewRow(w, g.next_queue[slot], 1, scale),
                else => try blankLine(w),
            }
        } else {
            try blankLine(w);
        }
    }
    try panelClose(w);
}

fn banner(
    w: anytype,
    oy: usize,
    board_x: usize,
    line1: []const u8,
    line2: []const u8,
    tc: [3]u8,
    c16_idx: u8,
) !void {
    const inner_left = board_x + 1;
    const width: usize = 18;
    const start_col = inner_left + (BOARD_INNER - width) / 2;
    const center_row = oy + 1 + game.ROWS / 2;
    const rows = [_][]const u8{ line1, line2 };

    var k: usize = 0;
    while (k < rows.len) : (k += 1) {
        try move_(w, center_row - 1 + k, start_col);
        try bgUi(w, .{ 18, 20, 30 }, 0);
        try fillRepeat(w, " ", width);
        const text = rows[k];
        const off = (width -| text.len) / 2;
        try move_(w, center_row - 1 + k, start_col + off);
        try fgUi(w, tc, c16_idx);
        try w.writeAll(text);
        try reset(w);
    }
}