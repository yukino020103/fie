const std = @import("std");
const lab = @import("lab.zig");
const vt = @import("vt.zig");
const Trial = lab.Trial;

const body_rows: usize = vt.rows - 2;
const prompt_row: usize = body_rows + 1;
const cursor_fg: u16 = 234;
const cursor_bg: u16 = 153;

const save_name: [:0]const u8 = "save.txt";
const session_name: [:0]const u8 = "session.txt";
const scratch_name = "[scratch 1]";
const fixture_line = "const item = 0;\n";
const session_original = "named session\n";
const scratch_keys = @import("fixture.zig").keys;

// Drain to the expected end position, not a presumed frame count.
const burst_keys: usize = 256;

// One full line of the named session, including its LF key. 100 letters plus
// the original line that remains after the cursor fit the 116 text columns
// next to the four-column gutter, so the session never wraps horizontally.
const line_span: usize = 100;
const line_keys: usize = line_span + 1;

const Cursor = struct {
    row: usize,
    col: usize,
};

const gutterFor = lab.gutterWidth;
const expectStatus = lab.expectStatus;

fn documentCursor(t: *const Trial) !Cursor {
    var found: ?Cursor = null;
    for (0..body_rows) |r| {
        for (0..vt.cols) |c| {
            if (t.screen.bg[r][c] != cursor_bg) continue;
            if (t.screen.fg[r][c] != cursor_fg) return error.WrongCursor;
            if (found != null) return error.WrongCursor;
            found = .{ .row = r, .col = c };
        }
    }
    return found orelse error.WrongCursor;
}

fn expectCursorAt(t: *const Trial, row: usize, col: usize) !void {
    const cursor = try documentCursor(t);
    if (cursor.row != row or cursor.col != col) return error.WrongCursor;
}

fn expectDocumentRow(t: *Trial, y: usize, gutter: usize, expected: []const u8) !void {
    const actual = std.mem.trimEnd(u8, t.screen.chars[y][gutter..], " ");
    if (!std.mem.eql(u8, actual, expected)) return error.WrongText;
}

fn expectSaveRows(t: *Trial, gutter: usize, lines: usize, edited: bool) !void {
    for (0..body_rows) |y| {
        const expected: []const u8 = if (y >= lines)
            ""
        else if (y == 0 and edited)
            "Xconst item = 0;"
        else
            "const item = 0;";
        try expectDocumentRow(t, y, gutter, expected);
    }
}

fn expectScratchRows(t: *Trial, gutter: usize, typed: []const u8) !void {
    for (0..body_rows) |y| {
        try expectDocumentRow(t, y, gutter, if (y == 0) typed else "");
    }
}

fn expectPrompt(t: *Trial, text: []const u8) !void {
    const row = t.screen.chars[prompt_row][0..];
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, row, " "), text)) return error.WrongPrompt;
    if (text.len >= vt.cols) return error.WrongPrompt;
    if (t.screen.chars[prompt_row][text.len] != ' ') return error.WrongPrompt;
    if (t.screen.bg[prompt_row][text.len] != cursor_bg or t.screen.fg[prompt_row][text.len] != cursor_fg)
        return error.WrongPrompt;
}

fn expectMessage(t: *Trial, text: []const u8) !void {
    const row = t.screen.chars[prompt_row][0..];
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, row, " "), text)) return error.WrongMessage;
}

