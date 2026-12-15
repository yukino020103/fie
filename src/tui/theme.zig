const std = @import("std");
const fie = @import("fie");
const vaxis = @import("vaxis");
const Rgb = fie.theme.Rgb;
const Role = fie.theme.Role;
const HighlightId = fie.highlight.HighlightId;
const Style = vaxis.Style;

pub const Depth = enum {
    mono,
    ansi,
    indexed,
    rgb,

    pub fn detect(caps: *const vaxis.Vaxis.Capabilities, term: []const u8) Depth {
        if (caps.no_color) return .mono;
        if (caps.rgb or std.mem.endsWith(u8, term, "-direct")) return .rgb;
        if (std.mem.indexOf(u8, term, "256color") != null) return .indexed;
        return .ansi;
    }

    fn color(self: Depth, value: ?Rgb) vaxis.Color {
        const c = value orelse return .default;
        return switch (self) {
            .mono => .default,
            .rgb => .{ .rgb = .{ c.r, c.g, c.b } },
            .ansi => .{ .index = nearest(c, 0, 16) },
            // Slots 0..15 depend on user configuration. Prefer the fixed
            // xterm color cube and grayscale ramp when they are available.
            .indexed => .{ .index = nearest(c, 16, 256) },
        };
    }

    fn convert(self: Depth, source: fie.theme.Style) Style {
        return .{
            .fg = self.color(source.fg),
            .bg = self.color(source.bg),
            .bold = source.bold,
            .italic = source.italic,
            .strikethrough = source.strikethrough,
            .ul_style = switch (source.underline) {
                .none => .off,
                .single => .single,
                .double => .double,
                .curly => .curly,
                .dotted => .dotted,
                .dashed => .dashed,
            },
        };
    }
};

/// Convert once after capability negotiation, never during a frame.
pub const Theme = struct {
    ui: std.enums.EnumArray(Role, Style),
    highlights: std.enums.EnumArray(HighlightId, Style),

    pub fn init(source: *const fie.theme.Theme, depth: Depth) Theme {
        var result: Theme = undefined;
        for (&result.ui.values, &source.ui.values) |*dst, src| dst.* = depth.convert(src);
        for (&result.highlights.values, &source.highlights.values) |*dst, src| dst.* = depth.convert(src);
        if (depth == .mono) {
            result.ui.getPtr(.search_match).bold = true;
            result.ui.getPtr(.picker_active).reverse = true;
            result.ui.getPtr(.picker_match).ul_style = .single;
            result.ui.getPtr(.selection).reverse = true;
            const cursor = result.ui.getPtr(.cursor);
            cursor.reverse = true;
            cursor.bold = true;
            const secondary = result.ui.getPtr(.cursor_secondary);
            secondary.reverse = true;
            secondary.ul_style = .single;
            result.ui.getPtr(.line_number).dim = true;
            result.ui.getPtr(.wrap_indicator).dim = true;
        }
        return result;
    }

    pub fn role(self: *const Theme, id: Role) Style {
        return self.ui.getPtrConst(id).*;
    }
};

/// Decorations override only the colors they supply and add attributes.
pub fn overlay(base: Style, decoration: Style) Style {
    var result = base;
    if (decoration.fg != .default) result.fg = decoration.fg;
    if (decoration.bg != .default) result.bg = decoration.bg;
    if (decoration.ul_style != .off) result.ul_style = decoration.ul_style;
    result.bold = base.bold or decoration.bold;
    result.italic = base.italic or decoration.italic;
    result.strikethrough = base.strikethrough or decoration.strikethrough;
    result.reverse = base.reverse or decoration.reverse;
    // Quantization can collapse a syntax color onto the selection background.
    if (result.fg == .index and result.bg == .index and result.fg.index == result.bg.index) {
        result.fg = .{ .index = if (result.bg.index == 15) 0 else 15 };
    }
    return result;
}

const palette = blk: {
    @setEvalBranchQuota(10000);
    var colors: [256]Rgb = undefined;
    const basic = [_]u24{
        0x000000, 0x800000, 0x008000, 0x808000, 0x000080, 0x800080, 0x008080, 0xc0c0c0,
        0x808080, 0xff0000, 0x00ff00, 0xffff00, 0x0000ff, 0xff00ff, 0x00ffff, 0xffffff,
    };
    for (basic, 0..) |hex, i| colors[i] = fie.theme.rgb(hex);
    const levels = [_]u8{ 0, 95, 135, 175, 215, 255 };
    for (colors[16..232], 0..) |*c, i| {
        c.* = .{ .r = levels[i / 36], .g = levels[i / 6 % 6], .b = levels[i % 6] };
    }
    for (colors[232..], 0..) |*c, i| {
        const gray: u8 = @intCast(8 + 10 * i);
        c.* = .{ .r = gray, .g = gray, .b = gray };
    }
    break :blk colors;
};

fn nearest(value: Rgb, comptime start: usize, comptime end: usize) u8 {
    var best: u8 = start;
    var distance: i32 = std.math.maxInt(i32);
    for (palette[start..end], start..) |c, index| {
        const dr = @as(i32, value.r) - c.r;
        const dg = @as(i32, value.g) - c.g;
        const db = @as(i32, value.b) - c.b;
        const d = dr * dr + dg * dg + db * db;
        if (d < distance) {
            best = @intCast(index);
            distance = d;
            if (d == 0) break;
        }
    }
    return best;
}

test "terminal palettes use true color, fixed cube, grayscale or ANSI after negotiation" {
    const rgb = fie.theme.rgb;
    try std.testing.expectEqual([3]u8{ 0x7a, 0xa2, 0xf7 }, Depth.rgb.color(rgb(0x7aa2f7)).rgb);
    try std.testing.expectEqual(196, Depth.indexed.color(rgb(0xfe0000)).index);
    try std.testing.expectEqual(244, Depth.indexed.color(rgb(0x808080)).index);
    try std.testing.expectEqual(9, Depth.ansi.color(rgb(0xff0000)).index);
    const caps: vaxis.Vaxis.Capabilities = .{ .rgb = true, .no_color = true };
    try std.testing.expectEqual(Depth.mono, Depth.detect(&caps, "xterm-256color"));
    const mono = Theme.init(&fie.theme.night, .mono);
    try std.testing.expect(mono.highlights.get(.comment).italic);
    try std.testing.expect(mono.role(.selection).reverse);
    try std.testing.expect(!mono.role(.status_line).reverse);
    try std.testing.expect(mono.role(.cursor).bold and mono.role(.cursor).reverse);
    try std.testing.expect(mono.role(.cursor_secondary).ul_style != mono.role(.cursor).ul_style);
}
