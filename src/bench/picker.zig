const std = @import("std");
const vt = @import("vt.zig");
const Trial = @import("lab.zig").Trial;

// A 120x40 terminal fixes the popup geometry: the header is screen row 3,
// the root is row 4, the list and preview start at row 5, the body ends at
// row 33 and the status row is 38. The preview pane starts at column 49,
// after the 40-column list and its separator. Bounded predicates wait for
// async discovery and preview frames rather than assuming one frame per event.
const header_row = 3;
const root_row = 4;
const body_row = 5;
const body_height = 29;
const preview_x = 49;
const preview_width = 63;
const status_row = 38;
const frame_limit = 4096;

fn rowHas(t: *const Trial, row: usize, text: []const u8) bool {
    return std.mem.indexOf(u8, t.screen.chars[row][0..], text) != null;
}

fn headerHas(t: *const Trial, text: []const u8) bool {
    return rowHas(t, header_row, text);
}

fn previewHas(t: *const Trial, text: []const u8) bool {
    for (body_row..body_row + body_height) |y| {
        if (std.mem.indexOf(u8, t.screen.chars[y][preview_x .. preview_x + preview_width], text) != null)
            return true;
    }
    return false;
}

fn previewResolved(t: *const Trial) bool {
    return previewHas(t, "alpha preview body") or
        previewHas(t, "bravo preview body") or
        previewHas(t, "filler");
}

fn findCount(t: *const Trial, matches: usize, discovered: usize, status: []const u8) bool {
    var buf: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, " {d}/{d} {s}", .{ matches, discovered, status }) catch return false;
    return headerHas(t, text);
}

const Snapshot = struct {
    chars: [vt.rows][vt.cols]u8,
    fg: [vt.rows][vt.cols]u16,
    bg: [vt.rows][vt.cols]u16,
};

fn snapshot(t: *const Trial) Snapshot {
    return .{ .chars = t.screen.chars, .fg = t.screen.fg, .bg = t.screen.bg };
}

fn sameVisible(screen: *const vt.Screen, snap: *const Snapshot) bool {
    for (0..vt.rows) |r| {
        if (!std.mem.eql(u8, &screen.chars[r], &snap.chars[r])) return false;
        if (!std.mem.eql(u16, &screen.fg[r], &snap.fg[r])) return false;
        if (!std.mem.eql(u16, &screen.bg[r], &snap.bg[r])) return false;
    }
    return true;
}

fn waitForState(t: *Trial, start: u64, matches: usize, discovered: usize, status: []const u8, prompt: []const u8) !u64 {
    var seen: usize = 0;
    while (seen < frame_limit) : (seen += 1) {
        const ns = try t.next(start);
        if (!findCount(t, matches, discovered, status)) continue;
        if (prompt.len != 0 and !headerHas(t, prompt)) continue;
        return ns;
    }
    return error.FrameLimit;
}

fn waitForPreview(t: *Trial, start: u64, text: []const u8) !u64 {
    var seen: usize = 0;
    while (seen < frame_limit) : (seen += 1) {
        const ns = try t.next(start);
        if (previewHas(t, text)) return ns;
    }
    return error.FrameLimit;
}

fn waitRestored(t: *Trial, start: u64, before: *const Snapshot) !u64 {
    var seen: usize = 0;
    while (seen < frame_limit) : (seen += 1) {
        const ns = try t.next(start);
        if (sameVisible(&t.screen, before)) return ns;
    }
    return error.WrongCancelRestore;
}

fn prepare(t: *Trial) !void {
    if (t.size < 2) return error.TooFewFiles;
    // An explicit marker pins the workspace root to this isolated directory.
    try t.dir.createDirPath(t.io, ".git");
    try t.writeFile("alpha.txt", "alpha preview body\n");
    try t.writeFile("bravo.txt", "bravo preview body\n");

    const fillers = t.size - 2;
    var ready: usize = std.math.maxInt(usize);
    var i: usize = 0;
    while (i < fillers) : (i += 1) {
        const group = i / 256;
        if (group != ready) {
            var dir_buf: [16]u8 = undefined;
            const dir_path = try std.fmt.bufPrint(&dir_buf, "bulk/d{d:0>2}", .{group});
            try t.dir.createDirPath(t.io, dir_path);
            ready = group;
        }
        var path_buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "bulk/d{d:0>2}/f_{d:0>4}.dat", .{ group, i });
        try t.writeFile(path, "filler\n");
    }
}

