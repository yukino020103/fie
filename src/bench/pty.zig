const std = @import("std");
const Executable = @import("executable.zig");

master: std.posix.fd_t,
slave: std.posix.fd_t = -1,
child: ?std.posix.pid_t = null,
exit_status: ?u32 = null,
cleanup_killed: bool = false,
peak_kib: ?usize = null,

pub const Pty = @This();

const columns: u16 = 120;
const rows: u16 = 40;
const sigkill_status: u32 = @backingInt(std.posix.SIG.KILL);

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname_r(fd: c_int, buf: [*]u8, len: usize) c_int;

pub fn now() u64 {
    var ts: std.posix.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

// A killed process stuck in kernel I/O can outlive the cleanup deadline.
// Do not start another trial on this thread until it has been reaped.
threadlocal var pending_reap: ?std.posix.pid_t = null;

pub fn open() !Pty {
    if (pending_reap) |pid| {
        var status: c_int = undefined;
        var usage: std.os.linux.rusage = undefined;
        if (pollWait(pid, &status, &usage) != .exited) return error.ChildNotReaped;
        pending_reap = null;
    }
    const master_fd = try openMaster();
    errdefer closeFd(master_fd);
    try prepareMaster(master_fd);

    var name_buf: [128]u8 = @splat(0);
    const name_err = ptsname_r(master_fd, &name_buf, name_buf.len);
    if (name_err != 0) return error.OpenPtyFailed;

    const slave_path: [*:0]u8 = @ptrCast(&name_buf);
    const slave_fd = try std.posix.openatZ(std.posix.AT.FDCWD, slave_path, .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0);
    errdefer closeFd(slave_fd);

    var ws: std.posix.winsize = .{ .row = rows, .col = columns, .xpixel = 0, .ypixel = 0 };
    if (std.c.ioctl(slave_fd, std.posix.T.IOCSWINSZ, @intFromPtr(&ws)) < 0)
        return error.OpenPtyFailed;

    try setNonBlocking(master_fd);
    return .{ .master = master_fd, .slave = slave_fd };
}

pub fn spawn(self: *Pty, exe: Executable, arg: [:0]const u8, cwd: [:0]const u8) !void {
    return self.spawnArgs(exe, &.{arg}, cwd);
}

pub fn spawnArgs(self: *Pty, exe: Executable, args: []const [:0]const u8, cwd: [:0]const u8) !void {
    if (args.len > 64) return error.TooManyArguments;
    if (self.master < 0 or self.slave < 0) return error.NotOpen;
    if (self.child != null) return error.AlreadySpawned;

    var env_bufs: [8][std.posix.PATH_MAX + 24]u8 = undefined;
    const env_names = [_][]const u8{
        "HOME",
        "XDG_CONFIG_HOME",
        "XDG_DATA_HOME",
        "XDG_STATE_HOME",
        "XDG_CACHE_HOME",
        "XDG_CONFIG_DIRS",
        "XDG_DATA_DIRS",
        "XDG_RUNTIME_DIR",
    };
    var env: [12]?[*:0]const u8 = undefined;
    for (env_names, 0..) |name, i| {
        const value = try std.mem.printSentinel(&env_bufs[i], "{s}={s}", .{ name, cwd }, 0);
        env[i] = value.ptr;
    }
    const term_env: [:0]const u8 = "TERM=xterm-256color";
    const lang_env: [:0]const u8 = "LANG=C.UTF-8";
    const lc_env: [:0]const u8 = "LC_ALL=C.UTF-8";
    env[8] = term_env.ptr;
    env[9] = lang_env.ptr;
    env[10] = lc_env.ptr;
    env[11] = null;

    var argv: [66]?[*:0]const u8 = undefined;
    argv[0] = exe.path.ptr;
    for (args, 1..) |arg, i| argv[i] = arg.ptr;
    argv[args.len + 1] = null;
    const argv_ptr = argv[0 .. args.len + 1 :null].ptr;
    const envp_ptr: [*:null]const ?[*:0]const u8 = @ptrCast(&env);

    // Do not block the parent on exec. The first read covers setup and
    // startup under the same deadline; an exec failure closes the slave.
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        if (std.c.setsid() < 0 or std.c.ioctl(self.slave, std.posix.T.IOCSCTTY, @as(usize, 0)) < 0)
            std.c._exit(126);
        for (0..3) |fd| {
            if (std.c.dup2(self.slave, @intCast(fd)) < 0) std.c._exit(126);
        }
        if (self.slave > 2) closeFd(self.slave);
        if (self.master > 2) closeFd(self.master);
        if (std.c.chdir(cwd.ptr) < 0) std.c._exit(126);
        // The executable descriptor is close-on-exec, so it closes only
        // after the kernel has resolved this path to the hashed inode.
        _ = std.c.execve(exe.fd_path.ptr, argv_ptr, envp_ptr);
        std.c._exit(127);
    }
    self.child = pid;
    closeFd(self.slave);
    self.slave = -1;
}

