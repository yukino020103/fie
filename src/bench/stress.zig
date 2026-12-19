const std = @import("std");
const lab = @import("lab.zig");
const vt = @import("vt.zig");
const nav = @import("navigation.zig");
const Trial = lab.Trial;

const line_width = 64;
const line_text = line_width - 1;
const paste_begin: []const u8 = "\x1b[200~";
const paste_end: []const u8 = "\x1b[201~";
const selection_bg: u16 = 60;
const cursor_bg: u16 = 153;
const cursor_fg: u16 = 234;

pub fn search(t: *Trial) !void {
    try requireFie(t);
    if (t.size < 2) return error.InvalidSize;

    // The padding is lower-case records; the pattern is a run of 'a' with a
    // final 'z', which cannot occur across a padded line break.
    const pad_lines: usize = if (t.quick) 1024 else 16384;
    const pad_bytes = pad_lines * line_width;
    const document = try t.arena.alloc(u8, pad_bytes + 2 * t.size + 1);
    try generateLines(document[0..pad_bytes]);
    const pattern = document[pad_bytes + t.size ..][0..t.size];
    @memset(pattern[0 .. pattern.len - 1], 'a');
    pattern[pattern.len - 1] = 'z';
    document[document.len - 1] = '\n';
    // An earlier suffix-only match exposes a truncated query even when
    // the visible prompt tail and final cursor glyph would be identical.
    @memcpy(document[pad_bytes..][0 .. pattern.len - 1], pattern[1..]);
    document[pad_bytes + pattern.len - 1] = '\n';

    const name: [:0]const u8 = "search.txt";
    t.stage = "search.open";
    try t.writeFile(name, document);
    _ = try t.open(name);
    try verifyStatus(t, "NORMAL", name, false, 1, 1);
    var first: [line_text]u8 = undefined;
    try fillLine(first[0..], 0);
    if (!t.find(first[0..])) return error.MissingInitialText;

    t.stage = "search.prompt";
    _ = try t.key("/");
    try verifyPrompt(t, '/', "");

    const sequence = try bracketedPaste(t.arena, pattern);
    const visible = @min(pattern.len, t.screen.chars[0].len - 2);
    const tail = pattern[pattern.len - visible ..];

    if (!t.screen.paste_enabled) return error.PasteNotEnabled;
    t.stage = "search.paste";
    const paste_ns = try t.key(sequence);
    try verifyPrompt(t, '/', tail);
    try verifyStatus(t, "NORMAL", name, false, pad_lines + 2, t.size);
    try verifySearchSelection(t, pad_lines, 'z');
    try t.bulk("search_paste", paste_ns, 1, t.size);

    t.stage = "search.confirm";
    const confirm_ns = try t.key("\r");
    try verifyPromptClosed(t);
    try verifyStatus(t, "NORMAL", name, false, pad_lines + 2, t.size);
    try verifySearchSelection(t, pad_lines, 'z');
    try t.sample("search_confirm", confirm_ns);
}

pub fn paste(t: *Trial) !void {
    try requireFie(t);
    const lines = try recordCount(t.size);
    const payload = try t.arena.alloc(u8, t.size);
    try generateLines(payload);

    const name: [:0]const u8 = "paste.txt";
    t.stage = "paste.open";
    try t.writeFile(name, "");
    _ = try t.open(name);
    try verifyStatus(t, "NORMAL", name, false, 1, 1);

    const sequence = try bracketedPaste(t.arena, payload);
    if (!t.screen.paste_enabled) return error.PasteNotEnabled;
    t.stage = "paste";
    const ns = try t.key(sequence);
    try verifyStatus(t, "NORMAL", name, true, lines, line_width);
    try verifyRecords(t, payload);

    try t.bulk("paste", ns, 1, t.size);
    t.stage = "paste.save";
    try save(t);
    try verifyFile(t, name, payload);
}