/// Dirty an existing file, prepare `:w` and time Enter through the verified
/// clean status, Written message and document cursor. The exact on-disk
/// bytes, including the trailing LF, are checked after the clock stops.
pub fn save(t: *Trial) !void {
    const size = t.size;
    if (size == 0 or size % fixture_line.len != 0) return error.InvalidSize;
    const lines = size / fixture_line.len;
    const original = try t.arena.alloc(u8, size);
    for (0..lines) |i| @memcpy(original[i * fixture_line.len ..][0..fixture_line.len], fixture_line);

    t.stage = "save_fixture";
    try t.writeFile(save_name, original);

    t.stage = "save_open";
    _ = try t.open(save_name);
    const gutter = gutterFor(lines + 1);
    try expectSaveRows(t, gutter, lines, false);
    try expectCursorAt(t, 0, gutter);
    try expectStatus(t, "NORMAL", save_name, false, 1, 1);
    try expectMessage(t, "");

    // Entering insert mode and the first edit only dirty the buffer; the
    // measured operation is the prepared save.
    t.stage = "save_insert";
    _ = try t.key("i");
    try expectSaveRows(t, gutter, lines, false);
    try expectCursorAt(t, 0, gutter);
    try expectStatus(t, "INSERT", save_name, false, 1, 1);

    t.stage = "save_dirty";
    _ = try t.key("X");
    try expectSaveRows(t, gutter, lines, true);
    try expectCursorAt(t, 0, gutter + 1);
    try expectStatus(t, "INSERT", save_name, true, 1, 2);

    // Leaving insert mode through the legacy 25 ms lone-ESC timeout is
    // setup and not part of the save latency.
    t.stage = "save_normal";
    _ = try t.key("\x1b");
    try expectSaveRows(t, gutter, lines, true);
    try expectCursorAt(t, 0, gutter + 1);
    try expectStatus(t, "NORMAL", save_name, true, 1, 2);

    t.stage = "save_prepare";
    _ = try t.key(":");
    try expectPrompt(t, ":");
    _ = try t.key("w");
    try expectPrompt(t, ":w");
    try expectSaveRows(t, gutter, lines, true);
    // The command line redraws only the bottom row, so the status still
    // shows the dirty buffer until Enter commits the write.
    try expectStatus(t, "NORMAL", save_name, true, 1, 2);

    t.stage = "save_enter";
    const ns = try t.key("\r");

    t.stage = "save_verify";
    try expectSaveRows(t, gutter, lines, true);
    try expectCursorAt(t, 0, gutter + 1);
    try expectStatus(t, "NORMAL", save_name, false, 1, 2);
    try expectMessage(t, "Written");

    t.stage = "save_disk";
    const written = try t.dir.readFileAlloc(t.io, save_name, t.arena, .limited(size + 2));
    if (written.len != size + 1 or written[0] != 'X' or !std.mem.eql(u8, written[1..], original))
        return error.WrongDisk;

    t.stage = "save_sample";
    try t.sample("save", ns);
    t.stage = "save_done";
}

/// Measure the first and every later individual edit in an unnamed scratch
/// buffer. Mode entry and startup are setup.
pub fn scratch(t: *Trial) !void {
    if (t.size == 0 or t.size > scratch_keys.len) return error.InvalidSize;
    const keys = scratch_keys[0..t.size];
    const gutter = gutterFor(1);

    t.stage = "scratch_open";
    _ = try t.open(null);
    try expectScratchRows(t, gutter, "");
    try expectCursorAt(t, 0, gutter);
    try expectStatus(t, "NORMAL", scratch_name, false, 1, 1);
    try expectMessage(t, "");

    t.stage = "scratch_insert";
    _ = try t.key("i");
    try expectScratchRows(t, gutter, "");
    try expectCursorAt(t, 0, gutter);
    try expectStatus(t, "INSERT", scratch_name, false, 1, 1);

    for (0..keys.len) |i| {
        t.stage = "scratch_edit";
        const ns = try t.key(keys[i..][0..1]);

        t.stage = "scratch_verify";
        const typed = keys[0 .. i + 1];
        try expectScratchRows(t, gutter, typed);
        try expectCursorAt(t, 0, gutter + typed.len);
        try expectStatus(t, "INSERT", scratch_name, true, 1, typed.len + 1);

        t.stage = "scratch_sample";
        try t.sample(if (i == 0) "first_edit" else "later_edit", ns);
    }
    t.stage = "scratch_done";
}

// A letter, or a document LF every line_keys keys. Input converts the LF to
// CR so Vaxis reports Enter and insert mode inserts a line break.
fn sessionChar(i: usize) u8 {
    if ((i + 1) % line_keys == 0) return '\n';
    const letters = i - (i + 1) / line_keys;
    return 'a' + @as(u8, @intCast(letters % 26));
}

