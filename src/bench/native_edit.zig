const std = @import("std");
const Bench = @import("samples.zig").Bench;
const fie = @import("fie");
const Buffer = fie.buffer.Buffer;
const Change = fie.document.Change;
const Document = fie.document.Document;
const Range = fie.document.Range;
const History = fie.history.History;
const Transaction = fie.history.Transaction;
const Literal = fie.search.Literal;
const Selections = fie.selection.Selections;
const mapAnchor = fie.selection.mapAnchor;

pub fn run(b: *Bench) !void {
    try measureLiteralSearch(b);
    try measureAnchorMapping(b);
    try measureTransactionRetention(b);
}

const pattern_sizes = [_]usize{ 64, 4096 };
const gap_len = 256;

fn measureLiteralSearch(b: *Bench) !void {
    for (pattern_sizes) |pattern_len| try literalSearchCase(b, pattern_len);
}

fn literalSearchCase(b: *Bench, pattern_len: usize) !void {
    const compile_name = "literal_compile";
    const select_name = "literal_select_matches";
    b.metric = compile_name;
    b.size = pattern_len;
    const selection_count: usize = if (b.quick) 16 else 64;
    const calls: usize = if (b.quick) 2 else 8;
    const compile_ops: usize = if (b.quick) 4 else 16;
    const blocks = 2 * (selection_count + calls);
    const block_len = pattern_len + gap_len;

    const pattern = try b.gpa.alloc(u8, pattern_len);
    defer b.gpa.free(pattern);
    fillPattern(pattern);

    const text = try b.gpa.alloc(u8, blocks * block_len);
    defer b.gpa.free(text);
    for (0..blocks) |block| {
        const at = block * block_len;
        @memcpy(text[at .. at + pattern_len], pattern);
        @memset(text[at + pattern_len .. at + block_len], 'x');
    }

    var doc = try Document.init(text, b.gpa);
    defer doc.deinit();

    var compiled: [16]Literal = undefined;
    var initialized: usize = 0;
    defer for (compiled[0..initialized]) |*literal| literal.deinit(b.gpa);
    const compile_start = b.now();
    for (compiled[0..compile_ops]) |*value| {
        value.* = try Literal.init(b.gpa, pattern);
        initialized += 1;
    }
    const compile_ns = b.now() - compile_start;

    for (compiled[0..initialized]) |*proof| {
        const whole: Range = .{ .start = 0, .end = doc.len() };
        const first = (try proof.find(&doc, whole, .forward)) orelse return error.UnexpectedSearchResult;
        if (first.start != 0 or first.end != pattern_len) return error.UnexpectedSearchResult;
        const last_start = (blocks - 1) * block_len;
        const last = (try proof.find(&doc, whole, .backward)) orelse return error.UnexpectedSearchResult;
        if (last.start != last_start or last.end != last_start + pattern_len) return error.UnexpectedSearchResult;
    }
    try b.record(compile_name, pattern_len, compile_ns, compile_ops, null, null);

    b.metric = select_name;
    var selections: Selections = .{ .items = .empty, .primary = 0 };
    defer selections.deinit(b.gpa);
    try selections.items.ensureTotalCapacity(b.gpa, selection_count);
    for (0..selection_count) |i| {
        const at = i * block_len;
        selections.items.appendAssumeCapacity(.{ .anchor = at, .head = at + pattern_len });
    }

    var wrapped = false;
    const select_start = b.now();
    for (0..calls) |_| {
        wrapped = (try selections.selectMatches(&doc, &compiled[0], .forward, 1, false)) or wrapped;
    }
    const select_ns = b.now() - select_start;

    if (wrapped) return error.UnexpectedSearchWrap;
    if (selections.items.items.len != selection_count) return error.UnexpectedSearchResult;
    if (selections.primary != 0) return error.UnexpectedSearchResult;
    for (selections.items.items, 0..) |sel, i| {
        const expected_start = (i + calls) * block_len;
        if (sel.anchor != expected_start or sel.head != expected_start + pattern_len or sel.goal != null) {
            return error.UnexpectedSearchResult;
        }
    }
    try b.record(select_name, pattern_len, select_ns, selection_count * calls, null, null);
}

fn fillPattern(buf: []u8) void {
    buf[0] = '<';
    for (buf[1..], 1..) |*c, i| {
        c.* = @as(u8, 'a') + @as(u8, @intCast((i * 7 + i / 11) % 26));
    }
    buf[buf.len - 1] = '>';
}

const anchor_stride = 16;
const anchor_base = 8;

const EditSpec = struct {
    start: usize,
    old_len: usize,
    new_len: usize,
};

