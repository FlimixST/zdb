const std = @import("std");
const testing = std.testing;
const zdb = @import("zdb");

test {
    _ = @import("allocation.zig");
    _ = @import("corruption.zig");
    _ = @import("ledger.zig");
}

const Role = enum(u8) { member, admin };

const Meta = union(enum) {
    none,
    note: []const u8,
    level: u16,
};

const User = struct {
    id: u64,
    slug: []const u8,
    role: Role = .member,
    likes: u32 = 0,
    bio: ?[]const u8 = null,
    meta: Meta = .none,
};

const Note = struct {
    key: []const u8,
    body: []const u8,
};

const Schema = struct {
    users: zdb.Table(User, .{
        .unique = .{.slug},
        .index = .{.role},
    }),
    notes: zdb.Table(Note, .{
        .pk = .key,
    }),
};

const MemDb = zdb.Db(Schema, .{
    .storage = zdb.MemoryStorage,
    .concurrency = .single,
    .durability = .sync,
});

const SharedMemDb = zdb.Db(Schema, .{
    .storage = zdb.MemoryStorage,
    .concurrency = .shared,
    .durability = .sync,
});

test "crud, indexes, range, prefix, and delta patch write amplification" {
    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    var db = try MemDb.open({}, testing.allocator, &storage, .{});
    defer db.deinit();

    const users = db.table(.users);
    const notes = db.table(.notes);

    const big_bio_arr: [2048]u8 = @splat('x');
    const big_bio: []const u8 = &big_bio_arr;
    try users.insert(.{
        .id = 1,
        .slug = "alice",
        .role = .admin,
        .likes = 10,
        .bio = big_bio,
        .meta = .{ .note = "founder" },
    });
    try testing.expectError(error.AlreadyExists, users.insert(.{ .id = 1, .slug = "dup" }));
    try testing.expectError(error.UniqueViolation, users.insert(.{ .id = 2, .slug = "alice" }));
    try users.put(.{ .id = 2, .slug = "bob", .role = .admin, .likes = 1 });
    try users.put(.{ .id = 3, .slug = "carol", .role = .member, .likes = 2 });

    // Delta patch should write a tiny record instead of the 2 KiB bio.
    const log_before = db.logSize();
    try testing.expect(try users.patch(1, .{ .likes = 42 }));
    const delta_bytes = db.logSize() - log_before;
    try testing.expect(delta_bytes < 128);

    try testing.expectEqual(@as(u32, 42), users.get(1).?.likes);
    try testing.expectEqualStrings(big_bio, users.get(1).?.bio.?);
    try testing.expectEqual(@as(u64, 2), users.by(.slug, "bob").?.id);

    // Non-unique index lookup and primary key range scan.
    {
        var view = db.read();
        defer view.deinit();

        var admins = view.table(.users).find(.role, .admin);
        try testing.expectEqual(@as(u64, 1), admins.next().?.id);
        try testing.expectEqual(@as(u64, 2), admins.next().?.id);
        try testing.expect(admins.next() == null);

        var r = view.table(.users).range(2, 3, true);
        try testing.expectEqual(@as(u64, 2), r.next().?.id);
        try testing.expectEqual(@as(u64, 3), r.next().?.id);
        try testing.expect(r.next() == null);
    }

    // String primary key with prefix scan.
    try notes.putMany(&.{
        .{ .key = "app:1", .body = "first" },
        .{ .key = "app:2", .body = "second" },
        .{ .key = "sys:1", .body = "other" },
    });
    {
        var view = db.read();
        defer view.deinit();
        var it = view.table(.notes).prefix("app:");
        try testing.expectEqualStrings("first", it.next().?.body);
        try testing.expectEqualStrings("second", it.next().?.body);
        try testing.expect(it.next() == null);
    }

    // Reopen from WAL and verify delta patch replayed accurately.
    db.deinit();
    db = try MemDb.open({}, testing.allocator, &storage, .{});
    try testing.expectEqual(@as(u32, 42), db.table(.users).get(1).?.likes);
    try testing.expectEqualStrings(big_bio, db.table(.users).get(1).?.bio.?);
    try testing.expectEqual(@as(u32, 3), db.table(.notes).count());
}

