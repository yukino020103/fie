const std = @import("std");
const document = @import("document.zig");
const Document = document.Document;
const ByteOffset = document.ByteOffset;
const Range = document.Range;
const columns = @import("width.zig");

pub const Options = struct {
    /// Text columns available after the gutter.
    width: usize,
    tab_width: u8,

    /// Only replace a character if it cannot fit even at column zero.
    /// The replacement occupies one column, not the original character's width.
    pub fn displayChar(self: Options, c: u21) u21 {
        if (self.width >= @max(2, self.tab_width)) return c;
        return if (columns.after(0, c, self.tab_width) > self.width) '\u{fffd}' else c;
    }
};

pub const VisualRow = struct {
    /// Absolute byte offsets in the document, excluding the line break.
    range: Range,
    /// Virtual columns before the first source character.
    indent: usize,
    /// Occupied columns, including the indent.
    width: usize,
    continuation: bool,
};

/// Soft wrap one line, borrowing the document until the next edit.
pub const LineLayout = struct {
    doc: *const Document,
    options: Options,
    at: ByteOffset,
    end: ByteOffset,
    chunk: []const u8 = "",
    hanging: usize,
    continuation: bool = false,
    done: bool,

    /// `line` is a range from `doc.lineAt`. A zero-width area has no rows.
    pub fn init(doc: *const Document, line: Range, options: Options) LineLayout {
        std.debug.assert(options.tab_width > 0);
        return .{
            .doc = doc,
            .options = options,
            .at = line.start,
            .end = line.end,
            .hanging = @min(options.tab_width, options.width / 2),
            .done = options.width == 0,
        };
    }

    /// A full last row leaves the line break or EOF for an empty continuation.
    pub fn next(self: *LineLayout) ?VisualRow {
        if (self.done) return null;
        const start = self.at;
        const limit = self.options.width;
        const tab = self.options.tab_width;
        var indent = if (self.continuation) self.hanging else 0;
        var col = indent;
        // If leading whitespace itself wraps, we have already reached the cap.
        var leading = !self.continuation;
        while (self.at < self.end) {
            if (self.chunk.len == 0) self.chunk = self.doc.rope.chunkAt(self.at);
            const len = std.unicode.utf8ByteSequenceLength(self.chunk[0]) catch unreachable;
            const c = if (len <= self.chunk.len)
                std.unicode.utf8Decode(self.chunk[0..len]) catch unreachable
            else
                // Only a code point split between leaves needs a copy.
                self.doc.charAt(self.at) catch unreachable;

            const after = columns.after(col, self.options.displayChar(c), tab);
            if (after > limit) {
                if (col > indent) break;
                // Give a wide character room before consuming any text columns.
                indent -= after - limit;
                col = limit;
            } else {
                col = after;
            }
            if (leading) {
                leading = c == ' ' or c == '\t';
                if (leading) self.hanging = @min(col + tab, limit / 2);
            }
            self.at += len;
            self.chunk = self.chunk[@min(len, self.chunk.len)..];
        }
        const row: VisualRow = .{
            .range = .{ .start = start, .end = self.at },
            .indent = indent,
            .width = col,
            .continuation = self.continuation,
        };
        self.continuation = true;
        self.done = self.at == self.end and col < limit;
        return row;
    }
};

const ExpectedRow = struct {
    end: ByteOffset,
    indent: usize = 0,
    width: usize,
};

fn expectRows(doc: *const Document, offset: ByteOffset, options: Options, expected: []const ExpectedRow) !void {
    const line = try doc.lineAt(offset);
    var rows = LineLayout.init(doc, line, options);
    var start = line.start;
    for (expected, 0..) |want, i| {
        const row = rows.next() orelse return error.MissingRow;
        try std.testing.expectEqual(VisualRow{
            .range = .{ .start = start, .end = want.end },
            .indent = want.indent,
            .width = want.width,
            .continuation = i != 0,
        }, row);
        start = want.end;
    }
    try std.testing.expect(rows.next() == null);
    if (options.width != 0) try std.testing.expectEqual(line.end, start);
}

