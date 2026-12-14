//! Fuzz targets for untrusted TLV decoding and WAL/Snapshot recovery.

const std = @import("std");
const testing = std.testing;
const zdb = @import("zdb");

const Meta = union(enum) {
    none,
    note: []const u8,
    score: i32,
};

const Doc = struct {
    id: u64,
    slug: []const u8,
    likes: u32 = 0,
    bio: ?[]const u8 = null,
    meta: Meta = .none,
};

const Schema = struct {
    docs: zdb.Table(Doc, .{ .unique = .{.slug} }),
};

const MemDb = zdb.Db(Schema, .{
    .storage = zdb.MemoryStorage,
    .concurrency = .single,
});

fn fuzzCodec(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    if (zdb.codec.decode(Doc, testing.allocator, input)) |doc| {
        defer zdb.free(Doc, testing.allocator, doc);
        const reencoded = try zdb.codec.encodeAlloc(Doc, testing.allocator, doc);
        defer testing.allocator.free(reencoded);
        const decoded2 = try zdb.codec.decode(Doc, testing.allocator, reencoded);
        defer zdb.free(Doc, testing.allocator, decoded2);
        try testing.expect(zdb.codec.eql(Doc, doc, decoded2));
    } else |_| {}
}

fn fuzzWalRecovery(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    try storage.wal_bytes.appendSlice(testing.allocator, input);
    storage.size_durable = input.len;

    if (MemDb.open({}, testing.allocator, &storage, .{})) |opened| {
        var db = opened;
        defer db.deinit();
    } else |_| {}
}

fn fuzzSnapshotRecovery(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    storage.snapshot = try testing.allocator.dupe(u8, input);

    if (MemDb.open({}, testing.allocator, &storage, .{})) |opened| {
        var db = opened;
        defer db.deinit();
    } else |_| {}
}

test "fuzz TLV codec" {
    const valid = try zdb.codec.encodeAlloc(Doc, testing.allocator, .{
        .id = 1,
        .slug = "seed",
        .likes = 42,
        .bio = "hello",
        .meta = .{ .note = "tag" },
    });
    defer testing.allocator.free(valid);

    try testing.fuzz({}, fuzzCodec, .{ .corpus = &.{ "", valid } });
}

test "fuzz WAL recovery" {
    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();
    {
        var db = try MemDb.open({}, testing.allocator, &storage, .{});
        defer db.deinit();
        try db.table(.docs).put(.{ .id = 1, .slug = "a", .likes = 5 });
        _ = try db.table(.docs).patch(1, .{ .likes = 9 });
    }
    try testing.fuzz({}, fuzzWalRecovery, .{ .corpus = &.{ "", storage.wal_bytes.items } });
}

test "fuzz snapshot recovery" {
    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();
    {
        var db = try MemDb.open({}, testing.allocator, &storage, .{});
        defer db.deinit();
        try db.table(.docs).put(.{ .id = 1, .slug = "a", .likes = 5 });
        try db.checkpoint();
    }
    try testing.fuzz({}, fuzzSnapshotRecovery, .{ .corpus = &.{ "", storage.snapshot.? } });
}
