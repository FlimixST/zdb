//! Thread-safe tracking allocator for measuring per-operation allocations and memory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Snapshot = struct {
    allocs: usize,
    bytes: usize,
    live: usize,
    peak: usize,
};

pub const TrackingAllocator = struct {
    parent: Allocator,
    allocs: std.atomic.Value(usize) = .init(0),
    bytes: std.atomic.Value(usize) = .init(0),
    live: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),

    pub fn init(parent: Allocator) TrackingAllocator {
        return .{ .parent = parent };
    }

    pub fn allocator(self: *TrackingAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    pub fn resetWindow(self: *TrackingAllocator) void {
        self.allocs.store(0, .monotonic);
        self.bytes.store(0, .monotonic);
        const cur = self.live.load(.monotonic);
        self.peak.store(cur, .monotonic);
    }

    pub fn snapshot(self: *const TrackingAllocator) Snapshot {
        return .{
            .allocs = self.allocs.load(.monotonic),
            .bytes = self.bytes.load(.monotonic),
            .live = self.live.load(.monotonic),
            .peak = self.peak.load(.monotonic),
        };
    }

    fn recordAlloc(self: *TrackingAllocator, len: usize) void {
        _ = self.allocs.fetchAdd(1, .monotonic);
        _ = self.bytes.fetchAdd(len, .monotonic);
        const new_live = self.live.fetchAdd(len, .monotonic) + len;
        var cur_peak = self.peak.load(.monotonic);
        while (new_live > cur_peak) {
            cur_peak = self.peak.cmpxchgWeak(cur_peak, new_live, .monotonic, .monotonic) orelse break;
        }
    }

    fn recordFree(self: *TrackingAllocator, len: usize) void {
        _ = self.live.fetchSub(len, .monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.parent.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.recordAlloc(len);
        return ptr;
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.parent.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            _ = self.bytes.fetchAdd(delta, .monotonic);
            const new_live = self.live.fetchAdd(delta, .monotonic) + delta;
            var cur_peak = self.peak.load(.monotonic);
            while (new_live > cur_peak) {
                cur_peak = self.peak.cmpxchgWeak(cur_peak, new_live, .monotonic, .monotonic) orelse break;
            }
        } else if (memory.len > new_len) {
            self.recordFree(memory.len - new_len);
        }
        return true;
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.parent.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) {
            self.recordAlloc(new_len - memory.len);
        } else if (memory.len > new_len) {
            self.recordFree(memory.len - new_len);
        }
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(memory, alignment, ret_addr);
        self.recordFree(memory.len);
    }
};
