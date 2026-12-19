const std = @import("std");
const Bench = @import("samples.zig").Bench;
const fie = @import("fie");

const Document = fie.document.Document;
const Range = fie.document.Range;
const Grammar = fie.syntax.Grammar;
const Syntax = fie.syntax.Syntax;
const Highlight = fie.highlight.Highlight;
const HighlightId = fie.highlight.HighlightId;
const zig_language = fie.language.zig;

const line_bytes: usize = 64;
const visible_bytes: usize = 4096;
const doc_sizes = [_]usize{ 64 * 1024, 1024 * 1024 };
const predicate_query = "((comment) @comment.documentation (#lua-match? @comment.documentation \"^//!\"))";
const control_query = "(comment) @comment.documentation";

pub fn run(b: *Bench) !void {
    try benchGrammar(b);

    var grammar = try Grammar.init(b.gpa, zig_language.tree_sitter(), zig_language.highlights);
    defer grammar.deinit(b.gpa);

    for (doc_sizes) |size| {
        try benchFullParse(b, size, &grammar);
        try benchIncremental(b, size, &grammar);
        try benchHighlights(b, size, &grammar);
    }
    try benchPredicates(b);
}

fn benchGrammar(b: *Bench) !void {
    const name = "syntax_grammar_compile";
    const size = zig_language.highlights.len;
    b.metric = name;
    b.size = size;
    const rounds: usize = if (b.quick) 2 else 8;
    const grammars = try b.gpa.alloc(Grammar, rounds);
    defer b.gpa.free(grammars);
    var compiled: usize = 0;
    defer for (grammars[0..compiled]) |*grammar| {
        grammar.deinit(b.gpa);
    };

    const start = b.now();
    for (grammars) |*grammar| {
        grammar.* = try Grammar.init(b.gpa, zig_language.tree_sitter(), zig_language.highlights);
        compiled += 1;
    }
    const ns = b.now() - start;

    for (grammars[0..compiled]) |*grammar| try verifyGrammar(grammar);
    try b.record(name, size, ns, compiled, null, null);
}

fn verifyGrammar(grammar: *const Grammar) !void {
    const captures: usize = @intCast(grammar.query.captureCount());
    if (captures < 10 or grammar.capture_ids.len != captures) return error.InvalidGrammarCaptures;
    const patterns: usize = @intCast(grammar.query.patternCount());
    if (patterns < 10 or grammar.predicates.len != patterns) return error.InvalidGrammarPatterns;

    var mapped: usize = 0;
    var has_keyword = false;
    var has_type = false;
    for (grammar.capture_ids) |maybe_id| {
        const id = maybe_id orelse continue;
        mapped += 1;
        if (id == HighlightId.keyword) has_keyword = true;
        if (id == HighlightId.type) has_type = true;
    }
    if (mapped == 0 or !has_keyword or !has_type) return error.InvalidGrammarCaptureIds;
}

fn buildFixture(allocator: std.mem.Allocator, size: usize) ![]u8 {
    if (size == 0 or size % line_bytes != 0) return error.InvalidFixtureSize;
    const text = try allocator.alloc(u8, size);
    errdefer allocator.free(text);
    const lines = size / line_bytes;
    for (0..lines) |index| {
        const line = text[index * line_bytes ..][0..line_bytes];
        const written = std.fmt.bufPrint(line[0 .. line_bytes - 1], "const item_{d:0>5} = {d};", .{ index, index }) catch return error.FixtureLineTooLong;
        @memset(line[written.len .. line_bytes - 1], ' ');
        line[line_bytes - 1] = '\n';
    }
    return text;
}

fn buildCommentFixture(allocator: std.mem.Allocator, size: usize) ![]u8 {
    if (size < 4) return error.InvalidFixtureSize;
    const text = try allocator.alloc(u8, size);
    errdefer allocator.free(text);
    @memset(text, 'x');
    @memcpy(text[0..3], "//!");
    text[size - 1] = '\n';
    return text;
}

fn verifyTree(syntax: *const Syntax, doc: *const Document) !void {
    if (syntax.version != doc.version) return error.TreeVersionMismatch;
    const root = syntax.tree.rootNode();
    if (root.startByte() != 0) return error.TreeStartMismatch;
    if (root.endByte() != @as(u32, @intCast(doc.len()))) return error.TreeLengthMismatch;
    if (root.hasError()) return error.TreeParseError;
}

fn checkSpans(spans: []const Highlight, range: Range) !void {
    if (spans.len == 0) return error.NoHighlights;
    for (spans, 0..) |span, index| {
        if (span.range.start < range.start or span.range.end > range.end or span.range.start >= span.range.end)
            return error.HighlightOutOfRange;
        if (index > 0) {
            const previous = spans[index - 1];
            if (span.range.start < previous.range.end) return error.HighlightOverlap;
            if (span.range.start == previous.range.end and span.id == previous.id) return error.HighlightNotMerged;
        }
    }
}

