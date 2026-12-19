const std = @import("std");
const ts = @import("tree-sitter");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const Range = document.Range;
const Change = document.Change;
const Rope = @import("rope.zig").Rope;
const highlight = @import("highlight.zig");
const HighlightId = highlight.HighlightId;
const Highlight = highlight.Highlight;

/// A language and its highlight query, shared by every document in that
/// language. The language must outlive the grammar.
pub const Grammar = struct {
    language: *const ts.Language,
    query: *ts.Query,
    /// Indexed by query capture index. Null for a capture that names no
    /// `HighlightId`, such as `@spell`; `Syntax` ignores those captures.
    capture_ids: []const ?HighlightId,
    /// Indexed by pattern index: the text checks every match of that
    /// pattern must pass.
    predicates: []const []const Predicate,
    /// Owns `capture_ids`, `predicates` and the patterns they hold. Predicate
    /// strings point into `query`.
    arena: std.heap.ArenaAllocator.State,

    /// Compile `highlights_source` for `language`. Fails with
    /// `error.UnsupportedPredicate` for a predicate or directive other than
    /// `#eq?`, `#any-of?`, `#lua-match?` and `#set!`, and with
    /// `error.UnsupportedPattern` for a `#lua-match?` pattern outside the
    /// subset `LuaPattern` supports.
    pub fn init(gpa: Allocator, language: *const ts.Language, highlights_source: []const u8) !Grammar {
        var error_offset: u32 = 0;
        const query = try ts.Query.create(language, highlights_source, &error_offset);
        errdefer query.destroy();

        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const arena_gpa = arena.allocator();

        const capture_ids = try arena_gpa.alloc(?HighlightId, query.captureCount());
        for (capture_ids, 0..) |*id, index| {
            id.* = HighlightId.fromCaptureName(query.captureNameForId(@intCast(index)).?);
        }

        const predicates = try arena_gpa.alloc([]const Predicate, query.patternCount());
        for (predicates, 0..) |*pattern_predicates, index| {
            pattern_predicates.* = try parsePredicates(arena_gpa, query, @intCast(index));
        }

        return .{
            .language = language,
            .query = query,
            .capture_ids = capture_ids,
            .predicates = predicates,
            .arena = arena.state,
        };
    }

    pub fn deinit(self: *Grammar, gpa: Allocator) void {
        self.arena.promote(gpa).deinit();
        self.query.destroy();
        self.* = undefined;
    }
};

