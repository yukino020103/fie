const std = @import("std");
const Io = std.Io;
const ts = @import("tree-sitter");

extern fn tree_sitter_zig() callconv(.c) *ts.Language;
const source_code =
    \\ const std = @import("std");
    \\ pub fn clamp(x: i32, max: i32) i32 {
    \\    if (x > max) return max;
    \\    return x;
    \\}
;

const fie = @import("fie");

test {
    _ = @import("tui/terminal.zig");
}

pub fn main(init: std.process.Init) !void {
    const language = tree_sitter_zig();
    defer language.destroy();

    const parser = ts.Parser.create();
    defer parser.destroy();
    try parser.setLanguage(language);

    const tree = parser.parseString(source_code, null) orelse return error.ParseFailed;
    defer tree.destroy();

    const root_node = tree.rootNode();

    std.debug.print("=== 1. Source Code ===\n{s}\n\n", .{source_code});

    const sexp = try root_node.toSexp(init.gpa);
    defer init.gpa.free(sexp);
    std.debug.print("=== 2. S-Expression Tree ===\n{s}\n\n", .{sexp});

    std.debug.print("=== 3. Concrete Syntax Tree Walk ===\n", .{});
    walkTree(root_node, source_code, 0);

    std.debug.print("\n=== 4. Query Captures ===\n", .{});
    const query_source =
        \\(function_declaration
        \\  name: (identifier) @fn_name
        \\  (parameters
        \\    (parameter
        \\      name: (identifier) @param_name
        \\      type: (builtin_type) @param_type)
        \\    (parameter
        \\      name: (identifier) @param_name
        \\      type: (builtin_type) @param_type)
        \\ ))
        \\(binary_expression
        \\  left: (identifier) @lhs
        \\  right: (identifier) @rhs)
    ;
    var error_offset: u32 = 0;
    const query = try ts.Query.create(language, query_source, &error_offset);
    defer query.destroy();

    const cursor = ts.QueryCursor.create();
    defer cursor.destroy();
    cursor.exec(query, root_node);

    while (cursor.nextMatch()) |match| {
        for (match.captures) |capture| {
            const capture_name = query.captureNameForId(capture.index).?;
            const start = capture.node.startByte();
            const end = capture.node.endByte();
            std.debug.print(" @{s:<10} -> \"{s}\"\n", .{
                capture_name,
                source_code[start..end],
            });
        }
    }
}

fn walkTree(node: ts.Node, source: []const u8, depth: usize) void {
    for (0..depth) |_| std.debug.print("  ", .{});

    const start_byte = node.startByte();
    const end_byte = node.endByte();
    const start_pt = node.startPoint();
    const end_pt = node.endPoint();
    const child_count = node.childCount();

    if (child_count == 0) {
        std.debug.print("{s} [{d}:{d}-{d}:{d}] -> \"{s}\"\n", .{
            node.kind(),
            start_pt.row,
            start_pt.column,
            end_pt.row,
            end_pt.column,
            source[start_byte..end_byte],
        });
    } else {
        std.debug.print("{s} [{d}:{d}-{d}:{d}]\n", .{
            node.kind(),
            start_pt.row,
            start_pt.column,
            end_pt.row,
            end_pt.column,
        });
    }

    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        if (node.child(i)) |child| {
            walkTree(child, source, depth + 1);
        }
    }
}

test "simple test" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList(i32) = .empty;
    defer list.deinit(gpa); // Try commenting this out and see if zig detects the memory leak!
    try list.append(gpa, 42);
    try std.testing.expectEqual(@as(i32, 42), list.pop());
}

test "fuzz example" {
    try std.testing.fuzz({}, testOne, .{});
}

fn testOne(context: void, smith: *std.testing.Smith) !void {
    _ = context;
    // Try command `zig build test --fuzz -Doptimize=ReleaseFast` to see if it manages to fail this test case!

    const gpa = std.testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    while (!smith.eos()) switch (smith.value(enum { add_data, dup_data })) {
        .add_data => {
            const slice = try list.addManyAsSlice(gpa, smith.value(u4));
            smith.bytes(slice);
        },
        .dup_data => {
            if (list.items.len == 0) continue;
            if (list.items.len > std.math.maxInt(u32)) return error.SkipZigTest;
            const len = smith.valueRangeAtMost(u32, 1, @min(32, list.items.len));
            const off = smith.valueRangeAtMost(u32, 0, @intCast(list.items.len - len));
            try list.appendSlice(gpa, list.items[off..][0..len]);
            try std.testing.expectEqualSlices(
                u8,
                list.items[off..][0..len],
                list.items[list.items.len - len ..],
            );
        },
    };
}
