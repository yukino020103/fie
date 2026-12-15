const std = @import("std");
const BufferId = @import("editor.zig").BufferId;

pub const Target = union(enum) {
    current,
    alternate,
    number: BufferId,
};

pub const Command = union(enum) {
    empty,
    open: []const u8,
    new,
    list,
    next,
    previous,
    focus: Target,
    close: struct { target: Target, force: bool },
    write: struct { path: ?[]const u8, quit: bool },
    write_all: struct { quit: bool },
    quit: struct { force: bool },
};

/// Parse the text after `:`. Paths borrow the input and keep all bytes
/// after the separator, with no quoting, expansion or shell evaluation.
pub fn parse(text: []const u8) !Command {
    const split = std.mem.findAny(u8, text, " \t") orelse text.len;
    const name = text[0..split];
    const arg = std.mem.trimStart(u8, text[split..], " \t");
    const is = std.mem.eql;
    if (is(u8, name, "e") or is(u8, name, "w") or is(u8, name, "wq")) {
        if (std.mem.findAny(u8, arg, "\x00\r\n") != null) return error.BadPathName;
        if (name[0] == 'e') return if (arg.len == 0) error.MissingFilename else .{ .open = arg };
        return .{ .write = .{ .path = if (arg.len == 0) null else arg, .quit = name.len == 2 } };
    }
    if (is(u8, name, "b")) return .{ .focus = try target(arg) };
    if (is(u8, name, "bc") or is(u8, name, "bc!")) return .{ .close = .{
        .target = if (arg.len == 0) .current else try target(arg),
        .force = name.len == 3,
    } };
    const command: Command = if (name.len == 0) .empty else if (is(u8, name, "new"))
        .new
    else if (is(u8, name, "ls"))
        .list
    else if (is(u8, name, "bn"))
        .next
    else if (is(u8, name, "bp"))
        .previous
    else if (is(u8, name, "b#"))
        .{ .focus = .alternate }
    else if (is(u8, name, "bc#") or is(u8, name, "bc!#"))
        .{ .close = .{ .target = .alternate, .force = name.len == 4 } }
    else if (is(u8, name, "wa") or is(u8, name, "wqa"))
        .{ .write_all = .{ .quit = name.len == 3 } }
    else if (is(u8, name, "q") or is(u8, name, "q!"))
        .{ .quit = .{ .force = name.len == 2 } }
    else
        return error.UnknownCommand;
    if (arg.len != 0) return error.UnexpectedArgument;
    return command;
}

fn target(arg: []const u8) !Target {
    const value = std.mem.trimEnd(u8, arg, " \t");
    if (std.mem.eql(u8, value, "#")) return .alternate;
    if (value.len == 0) return error.MissingBufferNumber;
    for (value) |c| if (!std.ascii.isDigit(c)) return error.InvalidBufferNumber;
    const number = std.fmt.parseInt(u32, value, 10) catch return error.InvalidBufferNumber;
    if (number == 0) return error.InvalidBufferNumber;
    return .{ .number = @fromBackingInt(number) };
}

test "a filename is one literal argument; ids and no-argument commands are strict" {
    try std.testing.expectEqualStrings("日 notes #2.tex", (try parse("e  日 notes #2.tex")).open);
    try std.testing.expectEqualStrings("a b ", (try parse("wq a b ")).write.path.?);
    try std.testing.expectError(error.MissingFilename, parse("e "));
    try std.testing.expectError(error.BadPathName, parse("e a\nb"));
    try std.testing.expectError(error.UnexpectedArgument, parse("bn foo"));
    try std.testing.expectError(error.UnexpectedArgument, parse("q! 2"));
    try std.testing.expectError(error.MissingBufferNumber, parse("b"));
    for ([_][]const u8{ "b 0", "b -1", "bc 1 2", "bc! abc", "bc 4294967296", "bc! #3" }) |cmd| {
        try std.testing.expectError(error.InvalidBufferNumber, parse(cmd));
    }
    try std.testing.expectEqual((try parse("bc #")).close, (try parse("bc#")).close);
    try std.testing.expectEqual((try parse("bc! #")).close, (try parse("bc!#")).close);
}