/// A document's syntax tree, kept in step with the document through `edit`.
pub const Syntax = struct {
    grammar: *const Grammar,
    parser: *ts.Parser,
    tree: *ts.Tree,
    /// The `Document.version` the tree reflects.
    version: u64,
    cursor: *ts.QueryCursor,
    /// Buffers `highlights` reuses between calls.
    captures: std.ArrayList(Capture) = .empty,
    open: std.ArrayList(u32) = .empty,
    text: std.ArrayList(u8) = .empty,
    /// Highlights for `visible_range`, filled by `visibleHighlights`.
    visible_spans: std.ArrayList(Highlight) = .empty,
    /// The range `visible_spans` holds, or null when it needs refilling.
    visible_range: ?Range = null,

    const Capture = struct {
        start: u32,
        end: u32,
        pattern: u16,
        id: HighlightId,

        /// Outer nodes before the nodes inside them, and earlier patterns
        /// before later ones on the same range.
        fn lessThan(_: void, a: Capture, b: Capture) bool {
            if (a.start != b.start) return a.start < b.start;
            if (a.end != b.end) return a.end > b.end;
            return a.pattern < b.pattern;
        }
    };

    /// Parse all of `doc`, reading the rope in place except where leaves split
    /// a code point. Fails with `error.DocumentTooLarge` past 4 GiB, the limit
    /// of tree-sitter's 32-bit byte offsets.
    pub fn init(grammar: *const Grammar, doc: *const Document) !Syntax {
        if (doc.len() > std.math.maxInt(u32)) return error.DocumentTooLarge;
        const parser = ts.Parser.create();
        errdefer parser.destroy();
        try parser.setLanguage(grammar.language);
        const tree = parseDocument(parser, doc, null);
        return .{
            .grammar = grammar,
            .parser = parser,
            .tree = tree,
            .version = doc.version,
            .cursor = ts.QueryCursor.create(),
        };
    }

    /// Apply `changes`, the edits that took `doc` from `self.version` to
    /// `doc.version` in the order they were made, then reparse once, reusing
    /// the parts of the tree the edits didn't touch. Call it after every
    /// command, before the next one; no changes leave the tree as it is.
    /// Fails with `error.DocumentTooLarge` when an edit grew `doc` past
    /// 4 GiB; the tree then still describes the old version, and the
    /// `Syntax` can only be deinitialized.
    pub fn edit(self: *Syntax, doc: *const Document, changes: []const Change) error{DocumentTooLarge}!void {
        if (changes.len == 0) return;
        self.visible_range = null;
        std.debug.assert(changes[0].version == self.version + 1);
        for (changes[0 .. changes.len - 1], changes[1..]) |a, b| std.debug.assert(b.version == a.version + 1);
        std.debug.assert(doc.version == changes[changes.len - 1].version);

        // Every length the document passed through must fit Tree-sitter's
        // u32 offsets. Walk back from the current length; the length before
        // the first change already fit.
        var length = doc.len();
        var index = changes.len;
        while (index > 0) {
            if (length > std.math.maxInt(u32)) return error.DocumentTooLarge;
            index -= 1;
            length = length - changes[index].new_end + changes[index].old_end;
        }

        // Each change's offsets fit in the lengths around it, and rows and
        // columns are never larger than byte offsets.
        for (changes) |change| self.tree.edit(.{
            .start_byte = @intCast(change.start),
            .old_end_byte = @intCast(change.old_end),
            .new_end_byte = @intCast(change.new_end),
            .start_point = tsPoint(change.start_point),
            .old_end_point = tsPoint(change.old_end_point),
            .new_end_point = tsPoint(change.new_end_point),
        });
        const tree = parseDocument(self.parser, doc, self.tree);
        self.tree.destroy();
        self.tree = tree;
        self.version = doc.version;
    }

    pub fn deinit(self: *Syntax, gpa: Allocator) void {
        self.captures.deinit(gpa);
        self.open.deinit(gpa);
        self.text.deinit(gpa);
        self.visible_spans.deinit(gpa);
        self.cursor.destroy();
        self.tree.destroy();
        self.parser.destroy();
        self.* = undefined;
    }

    /// Replace `out` with the highlights in `range`, which must end at or
    /// before `doc.len()`. Spans are sorted, don't overlap, and are cut to fit
    /// inside `range`; adjacent spans with the same id are merged. Where
    /// captures overlap, a node inside another wins over it, and on the same
    /// byte range the later pattern wins. `doc` must be at `self.version`.
    pub fn highlights(
        self: *Syntax,
        gpa: Allocator,
        doc: *const Document,
        range: Range,
        out: *std.ArrayList(Highlight),
    ) !void {
        std.debug.assert(doc.version == self.version);
        if (range.start > range.end or range.end > doc.len()) return error.InvalidRange;
        out.clearRetainingCapacity();
        if (range.start == range.end) return;

        self.captures.clearRetainingCapacity();
        // Checked above: start <= end, and both fit in u32 because the
        // document is unchanged since `init`.
        self.cursor.setByteRange(@intCast(range.start), @intCast(range.end)) catch unreachable;
        self.cursor.exec(self.grammar.query, self.tree.rootNode());
        while (self.cursor.nextMatch()) |match| {
            if (!try self.passesPredicates(gpa, &doc.rope, match)) continue;
            for (match.captures) |capture| {
                const id = self.grammar.capture_ids[capture.index] orelse continue;
                const start = capture.node.startByte();
                const end = capture.node.endByte();
                if (start == end or end <= range.start or start >= range.end) continue;
                try self.captures.append(gpa, .{
                    .start = start,
                    .end = end,
                    .pattern = match.pattern_index,
                    .id = id,
                });
            }
        }
        // Stable, so captures of one match on the same node keep their order.
        std.mem.sort(Capture, self.captures.items, {}, Capture.lessThan);

        // Walk the captures with a stack of the ones still open. Each capture
        // paints over the one below it until it ends.
        const captures = self.captures.items;
        var painter: Painter = .{ .gpa = gpa, .range = range, .out = out };
        self.open.clearRetainingCapacity();
        for (captures, 0..) |capture, index| {
            while (self.open.getLastOrNull()) |top| {
                if (captures[top].end > capture.start) break;
                try painter.paintTo(captures[top].end, captures[top].id);
                _ = self.open.pop();
            }
            if (self.open.getLastOrNull()) |top| try painter.paintTo(capture.start, captures[top].id);
            painter.pos = @max(painter.pos, capture.start);
            try self.open.append(gpa, @intCast(index));
        }
        while (self.open.pop()) |top| try painter.paintTo(captures[top].end, captures[top].id);
    }

    /// Borrow the last exact range until the next miss, edit or deinit.
    /// As with `highlights`, use the document and allocator of this tree.
    pub fn visibleHighlights(self: *Syntax, gpa: Allocator, doc: *const Document, range: Range) ![]const Highlight {
        std.debug.assert(doc.version == self.version);
        if (self.visible_range) |cached| {
            if (cached.start == range.start and cached.end == range.end) return self.visible_spans.items;
        }
        // Drop the old key before touching `visible_spans`, so a failed refill
        // cannot leave it pointing at a cleared or partial list.
        self.visible_range = null;
        try self.highlights(gpa, doc, range, &self.visible_spans);
        self.visible_range = range;
        return self.visible_spans.items;
    }

    fn passesPredicates(self: *Syntax, gpa: Allocator, rope: *const Rope, match: ts.Query.Match) !bool {
        for (self.grammar.predicates[match.pattern_index]) |predicate| {
            for (match.captures) |capture| {
                if (capture.index != predicate.capture) continue;
                if (!predicate.passes(try self.nodeText(gpa, rope, capture.node))) return false;
            }
        }
        return true;
    }

    /// The node's text, read in place when one rope leaf holds all of it.
    fn nodeText(self: *Syntax, gpa: Allocator, rope: *const Rope, node: ts.Node) ![]const u8 {
        const start = node.startByte();
        const len = node.endByte() - start;
        const chunk = rope.chunkAt(start);
        if (chunk.len >= len) return chunk[0..len];
        try self.text.resize(gpa, len);
        rope.copyRange(start, self.text.items);
        return self.text.items;
    }
};

