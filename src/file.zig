const std = @import("std");
const builtin = @import("builtin");
const Document = @import("document.zig").Document;

/// Return the absolute path used to identify a file, following symlinks.
/// For a missing file, resolve its parent if possible, otherwise use the
/// absolute path relative to `dir`. The caller frees the result with `gpa`.
pub fn identify(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) ![]u8 {
    const real = dir.realPathFileAlloc(io, path, gpa) catch |err| switch (err) {
        error.FileNotFound => {
            const parent = std.fs.path.dirname(path) orelse ".";
            const base = dir.realPathFileAlloc(io, parent, gpa) catch |parent_err| switch (parent_err) {
                error.FileNotFound => {
                    const cwd = try dir.realPathFileAlloc(io, ".", gpa);
                    defer gpa.free(cwd);
                    return std.fs.path.resolveAlloc(gpa, &.{ cwd, path });
                },
                else => |e| return e,
            };
            defer gpa.free(base);
            return std.fs.path.resolveAlloc(gpa, &.{ base, std.fs.path.basename(path) });
        },
        else => |e| return e,
    };
    defer gpa.free(real);
    return gpa.dupe(u8, real);
}

pub const Opened = struct { file: std.Io.File, stat: std.Io.File.Stat };

/// Open `path` in `dir` for reading without blocking, following symlinks; fail
/// with `error.NotRegularFile` unless it is a regular file. The caller closes
/// `file`.
pub fn openRegular(io: std.Io, dir: std.Io.Dir, path: []const u8) !Opened {
    const opened = if (builtin.os.tag == .windows)
        try dir.openFile(io, path, .{})
    else blk: {
        const fd = std.posix.openat(dir.handle, path, .{
            .ACCMODE = .RDONLY,
            .NONBLOCK = true,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0) catch |err| switch (err) {
            error.NoDevice => return error.NotRegularFile,
            else => |e| return e,
        };
        break :blk std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
    };
    errdefer opened.close(io);
    const stat = try opened.stat(io);
    if (stat.kind != .file) return error.NotRegularFile;
    return .{ .file = opened, .stat = stat };
}

/// How a file ends its lines. A document always holds LF: a `crlf` file
/// has the CR of every CRLF dropped when read and put back when written.
pub const LineEnding = enum { lf, crlf };

/// `crlf` only when `bytes` has an LF and every LF follows a CR. A file with
/// mixed endings is `lf` and keeps its CRs as characters, so it saves as it
/// was.
pub fn detect(bytes: []const u8) LineEnding {
    var seen = false;
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, bytes, from, '\n')) |lf| : (from = lf + 1) {
        if (lf == 0 or bytes[lf - 1] != '\r') return .lf;
        seen = true;
    }
    return if (seen) .crlf else .lf;
}

/// Drop the CR of every CRLF in place and return the shorter text. A CR not
/// followed by LF stays.
pub fn stripCr(bytes: []u8) []u8 {
    var out: usize = 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, from, "\r\n")) |cr| {
        std.mem.copyForwards(u8, bytes[out..], bytes[from..cr]);
        out += cr - from;
        from = cr + 1;
    }
    std.mem.copyForwards(u8, bytes[out..], bytes[from..]);
    return bytes[0 .. out + bytes.len - from];
}

/// Write `doc`'s text with every LF as `ending`, reading the rope in place.
pub fn write(doc: *const Document, ending: LineEnding, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var offset: usize = 0;
    while (offset < doc.len()) {
        var rest = doc.rope.chunkAt(offset);
        offset += rest.len;
        if (ending == .crlf) while (std.mem.indexOfScalar(u8, rest, '\n')) |lf| {
            try writer.writeAll(rest[0..lf]);
            try writer.writeAll("\r\n");
            rest = rest[lf + 1 ..];
        };
        try writer.writeAll(rest);
    }
}

test "identify agrees before and after creation through a symlinked parent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const missing_parent = try identify(gpa, io, tmp.dir, "src/new.txt");
    defer gpa.free(missing_parent);
    try tmp.dir.createDir(io, "src", .default_dir);
    try tmp.dir.symLink(io, "src", "alias", .{ .is_directory = true });
    const missing_file = try identify(gpa, io, tmp.dir, "alias/new.txt");
    defer gpa.free(missing_file);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/new.txt", .data = "text" });
    const existing = try identify(gpa, io, tmp.dir, "./src/new.txt");
    defer gpa.free(existing);
    try std.testing.expect(std.fs.path.isAbsolute(existing));
    try std.testing.expectEqualStrings(existing, missing_parent);
    try std.testing.expectEqualStrings(existing, missing_file);
}