pub fn read(self: *Pty, buf: []u8, deadline: u64) !usize {
    if (buf.len == 0) return 0;
    while (true) {
        const revents = try self.wait(@intCast(std.posix.POLL.IN), deadline);
        if (revents == 0) return error.Timeout;
        const hung_up = (revents & (std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0;
        const rc = std.c.read(self.master, buf.ptr, buf.len);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.ChildExited;
                return @intCast(rc);
            },
            .INTR => continue,
            .AGAIN => {
                if (hung_up) return error.ChildExited;
                continue;
            },
            .IO => return error.ChildExited,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

pub fn write(self: *Pty, buf: []const u8, deadline: u64) !void {
    var sent: usize = 0;
    while (sent < buf.len) {
        const revents = try self.wait(@intCast(std.posix.POLL.OUT), deadline);
        if (revents == 0) return error.Timeout;
        const closed = (revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0;
        if (closed and (revents & std.posix.POLL.OUT) == 0) return error.ChildExited;
        const rc = std.c.write(self.master, buf.ptr + sent, buf.len - sent);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.ChildExited;
                sent += @intCast(rc);
            },
            .INTR => continue,
            .AGAIN => continue,
            .IO, .PIPE => return error.ChildExited,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

pub fn deinit(self: *Pty) void {
    if (self.child) |pid| {
        if (terminate(pid, &self.peak_kib)) |outcome| {
            self.exit_status = outcome.status;
            self.cleanup_killed = outcome.killed;
        } else {
            pending_reap = pid;
        }
        self.child = null;
    }
    if (self.slave >= 0) {
        closeFd(self.slave);
        self.slave = -1;
    }
    if (self.master >= 0) {
        closeFd(self.master);
        self.master = -1;
    }
}

fn openMaster() !std.posix.fd_t {
    const flags: c_int = @intCast(@as(u32, @bitCast(std.posix.O{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
    })));
    while (true) {
        const fd = posix_openpt(flags);
        if (fd >= 0) return fd;
        if (std.posix.errno(fd) != .INTR) return error.OpenPtyFailed;
    }
}

fn prepareMaster(fd: std.posix.fd_t) !void {
    while (true) {
        const rc = grantpt(fd);
        if (rc == 0) break;
        if (std.posix.errno(rc) != .INTR) return error.OpenPtyFailed;
    }
    while (true) {
        const rc = unlockpt(fd);
        if (rc == 0) break;
        if (std.posix.errno(rc) != .INTR) return error.OpenPtyFailed;
    }
}

fn setNonBlocking(fd: std.posix.fd_t) !void {
    const current = std.c.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    if (current < 0) return error.OpenPtyFailed;
    const nonblock: c_int = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
    if (std.c.fcntl(fd, std.posix.F.SETFL, current | nonblock) < 0)
        return error.OpenPtyFailed;
}

fn closeFd(fd: std.posix.fd_t) void {
    if (fd >= 0) _ = std.c.close(fd);
}

const WaitResult = enum { exited, running, failed };

fn pollWait(pid: std.posix.pid_t, status: *c_int, usage: *std.os.linux.rusage) WaitResult {
    const wanted: usize = @intCast(pid);
    while (true) {
        const rc = std.os.linux.wait4(pid, status, std.posix.W.NOHANG, usage);
        if (rc == wanted) return .exited;
        if (rc == 0) return .running;
        if (std.os.linux.errno(rc) == .INTR) continue;
        return .failed;
    }
}

const Outcome = struct { status: u32, killed: bool };

// Sessions are disposable. Never send quit keys or save a dirty fixture.
fn terminate(pid: std.posix.pid_t, peak: *?usize) ?Outcome {
    var status: c_int = undefined;
    var usage: std.os.linux.rusage = undefined;

    // Pre-wait before signalling: a child that already exited must not be
    // attributed to the cleanup SIGKILL below.
    switch (pollWait(pid, &status, &usage)) {
        .exited => {
            peak.* = @intCast(usage.maxrss);
            return .{ .status = @bitCast(status), .killed = false };
        },
        .failed => return null,
        .running => {},
    }

    var killed = false;
    kill: {
        std.posix.kill(pid, .KILL) catch |err| switch (err) {
            error.ProcessNotFound => break :kill,
            else => return null,
        };
        killed = true;
    }

    const deadline = now() + std.time.ns_per_s;
    while (true) {
        switch (pollWait(pid, &status, &usage)) {
            .exited => {
                const raw: u32 = @bitCast(status);
                peak.* = @intCast(usage.maxrss);
                return .{ .status = raw, .killed = killed and raw == sigkill_status };
            },
            .running => {
                if (now() >= deadline) return null;
                _ = std.os.linux.sched_yield();
            },
            .failed => return null,
        }
    }
}

fn wait(self: *Pty, events: i16, deadline: u64) !i16 {
    while (true) {
        const current = now();
        if (current >= deadline) return error.Timeout;
        const remaining = deadline - current;
        const timeout: std.posix.timespec = .{
            .sec = @intCast(remaining / std.time.ns_per_s),
            .nsec = @intCast(remaining % std.time.ns_per_s),
        };
        var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = events, .revents = 0 }};
        const rc = std.posix.ppoll(&fds, &timeout, null) catch |err| switch (err) {
            error.SignalInterrupt => continue,
            else => return err,
        };
        if (rc == 0) return 0;
        return fds[0].revents;
    }
}

fn exitedStatus(exe: Executable, cwd: [:0]const u8) !?u32 {
    var p = try Pty.open();
    defer p.deinit();
    try p.spawnArgs(exe, &.{}, cwd);
    var buf: [8]u8 = undefined;
    try std.testing.expectError(error.ChildExited, p.read(&buf, Pty.now() + 2 * std.time.ns_per_s));
    p.deinit();
    return p.exit_status;
}

test "open creates a 120x40 PTY" {
    var p = try Pty.open();
    defer p.deinit();
    var ws: std.posix.winsize = undefined;
    try std.testing.expect(std.c.ioctl(p.slave, std.posix.T.IOCGWINSZ, @intFromPtr(&ws)) >= 0);
    try std.testing.expectEqual(@as(u16, 40), ws.row);
    try std.testing.expectEqual(@as(u16, 120), ws.col);
}

test "read respects its absolute deadline" {
    var p = try Pty.open();
    defer p.deinit();
    var buf: [8]u8 = undefined;
    try std.testing.expectError(error.Timeout, p.read(&buf, Pty.now() + std.time.ns_per_ms));
}

test "failed exec reports an error and reaps the child" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "bad",
        .data = "not a valid executable format\n",
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o755) },
    });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const bad_path = try tmp.dir.realPathFileAlloc(io, "bad", arena);
    const exe = try Executable.open(io, bad_path, arena);
    defer exe.close(io);

    var p = try Pty.open();
    defer p.deinit();
    try p.spawn(exe, "arg", dir_path);
    var buf: [4]u8 = undefined;
    try std.testing.expectError(error.ChildExited, p.read(&buf, Pty.now() + std.time.ns_per_s));
    p.deinit();
    try std.testing.expectEqual(@as(?u32, 127 << 8), p.exit_status);
}