/// Appends spans in order, cut to `range`, merging a span into the previous
/// one when they touch and share an id.
const Painter = struct {
    gpa: Allocator,
    range: Range,
    out: *std.ArrayList(Highlight),
    /// Bytes before `pos` are already painted or left unhighlighted.
    pos: usize = 0,

    fn paintTo(self: *Painter, end: usize, id: HighlightId) !void {
        const start = @max(self.pos, self.range.start);
        const stop = @min(end, self.range.end);
        self.pos = @max(self.pos, end);
        if (start >= stop) return;
        if (self.out.items.len > 0) {
            const last = &self.out.items[self.out.items.len - 1];
            if (last.id == id and last.range.end == start) {
                last.range.end = stop;
                return;
            }
        }
        try self.out.append(self.gpa, .{ .range = .{ .start = start, .end = stop }, .id = id });
    }
};

/// Parse `doc`, reusing `old`, which must already be edited to match `doc`.
fn parseDocument(parser: *ts.Parser, doc: *const Document, old: ?*const ts.Tree) *ts.Tree {
    // Parsing fails only without a language or after cancellation, and the
    // parser has a language and no progress callback. It finishes before this
    // returns, so `input` can live on the stack.
    var input: RopeInput = .{ .rope = &doc.rope };
    return parser.parse(.{ .payload = &input, .read = RopeInput.read }, old).?;
}

fn tsPoint(point: document.Point) ts.Point {
    return .{ .row = @intCast(point.row), .column = @intCast(point.column) };
}