test "detect calls a file CRLF only when every line break is" {
    try std.testing.expectEqual(LineEnding.crlf, detect("a\r\nb\r\n"));
    // A last line without a line break doesn't change that.
    try std.testing.expectEqual(LineEnding.crlf, detect("a\r\nb"));
    try std.testing.expectEqual(LineEnding.lf, detect("a\r\nb\n"));
    try std.testing.expectEqual(LineEnding.lf, detect("\na"));
    try std.testing.expectEqual(LineEnding.lf, detect("a\rb"));
    try std.testing.expectEqual(LineEnding.lf, detect("ab"));
    try std.testing.expectEqual(LineEnding.lf, detect(""));
}

test "stripCr drops only the CR of each CRLF" {
    var bytes = "a\r\nb\rc\r\n\r\r\n".*;
    try std.testing.expectEqualStrings("a\nb\rc\n\r\n", stripCr(&bytes));
}

test "openRegular opens only regular files" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "text" });
    const opened = try openRegular(io, tmp.dir, "file.txt");
    defer opened.file.close(io);
    try std.testing.expectEqual(std.Io.File.Kind.file, opened.stat.kind);

    const rc = std.os.linux.mknodat(tmp.dir.handle, "fifo", std.os.linux.S.IFIFO | 0o600, 0);
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));

    // Release a reader that blocks on the FIFO, recording that the guard
    // was needed; a non-blocking open finishes long before the wait ends.
    const Watchdog = struct {
        fn run(io_: std.Io, dir: std.Io.Dir, path: []const u8, done: *std.atomic.Value(bool), fired: *std.atomic.Value(bool)) void {
            for (0..500) |_| {
                if (done.load(.acquire)) return;
                std.Io.sleep(io_, .fromMilliseconds(10), .awake) catch {};
            }
            if (done.load(.acquire)) return;
            fired.store(true, .release);
            while (!done.load(.acquire)) {
                const fd = std.posix.openat(dir.handle, path, .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true }, 0) catch {
                    std.Io.sleep(io_, .fromMilliseconds(10), .awake) catch {};
                    continue;
                };
                var probe: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
                probe.close(io_);
                return;
            }
        }
    };
    var done = std.atomic.Value(bool).init(false);
    var fired = std.atomic.Value(bool).init(false);
    const watchdog = try std.Thread.spawn(.{}, Watchdog.run, .{ io, tmp.dir, "fifo", &done, &fired });
    const opened_fifo = openRegular(io, tmp.dir, "fifo");
    done.store(true, .release);
    watchdog.join();
    if (opened_fifo) |fifo| fifo.file.close(io) else |_| {}
    try std.testing.expect(!fired.load(.acquire));
    try std.testing.expectError(error.NotRegularFile, opened_fifo);
}

test "write puts back line endings" {
    const gpa = std.testing.allocator;
    var out: [8192]u8 = undefined;

    // Long enough to span rope leaves.
    var long: [3000]u8 = @splat('a');
    for (0..long.len / 100) |line| long[line * 100 + 99] = '\n';
    var doc = try Document.init(&long, gpa);
    defer doc.deinit();
    var writer: std.Io.Writer = .fixed(&out);
    try write(&doc, .crlf, &writer);
    const crlf = writer.buffered();
    try std.testing.expectEqual(long.len + 30, crlf.len);
    try std.testing.expect(std.mem.endsWith(u8, crlf, "a\r\n"));
    try std.testing.expectEqual(@as(usize, 30), std.mem.count(u8, crlf, "\r\n"));

    const Case = struct { text: []const u8, ending: LineEnding, file: []const u8 };
    for ([_]Case{
        .{ .text = "a\nb", .ending = .crlf, .file = "a\r\nb" },
        .{ .text = "a\r\nb", .ending = .lf, .file = "a\r\nb" },
        .{ .text = "a\n", .ending = .lf, .file = "a\n" },
        .{ .text = "", .ending = .crlf, .file = "" },
    }) |case| {
        var small = try Document.init(case.text, gpa);
        defer small.deinit();
        writer = .fixed(&out);
        try write(&small, case.ending, &writer);
        try std.testing.expectEqualStrings(case.file, writer.buffered());
    }
}