fn hasRangeId(spans: []const Highlight, range: Range, id: HighlightId) bool {
    for (spans) |span| {
        if (span.id == id and span.range.start == range.start and span.range.end == range.end) return true;
    }
    return false;
}

fn checkFirstLine(spans: []const Highlight) !void {
    if (!hasRangeId(spans, .{ .start = 0, .end = 5 }, HighlightId.keyword)) return error.MissingKeyword;
    if (!hasRangeId(spans, .{ .start = 6, .end = 16 }, HighlightId.variable)) return error.MissingVariable;
    if (!hasRangeId(spans, .{ .start = 17, .end = 18 }, HighlightId.operator)) return error.MissingOperator;
    if (!hasRangeId(spans, .{ .start = 19, .end = 20 }, HighlightId.number)) return error.MissingNumber;
    if (!hasRangeId(spans, .{ .start = 20, .end = 21 }, HighlightId.@"punctuation.delimiter"))
        return error.MissingDelimiter;
}

fn benchFullParse(b: *Bench, size: usize, grammar: *const Grammar) !void {
    const name = "syntax_full_parse";
    b.metric = name;
    b.size = size;
    const text = try buildFixture(b.gpa, size);
    defer b.gpa.free(text);
    var doc = try Document.init(text, b.gpa);
    defer doc.deinit();

    const rounds: usize = if (b.quick) 1 else if (size <= 64 * 1024) 4 else 2;
    const syntaxes = try b.gpa.alloc(Syntax, rounds);
    defer b.gpa.free(syntaxes);
    var parsed: usize = 0;
    defer for (syntaxes[0..parsed]) |*syntax| {
        syntax.deinit(b.gpa);
    };

    const start = b.now();
    for (syntaxes) |*syntax| {
        syntax.* = try Syntax.init(grammar, &doc);
        parsed += 1;
    }
    const ns = b.now() - start;

    for (syntaxes[0..parsed]) |*syntax| try verifyTree(syntax, &doc);

    const range = Range{ .start = 0, .end = @min(visible_bytes, doc.len()) };
    var spans: std.ArrayList(Highlight) = .empty;
    defer spans.deinit(b.gpa);
    try syntaxes[0].highlights(b.gpa, &doc, range, &spans);
    try checkSpans(spans.items, range);
    try checkFirstLine(spans.items);
    std.mem.doNotOptimizeAway(spans.items);

    try b.record(name, size, ns, parsed, null, null);
}

fn benchIncremental(b: *Bench, size: usize, grammar: *const Grammar) !void {
    const name = "syntax_incremental_parse";
    b.metric = name;
    b.size = size;
    const text = try buildFixture(b.gpa, size);
    defer b.gpa.free(text);
    var doc = try Document.init(text, b.gpa);
    defer doc.deinit();
    var syntax = try Syntax.init(grammar, &doc);
    defer syntax.deinit(b.gpa);

    const lines = size / line_bytes;
    const line_start = (lines / 2) * line_bytes;
    const insert_at = line_start + 5;
    const base_rounds: usize = if (size <= 64 * 1024) 16 else 8;
    const rounds: usize = if (b.quick) @max(base_rounds / 4, 2) else base_rounds;

    var total_ns: u64 = 0;
    for (0..rounds) |step| {
        const spaced = step % 2 == 0;
        const change = if (spaced)
            (try doc.insert(insert_at, " ")).?
        else
            (try doc.delete(.{ .start = insert_at, .end = insert_at + 1 })).?;
        const start = b.now();
        try syntax.edit(&doc, &.{change});
        total_ns += b.now() - start;

        try verifyTree(&syntax, &doc);
        if (doc.len() != size + @as(usize, if (spaced) 1 else 0)) return error.DocumentLengthMismatch;
    }

    const final_spaced = rounds % 2 == 1;
    const line_range = Range{
        .start = line_start,
        .end = line_start + line_bytes + @as(usize, if (final_spaced) 1 else 0),
    };
    var spans: std.ArrayList(Highlight) = .empty;
    defer spans.deinit(b.gpa);
    try syntax.highlights(b.gpa, &doc, line_range, &spans);
    try checkSpans(spans.items, line_range);
    if (!hasRangeId(spans.items, .{ .start = line_start, .end = line_start + 5 }, HighlightId.keyword))
        return error.IncrementalKeywordMissing;
    const name_start = line_start + 6 + @as(usize, if (final_spaced) 1 else 0);
    if (!hasRangeId(spans.items, .{ .start = name_start, .end = name_start + 10 }, HighlightId.variable))
        return error.IncrementalIdentifierMissing;
    std.mem.doNotOptimizeAway(spans.items);

    try b.record(name, size, total_ns, rounds, null, null);
}