/// What tree-sitter reads a document through. Every chunk holds whole code
/// points, because tree-sitter decodes a code point cut off at the end of a
/// chunk as invalid bytes.
const RopeInput = struct {
    rope: *const Rope,
    /// Holds a code point that rope leaves split, until the next read.
    split: [4]u8 = undefined,

    /// Tree-sitter's read callback. `byte_index` must be a code-point
    /// boundary: tree-sitter reads where a chunk ended or where a token or
    /// reused node starts, and in valid UTF-8 text those are boundaries.
    fn read(payload: ?*anyopaque, byte_index: u32, _: ts.Point, bytes_read: *u32) callconv(.c) [*c]const u8 {
        const self: *RopeInput = @ptrCast(@alignCast(payload.?));
        const chunk = self.chunkAt(byte_index);
        bytes_read.* = @intCast(chunk.len);
        return chunk.ptr;
    }

    /// The rest of the leaf at `offset` without a cut-off last code point,
    /// or, when the leaf cuts off its first code point, that code point
    /// copied whole into `split`. Empty at or past the end.
    fn chunkAt(self: *RopeInput, offset: usize) []const u8 {
        if (offset >= self.rope.length()) return "";
        const leaf = self.rope.chunkAt(offset);
        // UTF-8 continuation bytes have the form 0b10xxxxxx.
        std.debug.assert((leaf[0] & 0xC0) != 0x80);
        // `leaf` starts at a code-point boundary, so a lead byte stops this.
        var last = leaf.len - 1;
        while ((leaf[last] & 0xC0) == 0x80) last -= 1;
        const len = std.unicode.utf8ByteSequenceLength(leaf[last]) catch unreachable;
        if (last + len <= leaf.len) return leaf;
        if (last > 0) return leaf[0..last];
        self.rope.copyRange(offset, self.split[0..len]);
        return self.split[0..len];
    }
};

/// A text check on one capture. A match passes when every node of that
/// capture passes; a match without the capture passes.
const Predicate = struct {
    capture: u32,
    check: union(enum) {
        eq: []const u8,
        any_of: []const []const u8,
        lua_match: LuaPattern,
    },

    fn passes(self: Predicate, text: []const u8) bool {
        return switch (self.check) {
            .eq => |expected| std.mem.eql(u8, text, expected),
            .any_of => |options| for (options) |option| {
                if (std.mem.eql(u8, text, option)) break true;
            } else false,
            .lua_match => |pattern| pattern.matches(text),
        };
    }
};

fn parsePredicates(arena: Allocator, query: *const ts.Query, pattern: u32) ![]const Predicate {
    var predicates: std.ArrayList(Predicate) = .empty;
    var steps = query.predicatesForPattern(pattern);
    while (steps.len > 0) {
        // Tree-sitter ends every predicate with a `done` step.
        const end = for (steps, 0..) |step, index| {
            if (step.type == .done) break index;
        } else unreachable;
        if (try parsePredicate(arena, query, steps[0..end])) |predicate| {
            try predicates.append(arena, predicate);
        }
        steps = steps[end + 1 ..];
    }
    return predicates.items;
}

/// Null for `#set!`, which is accepted and ignored.
fn parsePredicate(arena: Allocator, query: *const ts.Query, steps: []const ts.Query.PredicateStep) !?Predicate {
    if (steps.len == 0 or steps[0].type != .string) return error.UnsupportedPredicate;
    const name = query.stringValueForId(steps[0].value_id).?;
    if (std.mem.eql(u8, name, "set!")) return null;

    // Every supported predicate takes one capture and then strings.
    const args = steps[1..];
    if (args.len < 2 or args[0].type != .capture) return error.UnsupportedPredicate;
    const strings = try arena.alloc([]const u8, args.len - 1);
    for (args[1..], strings) |arg, *string| {
        if (arg.type != .string) return error.UnsupportedPredicate;
        string.* = query.stringValueForId(arg.value_id) orelse "";
    }

    const capture = args[0].value_id;
    if (std.mem.eql(u8, name, "eq?") and strings.len == 1) {
        return .{ .capture = capture, .check = .{ .eq = strings[0] } };
    } else if (std.mem.eql(u8, name, "any-of?")) {
        return .{ .capture = capture, .check = .{ .any_of = strings } };
    } else if (std.mem.eql(u8, name, "lua-match?") and strings.len == 1) {
        return .{ .capture = capture, .check = .{ .lua_match = try LuaPattern.compile(arena, strings[0]) } };
    }
    return error.UnsupportedPredicate;
}

