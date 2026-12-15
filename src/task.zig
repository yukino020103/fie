const std = @import("std");
const Io = std.Io;

/// A joinable handle for void-returning work running through `std.Io`.
///
/// Keep the Task at a stable address from `start` until `join` or
/// `cancelAndJoin` returns: the worker holds a pointer to its completion flag.
/// One owner calls `start`, `join` and `cancelAndJoin`; `isDone` may be read
/// from any thread.
pub const Task = struct {
    future: ?Io.Future(void) = null,
    done: std.atomic.Value(bool) = .init(true),

    /// Start `function(args)` on a concurrent Io worker. `function` must return
    /// void or an error union whose payload is void; error results are discarded.
    /// On failure the handle remains inactive and can be started again.
    pub fn start(
        self: *Task,
        io: Io,
        function: anytype,
        args: std.meta.ArgsTuple(@TypeOf(function)),
    ) Io.ConcurrentError!void {
        const Return = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
        comptime {
            switch (@typeInfo(Return)) {
                .void => {},
                .error_union => |info| {
                    if (info.payload != void) {
                        @compileError("Task functions must return void or an error union with void payload");
                    }
                },
                else => {
                    @compileError("Task functions must return void or an error union with void payload");
                },
            }
        }

        std.debug.assert(self.future == null);
        const Args = @TypeOf(args);
        const Call = struct {
            task: *Task,
            args: Args,

            fn run(call: @This()) void {
                defer call.task.done.store(true, .release);
                switch (@typeInfo(Return)) {
                    .void => @call(.auto, function, call.args),
                    .error_union => {
                        @call(.auto, function, call.args) catch {};
                    },
                    else => unreachable,
                }
            }
        };

        self.done.store(false, .monotonic);
        const call: Call = .{ .task = self, .args = args };
        self.future = io.concurrent(Call.run, .{call}) catch |err| {
            self.done.store(true, .release);
            return err;
        };
    }

    /// Nonblocking completion check. True when the handle has no unfinished
    /// work: before a start, after the function returns (including from
    /// cancellation), and after a failed start.
    pub fn isDone(self: *const Task) bool {
        return self.done.load(.acquire);
    }

    /// True from a successful start until `join` or `cancelAndJoin` consumes
    /// the handle. Owner-only.
    pub fn isActive(self: *const Task) bool {
        return self.future != null;
    }

    /// Wait for the task to return without requesting cancellation. Idempotent
    /// and a no-op when the handle is inactive.
    pub fn join(self: *Task, io: Io) void {
        if (self.future) |*future| {
            future.await(io);
            self.future = null;
        }
    }

    /// Request cooperative cancellation, then wait for the task to return.
    /// The function must reach a cancellation point (such as a cancelable Io
    /// wait or `checkCancel`) or finish on its own. Idempotent and a no-op when
    /// the handle is inactive.
    pub fn cancelAndJoin(self: *Task, io: Io) void {
        if (self.future) |*future| {
            future.cancel(io);
            self.future = null;
        }
    }
};

const testing = std.testing;

test "Task join waits for completion and exposes completion" {
    const io = testing.io;
    const Context = struct {
        started: Io.Event = .unset,
        release: Io.Event = .unset,
        finished: bool = false,

        fn run(ctx: *@This(), task_io: Io) void {
            ctx.started.set(task_io);
            ctx.release.waitUncancelable(task_io);
            ctx.finished = true;
        }
    };

    var ctx: Context = .{};
    var task: Task = .{};
    task.start(io, Context.run, .{ &ctx, io }) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return error.SkipZigTest,
    };
    errdefer {
        ctx.release.set(io);
        task.join(io);
    }

    try ctx.started.wait(io);
    try testing.expect(task.isActive());
    try testing.expect(!task.isDone());
    try testing.expect(!ctx.finished);

    ctx.release.set(io);
    task.join(io);
    try testing.expect(!task.isActive());
    try testing.expect(task.isDone());
    try testing.expect(ctx.finished);

    task.join(io);
    task.cancelAndJoin(io);
}

test "Task cancelAndJoin cancels a cooperative cancellation point" {
    const io = testing.io;
    const Context = struct {
        started: Io.Event = .unset,
        block: Io.Event = .unset,
        canceled: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This(), task_io: Io) Io.Cancelable!void {
            ctx.started.set(task_io);
            ctx.block.wait(task_io) catch |err| {
                ctx.canceled.store(true, .release);
                return err;
            };
        }
    };

    var ctx: Context = .{};
    var task: Task = .{};
    task.start(io, Context.run, .{ &ctx, io }) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return error.SkipZigTest,
    };
    errdefer task.cancelAndJoin(io);

    try ctx.started.wait(io);
    try testing.expect(!task.isDone());

    task.cancelAndJoin(io);
    try testing.expect(!task.isActive());
    try testing.expect(task.isDone());
    try testing.expect(ctx.canceled.load(.acquire));

    task.cancelAndJoin(io);
    task.join(io);
}
