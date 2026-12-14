const std = @import("std");

const ChunkSize = 1024;

const Chunk = [ChunkSize]u8;
const ChunkPool = std.heap.MemoryPool(Chunk);

const Storage = struct {
    alloc: std.mem.Allocator,
    nodes: std.heap.MemoryPool(Node) = .empty,
    chunks: ChunkPool = .empty,

    fn deinit(self: *Storage) void {
        self.chunks.deinit(self.alloc);
        self.nodes.deinit(self.alloc);
    }
};

/// A zero-based position. Rows are separated by LF bytes.
pub const Point = struct {
    row: usize,
    /// Byte offset within the row.
    column: usize,
};

pub const Rope = struct {
    root: *Node,
    storage: Storage,

    const Self = @This();

    pub fn init(initial_text: []const u8, alloc: std.mem.Allocator) !Self {
        var storage: Storage = .{ .alloc = alloc };
        errdefer storage.deinit();
        const root = try Node.initTree(&storage, initial_text);

        return Self{
            .root = root,
            .storage = storage,
        };
    }

    pub fn deinit(self: *Self) void {
        self.storage.deinit();
    }

    pub fn length(self: *const Self) usize {
        return self.root.summary().bytes;
    }

    pub fn lineCount(self: *const Self) usize {
        return self.root.summary().lines + 1;
    }

    /// Insert at a byte offset in `[0, length()]`.
    pub fn insert(self: *Self, offset: usize, text: []const u8) std.mem.Allocator.Error!void {
        self.root = try Node.insert(&self.storage, self.root, offset, text);
    }

    /// Delete the half-open byte range `[start, end)`, with `start <= end <= length()`.
    pub fn deleteRange(self: *Self, start: usize, end: usize) void {
        self.root = Node.deleteRange(&self.storage, self.root, start, end);
    }

    /// Read the byte at `index`, which must be less than `length()`.
    pub fn byteAt(self: *const Self, index: usize) u8 {
        return self.root.byteAt(index);
    }

    /// Copy the byte range `[start, start + dest.len)` into `dest`; it must end at or before `length()`.
    pub fn copyRange(self: *const Self, start: usize, dest: []u8) void {
        std.debug.assert(start <= self.length() and dest.len <= self.length() - start);
        self.root.copyRange(start, dest);
    }

    /// The bytes from `offset` to the end of the leaf that holds them, read in
    /// place. `offset` must be at most `length()`; the result is empty only at
    /// `length()`. Any edit invalidates the result.
    pub fn chunkAt(self: *const Self, offset: usize) []const u8 {
        std.debug.assert(offset <= self.length());
        return self.root.chunk(offset, .after);
    }

    /// Borrow the leaf prefix ending just before `offset`, in source order.
    /// Empty only at zero. Any edit invalidates the result.
    pub fn chunkBefore(self: *const Self, offset: usize) []const u8 {
        std.debug.assert(offset <= self.length());
        return self.root.chunk(offset, .before);
    }

    /// Convert a byte offset in `[0, length()]` to its point.
    pub fn offsetToPoint(self: *const Self, offset: usize) Point {
        const row = self.root.linesBefore(offset);
        return .{ .row = row, .column = offset - self.root.lineStart(row) };
    }

    /// Convert a point to its byte offset. `point.row` must be less than
    /// `lineCount()`, and `point.column` at most that row's length without its LF.
    pub fn pointToOffset(self: *const Self, point: Point) usize {
        const start = self.root.lineStart(point.row);
        // Finding the row's end costs another descent, so check the column
        // only when safety checks are on.
        if (std.debug.runtime_safety) {
            const end = if (point.row + 1 < self.lineCount())
                self.root.lineStart(point.row + 1) - 1
            else
                self.length();
            std.debug.assert(point.column <= end - start);
        }
        return start + point.column;
    }
};

pub const Summary = struct {
    bytes: usize = 0,
    lines: usize = 0,

    pub fn add(a: Summary, b: Summary) Summary {
        return .{
            .bytes = a.bytes + b.bytes,
            .lines = a.lines + b.lines,
        };
    }
};

