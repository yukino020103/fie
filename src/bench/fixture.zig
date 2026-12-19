const std = @import("std");
const ansi = @import("ansi.zig");
const Screen = @import("vt.zig").Screen;

pub const Profile = enum {
    text,
    zig,

    pub fn name(self: Profile) [:0]const u8 {
        return switch (self) {
            .text => "bench.txt",
            .zig => "bench.zig",
        };
    }
};

pub const keys = "abcdefghijklmnopq";
pub const Stage = enum { startup, moved, insert, edit };
const gutter_width = 5;
const cursor_bg: u16 = 153;
const cursor_fg: u16 = 234;

fn expectGutter(screen: *const Screen, y: usize, cursor_line: usize) !void {
    var buf: [16]u8 = undefined;
    const label = if (y == cursor_line)
        try std.fmt.bufPrint(&buf, "{d}", .{y + 1})
    else
        try std.fmt.bufPrint(&buf, "{d}", .{@max(y, cursor_line) - @min(y, cursor_line)});
    if (label.len + 1 > gutter_width) return error.WrongViewport;
    const start = gutter_width - 1 - label.len;
    for (screen.chars[y][0..start]) |ch| if (ch != ' ') return error.WrongViewport;
    if (!std.mem.eql(u8, screen.chars[y][start .. start + label.len], label)) return error.WrongViewport;
    if (screen.chars[y][gutter_width - 1] != ' ') return error.WrongViewport;
}

// 4096 distinct, fixed-width declarations and a final LF. The editor
// reserves four line-number columns and one separator for this document.
pub fn generate(buf: *[65536]u8) void {
    @memcpy(buf[0..16], "const item = 0;\n");
    for (1..4096) |i| {
        _ = std.fmt.bufPrint(buf[16 * i ..][0..16], "const v{x:0>3} = 0;\n", .{i}) catch unreachable;
    }
}

pub fn verify(screen: *const Screen, data: *const [65536]u8, profile: Profile, stage: Stage, count: usize) !void {
    const eql = std.mem.eql;
    const col = if (stage == .startup) 0 else 6 + count;
    const cursor = gutter_width + col;
    const row = screen.chars[0][gutter_width..];
    var buf: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&buf, "const {s}item = 0;", .{keys[0..count]});
    if (!eql(u8, std.mem.trimEnd(u8, row, " "), expected)) return error.WrongText;
    if (std.mem.trimEnd(u8, &screen.chars[39], " ").len != 0) return error.WrongViewport;
    for (0..38) |y| {
        try expectGutter(screen, y, 0);
        if (y == 0) continue;
        const line = std.mem.trimEnd(u8, screen.chars[y][gutter_width..], " ");
        if (!eql(u8, line, data[16 * y ..][0..15])) return error.WrongViewport;
    }
    for (1..40) |y| {
        if (std.mem.indexOfScalar(u16, &screen.bg[y], cursor_bg) != null) return error.WrongCursor;
    }

    if (screen.bg[0][cursor] != cursor_bg or screen.fg[0][cursor] != cursor_fg) return error.WrongCursor;
    for (screen.bg[0], 0..) |bg, x| if (x != cursor and bg == cursor_bg) return error.WrongCursor;
    // Compare the keyword and identifier on an unobscured row, treating the
    // terminal's default white as the same color as explicit white.
    const keyword_fg = screen.fg[1][gutter_width + 1];
    const identifier_fg = screen.fg[1][gutter_width + 6];
    const has_contrast = !ansi.sameColor(keyword_fg, identifier_fg, true);
    if (has_contrast != (profile == .zig)) return error.WrongSyntax;

    const status = &screen.chars[38];
    const mode = if (stage == .startup or stage == .moved) "NORMAL" else "INSERT";
    if (!eql(u8, status[0..6], mode)) return error.WrongMode;
    if (!eql(u8, status[7..16], profile.name())) return error.WrongFilename;
    const info = try std.fmt.bufPrint(&buf, "1 sel  1:{d}  LF", .{col + 1});
    if (!std.mem.endsWith(u8, status, info)) return error.WrongPosition;
    const marker = std.mem.trim(u8, status[16 .. status.len - info.len], " ");
    if (!eql(u8, marker, if (stage == .edit) "[+]" else "")) return error.WrongDirty;
}

fn startupScreen(profile: Profile, data: *const [65536]u8) Screen {
    var screen: Screen = .{};
    for (0..38) |y| {
        const text = if (y == 0) data[0..15] else data[16 * y ..][0..15];
        @memcpy(screen.chars[y][gutter_width..][0..15], text);
        var label_buf: [16]u8 = undefined;
        const label = std.fmt.bufPrint(&label_buf, "{d}", .{if (y == 0) @as(usize, 1) else y}) catch unreachable;
        const start = gutter_width - 1 - label.len;
        @memcpy(screen.chars[y][start .. start + label.len], label);
        @memset(screen.fg[y][gutter_width..][0..15], 153);
    }
    if (profile == .zig) @memset(screen.fg[1][gutter_width..][0..5], 141);
    screen.bg[0][gutter_width] = cursor_bg;
    screen.fg[0][gutter_width] = cursor_fg;

    const status = &screen.chars[38];
    @memcpy(status[0..6], "NORMAL");
    @memcpy(status[7..16], profile.name());
    var info_buf: [32]u8 = undefined;
    const info = std.fmt.bufPrint(&info_buf, "1 sel  1:1  LF", .{}) catch unreachable;
    @memcpy(status[status.len - info.len ..], info);
    return screen;
}

test "verify checks hybrid gutter labels" {
    var data: [65536]u8 = undefined;
    generate(&data);
    for ([_]Profile{ .text, .zig }) |profile| {
        var screen = startupScreen(profile, &data);
        try verify(&screen, &data, profile, .startup, 0);
        screen.chars[5][3] = '9';
        try std.testing.expectError(error.WrongViewport, verify(&screen, &data, profile, .startup, 0));
    }
}

test "verify rejects a cursor painted on the message row" {
    var data: [65536]u8 = undefined;
    generate(&data);
    var screen = startupScreen(.text, &data);
    try verify(&screen, &data, .text, .startup, 0);
    screen.bg[39][20] = cursor_bg;
    try std.testing.expectError(error.WrongCursor, verify(&screen, &data, .text, .startup, 0));
}

test "verify checks actual keyword and identifier contrast" {
    var data: [65536]u8 = undefined;
    generate(&data);
    var zig_screen = startupScreen(.zig, &data);
    try verify(&zig_screen, &data, .zig, .startup, 0);
    zig_screen.fg[1][gutter_width + 6] = zig_screen.fg[1][gutter_width + 1];
    try std.testing.expectError(error.WrongSyntax, verify(&zig_screen, &data, .zig, .startup, 0));

    var plain_screen = startupScreen(.text, &data);
    try verify(&plain_screen, &data, .text, .startup, 0);
    plain_screen.fg[1][gutter_width + 6] = 141;
    try std.testing.expectError(error.WrongSyntax, verify(&plain_screen, &data, .text, .startup, 0));

    // Default white and explicit white are the same visible foreground.
    var default_white = startupScreen(.zig, &data);
    default_white.fg[1][gutter_width + 1] = 231;
    default_white.fg[1][gutter_width + 6] = 256;
    try std.testing.expectError(error.WrongSyntax, verify(&default_white, &data, .zig, .startup, 0));

    var plain_default = startupScreen(.text, &data);
    plain_default.fg[1][gutter_width + 1] = 256;
    plain_default.fg[1][gutter_width + 6] = 231;
    try verify(&plain_default, &data, .text, .startup, 0);
}
