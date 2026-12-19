const std = @import("std");
const Bench = @import("samples.zig").Bench;
const fie = @import("fie");

const Document = fie.document.Document;
const layout = fie.layout;
const width = fie.width;

const tab_width: u8 = 4;
const wrap_width: usize = 80;
const move_count: usize = 8;
const max_rounds: usize = 16;
const line_sizes = [_]usize{ 8 * 1024, 64 * 1024, 1024 * 1024 };

pub fn run(b: *Bench) !void {
    for (line_sizes) |size| {
        b.metric = "layout_width_column";
        b.size = size;
        const text = try buildLine(b.gpa, size);
        defer b.gpa.free(text);
        var doc = try Document.init(text, b.gpa);
        defer doc.deinit();

        try benchColumn(b, &doc, size);
        try benchPosition(b, &doc, size);
        try benchWrapRows(b, &doc, size);
        try benchMove(b, &doc, size, .up);
        try benchMove(b, &doc, size, .down);
        try benchWord(b, &doc, size, true);
        try benchWord(b, &doc, size, false);
    }
}

fn buildLine(gpa: std.mem.Allocator, size: usize) ![]u8 {
    if (size <= 8 * max_rounds) return error.InvalidFixtureSize;
    const text = try gpa.alloc(u8, size);
    @memset(text, 'a');
    return text;
}

fn roundsFor(size: usize, quick: bool) usize {
    const base: usize = if (size <= 8 * 1024) 16 else if (size <= 64 * 1024) 4 else 1;
    return if (quick) @max(base / 4, 1) else base;
}

fn roundOptions(round: usize) layout.Options {
    return .{ .width = wrap_width - round, .tab_width = tab_width };
}

fn elapsed(b: *Bench, start: u64) !u64 {
    const stop = b.now();
    if (stop < start) return error.ClockWentBackwards;
    return stop - start;
}

fn hanging(width_value: usize) usize {
    return @min(@as(usize, tab_width), width_value / 2);
}

fn expectedTotalRows(size: usize, width_value: usize) usize {
    if (size < width_value) return 1;
    return 2 + (size - width_value) / (width_value - hanging(width_value));
}

fn expectedRow(size: usize, index: usize, width_value: usize) layout.VisualRow {
    const hang = hanging(width_value);
    if (size < width_value) {
        return .{
            .range = .{ .start = 0, .end = size },
            .indent = 0,
            .width = size,
            .continuation = false,
            .last = true,
        };
    }
    if (index == 0) {
        return .{
            .range = .{ .start = 0, .end = width_value },
            .indent = 0,
            .width = width_value,
            .continuation = false,
            .last = false,
        };
    }
    const capacity = width_value - hang;
    const start = width_value + (index - 1) * capacity;
    const end = if (start >= size) start else @min(start + capacity, size);
    return .{
        .range = .{ .start = start, .end = end },
        .indent = hang,
        .width = hang + (end - start),
        .continuation = true,
        .last = index + 1 == expectedTotalRows(size, width_value),
    };
}

fn expectedPosition(offset: usize, width_value: usize) layout.VisualPosition {
    if (offset < width_value) return .{ .row = 0, .column = offset };
    const hang = hanging(width_value);
    const capacity = width_value - hang;
    const relative = offset - width_value;
    return .{ .row = 1 + relative / capacity, .column = hang + relative % capacity };
}

fn samePosition(a: layout.VisualPosition, b: layout.VisualPosition) bool {
    return a.row == b.row and a.column == b.column;
}

fn sameVisualRow(a: layout.VisualRow, b: layout.VisualRow) bool {
    return a.range.start == b.range.start and
        a.range.end == b.range.end and
        a.indent == b.indent and
        a.width == b.width and
        a.continuation == b.continuation and
        a.last == b.last;
}

fn foldValue(hash: u64, value: usize) u64 {
    return hash *% 31 +% @as(u64, @intCast(value));
}

fn foldRow(hash: u64, line: usize, row: layout.VisualRow) u64 {
    var value = hash;
    value = foldValue(value, line);
    value = foldValue(value, row.range.start);
    value = foldValue(value, row.range.end);
    value = foldValue(value, row.indent);
    value = foldValue(value, row.width);
    value = foldValue(value, @as(usize, @intFromBool(row.continuation)));
    value = foldValue(value, @as(usize, @intFromBool(row.last)));
    return value;
}