pub const Node = union(enum) {
    internal: Internal,
    leaf: Leaf,

    pub const Internal = struct {
        left: *Node,
        right: *Node,
        left_summary: Summary,
        total_summary: Summary,
        height: u8,
    };

    pub const Leaf = struct {
        buf: *align(ChunkPool.item_alignment.toByteUnits()) Chunk,
        len: u16,
        lines: u16,

        fn slice(self: *const Leaf) []const u8 {
            return self.buf[0..self.len];
        }

        fn insert(self: *Leaf, index: usize, text: []const u8) void {
            const new_len = @as(usize, self.len) + text.len;
            std.mem.copyBackwards(
                u8,
                self.buf[index + text.len .. new_len],
                self.buf[index..self.len],
            );
            @memcpy(self.buf[index .. index + text.len], text);
            self.len = @intCast(new_len);
            self.lines += @intCast(std.mem.count(u8, text, "\n"));
        }
    };

    const SplitResult = struct {
        left: ?*Node,
        right: ?*Node,
    };

    fn initLeaf(storage: *Storage, data: []const u8) !*Node {
        std.debug.assert(data.len <= ChunkSize);
        const node = try storage.nodes.create(storage.alloc);
        errdefer storage.nodes.destroy(node);
        const buf = try storage.chunks.create(storage.alloc);
        @memcpy(buf[0..data.len], data);
        node.* = .{ .leaf = .{
            .buf = buf,
            .len = @intCast(data.len),
            .lines = @intCast(std.mem.count(u8, data, "\n")),
        } };
        return node;
    }

    fn initTree(storage: *Storage, data: []const u8) std.mem.Allocator.Error!*Node {
        if (data.len <= ChunkSize) return initLeaf(storage, data);

        const chunks = 1 + (data.len - 1) / ChunkSize;
        const mid = (chunks / 2) * ChunkSize;
        const left = try initTree(storage, data[0..mid]);
        errdefer left.deinit(storage);
        const right = try initTree(storage, data[mid..]);
        errdefer right.deinit(storage);
        const node = try storage.nodes.create(storage.alloc);
        node.setInternal(left, right);
        return node;
    }

    fn clear(self: *Node, storage: *Storage) *Node {
        var node = self;
        while (node.* == .internal) {
            const in = node.internal;
            in.right.deinit(storage);
            storage.nodes.destroy(node);
            node = in.left;
        }
        node.leaf.len = 0;
        node.leaf.lines = 0;
        return node;
    }

    fn setInternal(node: *Node, left: *Node, right: *Node) void {
        node.* = .{
            .internal = .{
                .left = left,
                .right = right,
                .left_summary = undefined,
                .total_summary = undefined,
                .height = undefined,
            },
        };
        node.update();
    }

    fn deinit(self: *Node, storage: *Storage) void {
        switch (self.*) {
            .leaf => |lf| storage.chunks.destroy(lf.buf),
            .internal => |in| {
                in.left.deinit(storage);
                in.right.deinit(storage);
            },
        }
        storage.nodes.destroy(self);
    }

    fn summary(self: *const Node) Summary {
        return switch (self.*) {
            .internal => |in| in.total_summary,
            .leaf => |lf| .{ .bytes = lf.len, .lines = lf.lines },
        };
    }

    fn height(self: *const Node) u8 {
        return switch (self.*) {
            .leaf => 1,
            .internal => |in| in.height,
        };
    }

    fn balanceFactor(self: *const Node) i16 {
        return switch (self.*) {
            .leaf => 0,
            .internal => |in| @as(i16, in.left.height()) - @as(i16, in.right.height()),
        };
    }

    fn update(self: *Node) void {
        switch (self.*) {
            .leaf => {},
            .internal => |*in| {
                const l_sum = in.left.summary();
                const r_sum = in.right.summary();
                in.left_summary = l_sum;
                in.total_summary = Summary.add(l_sum, r_sum);
                in.height = 1 + @max(in.left.height(), in.right.height());
            },
        }
    }

    fn byteAt(self: *const Node, index: usize) u8 {
        std.debug.assert(index < self.summary().bytes);
        var curr = self;
        var rem = index;
        while (true) {
            switch (curr.*) {
                .leaf => |*lf| return lf.buf[rem],
                .internal => |in| {
                    if (rem < in.left_summary.bytes) {
                        curr = in.left;
                    } else {
                        rem -= in.left_summary.bytes;
                        curr = in.right;
                    }
                },
            }
        }
    }

    fn copyRange(self: *const Node, start: usize, dest: []u8) void {
        switch (self.*) {
            .leaf => |*lf| @memcpy(dest, lf.slice()[start..][0..dest.len]),
            .internal => |in| {
                const left_bytes = in.left_summary.bytes;
                if (start >= left_bytes) return in.right.copyRange(start - left_bytes, dest);
                const from_left = @min(dest.len, left_bytes - start);
                in.left.copyRange(start, dest[0..from_left]);
                if (from_left < dest.len) in.right.copyRange(0, dest[from_left..]);
            },
        }
    }

    fn chunk(self: *const Node, offset: usize, comptime side: enum { before, after }) []const u8 {
        var curr = self;
        var rem = offset;
        while (true) {
            switch (curr.*) {
                .leaf => |*lf| return if (side == .before) lf.slice()[0..rem] else lf.slice()[rem..],
                .internal => |in| {
                    if (rem < in.left_summary.bytes or (side == .before and rem == in.left_summary.bytes)) {
                        curr = in.left;
                    } else {
                        rem -= in.left_summary.bytes;
                        curr = in.right;
                    }
                },
            }
        }
    }

    /// Count the LF bytes in `[0, offset)`.
    fn linesBefore(self: *const Node, offset: usize) usize {
        std.debug.assert(offset <= self.summary().bytes);
        var curr = self;
        var rem = offset;
        var lines: usize = 0;
        while (true) {
            switch (curr.*) {
                .leaf => |*lf| return lines + std.mem.count(u8, lf.slice()[0..rem], "\n"),
                .internal => |in| {
                    if (rem < in.left_summary.bytes) {
                        curr = in.left;
                    } else {
                        rem -= in.left_summary.bytes;
                        lines += in.left_summary.lines;
                        curr = in.right;
                    }
                },
            }
        }
    }

    /// Find the byte offset where zero-based row `row` starts, just past the
    /// `row`-th LF.
    fn lineStart(self: *const Node, row: usize) usize {
        std.debug.assert(row <= self.summary().lines);
        if (row == 0) return 0;
        var curr = self;
        var rem = row;
        var offset: usize = 0;
        while (true) {
            switch (curr.*) {
                .leaf => |*lf| {
                    var index: usize = 0;
                    for (0..rem) |_| index = std.mem.findScalarPos(u8, lf.slice(), index, '\n').? + 1;
                    return offset + index;
                },
                .internal => |in| {
                    if (rem <= in.left_summary.lines) {
                        curr = in.left;
                    } else {
                        rem -= in.left_summary.lines;
                        offset += in.left_summary.bytes;
                        curr = in.right;
                    }
                },
            }
        }
    }

    // AVL Tree Rebalancing

    fn rotateRight(y: *Node) *Node {
        const x = y.internal.left;
        const t2 = x.internal.right;

        x.internal.right = y;
        y.internal.left = t2;

        y.update();
        x.update();
        return x;
    }

    fn rotateLeft(x: *Node) *Node {
        const y = x.internal.right;
        const t2 = y.internal.left;

        y.internal.left = x;
        x.internal.right = t2;

        x.update();
        y.update();
        return y;
    }

    fn rebalance(node: *Node) *Node {
        node.update();
        const bf = node.balanceFactor();

        if (bf > 1) {
            if (node.internal.left.balanceFactor() < 0) {
                node.internal.left = rotateLeft(node.internal.left);
            }
            return rotateRight(node);
        }
        if (bf < -1) {
            if (node.internal.right.balanceFactor() > 0) {
                node.internal.right = rotateRight(node.internal.right);
            }
            return rotateLeft(node);
        }
        return node;
    }

    // Concat & Split

    fn concat(storage: *Storage, left_opt: ?*Node, right_opt: ?*Node) !?*Node {
        const left = left_opt orelse return right_opt;
        const right = right_opt orelse return left;
        return try join(storage, left, right, null);
    }

    fn joinWithParent(storage: *Storage, left: *Node, right: *Node, parent: *Node) *Node {
        // A supplied parent lets the join finish without allocating.
        return join(storage, left, right, parent) catch unreachable;
    }

    fn join(
        storage: *Storage,
        left: *Node,
        right: *Node,
        parent: ?*Node,
    ) std.mem.Allocator.Error!*Node {
        if (left.* == .leaf and right.* == .leaf) {
            const total_len = @as(usize, left.leaf.len) + @as(usize, right.leaf.len);
            if (total_len <= ChunkSize) {
                @memcpy(
                    left.leaf.buf[left.leaf.len..total_len],
                    right.leaf.slice(),
                );
                left.leaf.len = @intCast(total_len);
                left.leaf.lines += right.leaf.lines;
                storage.chunks.destroy(right.leaf.buf);
                storage.nodes.destroy(right);
                if (parent) |node| storage.nodes.destroy(node);
                return left;
            }
        }

        const hl = left.height();
        const hr = right.height();

        if (hl > hr + 1) {
            left.internal.right = try join(storage, left.internal.right, right, parent);
            return rebalance(left);
        } else if (hr > hl + 1) {
            right.internal.left = try join(storage, left, right.internal.left, parent);
            return rebalance(right);
        }

        const node = parent orelse try storage.nodes.create(storage.alloc);
        node.setInternal(left, right);
        return node;
    }

    fn splitLeaf(storage: *Storage, node: *Node, index: usize) !*Node {
        const left = &node.leaf;
        const right = try initLeaf(storage, left.slice()[index..]);
        left.len = @intCast(index);
        left.lines -= right.leaf.lines;
        return right;
    }

    fn split(storage: *Storage, node: *Node, index: usize) std.mem.Allocator.Error!SplitResult {
        const total = node.summary().bytes;
        if (index == 0) return .{ .left = null, .right = node };
        if (index >= total) return .{ .left = node, .right = null };

        switch (node.*) {
            .leaf => return .{ .left = node, .right = try splitLeaf(storage, node, index) },
            .internal => |in| {
                const left_bytes = in.left_summary.bytes;
                const left_child = in.left;
                const right_child = in.right;

                if (index == left_bytes) {
                    storage.nodes.destroy(node);
                    return .{ .left = left_child, .right = right_child };
                } else if (index < left_bytes) {
                    const sub = try split(storage, left_child, index);
                    return .{
                        .left = sub.left,
                        .right = joinWithParent(storage, sub.right.?, right_child, node),
                    };
                } else {
                    const sub = try split(storage, right_child, index - left_bytes);
                    return .{
                        .left = joinWithParent(storage, left_child, sub.left.?, node),
                        .right = sub.right,
                    };
                }
            },
        }
    }

    // Insert & Delete

    fn insert(storage: *Storage, root: *Node, index: usize, text: []const u8) std.mem.Allocator.Error!*Node {
        const len = root.summary().bytes;
        std.debug.assert(index <= len);
        if (text.len == 0) return root;

        if (text.len <= ChunkSize / 2) {
            return insertSmall(storage, root, index, text);
        }
        if (root.* == .leaf and text.len <= ChunkSize - @as(usize, root.leaf.len)) {
            root.leaf.insert(index, text);
            return root;
        }

        const middle = try initTree(storage, text);
        errdefer middle.deinit(storage);
        if (len == 0) {
            root.deinit(storage);
            return middle;
        }
        if (index == 0) return (try concat(storage, middle, root)).?;
        if (index == len) return (try concat(storage, root, middle)).?;

        // Reserve both joins before splitting the live tree. The split can
        // only fail before it changes the tree, when allocating a leaf.
        const left_parent = try storage.nodes.create(storage.alloc);
        errdefer storage.nodes.destroy(left_parent);
        const right_parent = try storage.nodes.create(storage.alloc);
        errdefer storage.nodes.destroy(right_parent);
        const parts = try split(storage, root, index);
        const left_mid = joinWithParent(storage, parts.left.?, middle, left_parent);
        return joinWithParent(storage, left_mid, parts.right.?, right_parent);
    }

    fn insertSmall(storage: *Storage, node: *Node, index: usize, text: []const u8) std.mem.Allocator.Error!*Node {
        switch (node.*) {
            .leaf => |*lf| {
                if (text.len <= ChunkSize - @as(usize, lf.len)) {
                    lf.insert(index, text);
                    return node;
                }

                const parent = try storage.nodes.create(storage.alloc);
                errdefer storage.nodes.destroy(parent);
                const mid = lf.len / 2;
                const right = try splitLeaf(storage, node, mid);
                if (index <= mid) {
                    lf.insert(index, text);
                } else {
                    right.leaf.insert(index - mid, text);
                }
                parent.setInternal(node, right);
                return parent;
            },
            .internal => |*in| {
                if (index <= in.left_summary.bytes) {
                    in.left = try insertSmall(storage, in.left, index, text);
                } else {
                    in.right = try insertSmall(storage, in.right, index - in.left_summary.bytes, text);
                }
                return rebalance(node);
            },
        }
    }

    fn deleteRange(storage: *Storage, root: *Node, start: usize, end: usize) *Node {
        const len = root.summary().bytes;
        std.debug.assert(start <= end and end <= len);
        if (start == end) return root;
        if (start == 0 and end == len) return root.clear(storage);
        return root.deletePartial(storage, start, end).?;
    }

    fn deletePartial(node: *Node, storage: *Storage, start: usize, end: usize) ?*Node {
        if (start == 0 and end == node.summary().bytes) {
            node.deinit(storage);
            return null;
        }
        switch (node.*) {
            .leaf => |*lf| {
                const new_len = @as(usize, lf.len) - (end - start);
                lf.lines -= @intCast(std.mem.count(u8, lf.buf[start..end], "\n"));
                std.mem.copyForwards(u8, lf.buf[start..new_len], lf.buf[end..lf.len]);
                lf.len = @intCast(new_len);
                return node;
            },
            .internal => |in| {
                const left_bytes = in.left_summary.bytes;
                const left = if (start < left_bytes)
                    in.left.deletePartial(storage, start, @min(end, left_bytes))
                else
                    in.left;
                const right = if (end > left_bytes)
                    in.right.deletePartial(storage, start -| left_bytes, end - left_bytes)
                else
                    in.right;

                if (left != null and right != null) {
                    return joinWithParent(storage, left.?, right.?, node);
                }
                storage.nodes.destroy(node);
                return left orelse right;
            },
        }
    }
};

