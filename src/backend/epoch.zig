//! Epoch-Based Reclamation for wait-free RCU readers.
//!
//! Readers enter an epoch via a cache-line-aligned slot without taking any lock.
//! Writers retire replaced objects tagged with the current epoch and reclaim
//! them once all active readers have moved past that epoch.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const max_readers: usize = 128;
const inactive_epoch: u64 = std.math.maxInt(u64);

pub const DestroyFn = *const fn (gpa: Allocator, ptr: *anyopaque) void;

const Retired = struct {
    ptr: *anyopaque,
    destroy: DestroyFn,
    epoch: u64,
};

const ReaderSlot = struct {
    epoch: std.atomic.Value(u64) align(64) = .init(inactive_epoch),
};

pub const Guard = struct {
    collector: *Epoch,
    slot_index: usize,

    pub fn exit(guard: *Guard) void {
        guard.collector.slots[guard.slot_index].epoch.store(inactive_epoch, .release);
        guard.* = undefined;
    }
};

pub const Epoch = struct {
    global: std.atomic.Value(u64) = .init(1),
    next_hint: std.atomic.Value(usize) = .init(0),
    slots: [max_readers]ReaderSlot = @splat(.{}),
    retired: std.ArrayList(Retired) = .empty,

    pub fn init() Epoch {
        return .{};
    }

    pub fn deinit(self: *Epoch, gpa: Allocator) void {
        for (&self.slots) |*slot| {
            assert(slot.epoch.load(.acquire) == inactive_epoch);
        }
        for (self.retired.items) |item| {
            item.destroy(gpa, item.ptr);
        }
        self.retired.deinit(gpa);
        self.* = undefined;
    }

    threadlocal var tls_slot_hint: usize = max_readers;

    /// Acquires a reader slot and pins the current epoch. Lock-free and zero-alloc.
    pub fn enter(self: *Epoch) Guard {
        if (tls_slot_hint >= max_readers) {
            tls_slot_hint = self.next_hint.fetchAdd(1, .monotonic) % max_readers;
        }
        const start = tls_slot_hint;
        var spins: usize = 0;
        while (true) {
            for (0..max_readers) |offset| {
                const idx = (start + offset) % max_readers;
                const current = self.global.load(.acquire);
                if (self.slots[idx].epoch.cmpxchgWeak(
                    inactive_epoch,
                    current,
                    .acq_rel,
                    .monotonic,
                ) == null) {
                    return .{ .collector = self, .slot_index = idx };
                }
            }
            spins += 1;
            std.atomic.spinLoopHint();
            if (spins >= 1024) {
                std.Thread.yield() catch {};
                spins = 0;
            }
        }
    }

    /// Pre-allocates capacity in the retired queue so subsequent `retireAssumeCapacity`
    /// calls are infallible after WAL sync.
    pub fn reserve(self: *Epoch, gpa: Allocator, additional: usize) Allocator.Error!void {
        try self.retired.ensureUnusedCapacity(gpa, additional);
    }

    /// Schedules `ptr` for destruction without allocating. Requires prior `reserve`.
    pub fn retireAssumeCapacity(self: *Epoch, ptr: *anyopaque, destroy: DestroyFn) void {
        const current = self.global.load(.monotonic);
        self.retired.appendAssumeCapacity(.{
            .ptr = ptr,
            .destroy = destroy,
            .epoch = current,
        });
    }

    /// Schedules `ptr` for destruction after all current readers exit.
    /// Caller must hold the writer lock.
    pub fn retire(self: *Epoch, gpa: Allocator, ptr: *anyopaque, destroy: DestroyFn) Allocator.Error!void {
        try self.reserve(gpa, 1);
        self.retireAssumeCapacity(ptr, destroy);
    }

    /// Advances the global epoch and frees all objects no longer reachable by any reader.
    /// Caller must hold the writer lock.
    pub fn advanceAndReclaim(self: *Epoch, gpa: Allocator) void {
        _ = self.global.fetchAdd(1, .acq_rel);
        self.reclaim(gpa);
    }

    pub fn reclaim(self: *Epoch, gpa: Allocator) void {
        if (self.retired.items.len == 0) return;

        var min_epoch = self.global.load(.acquire);
        for (&self.slots) |*slot| {
            const slot_epoch = slot.epoch.load(.acquire);
            if (slot_epoch < min_epoch) {
                min_epoch = slot_epoch;
            }
        }

        var write_idx: usize = 0;
        for (self.retired.items) |item| {
            if (item.epoch < min_epoch) {
                item.destroy(gpa, item.ptr);
            } else {
                self.retired.items[write_idx] = item;
                write_idx += 1;
            }
        }
        self.retired.items.len = write_idx;
    }
};

const testing = std.testing;

test "epoch delays reclamation while a reader guard is active" {
    const Counter = struct {
        freed: *usize,
        fn destroy(gpa: Allocator, ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.freed.* += 1;
            gpa.destroy(self);
        }
    };

    var collector: Epoch = .init();
    defer collector.deinit(testing.allocator);

    var freed: usize = 0;
    const obj = try testing.allocator.create(Counter);
    obj.* = .{ .freed = &freed };

    var guard = collector.enter();
    try collector.retire(testing.allocator, obj, Counter.destroy);
    collector.advanceAndReclaim(testing.allocator);
    try testing.expectEqual(@as(usize, 0), freed);

    guard.exit();
    collector.advanceAndReclaim(testing.allocator);
    try testing.expectEqual(@as(usize, 1), freed);
}