test "raii transaction rollback and mvcc snapshot isolation" {
    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    var db = try MemDb.open({}, testing.allocator, &storage, .{});
    defer db.deinit();

    try db.table(.users).put(.{ .id = 1, .slug = "alice", .likes = 1 });

    // Pin an MVCC snapshot before modifying.
    var snap = db.read();
    defer snap.deinit();

    // Uncommitted transaction automatically rolls back on deinit.
    {
        var tx = try db.begin();
        defer tx.deinit();
        try tx.table(.users).put(.{ .id = 2, .slug = "bob", .likes = 9 });
        try testing.expect(try tx.table(.users).patch(1, .{ .likes = 99 }));
        try testing.expectEqual(@as(u32, 2), tx.table(.users).count());
        // Snapshot still sees old state.
        try testing.expectEqual(@as(u32, 1), snap.table(.users).count());
        try testing.expectEqual(@as(u32, 1), snap.table(.users).get(1).?.likes);
    }

    // Rolled back cleanly.
    try testing.expectEqual(@as(u32, 1), db.table(.users).count());
    try testing.expectEqual(@as(u32, 1), db.table(.users).get(1).?.likes);

    // Commit a new transaction while `snap` is still alive.
    {
        var tx = try db.begin();
        defer tx.deinit();
        try tx.table(.users).put(.{ .id = 2, .slug = "bob", .likes = 5 });
        try tx.commit();
    }

    try testing.expectEqual(@as(u32, 2), db.table(.users).count());
    try testing.expectEqual(@as(u32, 1), snap.table(.users).count());
}

test "zero-boilerplate schema evolution and semantic migrate across reopen" {
    const UserV1 = struct {
        id: u32,
        slug: []const u8,
        full_name: []const u8,
        legacy_flag: bool = false,
    };
    const SchemaV1 = struct {
        users: zdb.Table(UserV1, .{ .unique = .{.slug} }),
    };

    const UserV2 = struct {
        handle: []const u8,
        id: u64,
        first_name: []const u8 = "",
        last_name: []const u8 = "",
        score: u64 = 100,
    };
    const migrateV2 = struct {
        fn run(_: std.mem.Allocator, doc: *UserV2, raw: zdb.RawDoc) void {
            if (raw.getString("full_name")) |full| {
                var it = std.mem.splitScalar(u8, full, ' ');
                doc.first_name = it.next() orelse "";
                doc.last_name = it.rest();
            }
        }
    }.run;
    const SchemaV2 = struct {
        accounts: zdb.Table(UserV2, .{
            .alias = "users",
            .unique = .{.handle},
            .rename = .{ .slug = .handle },
            .migrate = migrateV2,
        }),
    };

    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    const DbV1 = zdb.Db(SchemaV1, .{
        .storage = zdb.MemoryStorage,
        .concurrency = .single,
    });
    {
        var db1 = try DbV1.open({}, testing.allocator, &storage, .{});
        defer db1.deinit();
        try db1.table(.users).put(.{
            .id = 7,
            .slug = "ada",
            .full_name = "Ada Lovelace",
            .legacy_flag = true,
        });
        try db1.checkpoint();
    }

    const DbV2 = zdb.Db(SchemaV2, .{
        .storage = zdb.MemoryStorage,
        .concurrency = .single,
    });
    var db2 = try DbV2.open({}, testing.allocator, &storage, .{});
    defer db2.deinit();

    try testing.expect(db2.recoveryInfo().schema_migrated);
    const ada = db2.table(.accounts).by(.handle, "ada").?;
    try testing.expectEqual(@as(u64, 7), ada.id);
    try testing.expectEqualStrings("Ada", ada.first_name);
    try testing.expectEqualStrings("Lovelace", ada.last_name);
    try testing.expectEqual(@as(u64, 100), ada.score);
}