fn checkpointLabel(operations: usize) ?[]const u8 {
    return switch (operations) {
        256 => "checkpoint_256",
        512 => "checkpoint_512",
        1024 => "checkpoint_1024",
        2048 => "checkpoint_2048",
        4096 => "checkpoint_4096",
        8192 => "checkpoint_8192",
        16384 => "checkpoint_16384",
        else => null,
    };
}

/// Verify the insert-mode screen against the expected text after `count`
/// typed keys. Every line fits one screen row, so the cursor's screen row
/// determines the viewport anchor and every visible row can be checked.
fn verifySession(t: *Trial, typed: []const u8, count: usize) !void {
    const row = count / line_keys;
    const column = count % line_keys;
    const gutter = gutterFor(row + 2);
    const cursor = try documentCursor(t);
    if (cursor.col != gutter + column or cursor.row != @min(row, body_rows - 6)) return error.WrongCursor;
    const anchor = row - cursor.row;
    for (0..body_rows) |y| {
        const logical = anchor + y;
        if (logical < row) {
            try expectDocumentRow(t, y, gutter, typed[logical * line_keys ..][0..line_span]);
        } else if (logical == row) {
            var buf: [116]u8 = undefined;
            const expected = try std.fmt.bufPrint(&buf, "{s}named session", .{typed[count - column .. count]});
            try expectDocumentRow(t, y, gutter, expected);
        } else try expectDocumentRow(t, y, gutter, "");
    }
    try expectStatus(t, "INSERT", session_name, true, row + 1, column + 1);
    try expectMessage(t, "");
}

/// Named long editing session: type `size` keys in insert mode through
/// bounded input bursts, drain every frame and verify each resulting state,
/// recording RSS checkpoints and sustained throughput.
pub fn session(t: *Trial) !void {
    if (t.size == 0) return error.InvalidSize;
    const typed = try t.arena.alloc(u8, t.size);
    for (0..t.size) |i| typed[i] = sessionChar(i);

    t.stage = "session_fixture";
    try t.writeFile(session_name, session_original);

    t.stage = "session_open";
    _ = try t.open(session_name);
    const startup_gutter = gutterFor(2);
    try expectDocumentRow(t, 0, startup_gutter, "named session");
    try expectDocumentRow(t, 1, startup_gutter, "");
    try expectCursorAt(t, 0, startup_gutter);
    try expectStatus(t, "NORMAL", session_name, false, 1, 1);
    try expectMessage(t, "");

    t.stage = "session_insert";
    _ = try t.key("i");
    try expectDocumentRow(t, 0, startup_gutter, "named session");
    try expectCursorAt(t, 0, startup_gutter);
    try expectStatus(t, "INSERT", session_name, false, 1, 1);

    var total_ns: u64 = 0;
    var count: usize = 0;
    while (count < t.size) {
        const n = @min(burst_keys, t.size - count);
        var burst: [burst_keys]u8 = undefined;
        for (0..n) |j| {
            const byte = typed[count + j];
            burst[j] = if (byte == '\n') '\r' else byte;
        }

        t.stage = "session_burst";
        count += n;
        var buf: [48]u8 = undefined;
        const end = try std.fmt.bufPrint(&buf, "1 sel  {d}:{d}  LF", .{ count / line_keys + 1, count % line_keys + 1 });
        const start = try t.send(burst[0..n]);
        while (true) {
            const elapsed = try t.next(start);
            if (!std.mem.endsWith(u8, &t.screen.chars[38], end)) continue;
            total_ns += elapsed;
            break;
        }

        t.stage = "session_verify";
        try verifySession(t, typed, count);
        if (checkpointLabel(count)) |label| {
            t.stage = "session_checkpoint";
            try t.sample(label, total_ns);
        }
    }

    t.stage = "session_final";
    try t.bulk("typing", total_ns, t.size, t.size);
    t.stage = "session_done";
}
