const std = @import("std");
const document = @import("document.zig");
const Document = document.Document;
const ByteOffset = document.ByteOffset;
const Range = document.Range;
const table = @import("width_table.zig");

/// The tab width of a buffer that doesn't set one, as in Helix.
pub const default_tab_width: u8 = 4;

/// How many columns `c` takes on screen: 0 for combining marks and format
/// characters (general categories Mn, Me and Cf), 2 for East Asian Wide and
/// Fullwidth characters, which include most emoji, and 1 for everything
/// else. Control characters take 1, as in Helix, so they stay visible and
/// editable. A tab's width depends on the column it starts at; see `column`.
pub fn codePointWidth(c: u21) u2 {
    if (c < 0x80) return 1;
    if (inRanges(&table.zero_width, c)) return 0;
    if (inRanges(&table.wide, c)) return 2;
    return 1;
}

/// Whether `c` lies in one of `ranges`, sorted inclusive ranges.
fn inRanges(ranges: []const [2]u21, c: u21) bool {
    // The first range starting after `c`; `c` can only be in the one before.
    var low: usize = 0;
    var high: usize = ranges.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (ranges[middle][0] <= c) low = middle + 1 else high = middle;
    }
    return low > 0 and c <= ranges[low - 1][1];
}

/// The column the character at `offset` starts at, counted from the start
/// of its line: the widths of the characters before it, where a tab runs to
/// the next multiple of `tab_width`, at least 1. At a line break or the end
/// of the text, the width of the line. Takes time linear in the line's
/// length up to `offset`.
pub fn column(doc: *const Document, offset: ByteOffset, tab_width: u8) error{InvalidOffset}!usize {
    const line = try doc.lineAt(offset);
    var col: usize = 0;
    var at = line.start;
    // `lineAt` checked `offset`, and the line's characters lie before it.
    while (at < offset) : (at = doc.nextBoundary(at) catch unreachable) {
        col = after(col, doc.charAt(at) catch unreachable, tab_width);
    }
    return col;
}

/// The character on `line`, as `Document.lineAt` gives it, whose columns
/// include `target`, never one of zero width. On a line too short, the end
/// of the line: its line break, or the end of the text on a last line
/// without one. Takes time linear in the line's length up to there.
pub fn offsetAtColumn(doc: *const Document, line: Range, target: usize, tab_width: u8) ByteOffset {
    var col: usize = 0;
    var at = line.start;
    // `line` holds whole characters of `doc`.
    while (at < line.end) : (at = doc.nextBoundary(at) catch unreachable) {
        const next = after(col, doc.charAt(at) catch unreachable, tab_width);
        // `col <= target` holds here, so a character of zero width never
        // passes this test.
        if (next > target) return at;
        col = next;
    }
    return line.end;
}

/// The column after `c`, which starts at `col`. A tab advances to the
/// next multiple of `tab_width`, which must be at least 1.
pub fn after(col: usize, c: u21, tab_width: u8) usize {
    std.debug.assert(tab_width > 0);
    if (c == '\t') return col + tab_width - col % tab_width;
    return col + codePointWidth(c);
}

test "code points take 0, 1 or 2 columns" {
    try std.testing.expectEqual(1, codePointWidth('a'));
    try std.testing.expectEqual(1, codePointWidth('\r'));
    try std.testing.expectEqual(1, codePointWidth('é'));
    // COMBINING ACUTE ACCENT and ZERO WIDTH JOINER.
    try std.testing.expectEqual(0, codePointWidth(0x0301));
    try std.testing.expectEqual(0, codePointWidth(0x200D));
    try std.testing.expectEqual(2, codePointWidth('日'));
    try std.testing.expectEqual(2, codePointWidth('😀'));
    // FULLWIDTH LATIN CAPITAL LETTER A, and an unassigned code point in
    // CJK Unified Ideographs Extension B, which defaults to wide.
    try std.testing.expectEqual(2, codePointWidth('Ａ'));
    try std.testing.expectEqual(2, codePointWidth(0x2FFF0));
    // Combining marks in wide blocks still take nothing: COMBINING
    // KATAKANA-HIRAGANA VOICED SOUND MARK.
    try std.testing.expectEqual(0, codePointWidth(0x3099));
}

test "columns count tabs to tab stops and wide characters twice" {
    const gpa = std.testing.allocator;
    // A tab from column 2 to 4, three wide characters, a short line, and
    // a last line without a line break.
    var doc = try Document.init("ab\tcd\n日本語x\nhi\n0123456789", gpa);
    defer doc.deinit();
    const tab = default_tab_width;

    // 'c' and 'd' after the tab, the line break after 'd', and the wide
    // characters' starts.
    try std.testing.expectEqual(2, try column(&doc, 2, tab));
    try std.testing.expectEqual(4, try column(&doc, 3, tab));
    try std.testing.expectEqual(5, try column(&doc, 4, tab));
    try std.testing.expectEqual(6, try column(&doc, 5, tab));
    try std.testing.expectEqual(2, try column(&doc, 9, tab));
    try std.testing.expectEqual(4, try column(&doc, 12, tab));
    try std.testing.expectEqual(6, try column(&doc, 15, tab));
    try std.testing.expectError(error.InvalidOffset, column(&doc, 7, tab));

    const first = try doc.lineAt(0);
    const second = try doc.lineAt(6);
    const third = try doc.lineAt(17);
    const last = try doc.lineAt(20);
    // The tab covers columns 2 and 3; a wide character both of its columns.
    try std.testing.expectEqual(2, offsetAtColumn(&doc, first, 3, tab));
    try std.testing.expectEqual(4, offsetAtColumn(&doc, first, 5, tab));
    try std.testing.expectEqual(12, offsetAtColumn(&doc, second, 4, tab));
    try std.testing.expectEqual(12, offsetAtColumn(&doc, second, 5, tab));
    // Past a line's end: its line break, or the end of the text.
    try std.testing.expectEqual(5, offsetAtColumn(&doc, first, 9, tab));
    try std.testing.expectEqual(19, offsetAtColumn(&doc, third, 5, tab));
    try std.testing.expectEqual(doc.len(), offsetAtColumn(&doc, last, 99, tab));
}

test "a tab runs to the next multiple of the tab width" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("abc\t|\nabcd\t|", gpa);
    defer doc.deinit();
    // From column 3 the tab takes 1 column; from column 4, all 4.
    try std.testing.expectEqual(4, try column(&doc, 4, 4));
    try std.testing.expectEqual(8, try column(&doc, 11, 4));
    // A tab width of 8 and of 1.
    try std.testing.expectEqual(8, try column(&doc, 4, 8));
    try std.testing.expectEqual(4, try column(&doc, 4, 1));
}

test "a combining mark adds no width and is never landed on" {
    const gpa = std.testing.allocator;
    // 'e' with a combining acute accent, then 'x'.
    var doc = try Document.init("e\u{0301}x", gpa);
    defer doc.deinit();
    const tab = default_tab_width;
    try std.testing.expectEqual(1, try column(&doc, 1, tab));
    try std.testing.expectEqual(1, try column(&doc, 3, tab));
    const line = try doc.lineAt(0);
    try std.testing.expectEqual(0, offsetAtColumn(&doc, line, 0, tab));
    try std.testing.expectEqual(3, offsetAtColumn(&doc, line, 1, tab));
}
