// Core Tetris engine: board, 7-bag randomizer, SRS rotation + wall kicks,
// ghost piece, hold, lock delay, scoring, combos, levels.
// Pure logic — no I/O, fully testable and portable.
const std = @import("std");
const piece = @import("piece.zig");

const Kind = piece.Kind;
const Rot = piece.Rot;

pub const COLS: usize = 10;
pub const ROWS: usize = 20;

pub const Cell = ?Kind;

pub const PieceState = struct {
    kind: Kind,
    rot: Rot,
    row: i32, // top row of the piece box; may go negative briefly during kicks
    col: i32,
};

pub const CellPos = struct { r: i32, c: i32 };

pub const State = enum { playing, paused, gameover };

pub const NEXT_COUNT: usize = 5;

pub const LOCK_DELAY_MS: i64 = 500;
pub const MAX_LOCK_RESETS: u32 = 15;

/// Classic: level = total lines / 10 + 1 (guideline).
/// PSP: per-level line goal of 5 × current level, overflow carries forward.
pub const LevelingMode = enum { classic, psp };

pub const Game = struct {
    board: [ROWS][COLS]Cell = [_][COLS]Cell{[_]Cell{null} ** COLS} ** ROWS,
    current: PieceState,
    ghost_row: i32 = 0,
    held: ?Kind = null,
    can_hold: bool = true,
    next_queue: [NEXT_COUNT]Kind,
    prng: std.Random.Xoshiro256,
    bag: [7]Kind = .{ .I, .O, .T, .S, .Z, .J, .L },
    bag_index: u8 = 7, // empty -> refills on first draw
    leveling: LevelingMode = .classic,
    score: u64 = 0,
    lines: u32 = 0,
    level_lines: u32 = 0, // lines cleared in the current level (PSP mode)
    level: u32 = 1,
    combo: i32 = -1,
    back_to_back: bool = false,
    pieces: u64 = 0,
    gravity_acc: i64 = 0,
    lock_timer: ?i64 = null,
    lock_resets: u32 = 0,
    last_clear_count: u32 = 0,
    state: State = .playing,

    pub fn init(seed: u64, leveling: LevelingMode) Game {
        var g = Game{
            .current = .{ .kind = .I, .rot = 0, .row = 0, .col = 3 },
            .next_queue = undefined,
            .prng = std.Random.Xoshiro256.init(seed),
            .leveling = leveling,
        };
        g.refillBag();
        // Prime the next queue.
        var i: usize = 0;
        while (i < NEXT_COUNT) : (i += 1) g.next_queue[i] = g.drawFromBag();
        g.spawnFromQueue();
        return g;
    }

    fn spawnPiece(kind: Kind) PieceState {
        return .{ .kind = kind, .rot = 0, .row = 0, .col = 3 };
    }

    // ---- bag / queue ---------------------------------------------------
    fn refillBag(self: *Game) void {
        self.bag = .{ .I, .O, .T, .S, .Z, .J, .L };
        // Fisher–Yates shuffle.
        var i: usize = 7;
        while (i > 1) {
            i -= 1;
            const j = self.prng.random().intRangeLessThan(usize, 0, i + 1);
            const tmp = self.bag[i];
            self.bag[i] = self.bag[j];
            self.bag[j] = tmp;
        }
        self.bag_index = 0;
    }

    fn drawFromBag(self: *Game) Kind {
        if (self.bag_index >= 7) self.refillBag();
        const k = self.bag[self.bag_index];
        self.bag_index += 1;
        return k;
    }

    fn spawnFromQueue(self: *Game) void {
        self.current = spawnPiece(self.next_queue[0]);
        var i: usize = 0;
        while (i < NEXT_COUNT - 1) : (i += 1) self.next_queue[i] = self.next_queue[i + 1];
        self.next_queue[NEXT_COUNT - 1] = self.drawFromBag();
        self.gravity_acc = 0;
        self.lock_timer = null;
        self.lock_resets = 0;
        self.pieces += 1;
        self.updateGhost();
        // Block-out: spawn collides with the stack.
        if (self.collides(self.current)) self.state = .gameover;
    }

    // ---- geometry ------------------------------------------------------
    pub fn cells(p: PieceState) [4]CellPos {
        const shape = piece.SHAPES[@intFromEnum(p.kind)][@intCast(p.rot)];
        var out: [4]CellPos = undefined;
        inline for (shape, 0..) |s, i| {
            out[i] = .{ .r = p.row + s[0], .c = p.col + s[1] };
        }
        return out;
    }

    pub fn collides(self: *const Game, p: PieceState) bool {
        for (cells(p)) |cl| {
            if (cl.c < 0 or cl.c >= COLS) return true;
            if (cl.r >= ROWS) return true;
            if (cl.r >= 0 and self.board[@intCast(cl.r)][@intCast(cl.c)] != null) return true;
        }
        return false;
    }

    fn canMoveDown(self: *const Game) bool {
        var p = self.current;
        p.row += 1;
        return !self.collides(p);
    }

    fn updateGhost(self: *Game) void {
        var r = self.current.row;
        while (true) {
            var p = self.current;
            p.row = r + 1;
            if (self.collides(p)) break;
            r += 1;
        }
        self.ghost_row = r;
    }

    // ---- player actions ------------------------------------------------
    pub fn moveLeft(self: *Game) void {
        if (self.state != .playing) return;
        if (self.tryMove(0, -1)) self.resetLockMaybe();
    }
    pub fn moveRight(self: *Game) void {
        if (self.state != .playing) return;
        if (self.tryMove(0, 1)) self.resetLockMaybe();
    }

    pub fn rotate(self: *Game, cw: bool) void {
        if (self.state != .playing) return;
        if (self.current.kind == .O) return; // O has no meaningful rotation
        const from = self.current.rot;
        const to: Rot = if (cw)
            @intCast((@as(u4, from) + 1) % 4)
        else
            @intCast((@as(u4, from) + 3) % 4);
        const idx = piece.kickIndex(from, to);
        const table = piece.kicks(self.current.kind, idx);
        for (table) |k| {
            const dc: i32 = k[0];
            const dr: i32 = -@as(i32, k[1]); // +y up -> row down
            var np = self.current;
            np.rot = to;
            np.row += dr;
            np.col += dc;
            if (!self.collides(np)) {
                self.current = np;
                self.resetLockMaybe();
                self.updateGhost();
                return;
            }
        }
    }

    /// One soft-drop cell. Returns true if it actually moved.
    pub fn softDrop(self: *Game) bool {
        if (self.state != .playing) return false;
        if (self.tryMove(1, 0)) {
            self.score += 1;
            return true;
        }
        return false;
    }

    pub fn hardDrop(self: *Game) void {
        if (self.state != .playing) return;
        var dropped: u32 = 0;
        while (self.tryMove(1, 0)) {
            dropped += 1;
        }
        self.score += @as(u64, 2) * dropped;
        self.lockCurrent();
    }

    pub fn hold(self: *Game) void {
        if (self.state != .playing) return;
        if (!self.can_hold) return;
        const cur = self.current.kind;
        if (self.held) |h| {
            self.current = spawnPiece(h);
            self.held = cur;
            self.updateGhost();
            if (self.collides(self.current)) self.state = .gameover;
        } else {
            self.held = cur;
            self.spawnFromQueue();
        }
        self.can_hold = false;
        self.lock_timer = null;
        self.lock_resets = 0;
    }

    pub fn togglePause(self: *Game) void {
        switch (self.state) {
            .playing => self.state = .paused,
            .paused => self.state = .playing,
            else => {},
        }
    }

    fn tryMove(self: *Game, dr: i32, dc: i32) bool {
        var np = self.current;
        np.row += dr;
        np.col += dc;
        if (!self.collides(np)) {
            self.current = np;
            self.updateGhost();
            return true;
        }
        return false;
    }

    fn resetLockMaybe(self: *Game) void {
        if (!self.canMoveDown()) {
            if (self.lock_resets < MAX_LOCK_RESETS) {
                self.lock_timer = 0;
                self.lock_resets += 1;
            }
        }
    }

    // ---- lock + line clears -------------------------------------------
    fn lockCurrent(self: *Game) void {
        var any_in_board = false;
        for (cells(self.current)) |cl| {
            if (cl.r >= 0 and cl.r < ROWS and cl.c >= 0 and cl.c < COLS) {
                self.board[@intCast(cl.r)][@intCast(cl.c)] = self.current.kind;
                any_in_board = true;
            }
        }
        const cleared = self.clearLines();
        self.last_clear_count = cleared;
        self.applyClearScore(cleared);

        // Lock-out: piece locked entirely above the playfield.
        if (!any_in_board) {
            self.state = .gameover;
            return;
        }
        self.can_hold = true;
        self.spawnFromQueue();
    }

    fn clearLines(self: *Game) u32 {
        var kept: [ROWS][COLS]Cell = undefined;
        var n_kept: usize = 0;
        var r: usize = 0;
        while (r < ROWS) : (r += 1) {
            var full = true;
            for (self.board[r]) |c| {
                if (c == null) {
                    full = false;
                    break;
                }
            }
            if (!full) {
                kept[n_kept] = self.board[r];
                n_kept += 1;
            }
        }
        const cleared: u32 = @intCast(ROWS - n_kept);
        var i: usize = 0;
        while (i < ROWS) : (i += 1) {
            if (i < ROWS - n_kept) {
                self.board[i] = [_]Cell{null} ** COLS;
            } else {
                self.board[i] = kept[i - (ROWS - n_kept)];
            }
        }
        return cleared;
    }

    fn applyClearScore(self: *Game, cleared: u32) void {
        const base: u64 = switch (cleared) {
            1 => 100,
            2 => 300,
            3 => 500,
            4 => 800,
            else => 0,
        };
        if (cleared == 0) {
            self.combo = -1;
            return;
        }
        var pts = base * self.level;
        const is_tetris = (cleared == 4);
        if (is_tetris and self.back_to_back) pts += base * self.level / 2; // +50%
        self.back_to_back = is_tetris;
        self.score += pts;
        self.combo += 1;
        if (self.combo > 0)
            self.score += @as(u64, 50) * @as(u64, @intCast(self.combo)) * self.level;
        self.advanceLeveling(cleared);
    }

    /// Lines required to complete the current level (PSP mode only).
    pub fn levelGoal(self: *const Game) u32 {
        return 5 * self.level;
    }

    fn advanceLeveling(self: *Game, cleared: u32) void {
        self.lines += cleared;
        switch (self.leveling) {
            .classic => self.level = self.lines / 10 + 1,
            .psp => {
                var remaining = cleared;
                while (remaining > 0) {
                    const goal = self.levelGoal();
                    const needed = goal - self.level_lines;
                    if (remaining >= needed) {
                        remaining -= needed;
                        self.level += 1;
                        self.level_lines = 0;
                    } else {
                        self.level_lines += remaining;
                        remaining = 0;
                    }
                }
            },
        }
    }

    // ---- timing --------------------------------------------------------
    fn gravityIntervalMs(self: *const Game) i64 {
        const tbl = [_]i64{ 1000, 793, 618, 473, 355, 262, 190, 135, 94, 64, 43, 28, 18, 11, 7, 4 };
        const idx = @min(self.level -| 1, tbl.len - 1);
        return tbl[idx];
    }

    /// Advance the simulation by `dt` milliseconds. `soft_drop` applies faster
    /// gravity while the player holds the soft-drop key.
    pub fn tick(self: *Game, dt: i64, soft_drop: bool) void {
        if (self.state != .playing) return;

        const gravity = if (soft_drop)
            @min(self.gravityIntervalMs(), 40)
        else
            self.gravityIntervalMs();

        self.gravity_acc += dt;
        var safety: u32 = 0;
        while (self.gravity_acc >= gravity and safety < 64) : (safety += 1) {
            self.gravity_acc -= gravity;
            if (self.tryMove(1, 0)) {
                if (soft_drop) self.score += 1;
                self.lock_timer = null;
            } else {
                self.gravity_acc = 0;
                break; // grounded; let lock timer handle it
            }
        }

        if (!self.canMoveDown()) {
            if (self.lock_timer == null) self.lock_timer = 0;
            self.lock_timer.? += dt;
            if (self.lock_timer.? >= LOCK_DELAY_MS) self.lockCurrent();
        } else {
            self.lock_timer = null;
        }
    }
};
