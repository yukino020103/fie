const std = @import("std");
const app = @import("tui/app.zig");

pub const panic = @import("tui/terminal.zig").Panic;
pub const std_options: std.Options = .{ .log_level = .err };

const usage =
    \\Usage: fie [file]
    \\       fie --help
    \\
    \\Open a UTF-8 file, or start an unnamed scratch buffer without a file.
    \\Use :w <path> to give a scratch buffer a new file without overwriting.
    \\i inserts, Esc returns to normal. :w writes, :q quits, :wq writes
    \\and quits, :q! discards changes. Press Enter to run a command.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next();
    const path = args.next();
    if (path != null and args.next() != null) {
        try std.Io.File.stderr().writeStreamingAll(init.io, usage);
        return 2;
    }
    if (path != null and std.mem.eql(u8, path.?, "--help")) {
        try std.Io.File.stdout().writeStreamingAll(init.io, usage);
        return 0;
    }
    app.run(init, path) catch |err| {
        std.debug.print("fie: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

test {
    _ = app;
}