test "deterministic crash and checkpoint simulation" {
    var prng: std.Random.DefaultPrng = .init(42);
    const rand = prng.random();

    var storage: zdb.MemoryStorage = .init(testing.allocator, .{
        .random = rand,
        .append_failure_percent = 5,
        .sync_failure_percent = 5,
        .snapshot_failure_percent = 10,
    });
    defer storage.deinit();

    var model: std.AutoHashMap(u64, u32) = .init(testing.allocator);
    defer model.deinit();

    var db = try MemDb.open({}, testing.allocator, &storage, .{});
    var db_open = true;
    defer if (db_open) db.deinit();

    const reopenAfterCrash = struct {
        fn run(s: *zdb.MemoryStorage, r: std.Random, d: *MemDb, open_flag: *bool, m: *std.AutoHashMap(u64, u32)) !void {
            s.crash(r);
            d.deinit();
            open_flag.* = false;
            const saved_faults = s.faults;
            s.faults = .{};
            defer s.faults = saved_faults;
            d.* = try MemDb.open({}, testing.allocator, s, .{});
            open_flag.* = true;
            m.clearRetainingCapacity();
            var view = d.read();
            defer view.deinit();
            var it = view.table(.users).iterator();
            while (it.next()) |u| try m.put(u.id, u.likes);
        }
    }.run;

    var slug_buf: [32]u8 = undefined;
    for (0..300) |step| {
        const id: u64 = rand.intRangeAtMost(u64, 1, 30);
        const action = rand.uintLessThan(u8, 100);

        if (action < 45) {
            const likes: u32 = rand.intRangeAtMost(u32, 0, 1000);
            const slug = std.fmt.bufPrint(&slug_buf, "u-{d}", .{id}) catch unreachable;
            if (db.table(.users).put(.{ .id = id, .slug = slug, .likes = likes })) {
                try model.put(id, likes);
            } else |_| {
                try reopenAfterCrash(&storage, rand, &db, &db_open, &model);
            }
        } else if (action < 75) {
            const likes: u32 = rand.intRangeAtMost(u32, 0, 1000);
            if (db.table(.users).patch(id, .{ .likes = likes })) |found| {
                if (found) try model.put(id, likes);
            } else |_| {
                try reopenAfterCrash(&storage, rand, &db, &db_open, &model);
            }
        } else if (action < 90) {
            if (db.table(.users).delete(id)) |_| {
                _ = model.remove(id);
            } else |_| {
                try reopenAfterCrash(&storage, rand, &db, &db_open, &model);
            }
        } else {
            db.checkpoint() catch {
                try reopenAfterCrash(&storage, rand, &db, &db_open, &model);
            };
        }

        if (step % 50 == 0) {
            try testing.expectEqual(@as(u32, @intCast(model.count())), db.table(.users).count());
            var it = model.iterator();
            while (it.next()) |entry| {
                try testing.expectEqual(entry.value_ptr.*, db.table(.users).get(entry.key_ptr.*).?.likes);
            }
        }
    }
}

test "shared concurrent readers, group-commit writers, and non-blocking checkpoints" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    var db = try SharedMemDb.open(io, testing.allocator, &storage, .{});
    defer db.deinit();

    const SharedCtx = struct {
        db: *SharedMemDb,
        stop: std.atomic.Value(bool) = .init(false),
    };
    var ctx: SharedCtx = .{ .db = &db };

    const readerFn = struct {
        fn run(c: *SharedCtx) void {
            while (!c.stop.load(.acquire)) {
                var view = c.db.read();
                defer view.deinit();
                var it = view.table(.users).iterator();
                while (it.next()) |u| {
                    std.mem.doNotOptimizeAway(u.likes);
                }
            }
        }
    }.run;

    const writerFn = struct {
        fn run(c: *SharedCtx, base: u64) !void {
            var buf: [32]u8 = undefined;
            for (0..40) |i| {
                const id = base + i;
                const slug = std.fmt.bufPrint(&buf, "w-{d}", .{id}) catch unreachable;
                try c.db.table(.users).put(.{ .id = id, .slug = slug, .likes = @intCast(i) });
                if (i == 20) try c.db.checkpoint();
            }
        }
    }.run;

    var r1 = try std.Thread.spawn(.{}, readerFn, .{&ctx});
    var r2 = try std.Thread.spawn(.{}, readerFn, .{&ctx});
    var w1 = try std.Thread.spawn(.{}, writerFn, .{ &ctx, 1 });
    var w2 = try std.Thread.spawn(.{}, writerFn, .{ &ctx, 100 });

    w1.join();
    w2.join();
    ctx.stop.store(true, .release);
    r1.join();
    r2.join();

    try testing.expectEqual(@as(u32, 80), db.table(.users).count());
}

test "file storage persistence across reopen and checkpoint" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const FileDb = zdb.Db(Schema, .{
        .storage = zdb.FileStorage,
        .concurrency = .shared,
        .durability = .sync,
    });

    {
        var storage = try zdb.FileStorage.open(io, tmp.dir, "store");
        defer storage.close();
        var db = try FileDb.open(io, testing.allocator, &storage, .{});
        defer db.deinit();

        try db.table(.users).put(.{ .id = 1, .slug = "disk-user", .likes = 5 });
        try testing.expect(try db.table(.users).patch(1, .{ .likes = 77 }));
        try db.checkpoint();
        try db.table(.users).put(.{ .id = 2, .slug = "wal-user", .likes = 3 });
    }

    {
        var storage = try zdb.FileStorage.open(io, tmp.dir, "store");
        defer storage.close();
        var db = try FileDb.open(io, testing.allocator, &storage, .{});
        defer db.deinit();

        try testing.expect(db.recoveryInfo().snapshot_loaded);
        try testing.expectEqual(@as(u64, 1), db.recoveryInfo().records_replayed);

        var view = db.read();
        defer view.deinit();
        try testing.expectEqual(@as(u32, 77), view.table(.users).get(1).?.likes);
        try testing.expectEqualStrings("wal-user", view.table(.users).get(2).?.slug);
    }
}