test "Rope edits preserve summaries and balance" {
    var rope = try Rope.init("Hello world!", std.testing.allocator);
    defer rope.deinit();

    try rope.insert(5, ",");
    try rope.insert(6, " zig");
    try std.testing.expectEqual(@as(usize, 17), rope.length());
    try std.testing.expectEqual(@as(u8, 'z'), rope.byteAt(7));

    for (0..150) |_| try rope.insert(rope.length(), "Line of text inside the rope\n");
    try std.testing.expectEqual(@as(usize, 151), rope.lineCount());
    try std.testing.expect(rope.root.height() <= 6);

    const before_len = rope.length();
    rope.deleteRange(5, 7);
    try std.testing.expectEqual(before_len - 2, rope.length());
    try std.testing.expectEqual(@as(u8, 'z'), rope.byteAt(5));
}

test "Rope preserves text across pool growth and reuses freed storage" {
    const prefix = "prefix\n";
    const suffix = "suffix";
    const original = prefix ++ suffix;
    const line = "0123456789abcdef\n";
    const repeats = 4 * ChunkSize;
    var expected: [prefix.len + line.len * repeats + suffix.len]u8 = undefined;
    const pasted = expected[prefix.len..][0 .. line.len * repeats];
    @memcpy(expected[0..prefix.len], prefix);
    for (0..repeats) |i| @memcpy(pasted[i * line.len ..][0..line.len], line);
    @memcpy(expected[expected.len - suffix.len ..], suffix);

    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rope = try Rope.init(original, backing.allocator());
    defer rope.deinit();

    for (0..2) |_| {
        try rope.insert(prefix.len, pasted);
        try std.testing.expectEqual(expected.len, rope.length());
        try std.testing.expectEqual(repeats + 2, rope.lineCount());
        for (&expected, 0..) |byte, i| try std.testing.expectEqual(byte, rope.byteAt(i));

        backing.fail_index = backing.alloc_index;
        backing.resize_fail_index = backing.resize_index;
        rope.deleteRange(prefix.len, prefix.len + pasted.len);
        try std.testing.expectEqual(original.len, rope.length());
        for (original, 0..) |byte, i| try std.testing.expectEqual(byte, rope.byteAt(i));
    }
}