fn benchHighlights(b: *Bench, size: usize, grammar: *const Grammar) !void {
    const name = "syntax_visible_highlights";
    b.metric = name;
    b.size = size;
    const text = try buildFixture(b.gpa, size);
    defer b.gpa.free(text);
    var doc = try Document.init(text, b.gpa);
    defer doc.deinit();
    var syntax = try Syntax.init(grammar, &doc);
    defer syntax.deinit(b.gpa);

    const range = Range{ .start = 0, .end = @min(visible_bytes, doc.len()) };
    var spans: std.ArrayList(Highlight) = .empty;
    defer spans.deinit(b.gpa);

    const rounds: usize = if (b.quick) 8 else 32;
    const start = b.now();
    for (0..rounds) |_| try syntax.highlights(b.gpa, &doc, range, &spans);
    const ns = b.now() - start;

    if (spans.items.len < 64) return error.TooFewHighlights;
    try checkSpans(spans.items, range);
    try checkFirstLine(spans.items);
    std.mem.doNotOptimizeAway(spans.items);
    try b.record(name, size, ns, rounds, null, null);
}

fn benchPredicates(b: *Bench) !void {
    const copy_name = "syntax_predicate_copy";
    const control_name = "syntax_predicate_control";
    b.metric = copy_name;
    b.size = doc_sizes[0];
    var with_predicate_grammar = try Grammar.init(b.gpa, zig_language.tree_sitter(), predicate_query);
    defer with_predicate_grammar.deinit(b.gpa);
    var control_grammar = try Grammar.init(b.gpa, zig_language.tree_sitter(), control_query);
    defer control_grammar.deinit(b.gpa);

    for (doc_sizes) |size| {
        b.metric = copy_name;
        b.size = size;
        const text = try buildCommentFixture(b.gpa, size);
        defer b.gpa.free(text);
        var doc = try Document.init(text, b.gpa);
        defer doc.deinit();
        var with_syntax = try Syntax.init(&with_predicate_grammar, &doc);
        defer with_syntax.deinit(b.gpa);
        var control_syntax = try Syntax.init(&control_grammar, &doc);
        defer control_syntax.deinit(b.gpa);
        try verifyTree(&with_syntax, &doc);
        try verifyTree(&control_syntax, &doc);

        const range = Range{ .start = 0, .end = doc.len() };
        var with_spans: std.ArrayList(Highlight) = .empty;
        defer with_spans.deinit(b.gpa);
        var control_spans: std.ArrayList(Highlight) = .empty;
        defer control_spans.deinit(b.gpa);

        const rounds: usize = if (b.quick) 8 else 32;
        const with_ns = try measureHighlights(b, &with_syntax, &doc, range, &with_spans, rounds);
        b.metric = control_name;
        const control_ns = try measureHighlights(b, &control_syntax, &doc, range, &control_spans, rounds);

        b.metric = copy_name;
        try checkSpans(with_spans.items, range);
        b.metric = control_name;
        try checkSpans(control_spans.items, range);
        if (with_spans.items.len != 1 or control_spans.items.len != 1) return error.PredicateSpanCount;
        const with_span = with_spans.items[0];
        const control_span = control_spans.items[0];
        if (with_span.range.start != control_span.range.start or
            with_span.range.end != control_span.range.end or
            with_span.id != control_span.id) return error.PredicateControlMismatch;
        if (with_span.id != HighlightId.@"comment.documentation") return error.PredicateSpanId;
        if (with_span.range.start != 0 or with_span.range.end != size - 1) return error.PredicateSpanRange;
        const span_len = with_span.range.end - with_span.range.start;
        if (doc.rope.chunkAt(with_span.range.start).len >= span_len) return error.PredicateSpanNotCrossingChunks;
        std.mem.doNotOptimizeAway(with_spans.items);
        std.mem.doNotOptimizeAway(control_spans.items);

        b.metric = copy_name;
        try b.record(copy_name, size, with_ns, rounds, null, null);
        b.metric = control_name;
        try b.record(control_name, size, control_ns, rounds, null, null);
    }
}

fn measureHighlights(
    b: *Bench,
    syntax: *Syntax,
    doc: *const Document,
    range: Range,
    spans: *std.ArrayList(Highlight),
    rounds: usize,
) !u64 {
    const start = b.now();
    for (0..rounds) |_| try syntax.highlights(b.gpa, doc, range, spans);
    const stop = b.now();
    if (stop < start) return error.ClockWentBackwards;
    return stop - start;
}
