const std = @import("std");
const HighlightId = @import("highlight.zig").HighlightId;

pub const Rgb = struct { r: u8, g: u8, b: u8 };

pub fn rgb(hex: u24) Rgb {
    return .{ .r = @intCast(hex >> 16), .g = @truncate(hex >> 8), .b = @truncate(hex) };
}

pub const Underline = enum { none, single, double, curly, dotted, dashed };

pub const Style = struct {
    fg: ?Rgb = null,
    bg: ?Rgb = null,
    bold: bool = false,
    italic: bool = false,
    underline: Underline = .none,
    strikethrough: bool = false,

    fn withDefaults(self: Style, text: Style) Style {
        var result = self;
        result.fg = self.fg orelse text.fg;
        result.bg = self.bg orelse text.bg;
        return result;
    }
};

pub const Role = enum {
    text,
    line_number,
    line_number_active,
    wrap_indicator,
    focused_line,
    search_match,
    selection,
    cursor,
    cursor_secondary,
    status_line,
    mode_normal,
    mode_insert,
    mode_select,
    modified,
    command_line,
    error_message,
    picker_active,
    picker_match,
};

pub const Theme = struct {
    pub const Ui = std.enums.EnumArray(Role, Style);
    pub const Rule = struct { HighlightId, Style };

    ui: Ui,
    highlights: std.enums.EnumArray(HighlightId, Style),

    /// Choose the nearest explicitly defined style as a whole. Only missing
    /// colors fall back to the base text, then to the frontend's defaults.
    pub fn init(ui: Ui, rules: []const Rule) Theme {
        var defined = std.enums.EnumArray(HighlightId, ?Style).initFill(null);
        for (rules) |rule| defined.set(rule[0], rule[1]);
        const text = ui.get(.text);
        var theme: Theme = .{ .ui = ui, .highlights = .initUndefined() };
        for (std.enums.values(HighlightId)) |id| {
            var ancestor: ?HighlightId = id;
            const style = while (ancestor) |key| : (ancestor = key.parent()) {
                if (defined.get(key)) |style| break style;
            } else text;
            theme.highlights.set(id, style.withDefaults(text));
        }
        for (std.enums.values(Role)) |role| switch (role) {
            // Decorations leave unspecified colors on the underlying glyph.
            .focused_line, .search_match, .selection, .cursor, .cursor_secondary => {},
            else => theme.ui.set(role, ui.get(role).withDefaults(text)),
        };
        return theme;
    }
};

/// Tokyo Night's Night palette. Leave the base background unset to keep
/// the frontend's own background, including behind the status line.
pub fn tokyoNight(comptime solid_background: bool) Theme {
    @setEvalBranchQuota(1_000_000);
    const bg = rgb(0x1a1b26);
    const fg = rgb(0xc0caf5);
    const muted = rgb(0x565f89);
    const blue = rgb(0x7aa2f7);
    const aqua = rgb(0x2ac3de);
    const cyan = rgb(0x7dcfff);
    const green = rgb(0x9ece6a);
    const magenta = rgb(0xbb9af7);
    const orange = rgb(0xff9e64);
    const yellow = rgb(0xe0af68);
    const red = rgb(0xf7768e);
    return Theme.init(.init(.{
        .text = .{ .fg = fg, .bg = if (solid_background) bg else null },
        .line_number = .{ .fg = muted },
        .line_number_active = .{ .fg = orange, .bold = true },
        .wrap_indicator = .{ .fg = muted },
        .focused_line = .{ .underline = .single },
        .search_match = .{ .fg = rgb(0xffe5a3), .bg = rgb(0x584522) },
        .selection = .{ .bg = rgb(0x33467c) },
        .cursor = .{ .fg = bg, .bg = fg },
        .cursor_secondary = .{ .fg = bg, .bg = cyan },
        .status_line = .{ .fg = rgb(0xa9b1d6) },
        .mode_normal = .{ .fg = blue, .bold = true },
        .mode_insert = .{ .fg = green, .bold = true },
        .mode_select = .{ .fg = magenta, .bold = true },
        .modified = .{ .fg = yellow },
        .command_line = .{ .fg = fg },
        .error_message = .{ .fg = red, .bold = true },
        .picker_active = .{ .fg = fg, .bg = rgb(0x283457) },
        .picker_match = .{ .fg = cyan, .bold = true },
    }), &.{
        .{ .keyword, .{ .fg = magenta } },
        .{ .function, .{ .fg = blue } },
        .{ .@"function.builtin", .{ .fg = cyan } },
        .{ .type, .{ .fg = aqua } },
        .{ .constructor, .{ .fg = aqua } },
        .{ .module, .{ .fg = cyan } },
        .{ .@"variable.parameter", .{ .fg = yellow } },
        .{ .@"variable.member", .{ .fg = rgb(0x73daca) } },
        .{ .@"variable.builtin", .{ .fg = red } },
        .{ .string, .{ .fg = green } },
        .{ .@"string.escape", .{ .fg = orange } },
        .{ .character, .{ .fg = green } },
        .{ .constant, .{ .fg = orange } },
        .{ .number, .{ .fg = orange } },
        .{ .boolean, .{ .fg = orange } },
        .{ .operator, .{ .fg = rgb(0x89ddff) } },
        .{ .label, .{ .fg = blue } },
        .{ .comment, .{ .fg = muted, .italic = true } },
        .{ .property, .{ .fg = blue } },
        .{ .attribute, .{ .fg = yellow } },
        .{ .tag, .{ .fg = magenta } },
        .{ .@"punctuation.special", .{ .fg = cyan } },
        .{ .@"markup.heading", .{ .fg = blue, .bold = true } },
        .{ .@"markup.quote", .{ .fg = muted, .italic = true } },
        .{ .@"markup.list", .{ .fg = cyan } },
        .{ .@"markup.link", .{ .fg = aqua, .underline = .single } },
        .{ .@"markup.raw", .{ .fg = green } },
        .{ .@"markup.math", .{ .fg = orange } },
        .{ .@"markup.strong", .{ .bold = true } },
        .{ .@"markup.italic", .{ .italic = true } },
    });
}

pub const night = tokyoNight(false);

test "nearest ancestor supplies a whole style, not its parent's modifiers or colors" {
    var ui = Theme.Ui.initFill(.{});
    const text: Style = .{ .fg = rgb(0xabcdef), .bg = rgb(0x123456) };
    ui.set(.text, text);
    const theme = Theme.init(ui, &.{
        .{ .function, .{ .fg = rgb(0x123), .italic = true } },
        .{ .@"function.method", .{ .bold = true } },
    });
    try std.testing.expectEqual(Style{ .fg = text.fg, .bg = text.bg, .bold = true }, theme.highlights.get(.@"function.method.call"));
    try std.testing.expect(theme.highlights.get(.@"function.call").italic);
    try std.testing.expectEqual(text, theme.highlights.get(.variable));
    try std.testing.expectEqual(Style{}, theme.ui.get(.selection));
}

test "solid and inherited backgrounds cover syntax and status but not overlay defaults" {
    const solid = comptime tokyoNight(true);
    try std.testing.expectEqual(@as(?Rgb, null), night.ui.get(.status_line).bg);
    try std.testing.expectEqual(@as(?Rgb, null), night.highlights.get(.@"keyword.return").bg);
    try std.testing.expectEqual(rgb(0x1a1b26), solid.ui.get(.status_line).bg.?);
    try std.testing.expectEqual(rgb(0x1a1b26), solid.highlights.get(.@"keyword.return").bg.?);
    try std.testing.expectEqual(@as(?Rgb, null), solid.ui.get(.selection).fg);
}