test "Rope keeps its text when allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn paste(alloc: std.mem.Allocator) !void {
            const prefix = "prefix\n";
            var original: [prefix.len + ChunkSize]u8 = @splat('x');
            @memcpy(original[0..prefix.len], prefix);
            const pasted: [6 * ChunkSize]u8 = @splat('\n');
            var rope = try Rope.init(&original, alloc);
            defer rope.deinit();

            rope.insert(prefix.len, &pasted) catch |err| {
                try std.testing.expectEqual(original.len, rope.length());
                for (&original, 0..) |byte, i| {
                    try std.testing.expectEqual(byte, rope.byteAt(i));
                }
                return err;
            };
        }
    }.paste, .{});
}

test "Rope copies byte ranges across leaves" {
    var text: [3 * ChunkSize + 17]u8 = undefined;
    for (&text, 0..) |*byte, i| byte.* = 'a' + @as(u8, @intCast(i % 23));
    var rope = try Rope.init(&text, std.testing.allocator);
    defer rope.deinit();

    var all: [text.len]u8 = undefined;
    rope.copyRange(0, &all);
    try std.testing.expectEqualSlices(u8, &text, &all);

    const start = ChunkSize / 2;
    var middle: [2 * ChunkSize]u8 = undefined;
    rope.copyRange(start, &middle);
    try std.testing.expectEqualSlices(u8, text[start..][0..middle.len], &middle);
}