fn editSpec(j: usize) EditSpec {
    const start = anchor_base + j * anchor_stride;
    return switch (j % 4) {
        0 => .{ .start = start, .old_len = 4, .new_len = 7 },
        1 => .{ .start = start, .old_len = 4, .new_len = 1 },
        2 => .{ .start = start, .old_len = 0, .new_len = 3 },
        else => .{ .start = start, .old_len = 4, .new_len = 4 },
    };
}

fn measureAnchorMapping(b: *Bench) !void {
    const change_sizes = if (b.quick) [_]usize{ 16, 256 } else [_]usize{ 64, 1024 };
    for (change_sizes) |changes_count| try anchorMappingCase(b, changes_count);
}

fn anchorMappingCase(b: *Bench, changes_count: usize) !void {
    const name = "anchor_map";
    b.metric = name;
    b.size = changes_count;
    const anchor_count: usize = if (b.quick) 64 else 256;
    const doc_len = anchor_stride * changes_count + 32;

    const text = try b.gpa.alloc(u8, doc_len);
    defer b.gpa.free(text);
    for (text, 0..) |*c, i| c.* = @as(u8, 'a') + @as(u8, @intCast(i % 26));

    var doc = try Document.init(text, b.gpa);
    defer doc.deinit();
    var tx: Transaction = .{};
    defer tx.deinit(b.gpa);

    var j = changes_count;
    while (j > 0) {
        j -= 1;
        const spec = editSpec(j);
        var replacement: [7]u8 = undefined;
        @memset(replacement[0..spec.new_len], 'Z');
        try tx.replace(b.gpa, &doc, .{ .start = spec.start, .end = spec.start + spec.old_len }, replacement[0..spec.new_len]);
    }
    if (tx.changes.items.len != changes_count) return error.UnexpectedChangeCount;

    const expected = try b.gpa.alloc(usize, anchor_count);
    defer b.gpa.free(expected);
    const mapped = try b.gpa.alloc(usize, anchor_count);
    defer b.gpa.free(mapped);
    for (0..anchor_count) |i| {
        const offset = anchorOffset(i, changes_count);
        expected[i] = expectedAnchor(offset, changes_count);
        mapped[i] = offset;
    }

    const changes = tx.changes.items;
    const map_start = b.now();
    for (mapped) |*at| at.* = mapAnchor(at.*, changes);
    const map_ns = b.now() - map_start;

    for (mapped, expected) |got, want| {
        if (got != want) return error.UnexpectedAnchorMapping;
    }
    try b.record(name, changes_count, map_ns, anchor_count * changes_count, null, null);
}

fn anchorOffset(i: usize, changes_count: usize) usize {
    // Anchor and change counts are powers of two, so stepping by five visits
    // every edit kind and spreads anchors across the document. A plain
    // quotient (1024 / 256) locked large cases onto every fourth change:
    // one replace-shaped edit kind only.
    const j = (i * 5) % changes_count;
    const spec = editSpec(j);
    return switch ((i / 4) % 6) {
        0 => spec.start - 4,
        1 => spec.start,
        2 => spec.start + 1,
        3 => spec.start + spec.old_len,
        4 => spec.start + spec.old_len + 1,
        else => spec.start + 8,
    };
}

fn addShift(value: usize, shift: isize) usize {
    if (shift >= 0) return value + @as(usize, @intCast(shift));
    return value - @as(usize, @intCast(-shift));
}

fn expectedAnchor(original: usize, changes_count: usize) usize {
    var shift: isize = 0;
    for (0..changes_count) |j| {
        const spec = editSpec(j);
        if (original < spec.start) return addShift(original, shift);
        if (spec.old_len == 0) {
            if (original == spec.start) return addShift(original, shift);
        } else if (original < spec.start + spec.old_len) {
            return addShift(spec.start, shift);
        }
        shift += @as(isize, @intCast(spec.new_len)) - @as(isize, @intCast(spec.old_len));
    }
    return addShift(original, shift);
}

const Retention = struct {
    text_bytes: usize,
    metadata_bytes: usize,
};

/// Capacity held by retained history transactions. `text_bytes` counts each
/// transaction's text capacity; `metadata_bytes` counts each transaction's
/// Change array capacity and its slot in Entry.transactions. This scope
/// excludes History.entries capacity, Entry.Author selection snapshots, the
/// document rope, allocator headers, and selections.
fn transactionRetention(history: *const History) Retention {
    var result: Retention = .{ .text_bytes = 0, .metadata_bytes = 0 };
    for (history.entries.items) |entry| {
        result.metadata_bytes += entry.transactions.capacity * @sizeOf(Transaction);
        for (entry.transactions.items) |tx| {
            result.text_bytes += tx.text.capacity;
            result.metadata_bytes += tx.changes.capacity * @sizeOf(Change);
        }
    }
    return result;
}