/// A Lua pattern limited to literal bytes, `[...]` sets of bytes and byte
/// ranges, `*` and `+` after an item, and `^` and `$` anchors. Like Lua's
/// `string.find`, an unanchored pattern may match anywhere in the text.
const LuaPattern = struct {
    anchored_start: bool,
    anchored_end: bool,
    items: []const Item,

    const Item = struct {
        bytes: std.StaticBitSet(256),
        repeat: enum { one, zero_or_more, one_or_more },
    };

    /// Fails with `error.UnsupportedPattern` for anything outside the subset.
    fn compile(arena: Allocator, source: []const u8) !LuaPattern {
        var rest = source;
        const anchored_start = std.mem.startsWith(u8, rest, "^");
        if (anchored_start) rest = rest[1..];
        const anchored_end = std.mem.endsWith(u8, rest, "$");
        if (anchored_end) rest = rest[0 .. rest.len - 1];

        var items: std.ArrayList(Item) = .empty;
        var i: usize = 0;
        while (i < rest.len) {
            var bytes: std.StaticBitSet(256) = .empty;
            switch (rest[i]) {
                '[' => {
                    i += 1;
                    // Negated sets and a leading literal ']' are unsupported.
                    if (i < rest.len and (rest[i] == '^' or rest[i] == ']')) return error.UnsupportedPattern;
                    while (true) {
                        if (i >= rest.len or rest[i] == '%') return error.UnsupportedPattern;
                        const low = rest[i];
                        if (low == ']') break;
                        if (i + 2 < rest.len and rest[i + 1] == '-' and rest[i + 2] != ']') {
                            const high = rest[i + 2];
                            if (high == '%') return error.UnsupportedPattern;
                            // Like Lua, a reversed range matches nothing.
                            if (low <= high) bytes.setRangeValue(.{ .start = low, .end = @as(usize, high) + 1 }, true);
                            i += 3;
                        } else {
                            bytes.set(low);
                            i += 1;
                        }
                    }
                    i += 1;
                },
                '^', '$', '*', '+', '?', '-', '.', '%', '(', ')', ']' => return error.UnsupportedPattern,
                else => |byte| {
                    bytes.set(byte);
                    i += 1;
                },
            }
            var item: Item = .{ .bytes = bytes, .repeat = .one };
            if (i < rest.len and (rest[i] == '*' or rest[i] == '+')) {
                item.repeat = if (rest[i] == '*') .zero_or_more else .one_or_more;
                i += 1;
            }
            try items.append(arena, item);
        }
        return .{ .anchored_start = anchored_start, .anchored_end = anchored_end, .items = items.items };
    }

    fn matches(self: LuaPattern, text: []const u8) bool {
        if (self.anchored_start) return self.matchFrom(self.items, text, 0);
        for (0..text.len + 1) |start| {
            if (self.matchFrom(self.items, text, start)) return true;
        }
        return false;
    }

    fn matchFrom(self: LuaPattern, items: []const Item, text: []const u8, start: usize) bool {
        if (items.len == 0) return !self.anchored_end or start == text.len;
        const item = items[0];
        const max: usize = if (item.repeat == .one) 1 else text.len - start;
        var count: usize = 0;
        while (count < max and start + count < text.len and item.bytes.isSet(text[start + count])) count += 1;
        const min: usize = if (item.repeat == .zero_or_more) 0 else 1;
        // Like Lua, try the longest run first and back off one byte at a time.
        while (count >= min) : (count -= 1) {
            if (self.matchFrom(items[1..], text, start + count)) return true;
            if (count == 0) break;
        }
        return false;
    }
};

const zig_language = @import("language.zig").zig;

/// Highlight `source` with `query_source` and render it like `render`.
fn renderHighlights(query_source: []const u8, source: []const u8, range: ?Range) ![]u8 {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), query_source);
    defer grammar.deinit(gpa);
    var doc = try Document.init(source, gpa);
    defer doc.deinit();
    var syntax = try Syntax.init(&grammar, &doc);
    defer syntax.deinit(gpa);
    return render(&syntax, &doc, range);
}

/// Render each highlight in `range`, or the whole document, as "text=id" on
/// its own line, with a leading newline so tests can look up one span as
/// "\ntext=id\n".
fn render(syntax: *Syntax, doc: *const Document, range: ?Range) ![]u8 {
    const gpa = std.testing.allocator;
    var spans: std.ArrayList(Highlight) = .empty;
    defer spans.deinit(gpa);
    try syntax.highlights(gpa, doc, range orelse .{ .start = 0, .end = doc.len() }, &spans);

    var rendered: std.ArrayList(u8) = .empty;
    errdefer rendered.deinit(gpa);
    try rendered.append(gpa, '\n');
    for (spans.items) |span| {
        const text = try doc.slice(span.range, gpa);
        defer gpa.free(text);
        try rendered.print(gpa, "{s}={t}\n", .{ text, span.id });
    }
    return rendered.toOwnedSlice(gpa);
}