test "Rope reads its text in place one leaf at a time" {
    var text: [3 * ChunkSize + 17]u8 = undefined;
    for (&text, 0..) |*byte, i| byte.* = 'a' + @as(u8, @intCast(i % 23));
    var rope = try Rope.init(&text, std.testing.allocator);
    defer rope.deinit();

    // Starting inside a leaf returns the rest of that leaf.
    try std.testing.expectEqualSlices(u8, text[10..ChunkSize], rope.chunkAt(10));

    var offset: usize = 10;
    while (offset < text.len) {
        const chunk = rope.chunkAt(offset);
        try std.testing.expect(chunk.len > 0);
        try std.testing.expectEqualSlices(u8, text[offset..][0..chunk.len], chunk);
        offset += chunk.len;
    }
    try std.testing.expectEqual(@as(usize, 0), rope.chunkAt(text.len).len);
    try std.testing.expectEqualSlices(u8, text[ChunkSize..][0..10], rope.chunkBefore(ChunkSize + 10));
    while (offset > 0) {
        const chunk = rope.chunkBefore(offset);
        try std.testing.expect(chunk.len > 0);
        try std.testing.expectEqualSlices(u8, text[offset - chunk.len .. offset], chunk);
        offset -= chunk.len;
    }
    try std.testing.expectEqual(0, rope.chunkBefore(0).len);
}