fn measureTransactionRetention(b: *Bench) !void {
    const typing_sizes = if (b.quick) [_]usize{ 64, 512 } else [_]usize{ 256, 4096 };
    for (typing_sizes) |edits_count| try typingRetentionCase(b, edits_count);
    const delete_sizes = if (b.quick) [_]usize{ 16 * 1024, 64 * 1024 } else [_]usize{ 64 * 1024, 1024 * 1024 };
    for (delete_sizes) |bytes| try deleteRetentionCase(b, bytes);
}

fn typingRetentionCase(b: *Bench, edits_count: usize) !void {
    const name = "transaction_typing";
    b.metric = name;
    b.size = edits_count;
    var buffer = try Buffer.init(b.gpa, "", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(0));
    buffer.beginStep(id);

    const edit_start = b.now();
    for (0..edits_count) |_| {
        try buffer.edit(id, .typeAtCursor("x"));
    }
    const edit_ns = b.now() - edit_start;
    buffer.endStep(id);

    if (buffer.document.len() != edits_count) return error.UnexpectedDocument;
    for (0..edits_count) |i| {
        if (buffer.document.rope.byteAt(i) != 'x') return error.UnexpectedDocument;
    }
    if (buffer.history.entries.items.len != 1) return error.UnexpectedHistory;
    const entry = buffer.history.entries.items[0];
    var stored: usize = 0;
    for (entry.transactions.items) |tx| stored += tx.text.items.len;
    if (stored != edits_count) return error.UnexpectedHistory;
    const selections = buffer.selectionSet(id);
    if (selections.items.items.len != 1) return error.UnexpectedSelection;
    const sel = selections.items.items[0];
    if (sel.anchor != edits_count or sel.head != edits_count) return error.UnexpectedSelection;

    const retention = transactionRetention(&buffer.history);
    if (retention.text_bytes < edits_count) return error.InvalidRetention;

    try b.record(name, edits_count, edit_ns, edits_count, retention.text_bytes, retention.metadata_bytes);

    try buffer.undo();
    if (buffer.document.len() != 0) return error.UnexpectedUndo;
    try buffer.redo();
    if (buffer.document.len() != edits_count) return error.UnexpectedRedo;
}

fn deleteRetentionCase(b: *Bench, bytes: usize) !void {
    const name = "transaction_delete";
    b.metric = name;
    b.size = bytes;
    const chunks: usize = if (b.quick) 32 else 256;
    if (bytes % chunks != 0) return error.InvalidBenchmarkSize;
    const chunk_len = bytes / chunks;

    const text = try b.gpa.alloc(u8, bytes);
    defer b.gpa.free(text);
    for (text, 0..) |*c, i| {
        if ((i + 1) % 80 == 0) {
            c.* = '\n';
        } else {
            c.* = @as(u8, 'a') + @as(u8, @intCast(i % 26));
        }
    }

    var buffer = try Buffer.init(b.gpa, text, null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = chunk_len });
    for (1..chunks) |i| {
        const offset = i * chunk_len;
        try buffer.addSelection(id, .{ .anchor = offset, .head = offset + chunk_len });
    }
    if (buffer.selectionSet(id).items.items.len != chunks) return error.UnexpectedSelection;

    const edit_start = b.now();
    try buffer.edit(id, .delete);
    const edit_ns = b.now() - edit_start;

    if (buffer.document.len() != 0) return error.UnexpectedDocument;
    if (buffer.history.entries.items.len != 1) return error.UnexpectedHistory;
    const entry = buffer.history.entries.items[0];
    if (entry.transactions.items.len != 1) return error.UnexpectedHistory;
    const tx = entry.transactions.items[0];
    if (tx.changes.items.len != chunks) return error.UnexpectedHistory;
    if (tx.text.items.len != bytes) return error.UnexpectedHistory;

    const retention = transactionRetention(&buffer.history);
    if (retention.text_bytes < bytes) return error.InvalidRetention;
    if (retention.metadata_bytes < chunks * @sizeOf(Change)) return error.InvalidRetention;

    try b.record(name, bytes, edit_ns, chunks, retention.text_bytes, retention.metadata_bytes);

    try buffer.undo();
    if (buffer.document.len() != bytes) return error.UnexpectedUndo;
    const restored = try buffer.document.slice(.{ .start = 0, .end = bytes }, b.gpa);
    defer b.gpa.free(restored);
    if (!std.mem.eql(u8, restored, text)) return error.UnexpectedUndo;
}