pub fn deletion(t: *Trial) !void {
    try requireFie(t);
    const lines = try recordCount(t.size);
    const original = try t.arena.alloc(u8, t.size);
    try generateLines(original);
    const name: [:0]const u8 = "delete.txt";
    t.stage = "delete.open";
    try t.writeFile(name, original);
    _ = try t.open(name);
    try verifyStatus(t, "NORMAL", name, false, 1, 1);
    var first: [line_text]u8 = undefined;
    try fillLine(first[0..], 0);
    if (!t.find(first[0..])) return error.MissingInitialText;

    t.stage = "delete.select";
    _ = try t.key("%");
    try verifyStatus(t, "NORMAL", name, false, lines, line_width);
    try verifyRecords(t, original);

    t.stage = "delete";
    const delete_ns = try t.key("d");
    try verifyStatus(t, "NORMAL", name, true, 1, 1);
    try verifyRecords(t, "");
    try t.bulk("delete", delete_ns, 1, t.size);
    t.stage = "delete.save";
    try save(t);
    try verifyFile(t, name, "");

    // Saving the deletion moved the saved history position, so undoing it
    // restores the text as an unsaved change, including the select-all
    // selection that was current when the deletion was made.
    t.stage = "delete.undo";
    const undo_ns = try t.key("u");
    try verifyStatus(t, "NORMAL", name, true, lines, line_width);
    try verifyRecords(t, original);
    try t.bulk("undo", undo_ns, 1, t.size);
    t.stage = "delete.undo.save";
    try save(t);
    try verifyFile(t, name, original);

    t.stage = "delete.redo";
    const redo_ns = try t.key("U");
    try verifyStatus(t, "NORMAL", name, true, 1, 1);
    try verifyRecords(t, "");
    try t.bulk("redo", redo_ns, 1, t.size);
    t.stage = "delete.redo.save";
    try save(t);
    try verifyFile(t, name, "");
}

fn verifyRecords(t: *Trial, data: []const u8) !void {
    const lines = data.len / line_width;
    const gutter = lab.gutterWidth(lines + 1);
    const row: usize = if (lines == 0) 0 else 32;
    const col = gutter + if (lines == 0) @as(usize, 0) else line_text;
    // Paste, select-all and undo all leave the entire document selected,
    // including the LF at the end of each record.
    for (0..vt.rows - 2) |y| {
        const active = lines != 0 and y <= row;
        const expected = if (active) data[(lines - 1 - row + y) * line_width ..][0..line_text] else "";
        const text = std.mem.trimEnd(u8, t.screen.chars[y][gutter..], " ");
        if (!std.mem.eql(u8, text, expected)) return error.WrongDocumentFrame;
        for (t.screen.bg[y], 0..) |bg, x| {
            const cursor = y == row and x == col;
            const selected = active and x >= gutter and x <= col and !cursor;
            if ((bg == cursor_bg) != cursor or (cursor and t.screen.fg[y][x] != cursor_fg)) return error.WrongCursor;
            if ((bg == selection_bg) != selected) return error.WrongSelection;
        }
    }
}

fn requireFie(t: *Trial) !void {
    if (t.editor != .fie) return error.UnsupportedEditor;
}

fn recordCount(bytes: usize) !usize {
    if (bytes == 0 or bytes % line_width != 0) return error.InvalidSize;
    return bytes / line_width;
}

fn generateLines(buffer: []u8) !void {
    if (buffer.len % line_width != 0) return error.InvalidSize;
    var offset: usize = 0;
    var index: usize = 0;
    while (offset < buffer.len) : (offset += line_width) {
        try fillLine(buffer[offset .. offset + line_text], index);
        buffer[offset + line_text] = '\n';
        index += 1;
    }
}

fn fillLine(line: []u8, index: usize) !void {
    if (line.len != line_text) return error.InvalidLine;
    const written = std.fmt.bufPrint(line[0..7], "{d:0>6} ", .{index}) catch return error.InvalidLineIndex;
    if (written.len != 7) return error.InvalidLineIndex;
    @memset(line[7..], 'a' + @as(u8, @intCast(index % 26)));
}

fn bracketedPaste(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, paste_begin.len + data.len + paste_end.len);
    @memcpy(out[0..paste_begin.len], paste_begin);
    @memcpy(out[paste_begin.len..][0..data.len], data);
    @memcpy(out[paste_begin.len + data.len ..][0..paste_end.len], paste_end);
    return out;
}