test "Rope converts offsets and points like a linear scan" {
    var empty = try Rope.init("", std.testing.allocator);
    defer empty.deinit();
    try std.testing.expectEqual(Point{ .row = 0, .column = 0 }, empty.offsetToPoint(0));
    try std.testing.expectEqual(@as(usize, 0), empty.pointToOffset(.{ .row = 0, .column = 0 }));

    // Leaves split this text at bytes 1024, 2048, and 3072. LFs sit on both
    // sides of the first split and start the last leaf, the third leaf has
    // none, and the text ends with an LF.
    var text: [3 * ChunkSize + 17]u8 = @splat('x');
    for ([_]usize{ 5, ChunkSize - 1, ChunkSize, 3 * ChunkSize, text.len - 1 }) |i| text[i] = '\n';
    var rope = try Rope.init(&text, std.testing.allocator);
    defer rope.deinit();

    var expected: Point = .{ .row = 0, .column = 0 };
    for (0..text.len + 1) |offset| {
        try std.testing.expectEqual(expected, rope.offsetToPoint(offset));
        try std.testing.expectEqual(offset, rope.pointToOffset(expected));
        if (offset < text.len and text[offset] == '\n') {
            expected = .{ .row = expected.row + 1, .column = 0 };
        } else {
            expected.column += 1;
        }
    }
}