/// Fail unless both trees have the same nodes with the same byte and point
/// ranges.
fn expectSameTree(expected: *const ts.Tree, actual: *const ts.Tree) !void {
    var want = expected.walk();
    defer want.destroy();
    var got = actual.walk();
    defer got.destroy();
    while (true) {
        const a = want.node();
        const b = got.node();
        try std.testing.expectEqualStrings(a.kind(), b.kind());
        try std.testing.expectEqual(a.startByte(), b.startByte());
        try std.testing.expectEqual(a.endByte(), b.endByte());
        try std.testing.expectEqual(a.startPoint(), b.startPoint());
        try std.testing.expectEqual(a.endPoint(), b.endPoint());

        // Step in preorder: the first child, else the next sibling of the
        // nearest node that has one.
        const down = want.gotoFirstChild();
        try std.testing.expectEqual(down, got.gotoFirstChild());
        if (down) continue;
        while (true) {
            const next = want.gotoNextSibling();
            try std.testing.expectEqual(next, got.gotoNextSibling());
            if (next) break;
            const up = want.gotoParent();
            try std.testing.expectEqual(up, got.gotoParent());
            if (!up) return;
        }
    }
}

/// Fail unless `syntax`, kept in step with `doc` through `edit`, has the
/// tree and highlights of a fresh parse of `doc`.
fn expectMatchesFreshParse(grammar: *const Grammar, syntax: *Syntax, doc: *const Document) !void {
    const gpa = std.testing.allocator;
    var fresh = try Syntax.init(grammar, doc);
    defer fresh.deinit(gpa);
    try expectSameTree(fresh.tree, syntax.tree);
    const expected = try render(&fresh, doc, null);
    defer gpa.free(expected);
    const actual = try render(syntax, doc, null);
    defer gpa.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

fn expectSpans(rendered: []const u8, comptime spans: []const u8) !void {
    if (std.mem.indexOf(u8, rendered, "\n" ++ spans ++ "\n") == null) {
        std.debug.print("expected spans\n{s}\nin{s}", .{ spans, rendered });
        return error.TestUnexpectedResult;
    }
}

const zig_highlights = zig_language.highlights;

test "Syntax gives a node the id of the last pattern whose predicates pass" {
    const rendered = try renderHighlights(zig_highlights,
        \\const std = @import("std");
        \\const Foo = 1;
        \\const FOO_BAR = 2;
        \\fn foo() void {
        \\    _ = x;
        \\}
    , null);
    defer std.testing.allocator.free(rendered);

    // `foo` also matches `@variable`; its `@type`, `@constant` and
    // `@variable.builtin` patterns fail their predicates.
    try expectSpans(rendered, "foo=function");
    // `#lua-match?`: both patterns pass for `FOO_BAR`, and the later wins.
    try expectSpans(rendered, "Foo=type");
    try expectSpans(rendered, "FOO_BAR=constant");
    // `#eq?` beats `@type`, whose pattern also matches `_`.
    try expectSpans(rendered, "_=variable.builtin");
    // `#any-of?` beats `@function.builtin`.
    try expectSpans(rendered, "std=module");
    try expectSpans(rendered, "@import=keyword.import");
}

test "Syntax splits a node around the nodes inside it" {
    const rendered = try renderHighlights(zig_highlights, "const s = \"a\\nb\";", null);
    defer std.testing.allocator.free(rendered);
    try expectSpans(rendered, "\"a=string\n\\n=string.escape\nb\"=string");
}

test "Syntax parses a code point that rope leaves split" {
    // A 1028-byte text fills a 1024-byte leaf and starts a second one, so
    // "é" (bytes 1023-1024) starts at the end of the first leaf.
    var source: [1028]u8 = @splat('x');
    @memcpy(source[0..2], "//");
    source[1011] = '\n';
    @memcpy(source[1012..], "const c = 'é';\n");
    const gpa = std.testing.allocator;
    var doc = try Document.init(&source, gpa);
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 1024), doc.rope.chunkAt(0).len);

    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);
    var syntax = try Syntax.init(&grammar, &doc);
    defer syntax.deinit(gpa);
    // A split "é" lexes as two invalid bytes, and the character literal
    // gets an ERROR node; its highlight would not change.
    try std.testing.expect(!syntax.tree.rootNode().hasError());
}

