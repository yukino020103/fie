const std = @import("std");
const ts = @import("tree-sitter");
const Allocator = std.mem.Allocator;
const Grammar = @import("syntax.zig").Grammar;

/// A language fie bundles: the file extensions that mark its files, and its
/// Tree-sitter language and highlight query.
pub const Language = struct {
    name: []const u8,
    /// Without the dot, compared exactly.
    extensions: []const []const u8,
    tree_sitter: *const fn () callconv(.c) *const ts.Language,
    highlights: []const u8,
};

extern fn tree_sitter_zig() callconv(.c) *const ts.Language;

/// Zig, whose files Helix also marks with `zon`. The grammar parses a ZON
/// file with an error, so its highlighting is approximate.
pub const zig: Language = .{
    .name = "zig",
    .extensions = &.{ "zig", "zon" },
    .tree_sitter = &tree_sitter_zig,
    .highlights = @embedFile("zig_highlights"),
};

/// The other grammars export tree_sitter_<name> and use fie's queries.
fn languageSpec(comptime name: []const u8, extensions: []const []const u8) Language {
    return .{
        .name = name,
        .extensions = extensions,
        .tree_sitter = @extern(*const fn () callconv(.c) *const ts.Language, .{ .name = "tree_sitter_" ++ name }),
        .highlights = @embedFile("queries/" ++ name ++ ".scm"),
    };
}

/// The languages compiled into fie.
pub const bundled = [_]Language{
    zig,
    languageSpec("markdown", &.{ "md", "markdown" }),
    languageSpec("yaml", &.{ "yaml", "yml" }),
    languageSpec("json", &.{"json"}),
    languageSpec("latex", &.{ "tex", "latex", "sty", "cls" }),
    languageSpec("toml", &.{"toml"}),
    languageSpec("c", &.{ "c", "h" }),
    languageSpec("python", &.{ "py", "pyi" }),
    languageSpec("julia", &.{"jl"}),
    languageSpec("fish", &.{"fish"}),
    languageSpec("bash", &.{ "bash", "sh" }),
    languageSpec("typst", &.{"typ"}),
};

/// The language of the file at `path`, by the extension after the last dot
/// of its name, compared exactly; null for none. A name whose only dot
/// starts it, such as `.zig`, has no extension.
pub fn forPath(path: []const u8) ?*const Language {
    const extension = std.fs.path.extension(path);
    if (extension.len < 2) return null;
    for (&bundled) |*language| {
        for (language.extensions) |each| {
            if (std.mem.eql(u8, each, extension[1..])) return language;
        }
    }
    return null;
}

/// The grammars of the bundled languages, each compiled on first use and
/// kept until `deinit`. Each is allocated on its own, so a grammar stays
/// where it is while buffers borrow it.
pub const Languages = struct {
    gpa: Allocator,
    grammars: [bundled.len]?*Grammar = @splat(null),

    pub fn init(gpa: Allocator) Languages {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Languages) void {
        for (self.grammars) |maybe| if (maybe) |compiled| {
            compiled.deinit(self.gpa);
            self.gpa.destroy(compiled);
        };
        self.* = undefined;
    }

    /// The grammar of `language`, one of `bundled`, compiled on its first
    /// use. A failed compilation keeps nothing.
    pub fn grammar(self: *Languages, language: *const Language) !*const Grammar {
        const index = for (&bundled, 0..) |*each, at| {
            if (each == language) break at;
        } else unreachable;
        if (self.grammars[index]) |compiled| return compiled;
        const compiled = try self.gpa.create(Grammar);
        errdefer self.gpa.destroy(compiled);
        compiled.* = try Grammar.init(self.gpa, language.tree_sitter(), language.highlights);
        self.grammars[index] = compiled;
        return compiled;
    }

    /// The grammar of the file at `path`'s language; null for a file with
    /// none.
    pub fn grammarFor(self: *Languages, path: []const u8) !?*const Grammar {
        return try self.grammar(forPath(path) orelse return null);
    }
};

test "a file's language goes by its extension" {
    try std.testing.expectEqual(&bundled[0], forPath("src/main.zig").?);
    try std.testing.expectEqual(&bundled[0], forPath("build.zig.zon").?);
    try std.testing.expectEqual(&bundled[0], forPath("a.tar.zig").?);
    try std.testing.expectEqual(forPath("README.md").?, forPath("notes.markdown").?);
    try std.testing.expectEqual(null, forPath("notes.txt"));
    try std.testing.expectEqual(null, forPath("Makefile"));
    try std.testing.expectEqual(null, forPath(".zig"));
    try std.testing.expectEqual(null, forPath("MAIN.ZIG"));
    try std.testing.expectEqual(null, forPath("zig."));
}

test "a grammar is compiled once and shared" {
    var languages: Languages = .init(std.testing.allocator);
    defer languages.deinit();
    const first = (try languages.grammarFor("a.zig")).?;
    try std.testing.expectEqual(first, (try languages.grammarFor("b.zon")).?);
    try std.testing.expectEqual(null, try languages.grammarFor("notes.txt"));
}

test "a grammar that fails to compile is not kept" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn compile(gpa: Allocator) !void {
            var languages: Languages = .init(gpa);
            defer languages.deinit();
            _ = languages.grammarFor("a.zig") catch |err| {
                try std.testing.expectEqual(null, languages.grammars[0]);
                return err;
            };
        }
    }.compile, .{});
}
