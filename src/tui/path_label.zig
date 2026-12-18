const std = @import("std");
const Allocator = std.mem.Allocator;
const width = @import("fie").width;

/// Display encoding for filesystem paths:
/// - literal backslash is escaped as `\\`
/// - control and non-printable scalars use `\xHH` or `\u{HHH}`
/// - invalid UTF-8 bytes use `\xHH`
/// - ordinary Unicode passes through unchanged
///
/// The escapes are unambiguous because every backslash that begins an escape
/// is distinct from a literal backslash in the raw path. Raw paths stay
/// untouched for filesystem operations; this is only for terminal output.
pub fn needsEscape(raw: []const u8) bool {
    const view = std.unicode.Utf8View.init(raw) catch return true;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp == '\\' or nonPrintable(cp)) return true;
    }
    return false;
}

/// Return `raw` itself when it is already a safe label, otherwise allocate an
/// escaped copy from `allocator`. The returned slice may borrow `raw`.
pub fn escaped(allocator: Allocator, raw: []const u8) ![]const u8 {
    if (!needsEscape(raw)) return raw;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendEncoded(&out, allocator, raw);
    return out.toOwnedSlice(allocator);
}

/// Append the escaped display label for `raw` to `out`.
pub fn append(out: *std.ArrayList(u8), allocator: Allocator, raw: []const u8) !void {
    if (!needsEscape(raw)) return out.appendSlice(allocator, raw);
    return appendEncoded(out, allocator, raw);
}

fn appendEncoded(out: *std.ArrayList(u8), allocator: Allocator, raw: []const u8) !void {
    try out.ensureUnusedCapacity(allocator, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        const byte = raw[i];
        if (byte == '\\') {
            try out.appendSlice(allocator, "\\\\");
            i += 1;
            continue;
        }
        if (byte < 0x80) {
            if (nonPrintable(byte)) {
                try appendByteEscape(out, allocator, byte);
            } else {
                try out.append(allocator, byte);
            }
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(byte) catch {
            try appendByteEscape(out, allocator, byte);
            i += 1;
            continue;
        };
        if (i + len > raw.len) {
            try appendByteEscape(out, allocator, byte);
            i += 1;
            continue;
        }
        const sequence = raw[i..][0..len];
        const cp = std.unicode.utf8Decode(sequence) catch {
            try appendByteEscape(out, allocator, byte);
            i += 1;
            continue;
        };
        if (nonPrintable(cp)) {
            try out.print(allocator, "\\u{{{x}}}", .{cp});
        } else {
            try out.appendSlice(allocator, sequence);
        }
        i += len;
    }
}

fn hexDigit(n: u8) u8 {
    return "0123456789abcdef"[n];
}

fn appendByteEscape(out: *std.ArrayList(u8), allocator: Allocator, byte: u8) !void {
    try out.appendSlice(allocator, &.{ '\\', 'x', hexDigit(byte >> 4), hexDigit(byte & 0xf) });
}

fn nonPrintable(cp: u21) bool {
    // UI labels skip zero-width code points. Escape them rather than
    // making two different filenames display identically.
    return cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or cp == 0x2028 or cp == 0x2029 or
        (cp >= 0x80 and width.codePointWidth(cp) == 0);
}

const testing = std.testing;

test "literal backslashes, escapes, controls and invalid bytes are unambiguous" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    try testing.expectEqualStrings("src/日 λ.zig", try escaped(gpa, "src/日 λ.zig"));
    try testing.expectEqualStrings("a\\\\nb", try escaped(gpa, "a\\nb"));
    try testing.expectEqualStrings("a\\x0ab", try escaped(gpa, "a\nb"));
    try testing.expectEqualStrings("a\\\\x0ab", try escaped(gpa, "a\\x0ab"));
    try testing.expectEqualStrings("bad\\xff.zig", try escaped(gpa, "bad\xff.zig"));
    try testing.expectEqualStrings("\\x00\\x1b\\x7f", try escaped(gpa, "\x00\x1b\x7f"));
    try testing.expectEqualStrings("a\\u{9b}31mb", try escaped(gpa, "a\xc2\x9b31mb"));
    try testing.expectEqualStrings("x\\u{2028}y", try escaped(gpa, "x\xe2\x80\xa8y"));
    try testing.expectEqualStrings("x\\\\u{2028}y", try escaped(gpa, "x\\u{2028}y"));
    try testing.expectEqualStrings("e\\u{301}", try escaped(gpa, "e\u{301}"));
}

test "append writes the same label as escaped" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try append(&out, testing.allocator, "a\\nb\n\xff");
    try testing.expectEqualStrings("a\\\\nb\\x0a\\xff", out.items);
}
