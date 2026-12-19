const std = @import("std");
const builtin = @import("builtin");

pub const Executable = @This();

const Sha256 = std.crypto.hash.sha2.Sha256;
const fd_prefix = "/proc/self/fd/";

path: [:0]const u8,
fd_path: [:0]const u8,
fd: std.posix.fd_t,
sha256: [64]u8,

/// Open an absolute executable path without blocking, require a regular file
/// with an execute bit, hash that exact descriptor, and keep it open (with
/// close-on-exec) so the child can execute the hashed inode. Native binaries
/// use `/proc/self/fd/N`; shebang scripts use `/proc/<pid>/fd/N` so their
/// interpreter can reopen the pinned inode after the descriptor closes.
pub fn open(io: std.Io, path: [:0]const u8, arena: std.mem.Allocator) !Executable {
    if (path.len == 0 or path[0] != '/') return error.ExeNotAbsolute;
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{
        .ACCMODE = .RDONLY,
        .NONBLOCK = true,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0) catch |err| switch (err) {
        error.NoDevice => return error.NotRegularFile,
        else => |e| return e,
    };
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.NotRegularFile;
    if ((stat.permissions.toMode() & 0o111) == 0) return error.NotExecutable;
    const hashed = try hashDescriptor(io, file);
    const fd_path = if (builtin.os.tag == .linux and hashed.shebang)
        try arena.printSentinel("/proc/{d}/fd/{d}", .{ std.os.linux.getpid(), fd }, 0)
    else
        try arena.printSentinel(fd_prefix ++ "{d}", .{fd}, 0);
    return .{
        .path = path,
        .fd_path = fd_path,
        .fd = fd,
        .sha256 = hashed.sha256,
    };
}

const DescriptorHash = struct { sha256: [64]u8, shebang: bool };

fn hashDescriptor(io: std.Io, file: std.Io.File) !DescriptorHash {
    var digest = Sha256.init(.{});
    var magic: [2]u8 = undefined;
    var magic_len: usize = 0;
    var block: [65536]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&block}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (magic_len < magic.len) {
            const take = @min(magic.len - magic_len, n);
            @memcpy(magic[magic_len..][0..take], block[0..take]);
            magic_len += take;
        }
        digest.update(block[0..n]);
    }
    return .{
        .sha256 = std.fmt.bytesToHex(digest.finalResult(), .lower),
        .shebang = magic_len == magic.len and magic[0] == '#' and magic[1] == '!',
    };
}

pub fn hash(io: std.Io, file: std.Io.File) ![64]u8 {
    return (try hashDescriptor(io, file)).sha256;
}

pub fn close(self: Executable, io: std.Io) void {
    const file: std.Io.File = .{ .handle = self.fd, .flags = .{ .nonblocking = false } };
    file.close(io);
}

test "open validates an absolute executable and hashes its descriptor" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const data = "not an ELF, just bytes";
    try tmp.dir.writeFile(io, .{
        .sub_path = "exe",
        .data = data,
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o755) },
    });
    const file_path = try tmp.dir.realPathFileAlloc(io, "exe", arena);
    try std.testing.expectError(error.ExeNotAbsolute, open(io, "exe", arena));

    const exe = try open(io, file_path, arena);
    defer exe.close(io);
    try std.testing.expectEqualStrings(file_path, exe.path);
    try std.testing.expect(std.mem.startsWith(u8, exe.fd_path, fd_prefix));
    try std.testing.expectEqual(exe.fd, try std.fmt.parseInt(std.posix.fd_t, exe.fd_path[fd_prefix.len..], 10));
    var digest: [32]u8 = undefined;
    Sha256.hash(data, &digest, .{});
    const expected = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings(&expected, &exe.sha256);
    try std.testing.expectEqual(@as(c_int, 1), std.c.fcntl(exe.fd, std.posix.F.GETFD, @as(c_int, 0)));

    try tmp.dir.writeFile(io, .{
        .sub_path = "plain",
        .data = "plain",
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o644) },
    });
    const plain = try tmp.dir.realPathFileAlloc(io, "plain", arena);
    try std.testing.expectError(error.NotExecutable, open(io, plain, arena));
}