fn save(t: *Trial) !void {
    _ = try t.key(":");
    _ = try t.key("w");
    _ = try t.key("\r");
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, &t.screen.chars[39], " "), "Written") or
        std.mem.indexOf(u8, &t.screen.chars[38], "[+]") != null) return error.WriteFailed;
}

fn verifyFile(t: *Trial, name: []const u8, expected: []const u8) !void {
    var file = try t.dir.openFile(t.io, name, .{});
    defer file.close(t.io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(t.io, &.{});
    var offset: usize = 0;
    while (true) {
        const n = reader.interface.readSliceShort(buffer[0..]) catch |err| switch (err) {
            error.ReadFailed => {
                if (reader.err) |read_err| return read_err;
                return error.ReadFailed;
            },
        };
        if (n == 0) break;
        if (offset > expected.len or n > expected.len - offset) return error.SavedSizeMismatch;
        if (!std.mem.eql(u8, buffer[0..n], expected[offset..][0..n])) return error.SavedContentMismatch;
        offset += n;
    }
    if (offset != expected.len) return error.SavedSizeMismatch;
}

const verifyStatus = lab.expectStatus;

/// Verify the exact visible cells of the wrapped search selection. The
/// selected match is one long line; the viewport may show only part of its
/// wrapped rows, so the cursor's wrapped position fixes the visible geometry.
fn verifySearchSelection(t: *Trial, pad_lines: usize, last_char: u8) !void {
    const screen = &t.screen;
    const body_rows = vt.rows - 2;
    const gutter = lab.gutterWidth(pad_lines + 3);
    const text_width = vt.cols - gutter;
    const size = t.size;

    const pos = try nav.wrapPosition(size, text_width, size - 1);
    // Both fixtures scroll from line one to the bottom scroll margin.
    const cy = body_rows - 1 - 5;
    const cx = gutter + pos.col;
    var label_buf: [32]u8 = undefined;
    const label = try std.fmt.bufPrint(&label_buf, "{d}", .{pad_lines + 2});
    for (0..body_rows) |y| {
        const in_match = y <= cy and cy - y <= pos.row;
        var start: usize = 0;
        var end: usize = 0;
        if (in_match) {
            const index = pos.row - (cy - y);
            const row = nav.wrapRow(size, text_width, index);
            try nav.expectGutter(t, y, gutter, if (index == 0) label else ">");
            start = gutter + row.indent;
            end = start + row.len;
        }
        for (screen.bg[y], 0..) |bg, x| {
            const cursor = y == cy and x == cx;
            const matched = x >= start and x < end;
            if ((bg == cursor_bg) != cursor or (cursor and screen.fg[y][x] != cursor_fg)) return error.WrongCursor;
            if ((bg == selection_bg) != (matched and !cursor)) return error.WrongSelection;
            if (in_match and x >= gutter) {
                const expected: u8 = if (cursor) last_char else if (matched) 'a' else ' ';
                if (screen.chars[y][x] != expected) return error.WrongSelectionText;
            }
        }
    }
}

fn verifyPrompt(t: *Trial, prefix: u8, tail: []const u8) !void {
    const screen = &t.screen;
    const y = screen.chars.len - 1;
    const row = screen.chars[y][0..];
    if (row[0] != prefix) return error.WrongPrompt;
    const end = 1 + tail.len;
    if (end >= row.len) return error.PromptTooLong;
    if (!std.mem.eql(u8, row[1..end], tail)) return error.WrongPromptText;
    if (row[end] != ' ') return error.WrongPromptCursorCell;
    if (screen.bg[y][end] != cursor_bg or screen.fg[y][end] != cursor_fg) return error.WrongPromptCursor;
    if (end + 1 < row.len and std.mem.trim(u8, row[end + 1 ..], " ").len != 0) return error.WrongPromptTail;
}

fn verifyPromptClosed(t: *Trial) !void {
    const screen = &t.screen;
    const y = screen.chars.len - 1;
    if (std.mem.trim(u8, screen.chars[y][0..], " ").len != 0) return error.UnexpectedPrompt;
}
