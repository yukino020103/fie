const std = @import("std");
const app = @import("tui/app.zig");
const path_label = @import("tui/path_label.zig");
const fie = @import("fie");

pub const panic = @import("tui/terminal.zig").Panic;
pub const std_options: std.Options = .{ .log_level = .err };

const usage =
    \\Usage: fie [file ...]
    \\       fie --recover <checkpoint.fie>
    \\       fie --help
    \\
    \\Open UTF-8 files in order, or start an unnamed scratch buffer.
    \\--recover opens a recovery checkpoint as an unsaved scratch buffer.
    \\Set FIE_RECOVERY_DIR to an absolute directory, or empty to disable.
    \\Space b or :ls opens the buffer picker. Type to filter, Enter to switch.
    \\Space f finds workspace files. Type to filter, Enter to open, Esc cancels.
    \\:e <path> opens, :new creates a scratch buffer. :bn, :bp, :b <id>
    \\and :b# switch buffers. :bc [id|#] closes one; :bc! discards its edits.
    \\i inserts, Esc returns to normal. :w writes, :w <path> names a scratch
    \\buffer. :wa writes all. :q quits, :wq writes one before quitting,
    \\:wqa writes all and quits, :q! discards all changes. Enter runs a command.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next();
    var editor = fie.editor.Editor.init(init.gpa, init.io, .cwd(), &fie.keymap.default);
    defer editor.deinit();
    while (args.next()) |path| {
        if (std.mem.eql(u8, path, "--help")) {
            try std.Io.File.stdout().writeStreamingAll(init.io, usage);
            return 0;
        }
        if (std.mem.eql(u8, path, "--recover")) {
            const checkpoint = args.next() orelse {
                std.debug.print("fie: --recover requires a checkpoint file\n", .{});
                return 1;
            };
            fie.recovery.recover(&editor, checkpoint) catch |err| {
                const label = try path_label.escaped(init.arena.allocator(), checkpoint);
                std.debug.print("fie: cannot recover {s}: {s}\n", .{ label, @errorName(err) });
                return 1;
            };
            continue;
        }
        _ = editor.open(path) catch |err| {
            const label = try path_label.escaped(init.arena.allocator(), path);
            std.debug.print("fie: {s}: {s}\n", .{ label, @errorName(err) });
            return 1;
        };
    }
    if (editor.focused == null) _ = try editor.scratch();
    editor.focusFirst();
    // TTY hangup also ends the read. Let that error unwind the event
    // loop and checkpoint recent edits instead of dying on SIGHUP.
    if (@import("builtin").os.tag != .windows and std.posix.Sigaction != void) {
        std.posix.sigaction(.HUP, &.{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        }, null);
    }
    app.run(init, &editor) catch |err| {
        std.debug.print("fie: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

test {
    _ = app;
}