test "Syntax.edit matches a fresh parse" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);
    var doc = try Document.init(
        \\const s = "x"; const ab = 1;
        \\fn foo() void {
        \\    _ = ab;
        \\}
        \\fn bar() void {}
        \\
    , gpa);
    defer doc.deinit();
    var syntax = try Syntax.init(&grammar, &doc);
    defer syntax.deinit(gpa);

    // Each step edits just before the first occurrence of `before` and
    // leaves valid Zig; the next test covers code with errors.
    const Step = struct { before: []const u8, delete: usize = 0, insert: []const u8 = "" };
    const steps = [_]Step{
        // Shifts the rest of row 0 right by two byte columns.
        .{ .before = "\"; const", .insert = "é" },
        // Joins rows 1 and 2, so the old end is a row below the start.
        .{ .before = "\n    _", .delete = 5 },
        // Adds a row above `bar`.
        .{ .before = "fn bar", .insert = "const c = 2;\n" },
        // Renames `ab` to `AB` in two edits, so `@constant`'s
        // `#lua-match?` passes.
        .{ .before = "ab = 1", .insert = "AB" },
        .{ .before = "ab = 1", .delete = 2 },
    };
    for (steps) |step| {
        const text = try doc.slice(.{ .start = 0, .end = doc.len() }, gpa);
        defer gpa.free(text);
        const at = std.mem.indexOf(u8, text, step.before).?;
        const change = if (step.delete > 0)
            try doc.delete(.{ .start = at, .end = at + step.delete })
        else
            try doc.insert(at, step.insert);
        try syntax.edit(&doc, &.{change.?});

        try expectMatchesFreshParse(&grammar, &syntax, &doc);
    }

    const rendered = try render(&syntax, &doc, null);
    defer gpa.free(rendered);
    try expectSpans(rendered, "AB=constant");
}

test "Syntax.edit matches a fresh parse while code is malformed" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);
    var doc = try Document.init("const x = 123;\nfn f() void {}\n", gpa);
    defer doc.deinit();
    var syntax = try Syntax.init(&grammar, &doc);
    defer syntax.deinit(gpa);

    // Every state but the last is malformed. At `const x =` the parser reads
    // the next line as the missing value, and the string stays open for six
    // keystrokes.
    var end: usize = "const x = 123;".len;
    while (end > "const x =".len) : (end -= 1) {
        try syntax.edit(&doc, &.{(try doc.delete(.{ .start = end - 1, .end = end })).?});
        try expectMatchesFreshParse(&grammar, &syntax, &doc);
    }
    for (" \"hello\";", "const x =".len..) |byte, at| {
        try syntax.edit(&doc, &.{(try doc.insert(at, &.{byte})).?});
        try expectMatchesFreshParse(&grammar, &syntax, &doc);
    }

    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("const x = \"hello\";\nfn f() void {}\n", text);
}

test "Syntax.edit applies one command's changes with one reparse" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);
    var doc = try Document.init("const ab = 1;\nfn f() void {\n    _ = ab;\n}\n", gpa);
    defer doc.deinit();
    var syntax = try Syntax.init(&grammar, &doc);
    defer syntax.deinit(gpa);

    // As a command would, edit back to front: rename both `ab`s to `AB`, with
    // a declaration inserted between them, which moves the already renamed
    // second `AB` a row down.
    var changes: [5]Change = undefined;
    changes[0] = (try doc.delete(.{ .start = 36, .end = 38 })).?;
    changes[1] = (try doc.insert(36, "AB")).?;
    changes[2] = (try doc.insert(14, "const c = 2;\n")).?;
    changes[3] = (try doc.delete(.{ .start = 6, .end = 8 })).?;
    changes[4] = (try doc.insert(6, "AB")).?;
    try syntax.edit(&doc, &changes);

    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("const AB = 1;\nconst c = 2;\nfn f() void {\n    _ = AB;\n}\n", text);
    try expectMatchesFreshParse(&grammar, &syntax, &doc);
    const rendered = try render(&syntax, &doc, null);
    defer gpa.free(rendered);
    try expectSpans(rendered, "AB=constant");
}

test "Syntax ignores captures that name no highlight id" {
    // `(comment) @comment @spell`: `@spell` would otherwise win the span.
    const rendered = try renderHighlights(zig_highlights, "// hi\n//! doc\n", null);
    defer std.testing.allocator.free(rendered);
    try expectSpans(rendered, "// hi=comment");
    try expectSpans(rendered, "//! doc=comment.documentation");
}