fn benchColumn(b: *Bench, doc: *const Document, size: usize) !void {
    const name = "layout_width_column";
    b.metric = name;
    b.size = size;
    const rounds = roundsFor(size, b.quick);
    var results: [max_rounds]usize = undefined;
    const start = b.now();
    for (0..rounds) |round| {
        const offset = size - 1 - round;
        results[round] = try width.column(doc, offset, tab_width);
    }
    const ns = try elapsed(b, start);
    for (0..rounds) |round| {
        const offset = size - 1 - round;
        if (results[round] != offset) return error.WrongColumn;
    }
    try b.record(name, size, ns, rounds, null, null);
}

fn benchPosition(b: *Bench, doc: *const Document, size: usize) !void {
    const name = "layout_position";
    b.metric = name;
    b.size = size;
    const rounds = roundsFor(size, b.quick);
    const line = try doc.lineAt(0);
    var results: [max_rounds]layout.VisualPosition = undefined;
    const start = b.now();
    for (0..rounds) |round| {
        const options = roundOptions(round);
        const offset = size - 1 - round;
        results[round] = layout.position(doc, line, offset, options);
    }
    const ns = try elapsed(b, start);
    for (0..rounds) |round| {
        const options = roundOptions(round);
        const offset = size - 1 - round;
        if (!samePosition(results[round], expectedPosition(offset, options.width)))
            return error.WrongPosition;
    }
    try b.record(name, size, ns, rounds, null, null);
}

const WrapResult = struct {
    count: usize,
    hash: u64,
};

fn benchWrapRows(b: *Bench, doc: *const Document, size: usize) !void {
    const name = "layout_wrap_rows";
    b.metric = name;
    b.size = size;
    const rounds = roundsFor(size, b.quick);
    var results: [max_rounds]WrapResult = undefined;
    const start = b.now();
    for (0..rounds) |round| {
        const options = roundOptions(round);
        const anchor = size - 1 - round;
        var rows = layout.Rows.init(doc, anchor, options);
        var count: usize = 0;
        var hash: u64 = 0;
        while (rows.next()) |row| {
            count += 1;
            hash = foldRow(hash, row.line, row.visual);
        }
        results[round] = .{ .count = count, .hash = hash };
    }
    const ns = try elapsed(b, start);
    for (0..rounds) |round| {
        const options = roundOptions(round);
        const anchor = size - 1 - round;
        const start_row = expectedPosition(anchor, options.width).row;
        const total = expectedTotalRows(size, options.width);
        var expected_count: usize = 0;
        var expected_hash: u64 = 0;
        var index = start_row;
        while (index < total) : (index += 1) {
            expected_count += 1;
            expected_hash = foldRow(expected_hash, 0, expectedRow(size, index, options.width));
        }
        if (results[round].count != expected_count or results[round].hash != expected_hash)
            return error.WrongWrapRows;
    }
    try b.record(name, size, ns, rounds, null, null);
}

fn benchMove(b: *Bench, doc: *const Document, size: usize, direction: layout.Direction) !void {
    const name: []const u8 = switch (direction) {
        .up => "layout_move_up",
        .down => "layout_move_down",
    };
    b.metric = name;
    b.size = size;
    const rounds = roundsFor(size, b.quick);
    var results: [max_rounds]layout.DocumentRow = undefined;
    const start = b.now();
    for (0..rounds) |round| {
        const options = roundOptions(round);
        const back = if (direction == .down) move_count * (options.width - hanging(options.width)) else 0;
        const anchor = size - 1 - round - back;
        results[round] = layout.moveRows(doc, anchor, direction, move_count, options);
    }
    const ns = try elapsed(b, start);
    for (0..rounds) |round| {
        const options = roundOptions(round);
        const anchor = size - 1 - round;
        const end_row = expectedPosition(anchor, options.width).row;
        const target = if (direction == .up) end_row - move_count else end_row;
        const want = expectedRow(size, target, options.width);
        const got = results[round];
        if (got.line != 0 or !sameVisualRow(got.visual, want)) return error.WrongMovedRow;
    }
    try b.record(name, size, ns, rounds, null, null);
}

fn benchWord(b: *Bench, doc: *const Document, size: usize, forward: bool) !void {
    const name: []const u8 = if (forward) "layout_word_forward" else "layout_word_backward";
    b.metric = name;
    b.size = size;
    const rounds = roundsFor(size, b.quick);
    var results: [max_rounds]usize = undefined;
    const start = b.now();
    for (0..rounds) |round| {
        const offset = if (forward) size - size / 8 - round else size - 1 - round;
        results[round] = doc.wordBoundary(offset, forward);
    }
    const ns = try elapsed(b, start);
    const expected: usize = if (forward) size else 0;
    for (0..rounds) |round| {
        if (results[round] != expected) {
            if (forward) return error.WrongWordForward;
            return error.WrongWordBackward;
        }
    }
    try b.record(name, size, ns, rounds, null, null);
}
