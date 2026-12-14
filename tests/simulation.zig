//! Reproducible deterministic crash and sector-reordering simulator.
//!
//! Usage: zig build test-sim -- --seed 42 --operations 5000

const std = @import("std");
const zdb = @import("zdb");

const Role = enum(u8) { member, admin, mod };

const User = struct {
    id: u64,
    slug: []const u8,
    role: Role = .member,
    likes: u32 = 0,
};

const Schema = struct {
    users: zdb.Table(User, .{
        .unique = .{.slug},
        .index = .{.role},
    }),
};

const MemDb = zdb.Db(Schema, .{
    .storage = zdb.MemoryStorage,
    .concurrency = .single,
    .durability = .sync,
});

const ModelEntry = struct {
    slug: [24]u8,
    slug_len: u8,
    role: Role,
    likes: u32,

    fn slugSlice(self: *const ModelEntry) []const u8 {
        return self.slug[0..self.slug_len];
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var seed: u64 = 42;
    var operations: u64 = 3000;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--seed") and i + 1 < args.len) {
            i += 1;
            seed = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--operations") and i + 1 < args.len) {
            i += 1;
            operations = try std.fmt.parseInt(u64, args[i], 10);
        }
    }

    try runSimulation(gpa, seed, operations);
}

fn runSimulation(gpa: std.mem.Allocator, seed: u64, operations: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const rand = prng.random();

    var storage: zdb.MemoryStorage = .init(gpa, .{
        .random = rand,
        .append_failure_percent = 3,
        .sync_failure_percent = 3,
        .snapshot_failure_percent = 8,
    });
    defer storage.deinit();

    var model: std.AutoHashMap(u64, ModelEntry) = .init(gpa);
    defer model.deinit();

    var db = try MemDb.open({}, gpa, &storage, .{});
    var db_open = true;
    defer if (db_open) db.deinit();

    var crashes: u64 = 0;
    var checkpoints: u64 = 0;
    var slug_buf: [24]u8 = undefined;

    for (0..operations) |step| {
        const id: u64 = rand.intRangeAtMost(u64, 1, 64);
        const action = rand.uintLessThan(u8, 100);

        if (action < 40) {
            const likes: u32 = rand.intRangeAtMost(u32, 0, 10_000);
            const role: Role = @fromBackingInt(rand.intRangeAtMost(u8, 0, 2));
            const slug = std.fmt.bufPrint(&slug_buf, "u-{d}", .{id}) catch unreachable;
            if (db.table(.users).put(.{ .id = id, .slug = slug, .role = role, .likes = likes })) {
                var entry: ModelEntry = .{
                    .slug = undefined,
                    .slug_len = @intCast(slug.len),
                    .role = role,
                    .likes = likes,
                };
                @memcpy(entry.slug[0..slug.len], slug);
                try model.put(id, entry);
            } else |_| {
                try simulateCrash(gpa, &storage, rand, &db, &db_open, &model);
                crashes += 1;
            }
        } else if (action < 70) {
            const likes: u32 = rand.intRangeAtMost(u32, 0, 10_000);
            if (db.table(.users).patch(id, .{ .likes = likes })) |found| {
                if (found) {
                    model.getPtr(id).?.likes = likes;
                }
            } else |_| {
                try simulateCrash(gpa, &storage, rand, &db, &db_open, &model);
                crashes += 1;
            }
        } else if (action < 85) {
            if (db.table(.users).delete(id)) |_| {
                _ = model.remove(id);
            } else |_| {
                try simulateCrash(gpa, &storage, rand, &db, &db_open, &model);
                crashes += 1;
            }
        } else if (action < 95) {
            // Multi-op transaction with occasional rollback.
            var tx = db.begin() catch {
                try simulateCrash(gpa, &storage, rand, &db, &db_open, &model);
                crashes += 1;
                continue;
            };
            defer tx.deinit();
            const likes: u32 = rand.intRangeAtMost(u32, 0, 10_000);
            const found = tx.table(.users).patch(id, .{ .likes = likes }) catch {
                continue;
            };
            if (rand.boolean()) {
                if (tx.commit()) {
                    if (found) model.getPtr(id).?.likes = likes;
                } else |_| {
                    try simulateCrash(gpa, &storage, rand, &db, &db_open, &model);
                    crashes += 1;
                }
            }
        } else {
            if (db.checkpoint()) {
                checkpoints += 1;
            } else |_| {
                try simulateCrash(gpa, &storage, rand, &db, &db_open, &model);
                crashes += 1;
            }
        }

        if (step % 100 == 0) {
            try verifyModel(&db, &model);
        }
    }

    try verifyModel(&db, &model);
    std.debug.print(
        "sim ok: seed={d} ops={d} crashes={d} checkpoints={d} live_docs={d}\n",
        .{ seed, operations, crashes, checkpoints, db.table(.users).count() },
    );
}

fn simulateCrash(
    gpa: std.mem.Allocator,
    storage: *zdb.MemoryStorage,
    rand: std.Random,
    db: *MemDb,
    db_open: *bool,
    model: *std.AutoHashMap(u64, ModelEntry),
) !void {
    if (rand.boolean() and storage.wal_bytes.items.len > storage.size_durable) {
        const kept = rand.intRangeAtMost(usize, storage.size_durable, storage.wal_bytes.items.len);
        storage.crashSectors(512, rand.int(u64), kept);
    } else {
        storage.crash(rand);
    }

    db.deinit();
    db_open.* = false;

    const saved = storage.faults;
    storage.faults = .{};
    defer storage.faults = saved;

    db.* = try MemDb.open({}, gpa, storage, .{});
    db_open.* = true;

    model.clearRetainingCapacity();
    var view = db.read();
    defer view.deinit();
    var it = view.table(.users).iterator();
    while (it.next()) |u| {
        var entry: ModelEntry = .{
            .slug = undefined,
            .slug_len = @intCast(u.slug.len),
            .role = u.role,
            .likes = u.likes,
        };
        @memcpy(entry.slug[0..u.slug.len], u.slug);
        try model.put(u.id, entry);
    }
}

fn verifyModel(db: *MemDb, model: *const std.AutoHashMap(u64, ModelEntry)) !void {
    var view = db.read();
    defer view.deinit();
    const users = view.table(.users);
    if (users.count() != model.count()) return error.ModelCountMismatch;

    var it = model.iterator();
    while (it.next()) |kv| {
        const doc = users.get(kv.key_ptr.*) orelse return error.MissingDocument;
        const expected = kv.value_ptr.*;
        if (doc.likes != expected.likes) return error.LikesMismatch;
        if (doc.role != expected.role) return error.RoleMismatch;
        if (!std.mem.eql(u8, doc.slug, expected.slugSlice())) return error.SlugMismatch;
        const by_slug = users.by(.slug, expected.slugSlice()) orelse return error.UniqueIndexMismatch;
        if (by_slug.id != kv.key_ptr.*) return error.UniqueIndexWrongId;
    }
}
