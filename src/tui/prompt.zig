const std = @import("std");
const fie = @import("fie");
const Key = fie.key.Key;
const Keymap = fie.keymap.Keymap;
const Allocator = std.mem.Allocator;

/// A single row of editable UTF-8 input. The owner chooses the prefix and
/// interprets the result; pasted text never goes through key dispatch.
pub const Prompt = struct {
    prefix: u8,
    text: std.ArrayList(u8) = .empty,
    /// Insertion point, always a byte boundary between Unicode scalars.
    cursor: usize = 0,

    pub const Result = enum { editing, submit, cancel };

    pub fn deinit(self: *Prompt, gpa: Allocator) void {
        self.text.deinit(gpa);
        self.* = undefined;
    }

    pub fn reset(self: *Prompt, prefix: u8) void {
        self.prefix = prefix;
        self.text.clearRetainingCapacity();
        self.cursor = 0;
    }

    pub fn insert(self: *Prompt, gpa: Allocator, bytes: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        try self.text.insertSlice(gpa, self.cursor, bytes);
        self.cursor += bytes.len;
    }

    pub fn handle(self: *Prompt, gpa: Allocator, map: *const Keymap, key: Key) !Result {
        const edit = map.promptAction(key) orelse {
            if (key.code == .char and !key.alt and !key.ctrl) {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(key.code.char, &buf) catch unreachable;
                try self.insert(gpa, buf[0..len]);
            }
            return .editing;
        };
        switch (edit) {
            .submit => return .submit,
            .cancel => return .cancel,
            .left => self.cursor = previous(self.text.items, self.cursor),
            .right => self.cursor = next(self.text.items, self.cursor),
            .home => self.cursor = 0,
            .end => self.cursor = self.text.items.len,
            .word_back => self.cursor = self.wordBoundary(false),
            .word_forward => self.cursor = self.wordBoundary(true),
            .backspace => self.erase(previous(self.text.items, self.cursor), self.cursor),
            .delete_forward => self.erase(self.cursor, next(self.text.items, self.cursor)),
            .erase_start => self.erase(0, self.cursor),
            .erase_back => self.erase(self.wordBoundary(false), self.cursor),
            .erase_forward => self.erase(self.cursor, self.wordBoundary(true)),
        }
        return .editing;
    }

    fn erase(self: *Prompt, start: usize, end: usize) void {
        if (start == end) return;
        const bytes = self.text.items;
        std.mem.copyForwards(u8, bytes[start..], bytes[end..]);
        self.text.shrinkRetainingCapacity(bytes.len - (end - start));
        self.cursor = start;
    }

    fn wordBoundary(self: *const Prompt, forward: bool) usize {
        const bytes = self.text.items;
        var at = self.cursor;
        var run: fie.document.WordRun = .{};
        while (true) {
            const to = if (forward) next(bytes, at) else previous(bytes, at);
            if (to == at) return at;
            const cp = std.unicode.utf8Decode(bytes[@min(at, to)..@max(at, to)]) catch unreachable;
            if (!run.take(cp)) return at;
            at = to;
        }
    }
};

pub fn previous(text: []const u8, at: usize) usize {
    if (at == 0) return 0;
    var i = at - 1;
    while (text[i] & 0xc0 == 0x80) i -= 1;
    return i;
}

pub fn next(text: []const u8, at: usize) usize {
    if (at == text.len) return at;
    return at + (std.unicode.utf8ByteSequenceLength(text[at]) catch unreachable);
}

const testing = std.testing;

fn editKeys(prompt: *Prompt, keys: []const Key) !void {
    for (keys) |key| try testing.expectEqual(Prompt.Result.editing, try prompt.handle(testing.allocator, &fie.keymap.default, key));
}

test "insert and erase at Unicode boundaries, including pasted text in the middle" {
    var p: Prompt = .{ .prefix = ':' };
    defer p.deinit(testing.allocator);
    try p.insert(testing.allocator, "a日b");
    try editKeys(&p, &.{ .{ .code = .left }, .ctrlChar('b'), .ctrlChar('f'), .{ .code = .backspace } });
    try testing.expectEqualStrings("ab", p.text.items);
    try p.insert(testing.allocator, "é\n:q!");
    try testing.expectEqualStrings("aé\n:q!b", p.text.items);
    try testing.expectError(error.InvalidUtf8, p.insert(testing.allocator, "\xff"));
    try editKeys(&p, &.{ .ctrlChar('u'), .{ .code = .right }, .char('日'), .ctrlChar('a'), .char('x'), .ctrlChar('e'), .char('y') });
    try testing.expectEqualStrings("xb日y", p.text.items);
    try editKeys(&p, &.{ .{ .code = .home }, .{ .code = .backspace }, .char('!'), .{ .code = .end }, .char('?') });
    try testing.expectEqualStrings("!xb日y?", p.text.items);
    try testing.expectEqual(Prompt.Result.cancel, try p.handle(testing.allocator, &fie.keymap.default, .ctrlChar('[')));
    p.reset(':');
    try editKeys(&p, &.{.char('w')});
    try testing.expectEqualStrings("w", p.text.items);
    try testing.expectEqual(Prompt.Result.submit, try p.handle(testing.allocator, &fie.keymap.default, .{ .code = .enter }));
}

test "word commands skip spaces and stop between punctuation, words and line breaks" {
    var p: Prompt = .{ .prefix = ':' };
    defer p.deinit(testing.allocator);
    try p.insert(testing.allocator, "foo.bar  日_2\nend");
    try editKeys(&p, &.{ .ctrlChar('a'), .altChar('f') });
    try testing.expectEqual(3, p.cursor);
    try editKeys(&p, &.{ .altChar('d'), .altChar('f'), .altChar('f'), .altChar('d') });
    try testing.expectEqualStrings("foobar  日_2\nend", p.text.items);
    try editKeys(&p, &.{ .altChar('b'), .ctrlChar('w') });
    try testing.expectEqualStrings("日_2\nend", p.text.items);
    try editKeys(&p, &.{ .ctrlChar('e'), .ctrlChar('w'), .ctrlChar('w') });
    try testing.expectEqualStrings("日_2\n", p.text.items);
}

test "Ctrl-h and Ctrl-d erase UTF-8 scalars, including line breaks, at the edges" {
    var p: Prompt = .{ .prefix = ':' };
    defer p.deinit(testing.allocator);
    try p.insert(testing.allocator, "a日\né");
    try editKeys(&p, &.{ .ctrlChar('d'), .ctrlChar('a'), .ctrlChar('h'), .ctrlChar('f') });
    try editKeys(&p, &.{ .ctrlChar('d'), .ctrlChar('d') });
    try testing.expectEqualStrings("aé", p.text.items);
    try testing.expectEqual(1, p.cursor);
    try editKeys(&p, &.{ .ctrlChar('e'), .ctrlChar('h') });
    try testing.expectEqualStrings("a", p.text.items);
    try testing.expectEqual(1, p.cursor);
}