test "Syntax cuts spans to the requested range" {
    const rendered = try renderHighlights(zig_highlights, "fn foo() void{}", .{ .start = 1, .end = 5 });
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings("\nn=keyword.function\nfo=function\n", rendered);

    try std.testing.expectError(
        error.InvalidRange,
        renderHighlights(zig_highlights, "fn foo() void{}", .{ .start = 0, .end = 16 }),
    );
}

test "visible highlights match uncached queries across clipping, empty results and edits" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), "(function_declaration) @function");
    defer grammar.deinit(gpa);
    var doc = try Document.init("fn f() void {\n    return;\n}\n", gpa);
    defer doc.deinit();
    var syntax = try Syntax.init(&grammar, &doc);
    defer syntax.deinit(gpa);
    var expected: std.ArrayList(Highlight) = .empty;
    defer expected.deinit(gpa);

    const inside: Range = .{ .start = 15, .end = 20 };
    for ([_]Range{
        inside,
        .{ .start = 0, .end = doc.len() },
        .{ .start = doc.len() - 1, .end = doc.len() },
        .{ .start = 0, .end = 0 },
        inside,
    }) |range| {
        try syntax.highlights(gpa, &doc, range, &expected);
        for (0..2) |_| {
            const spans = try syntax.visibleHighlights(gpa, &doc, range);
            try std.testing.expectEqualSlices(Highlight, expected.items, spans);
        }
    }
    try std.testing.expectEqualSlices(Highlight, &.{.{ .range = inside, .id = .function }}, expected.items);

    // An edit outside the visible range can change the enclosing token
    // without shifting a single byte of the viewport.
    const change = (try doc.replace(.{ .start = 0, .end = 2 }, "//")).?;
    try syntax.edit(&doc, &.{change});
    try std.testing.expectEqual(0, (try syntax.visibleHighlights(gpa, &doc, inside)).len);
    try std.testing.expectError(error.InvalidRange, syntax.visibleHighlights(gpa, &doc, .{ .start = 0, .end = doc.len() + 1 }));
}

test "Syntax.visibleHighlights drops the old key before a failed refill" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);
    var doc = try Document.init("const a = 1;\nconst b = 2;\nconst c = 3;\n", gpa);
    defer doc.deinit();
    var failing = std.testing.FailingAllocator.init(gpa, .{});
    const alloc = failing.allocator();
    var syntax = try Syntax.init(&grammar, &doc);
    defer syntax.deinit(alloc);

    const tiny: Range = .{ .start = 0, .end = 5 };
    const all: Range = .{ .start = 0, .end = doc.len() };
    var expected: std.ArrayList(Highlight) = .empty;
    defer expected.deinit(alloc);

    try syntax.highlights(alloc, &doc, tiny, &expected);
    const warmed = try syntax.visibleHighlights(alloc, &doc, tiny);
    try std.testing.expectEqualSlices(Highlight, expected.items, warmed);

    // Fail every allocation and resize while refilling a wider range.
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(error.OutOfMemory, syntax.visibleHighlights(alloc, &doc, all));
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);

    // The failed miss must not leave the old key pointing at a cleared or
    // partial list: both ranges recompute cleanly once memory is back.
    try std.testing.expectEqualSlices(Highlight, expected.items, try syntax.visibleHighlights(alloc, &doc, tiny));
    try syntax.highlights(alloc, &doc, all, &expected);
    try std.testing.expectEqualSlices(Highlight, expected.items, try syntax.visibleHighlights(alloc, &doc, all));
}

test "Syntax matches Lua patterns like Lua" {
    const rendered = try renderHighlights(
        \\((identifier) @function (#lua-match? @function "^[a-z]*o$"))
        \\((identifier) @type (#lua-match? @type "ar"))
    , "const foo = bar;", null);
    defer std.testing.allocator.free(rendered);
    // `[a-z]*` first takes all of "foo", then backs off so `o` can match;
    // the unanchored "ar" matches inside "bar".
    try std.testing.expectEqualStrings("\nfoo=function\nbar=type\n", rendered);
}

test "Grammar rejects predicates and patterns it cannot check" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedPredicate, Grammar.init(gpa, zig_language.tree_sitter(),
        \\((identifier) @variable (#match? @variable "^a"))
    ));
    try std.testing.expectError(error.UnsupportedPattern, Grammar.init(gpa, zig_language.tree_sitter(),
        \\((identifier) @variable (#lua-match? @variable "^%a"))
    ));
}
