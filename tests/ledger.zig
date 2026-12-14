//! Multi-threaded banking ledger invariant test.
//!
//! Writer threads transfer money atomically between accounts via RAII transactions
//! and trigger non-blocking checkpoints while reader threads continuously scan all
//! accounts via wait-free MVCC `db.read()`. Every read snapshot must observe the
//! exact conserved total balance.

const std = @import("std");
const testing = std.testing;
const zdb = @import("zdb");

const Account = struct {
    id: u64,
    name: []const u8,
    balance: i64,
};

const Schema = struct {
    accounts: zdb.Table(Account, .{ .unique = .{.name} }),
};

const SharedDb = zdb.Db(Schema, .{
    .storage = zdb.MemoryStorage,
    .concurrency = .shared,
    .durability = .sync,
});

test "concurrent ledger transfers preserve exact total balance under MVCC reads and checkpoints" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var storage: zdb.MemoryStorage = .init(testing.allocator, .{});
    defer storage.deinit();

    var db = try SharedDb.open(io, testing.allocator, &storage, .{});
    defer db.deinit();

    const account_count: u64 = 16;
    const initial_balance: i64 = 10_000;
    const expected_total: i64 = @intCast(account_count * @as(u64, @intCast(initial_balance)));

    var name_buf: [32]u8 = undefined;
    {
        var tx = try db.begin();
        defer tx.deinit();
        for (1..account_count + 1) |i| {
            const name = std.fmt.bufPrint(&name_buf, "acct-{d}", .{i}) catch unreachable;
            try tx.table(.accounts).put(.{ .id = i, .name = name, .balance = initial_balance });
        }
        try tx.commit();
    }

    const Ctx = struct {
        db: *SharedDb,
        stop: std.atomic.Value(bool) = .init(false),
        reads_verified: std.atomic.Value(u64) = .init(0),
        failed: std.atomic.Value(bool) = .init(false),
    };
    var ctx: Ctx = .{ .db = &db };

    const readerFn = struct {
        fn run(c: *Ctx) void {
            while (!c.stop.load(.acquire)) {
                var view = c.db.read();
                defer view.deinit();
                var sum: i64 = 0;
                var count: u64 = 0;
                var it = view.table(.accounts).iterator();
                while (it.next()) |acct| {
                    sum += acct.balance;
                    count += 1;
                }
                if (count != account_count or sum != expected_total) {
                    c.failed.store(true, .release);
                    return;
                }
                _ = c.reads_verified.fetchAdd(1, .monotonic);
            }
        }
    }.run;

    const writerFn = struct {
        fn run(c: *Ctx, tid: usize) !void {
            var prng: std.Random.DefaultPrng = .init(tid + 777);
            const rand = prng.random();
            for (0..80) |step| {
                const from = rand.intRangeAtMost(u64, 1, account_count);
                var to = rand.intRangeAtMost(u64, 1, account_count);
                if (to == from) to = (from % account_count) + 1;
                const amount: i64 = rand.intRangeAtMost(i64, 1, 250);

                {
                    var tx = try c.db.begin();
                    defer tx.deinit();
                    const a = tx.table(.accounts).get(from).?;
                    const b = tx.table(.accounts).get(to).?;
                    if (a.balance >= amount) {
                        _ = try tx.table(.accounts).patch(from, .{ .balance = a.balance - amount });
                        _ = try tx.table(.accounts).patch(to, .{ .balance = b.balance + amount });
                        // Occasionally abort to exercise rollback under concurrency.
                        if (step % 7 != 0) {
                            try tx.commit();
                        }
                    }
                }
                if (step == 40 and tid == 0) {
                    try c.db.checkpoint();
                }
            }
        }
    }.run;

    var r1 = try std.Thread.spawn(.{}, readerFn, .{&ctx});
    var r2 = try std.Thread.spawn(.{}, readerFn, .{&ctx});
    var w1 = try std.Thread.spawn(.{}, writerFn, .{ &ctx, 0 });
    var w2 = try std.Thread.spawn(.{}, writerFn, .{ &ctx, 1 });
    var w3 = try std.Thread.spawn(.{}, writerFn, .{ &ctx, 2 });

    w1.join();
    w2.join();
    w3.join();
    ctx.stop.store(true, .release);
    r1.join();
    r2.join();

    try testing.expect(!ctx.failed.load(.acquire));
    try testing.expect(ctx.reads_verified.load(.monotonic) > 0);

    // Reopen from snapshot + WAL and verify total balance is still conserved.
    db.deinit();
    db = try SharedDb.open(io, testing.allocator, &storage, .{});
    var view = db.read();
    defer view.deinit();
    var sum: i64 = 0;
    var it = view.table(.accounts).iterator();
    while (it.next()) |acct| sum += acct.balance;
    try testing.expectEqual(expected_total, sum);
}