test "live AdminSocket mutates running db with instant MVCC visibility and unique checks" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    var db = try SharedMemDb.open(io, testing.allocator, &storage, .{});
    defer db.deinit();

    try db.table(.users).put(.{ .id = 1, .slug = "alice", .role = .member, .likes = 5 });

    const sock_path = ".zig-cache/zdb-live-test.sock";
    var admin = try zdb.AdminSocket(SharedMemDb).open(io, testing.allocator, &db, sock_path);
    defer admin.close();

    var server_thread = try std.Thread.spawn(.{}, zdb.AdminSocket(SharedMemDb).serve, .{&admin});
    defer {
        admin.requestStop();
        server_thread.join();
    }

    const sendReq = struct {
        fn call(io_arg: std.Io, path: []const u8, req_json: []const u8) ![]u8 {
            const addr = try std.Io.net.UnixAddress.init(path);
            const stream = try addr.connect(io_arg);
            defer stream.close(io_arg);
            var wbuf: [1024]u8 = undefined;
            var rbuf: [4096]u8 = undefined;
            var sw = stream.writer(io_arg, &wbuf);
            var sr = stream.reader(io_arg, &rbuf);
            try sw.interface.writeAll(req_json);
            try sw.interface.writeByte('\n');
            try sw.interface.flush();
            const line = (try sr.interface.takeDelimiter('\n')).?;
            return testing.allocator.dupe(u8, line);
        }
    }.call;

    // 1. Live patch: promote alice to admin and grant 999 likes while server is running.
    {
        const resp = try sendReq(io, sock_path, "{\"cmd\":\"patch\",\"table\":\"users\",\"pk\":\"1\",\"delta\":{\"role\":\"admin\",\"likes\":999}}");
        defer testing.allocator.free(resp);
        try testing.expect(std.mem.indexOf(u8, resp, "\"ok\":true") != null);
        try testing.expect(std.mem.indexOf(u8, resp, "\"slug\":\"alice\"") != null);
    }

    // 2. Server's live MVCC read sees the change immediately without restart.
    {
        var view = db.read();
        defer view.deinit();
        const alice = view.table(.users).get(1).?;
        try testing.expectEqual(Role.admin, alice.role);
        try testing.expectEqual(@as(u32, 999), alice.likes);
    }

    // 3. Unique index violation is rejected cleanly over the live socket.
    {
        const resp = try sendReq(io, sock_path, "{\"cmd\":\"put\",\"table\":\"users\",\"doc\":{\"id\":2,\"slug\":\"alice\"}}");
        defer testing.allocator.free(resp);
        try testing.expect(std.mem.indexOf(u8, resp, "\"UniqueViolation\"") != null);
    }
}

test "AdminSocket patch preserves untouched nested slices after immediate reclamation" {
    const Entry = struct {
        id: u64,
        name: []const u8,
        tags: []const []const u8 = &.{},
        likes: u32 = 0,
    };
    const NestedSchema = struct {
        entries: zdb.Table(Entry, .{}),
    };
    const SingleDb = zdb.Db(NestedSchema, .{
        .storage = zdb.MemoryStorage,
        .concurrency = .single,
    });

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    var db = try SingleDb.open({}, testing.allocator, &storage, .{});
    defer db.deinit();

    try db.table(.entries).put(.{
        .id = 1,
        .name = "alpha",
        .tags = &.{ "one", "two" },
        .likes = 1,
    });

    const sock_path = ".zig-cache/zdb-patch-uaf-test.sock";
    var admin = try zdb.AdminSocket(SingleDb).open(io, testing.allocator, &db, sock_path);
    defer admin.close();

    var server_thread = try std.Thread.spawn(.{}, zdb.AdminSocket(SingleDb).serve, .{&admin});
    defer {
        admin.requestStop();
        server_thread.join();
    }

    const addr = try std.Io.net.UnixAddress.init(sock_path);
    const stream = try addr.connect(io);
    defer stream.close(io);

    var wbuf: [1024]u8 = undefined;
    var rbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var sr = stream.reader(io, &rbuf);
    try sw.interface.writeAll(
        "{\"cmd\":\"patch\",\"table\":\"entries\",\"pk\":\"1\",\"delta\":{\"likes\":42}}\n",
    );
    try sw.interface.flush();

    const resp = (try sr.interface.takeDelimiter('\n')).?;
    try testing.expect(std.mem.indexOf(u8, resp, "\"ok\":true") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "\"name\":\"alpha\"") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "\"tags\":[\"one\",\"two\"]") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "\"likes\":42") != null);
}