test "descriptor execution survives replacement between launches" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // tmpDir lives under the checkout's .zig-cache, not a possibly noexec /tmp.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const true_src = "/bin/true";
    const false_src = "/bin/false";
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const exe_path = try std.fs.path.joinZ(arena, &.{ dir_path, "exe" });
    try std.Io.Dir.copyFileAbsolute(true_src, exe_path, io, .{ .replace = true });
    const exe = try Executable.open(io, exe_path, arena);
    defer exe.close(io);
    const original_hash = exe.sha256;

    try std.testing.expectEqual(@as(?u32, 0), try exitedStatus(exe, dir_path));

    // Replacing the path gives a new inode; the already-open descriptor
    // must still execute and hash the original binary.
    try std.Io.Dir.copyFileAbsolute(false_src, exe_path, io, .{ .replace = true });
    const replaced = try Executable.open(io, exe_path, arena);
    defer replaced.close(io);
    try std.testing.expect(!std.mem.eql(u8, &original_hash, &replaced.sha256));
    try std.testing.expectEqual(@as(?u32, 0), try exitedStatus(exe, dir_path));
    try std.testing.expectEqual(@as(?u32, 1 << 8), try exitedStatus(replaced, dir_path));
}

test "shebang launcher survives replacement between launches" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const exe_path = try std.fs.path.joinZ(arena, &.{ dir_path, "exe" });

    try tmp.dir.writeFile(io, .{
        .sub_path = "exe",
        .data = "#!/bin/sh\nexit 0\n",
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o755) },
    });
    const original = try Executable.open(io, exe_path, arena);
    defer original.close(io);
    const original_hash = original.sha256;

    try std.testing.expectEqual(@as(?u32, 0), try exitedStatus(original, dir_path));

    try tmp.dir.writeFile(io, .{
        .sub_path = "next",
        .data = "#!/bin/sh\nexit 1\n",
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o755) },
    });
    try tmp.dir.rename("next", tmp.dir, "exe", io);
    const replaced = try Executable.open(io, exe_path, arena);
    defer replaced.close(io);
    try std.testing.expect(!std.mem.eql(u8, &original_hash, &replaced.sha256));

    try std.testing.expectEqual(@as(?u32, 0), try exitedStatus(original, dir_path));
    try std.testing.expectEqual(@as(?u32, 1 << 8), try exitedStatus(replaced, dir_path));
}

test "preexisting SIGKILL is not reported as cleanup termination" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cat_src = "/bin/cat";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const exe = try Executable.open(io, cat_src, arena);
    defer exe.close(io);

    var p = try Pty.open();
    defer p.deinit();
    try p.spawnArgs(exe, &.{}, dir_path);
    const pid = p.child.?;
    try std.posix.kill(pid, .KILL);
    var path_buf: [64]u8 = undefined;
    const stat_path = try std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid});
    var stat_buf: [512]u8 = undefined;
    const deadline = Pty.now() + std.time.ns_per_s;
    while (true) {
        const data = std.Io.Dir.cwd().readFile(io, stat_path, &stat_buf) catch |err| switch (err) {
            error.FileNotFound => break,
            else => return err,
        };
        const close_paren = std.mem.lastIndexOfScalar(u8, data, ')') orelse return error.MissingProcStat;
        if (close_paren + 2 < data.len and data[close_paren + 2] == 'Z') break;
        if (Pty.now() >= deadline) return error.Timeout;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    p.deinit();
    try std.testing.expectEqual(@as(?u32, sigkill_status), p.exit_status);
    try std.testing.expect(!p.cleanup_killed);
}

test {
    _ = Executable;
}