test "open rejects non-regular paths without blocking" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const rc = std.os.linux.mknodat(tmp.dir.handle, "fifo", std.os.linux.S.IFIFO | 0o700, 0);
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
    const fifo = try tmp.dir.realPathFileAlloc(io, "fifo", arena);
    try std.testing.expectError(error.NotRegularFile, open(io, fifo, arena));

    try tmp.dir.createDir(io, "dir", .default_dir);
    const dir = try tmp.dir.realPathFileAlloc(io, "dir", arena);
    try std.testing.expectError(error.NotRegularFile, open(io, dir, arena));

    try tmp.dir.symLink(io, "/dev/null", "null-link", .{});
    const null_link = try tmp.dir.realPathFileAlloc(io, "null-link", arena);
    try std.testing.expectError(error.NotRegularFile, open(io, null_link, arena));
}

test "shebang launcher version query executes the pinned script" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "launcher",
        .data = "#!/bin/sh\nprintf 'original %s\\n' \"$1\"\n",
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o755) },
    });
    const script_path = try tmp.dir.realPathFileAlloc(io, "launcher", arena);
    const original = try open(io, script_path, arena);
    defer original.close(io);

    const expected_path = try arena.printSentinel(
        "/proc/{d}/fd/{d}",
        .{ std.os.linux.getpid(), original.fd },
        0,
    );
    try std.testing.expectEqualStrings(expected_path, original.fd_path);
    const fd_flags = std.c.fcntl(original.fd, std.posix.F.GETFD, @as(c_int, 0));
    try std.testing.expect(fd_flags >= 0);
    try std.testing.expect((fd_flags & @as(c_int, std.posix.FD_CLOEXEC)) != 0);

    const original_version = try std.process.run(arena, io, .{
        .argv = &.{ original.fd_path, "--version" },
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } },
    });
    try std.testing.expect(original_version.term.success());
    try std.testing.expectEqualStrings("original --version\n", original_version.stdout);

    try tmp.dir.writeFile(io, .{
        .sub_path = "replacement",
        .data = "#!/bin/sh\nprintf 'replacement %s\\n' \"$1\"\n",
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o755) },
    });
    try tmp.dir.rename("replacement", tmp.dir, "launcher", io);

    const pinned_version = try std.process.run(arena, io, .{
        .argv = &.{ original.fd_path, "--version" },
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } },
    });
    try std.testing.expect(pinned_version.term.success());
    try std.testing.expectEqualStrings("original --version\n", pinned_version.stdout);
}

test "descriptor hash ignores a replacement at the path" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "exe",
        .data = "first",
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o755) },
    });
    const file_path = try tmp.dir.realPathFileAlloc(io, "exe", arena);
    const original = try open(io, file_path, arena);
    defer original.close(io);

    try tmp.dir.writeFile(io, .{
        .sub_path = "next",
        .data = "second",
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o755) },
    });
    try tmp.dir.rename("next", tmp.dir, "exe", io);

    var first_digest: [32]u8 = undefined;
    Sha256.hash("first", &first_digest, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(first_digest, .lower), &original.sha256);

    const held = try std.Io.Dir.openFileAbsolute(io, original.fd_path, .{});
    defer held.close(io);
    var buf: [16]u8 = undefined;
    const n = try held.readStreaming(io, &.{&buf});
    try std.testing.expectEqualStrings("first", buf[0..n]);

    const replaced = try open(io, file_path, arena);
    defer replaced.close(io);
    var second_digest: [32]u8 = undefined;
    Sha256.hash("second", &second_digest, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(second_digest, .lower), &replaced.sha256);
}
