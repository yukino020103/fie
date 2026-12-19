const std = @import("std");
const Executable = @import("executable.zig");
const Pty = @import("pty.zig");
const Wire = @import("wire.zig");
const vt = @import("vt.zig");

pub const Editor = enum { fie, vim, helix };
pub const Sample = struct {
    metric: []const u8,
    ns: u64,
    rss_kib: ?usize = null,
    hwm_kib: ?usize = null,
    operations: usize,
    bytes: usize,
    operations_per_s: ?f64,
    bytes_per_s: ?f64,
};

const timeout = 15 * std.time.ns_per_s;
const small_max_bytes = 64 * 1024;

pub const Trial = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    cwd: [:0]const u8,
    dir: std.Io.Dir,
    quick: bool,
    size: usize,
    exe: Executable,
    editor: Editor,
    screen: vt.Screen = .{},
    pty: Pty,
    wire: Wire = .{},
    stage: []const u8 = "prepare",
    samples: std.ArrayList(Sample) = .empty,
    fixture_hash: std.crypto.hash.sha2.Sha256 = .init(.{}),

    pub fn writeFile(t: *Trial, name: []const u8, data: []const u8) !void {
        try t.dir.writeFile(t.io, .{ .sub_path = name, .data = data });
        t.fixture_hash.update(name);
        t.fixture_hash.update(&.{0});
        t.fixture_hash.update(data);
    }

    pub fn open(t: *Trial, file: ?[:0]const u8) !u64 {
        // Decide the handshake bound before starting the clock. Stat the
        // fixture rather than trusting the workload's nominal size.
        const small = if (file) |name| blk: {
            const stat = t.dir.statFile(t.io, name, .{}) catch |err| switch (err) {
                error.FileNotFound => break :blk true,
                else => return err,
            };
            break :blk stat.size <= small_max_bytes;
        } else true;
        const start = Pty.now();
        try t.pty.spawnArgs(t.exe, if (file) |name| &.{name} else &.{}, t.cwd);
        return t.wire.next(&t.pty, &t.screen, start, timeout, small);
    }

    pub fn key(t: *Trial, bytes: []const u8) !u64 {
        return t.next(try t.send(bytes));
    }

    pub fn send(t: *Trial, bytes: []const u8) !u64 {
        const start = Pty.now();
        try t.pty.write(bytes, start + timeout);
        return start;
    }

    pub fn next(t: *Trial, start: u64) !u64 {
        return t.wire.next(&t.pty, &t.screen, start, timeout, false);
    }

    pub fn find(t: *const Trial, text: []const u8) bool {
        for (&t.screen.chars) |*row| if (std.mem.indexOf(u8, row, text) != null) return true;
        return false;
    }

    pub fn timing(t: *Trial, label: []const u8, ns: u64) !void {
        if (ns == 0) return error.InvalidSample;
        try t.samples.append(t.arena, .{
            .metric = label,
            .ns = ns,
            .operations = 1,
            .bytes = 0,
            .operations_per_s = null,
            .bytes_per_s = null,
        });
    }

    pub fn sample(t: *Trial, label: []const u8, ns: u64) !void {
        try t.bulk(label, ns, 1, 0);
    }

    // Read the child's live high-water mark too: wait4 may include the
    // runner's pre-exec resident pages. Neither is an allocator byte count.
    pub fn bulk(t: *Trial, label: []const u8, ns: u64, operations: usize, bytes: usize) !void {
        if (ns == 0 or operations == 0) return error.InvalidSample;
        var path: [64]u8 = undefined;
        const file = try std.fmt.bufPrint(&path, "/proc/{d}/status", .{t.pty.child.?});
        var buf: [4096]u8 = undefined;
        const status = try std.Io.Dir.cwd().readFile(t.io, file, &buf);
        const scale = 1e9 / @as(f64, @floatFromInt(ns));
        try t.samples.append(t.arena, .{
            .metric = label,
            .ns = ns,
            .rss_kib = try kib(status, "VmRSS:"),
            .hwm_kib = try kib(status, "VmHWM:"),
            .operations = operations,
            .bytes = bytes,
            .operations_per_s = if (operations > 1) @as(f64, @floatFromInt(operations)) * scale else null,
            .bytes_per_s = if (bytes != 0) @as(f64, @floatFromInt(bytes)) * scale else null,
        });
    }
};

pub fn gutterWidth(lines: usize) usize {
    return @max(3, std.fmt.count("{d}", .{lines})) + 1;
}

pub fn expectStatus(t: *const Trial, mode: []const u8, name: []const u8, dirty: bool, line: usize, col: usize) !void {
    const row = &t.screen.chars[38];
    if (!std.mem.startsWith(u8, row, mode) or row[mode.len] != ' ') return error.WrongMode;
    const start = mode.len + 1;
    if (!std.mem.startsWith(u8, row[start..], name)) return error.WrongFilename;
    var buf: [64]u8 = undefined;
    const info = try std.fmt.bufPrint(&buf, "1 sel  {d}:{d}  LF", .{ line, col });
    if (!std.mem.endsWith(u8, row, info)) return error.WrongPosition;
    const marker = std.mem.trim(u8, row[start + name.len .. row.len - info.len], " ");
    if (!std.mem.eql(u8, marker, if (dirty) "[+]" else "")) return error.WrongDirty;
}

fn kib(status: []const u8, key: []const u8) !usize {
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var tokens = std.mem.tokenizeAny(u8, line[key.len..], " \t\r");
        const value = tokens.next() orelse return error.MissingResidentSize;
        return std.fmt.parseInt(usize, value, 10);
    }
    return error.MissingResidentSize;
}

test "proc fields match only at the start of a line" {
    const status = "Name:\tVmHWM: 1\nRssAnon:\t1 kB\nVmRSS:\t 42 kB\nVmHWM:\t 99 kB\n";
    try std.testing.expectEqual(@as(usize, 42), try kib(status, "VmRSS:"));
    try std.testing.expectEqual(@as(usize, 99), try kib(status, "VmHWM:"));
    try std.testing.expectError(error.MissingResidentSize, kib("XName:\tfoo\n", "Name:"));
}