pub fn picker(t: *Trial) !void {
    t.stage = "setup";
    try prepare(t);

    t.stage = "startup";
    _ = try t.open(null);
    const before_open = snapshot(t);

    // Queue a query with open. Measure through its first appearance even
    // if some discovery frames have already arrived by then.
    t.stage = "open";
    const start = try t.send(" falpha");
    const open_ns = try t.next(start);
    if (!rowHas(t, header_row, "Files") or !rowHas(t, header_row, ">") or
        rowHas(t, header_row, ">a"))
        return error.WrongOpenHeader;
    if (!rowHas(t, root_row, "Root: /")) return error.MissingRoot;
    if (!findCount(t, 0, 0, "scanning") or !rowHas(t, body_row, "Scanning files..."))
        return error.MissingScanningState;

    // Discovery, prompt updates and preview can finish in any order. The
    // first preview that resolves can belong to a filler before the query
    // settles, so record any resolved preview and keep waiting for alpha.
    t.stage = "discovery";
    var input_ns: ?u64 = null;
    var discovery_ns: ?u64 = null;
    var preview_ns: ?u64 = null;
    var count_buf: [32]u8 = undefined;
    const done = try std.fmt.bufPrint(&count_buf, "/{d} complete", .{t.size});
    for (0..frame_limit) |_| {
        const ns = try t.next(start);
        if (input_ns == null and headerHas(t, ">alpha")) input_ns = ns;
        if (discovery_ns == null and headerHas(t, done)) discovery_ns = ns;
        if (preview_ns == null and previewResolved(t)) preview_ns = ns;
        if (!headerHas(t, ">alpha") or !findCount(t, 1, t.size, "complete")) continue;
        if (!rowHas(t, body_row, "alpha.txt")) return error.WrongSelection;
        if (previewHas(t, "alpha preview body") and !previewHas(t, "Loading preview...")) break;
    } else return error.FrameLimit;
    // These observations share one start. Never read /proc in the middle.
    try t.timing("picker.open", open_ns);
    try t.timing("picker.open_and_query", input_ns orelse return error.MissingInputFrame);
    try t.timing("picker.discovery_complete", discovery_ns orelse return error.MissingDiscoveryFrame);
    try t.timing("picker.preview_initial", preview_ns orelse return error.MissingPreviewFrame);

    // Clearing the query shows all files in raw path order with alpha selected.
    t.stage = "clear_query";
    const clear_start = try t.send("\x17");
    const clear_ns = try waitForState(t, clear_start, t.size, t.size, "complete", "");
    if (headerHas(t, ">alpha") or headerHas(t, ">a") or !rowHas(t, body_row, "alpha.txt") or
        !previewHas(t, "alpha preview body"))
        return error.WrongClearedList;
    try t.sample("picker.clear_query", clear_ns);

    // "b" matches bravo and every filler; bravo wins on basename preference and
    // fillers tie-break by raw path, exercising a full rerank of all candidates.
    t.stage = "rerank";
    const rerank_start = try t.send("b");
    const rerank_ns = try waitForState(t, rerank_start, t.size - 1, t.size, "complete", ">b");
    if (!rowHas(t, body_row, "bravo.txt") or
        !rowHas(t, body_row + 1, "bulk/d00/f_0000.dat") or
        !headerHas(t, ">b"))
        return error.WrongRerank;

    t.stage = "preview_switch";
    const switch_ns = if (previewHas(t, "bravo preview body")) rerank_ns else try waitForPreview(t, rerank_start, "bravo preview body");
    if (!findCount(t, t.size - 1, t.size, "complete") or
        !rowHas(t, body_row, "bravo.txt") or !previewHas(t, "bravo preview body") or
        previewHas(t, "alpha preview body") or previewHas(t, "Loading preview..."))
        return error.WrongPreviewSwitch;
    try t.timing("picker.rerank", rerank_ns);
    try t.sample("picker.preview_switch", switch_ns);

    // A bare Escape takes the terminal's 25 ms lone-ESC timeout. Cancelling
    // must restore every visible cell to the pre-open screen.
    t.stage = "cancel_after_preview";
    const esc_start = try t.send("\x1b");
    const esc_ns = try waitRestored(t, esc_start, &before_open);
    try t.sample("picker.cancel_esc25ms", esc_ns);

    // Queue an unambiguous Escape behind the open keys. This measures the
    // open/cancel pair, not the time taken by the join in isolation.
    t.stage = "cancel_during_discovery";
    const scan_start = try t.send(" f\x1b[27u");
    _ = try t.next(scan_start);
    if (!findCount(t, 0, 0, "scanning") or !rowHas(t, body_row, "Scanning files..."))
        return error.NotScanningBeforeCancel;
    const scan_cancel_ns = try waitRestored(t, scan_start, &before_open);
    try t.sample("picker.open_and_cancel", scan_cancel_ns);
}