test "line ranges exclude LF, including empty lines and the empty last line" {
    var doc = try Document.init("\nabc\n", std.testing.allocator);
    defer doc.deinit();
    const options: Options = .{ .width = 8, .tab_width = 4 };
    try expectRows(&doc, 0, options, &.{.{ .end = 0, .width = 0 }});
    try expectRows(&doc, 2, options, &.{.{ .end = 4, .width = 3 }});
    try expectRows(&doc, 5, options, &.{.{ .end = 5, .width = 0 }});
    try expectRows(&doc, 1, .{ .width = 0, .tab_width = 4 }, &.{});
}

test "a full row keeps its combining mark and leaves a position for LF or EOF" {
    var doc = try Document.init("abe\u{0301}\nabcde", std.testing.allocator);
    defer doc.deinit();
    const options: Options = .{ .width = 3, .tab_width = 4 };
    try expectRows(&doc, 0, options, &.{
        .{ .end = 5, .width = 3 },
        .{ .end = 5, .indent = 1, .width = 1 },
    });
    try expectRows(&doc, 6, options, &.{
        .{ .end = 9, .width = 3 },
        .{ .end = 11, .indent = 1, .width = 3 },
        .{ .end = 11, .indent = 1, .width = 1 },
    });
}

test "tab stops follow the visual row, including its hanging indent" {
    var doc = try Document.init("abcdefghijk\tX", std.testing.allocator);
    defer doc.deinit();
    // The tab advances from 5 to 8, not from logical column 11 to 12.
    try expectRows(&doc, 0, .{ .width = 10, .tab_width = 4 }, &.{
        .{ .end = 10, .width = 10 },
        .{ .end = 13, .indent = 4, .width = 9 },
    });
    try expectRows(&doc, 0, .{ .width = 16, .tab_width = 4 }, &.{.{ .end = 13, .width = 13 }});
    try std.testing.expectEqual(0, doc.version);
}

test "hanging indent measures leading tabs and spaces and stops at half the width" {
    var doc = try Document.init("\t abcdefghijklmnop", std.testing.allocator);
    defer doc.deinit();
    try expectRows(&doc, 0, .{ .width = 20, .tab_width = 4 }, &.{
        .{ .end = 17, .width = 20 },
        .{ .end = 18, .indent = 9, .width = 10 },
    });
    try expectRows(&doc, 0, .{ .width = 10, .tab_width = 4 }, &.{
        .{ .end = 7, .width = 10 },
        .{ .end = 12, .indent = 5, .width = 10 },
        .{ .end = 17, .indent = 5, .width = 10 },
        .{ .end = 18, .indent = 5, .width = 6 },
    });
}

test "wrap before a wide character and reduce the indent only where needed" {
    var doc = try Document.init("a日b", std.testing.allocator);
    defer doc.deinit();
    try expectRows(&doc, 0, .{ .width = 2, .tab_width = 4 }, &.{
        .{ .end = 1, .width = 1 },
        .{ .end = 4, .width = 2 },
        .{ .end = 5, .indent = 1, .width = 2 },
        .{ .end = 5, .indent = 1, .width = 1 },
    });
}

test "oversized characters take one marker column but keep all source bytes" {
    var doc = try Document.init("日\tx", std.testing.allocator);
    defer doc.deinit();
    const narrow: Options = .{ .width = 1, .tab_width = 4 };
    try std.testing.expectEqual(@as(u21, '�'), narrow.displayChar('日'));
    try expectRows(&doc, 0, narrow, &.{
        .{ .end = 3, .width = 1 },
        .{ .end = 4, .width = 1 },
        .{ .end = 5, .width = 1 },
        .{ .end = 5, .width = 0 },
    });
    const wider: Options = .{ .width = 3, .tab_width = 4 };
    try std.testing.expectEqual(@as(u21, '日'), wider.displayChar('日'));
    try std.testing.expectEqual(@as(u21, '�'), wider.displayChar('\t'));
    try expectRows(&doc, 0, wider, &.{
        .{ .end = 4, .width = 3 },
        .{ .end = 5, .indent = 1, .width = 2 },
    });
}

test "a code point split across rope leaves wraps whole" {
    var source: [1028]u8 = @splat('x');
    @memcpy(source[1023..], "日yz");
    var doc = try Document.init(&source, std.testing.allocator);
    defer doc.deinit();
    try std.testing.expectEqual(1024, doc.rope.chunkAt(0).len);
    try expectRows(&doc, 0, .{ .width = 1024, .tab_width = 4 }, &.{
        .{ .end = 1023, .width = 1023 },
        .{ .end = 1028, .indent = 4, .width = 8 },
    });
}
