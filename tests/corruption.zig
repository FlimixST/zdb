//! Corruption, torn-tail, sector-reordering, and strict-recovery tests.

const std = @import("std");
const testing = std.testing;
const zdb = @import("zdb");

const Doc = struct {
    id: u64,
    slug: []const u8,
    value: u64 = 0,
};

const Schema = struct {
    docs: zdb.Table(Doc, .{ .unique = .{.slug} }),
};

const MemDb = zdb.Db(Schema, .{
    .storage = zdb.MemoryStorage,
    .concurrency = .single,
});

test "mid-log bit flip returns Corrupted; torn tail truncates unless strict_recovery" {
    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    {
        var db = try MemDb.open({}, testing.allocator, &storage, .{});
        defer db.deinit();
        try db.table(.docs).put(.{ .id = 1, .slug = "a", .value = 10 });
        try db.table(.docs).put(.{ .id = 2, .slug = "b", .value = 20 });
        try db.table(.docs).put(.{ .id = 3, .slug = "c", .value = 30 });
    }

    // Corrupt a byte in the first batch while later batches are intact.
    var mid_corrupt: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer mid_corrupt.deinit();
    try mid_corrupt.wal_bytes.appendSlice(testing.allocator, storage.wal_bytes.items);
    mid_corrupt.size_durable = storage.wal_bytes.items.len;
    mid_corrupt.corruptDurable(8);
    try testing.expectError(error.Corrupted, MemDb.open({}, testing.allocator, &mid_corrupt, .{}));

    // Append garbage tail after valid WAL.
    try storage.wal_bytes.appendSlice(testing.allocator, "partial-torn-tail");

    // Strict mode rejects torn tail.
    try testing.expectError(
        error.Corrupted,
        MemDb.open({}, testing.allocator, &storage, .{ .strict_recovery = true }),
    );

    // Default mode truncates torn tail and recovers all 3 committed docs.
    var db = try MemDb.open({}, testing.allocator, &storage, .{});
    defer db.deinit();
    try testing.expectEqual(@as(u64, 17), db.recoveryInfo().bytes_truncated);
    try testing.expectEqual(@as(u32, 3), db.table(.docs).count());
}

test "snapshot corruption is rejected on open" {
    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    {
        var db = try MemDb.open({}, testing.allocator, &storage, .{});
        defer db.deinit();
        try db.table(.docs).put(.{ .id = 1, .slug = "a", .value = 1 });
        try db.checkpoint();
    }

    const snap = storage.snapshot.?;
    snap[snap.len / 2] ^= 0x80;
    try testing.expectError(
        error.SnapshotCorrupted,
        MemDb.open({}, testing.allocator, &storage, .{}),
    );
}

test "out-of-order sector persistence in unsynced tail never exposes partial batch" {
    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    // Commit batch 1 durably.
    {
        var db = try MemDb.open({}, testing.allocator, &storage, .{});
        defer db.deinit();
        try db.table(.docs).put(.{ .id = 1, .slug = "durable", .value = 100 });
    }
    const durable_end = storage.size_durable;

    // Append a large multi-sector batch without marking it durable (buffered mode).
    const BufferedDb = zdb.Db(Schema, .{
        .storage = zdb.MemoryStorage,
        .concurrency = .single,
        .durability = .buffered,
    });
    {
        var db = try BufferedDb.open({}, testing.allocator, &storage, .{});
        defer db.deinit();
        var tx = try db.begin();
        defer tx.deinit();
        var buf: [32]u8 = undefined;
        for (2..40) |i| {
            const slug = std.fmt.bufPrint(&buf, "s-{d}", .{i}) catch unreachable;
            try tx.table(.docs).put(.{ .id = i, .slug = slug, .value = i * 10 });
        }
        try tx.commit();
    }

    // Keep later sectors while zeroing earlier sectors in the unsynced tail.
    const total_len = storage.wal_bytes.items.len;
    try testing.expect(total_len > durable_end + 1024);
    storage.crashSectors(512, 0b1010_1010, total_len);

    // Must either reject corrupted mid-batch or recover cleanly to batch 1 (never half-applied).
    if (MemDb.open({}, testing.allocator, &storage, .{})) |opened| {
        var db = opened;
        defer db.deinit();
        try testing.expectEqual(@as(u32, 1), db.table(.docs).count());
        try testing.expectEqual(@as(u64, 100), db.table(.docs).get(1).?.value);
    } else |err| {
        try testing.expectEqual(error.Corrupted, err);
    }
}

test "unknown table policy controls opening files with dropped tables" {
    const Extra = struct { id: u64, data: u32 };
    const OldSchema = struct {
        docs: zdb.Table(Doc, .{ .unique = .{.slug} }),
        legacy: zdb.Table(Extra, .{}),
    };
    const OldDb = zdb.Db(OldSchema, .{
        .storage = zdb.MemoryStorage,
        .concurrency = .single,
    });

    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    {
        var db = try OldDb.open({}, testing.allocator, &storage, .{});
        defer db.deinit();
        try db.table(.docs).put(.{ .id = 1, .slug = "keep", .value = 5 });
        try db.table(.legacy).put(.{ .id = 9, .data = 99 });
    }

    try testing.expectError(
        error.UnknownTable,
        MemDb.open({}, testing.allocator, &storage, .{ .unknown_tables = .error_on_unknown }),
    );

    var db = try MemDb.open({}, testing.allocator, &storage, .{ .unknown_tables = .ignore });
    defer db.deinit();
    try testing.expectEqual(@as(u32, 1), db.table(.docs).count());
    try testing.expectEqual(@as(u64, 5), db.table(.docs).get(1).?.value);
}
