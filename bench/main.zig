//! Reproducible benchmark suite for zdb.
//!
//! Usage:
//!   zig build bench -Doptimize=ReleaseFast -- [all|memory|file|contention] \
//!       [--records N] [--operations N] [--threads N]

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const zdb = @import("zdb");
const TrackingAllocator = @import("tracking.zig").TrackingAllocator;

const Role = enum(u8) { member, admin, mod };

const User = struct {
    id: u64,
    slug: []const u8,
    role: Role = .member,
    likes: u32 = 0,
    bio: []const u8 = "",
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

const SharedMemDb = zdb.Db(Schema, .{
    .storage = zdb.MemoryStorage,
    .concurrency = .shared,
    .durability = .sync,
});

const SharedFileDb = zdb.Db(Schema, .{
    .storage = zdb.FileStorage,
    .concurrency = .shared,
    .durability = .sync,
});

const Suite = enum { all, memory, file, contention };

const Config = struct {
    suite: Suite = .all,
    records: u64 = 10_000,
    operations: usize = 20_000,
    threads: usize = 4,
};

const Stats = struct {
    ops: u64,
    total_ns: u64,
    p50_ns: u64,
    p95_ns: u64,
    p99_ns: u64,
    allocs: usize,
    bytes: usize,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var cfg: Config = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "all")) {
            cfg.suite = .all;
        } else if (std.mem.eql(u8, args[i], "memory")) {
            cfg.suite = .memory;
        } else if (std.mem.eql(u8, args[i], "file")) {
            cfg.suite = .file;
        } else if (std.mem.eql(u8, args[i], "contention")) {
            cfg.suite = .contention;
        } else if (std.mem.eql(u8, args[i], "--records") and i + 1 < args.len) {
            i += 1;
            cfg.records = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--operations") and i + 1 < args.len) {
            i += 1;
            cfg.operations = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--threads") and i + 1 < args.len) {
            i += 1;
            cfg.threads = @max(1, try std.fmt.parseInt(usize, args[i], 10));
        }
    }

    const stdout = Io.File.stdout();
    var out_buf: [4096]u8 = undefined;
    var writer = stdout.writer(io, &out_buf);
    const w = &writer.interface;

    try w.print("\nzdb benchmark (records={d}, ops={d}, threads={d})\n", .{
        cfg.records,
        cfg.operations,
        cfg.threads,
    });
    try w.print("{s:<30} {s:>12} {s:>9} {s:>9} {s:>9} {s:>8} {s:>8}  {s}\n", .{
        "Workload",
        "Throughput",
        "p50",
        "p95",
        "p99",
        "alloc/op",
        "B/op",
        "Notes",
    });
    const sep: [112]u8 = @splat('-');
    try w.print("{s}\n", .{&sep});
    try w.flush();

    if (cfg.suite == .all or cfg.suite == .memory) {
        try benchMemory(io, gpa, cfg, w);
        try benchSharedScale(io, gpa, cfg, w);
    }
    if (cfg.suite == .all or cfg.suite == .file or cfg.suite == .contention) {
        try benchFile(io, gpa, cfg, w);
    }
    try w.flush();
}

fn benchMemory(io: Io, raw_gpa: Allocator, cfg: Config, w: anytype) !void {
    var tracking: TrackingAllocator = .init(raw_gpa);
    const gpa = tracking.allocator();

    var storage: zdb.MemoryStorage = .init(gpa, .{});
    defer storage.deinit();

    var db = try MemDb.open({}, gpa, &storage, .{});
    defer db.deinit();

    const bio_arr: [200]u8 = @splat('a');
    const bio: []const u8 = &bio_arr;
    var slug_buf: [32]u8 = undefined;

    {
        var tx = try db.begin();
        defer tx.deinit();
        for (1..cfg.records + 1) |i| {
            const slug = std.fmt.bufPrint(&slug_buf, "user-{d}", .{i}) catch unreachable;
            const role: Role = @fromBackingInt(@as(u8, @intCast(i % 3)));
            try tx.table(.users).put(.{
                .id = i,
                .slug = slug,
                .role = role,
                .likes = @intCast(i),
                .bio = bio,
            });
        }
        try tx.commit();
    }

    // 1. get (by id)
    {
        const ops = cfg.operations * 5;
        const samples = try raw_gpa.alloc(u64, ops);
        defer raw_gpa.free(samples);
        var prng: std.Random.DefaultPrng = .init(1);
        const rand = prng.random();
        var acc: u64 = 0;
        tracking.resetWindow();
        const t_all = Io.Clock.awake.now(io);
        for (0..ops) |i| {
            const id = rand.intRangeAtMost(u64, 1, cfg.records);
            const t0 = Io.Clock.awake.now(io);
            if (db.table(.users).get(id)) |u| acc +%= u.likes;
            samples[i] = elapsedNs(io, t0);
        }
        const total = elapsedNs(io, t_all);
        std.mem.doNotOptimizeAway(acc);
        try report(w, "get (by id, memory)", computeStats(ops, total, samples, tracking.snapshot()), "CoW B-tree");
    }

    // 2. by (unique slug)
    {
        const ops = cfg.operations * 3;
        const samples = try raw_gpa.alloc(u64, ops);
        defer raw_gpa.free(samples);
        const key_pool = @min(cfg.records, 1024);
        var slugs = try raw_gpa.alloc([]u8, @intCast(key_pool));
        defer {
            for (slugs) |s| raw_gpa.free(s);
            raw_gpa.free(slugs);
        }
        for (0..slugs.len) |i| slugs[i] = try raw_gpa.print("user-{d}", .{i + 1});

        var acc: u64 = 0;
        tracking.resetWindow();
        const t_all = Io.Clock.awake.now(io);
        for (0..ops) |i| {
            const t0 = Io.Clock.awake.now(io);
            if (db.table(.users).by(.slug, slugs[i % slugs.len])) |u| acc +%= u.likes;
            samples[i] = elapsedNs(io, t0);
        }
        const total = elapsedNs(io, t_all);
        std.mem.doNotOptimizeAway(acc);
        try report(w, "by (unique slug, memory)", computeStats(ops, total, samples, tracking.snapshot()), "ordered string B-tree");
    }

    // 3. range (100 docs, MVCC)
    if (cfg.records > 100) {
        const ops = cfg.operations;
        const samples = try raw_gpa.alloc(u64, ops);
        defer raw_gpa.free(samples);
        var acc: u64 = 0;
        tracking.resetWindow();
        const t_all = Io.Clock.awake.now(io);
        for (0..ops) |i| {
            const start: u64 = (i % (cfg.records - 100)) + 1;
            const t0 = Io.Clock.awake.now(io);
            var view = db.read();
            defer view.deinit();
            var it = view.table(.users).range(start, start + 99, true);
            while (it.next()) |u| acc +%= u.likes;
            samples[i] = elapsedNs(io, t0);
        }
        const total = elapsedNs(io, t_all);
        std.mem.doNotOptimizeAway(acc);
        try report(w, "range (100 docs, MVCC)", computeStats(ops, total, samples, tracking.snapshot()), "ordered scan");
    }

    // 4. put (1 doc, memory)
    {
        const ops = cfg.operations;
        const samples = try raw_gpa.alloc(u64, ops);
        defer raw_gpa.free(samples);
        tracking.resetWindow();
        const t_all = Io.Clock.awake.now(io);
        for (0..ops) |i| {
            const id: u64 = (i % cfg.records) + 1;
            const slug = std.fmt.bufPrint(&slug_buf, "user-{d}", .{id}) catch unreachable;
            const t0 = Io.Clock.awake.now(io);
            try db.table(.users).put(.{
                .id = id,
                .slug = slug,
                .role = @fromBackingInt(@as(u8, @intCast(id % 3))),
                .likes = @intCast(i),
                .bio = bio,
            });
            samples[i] = elapsedNs(io, t0);
        }
        const total = elapsedNs(io, t_all);
        try report(w, "put (1 doc, memory)", computeStats(ops, total, samples, tracking.snapshot()), "TLV + CoW + CRC32C");
    }

    // 5. patch (1 scalar field, memory)
    {
        const ops = cfg.operations;
        const samples = try raw_gpa.alloc(u64, ops);
        defer raw_gpa.free(samples);
        const log_before = db.logSize();
        tracking.resetWindow();
        const t_all = Io.Clock.awake.now(io);
        for (0..ops) |i| {
            const id: u64 = (i % cfg.records) + 1;
            const t0 = Io.Clock.awake.now(io);
            _ = try db.table(.users).patch(id, .{ .likes = @as(u32, @intCast(i)) });
            samples[i] = elapsedNs(io, t0);
        }
        const total = elapsedNs(io, t_all);
        const bytes_per_op = (db.logSize() - log_before) / ops;
        var note_buf: [64]u8 = undefined;
        const note = std.fmt.bufPrint(&note_buf, "WAL delta: {d} B/op", .{bytes_per_op}) catch "";
        try report(w, "patch (1 field, memory)", computeStats(ops, total, samples, tracking.snapshot()), note);
    }
}

fn benchSharedScale(io: Io, raw_gpa: Allocator, cfg: Config, w: anytype) !void {
    var tracking: TrackingAllocator = .init(raw_gpa);
    const gpa = tracking.allocator();

    var storage: zdb.MemoryStorage = .init(gpa, .{});
    defer storage.deinit();

    var db = try SharedMemDb.open(io, gpa, &storage, .{});
    defer db.deinit();

    var slug_buf: [32]u8 = undefined;
    {
        var tx = try db.begin();
        defer tx.deinit();
        for (1..cfg.records + 1) |i| {
            const slug = std.fmt.bufPrint(&slug_buf, "user-{d}", .{i}) catch unreachable;
            try tx.table(.users).put(.{ .id = i, .slug = slug, .likes = @intCast(i) });
        }
        try tx.commit();
    }

    const ops_per_thread: u64 = 500_000;
    const Ctx = struct { db: *SharedMemDb, records: u64, seed: u64 };
    const worker = struct {
        fn run(ctx: Ctx) void {
            var prng: std.Random.DefaultPrng = .init(ctx.seed);
            const rand = prng.random();
            var acc: u64 = 0;
            var view = ctx.db.read();
            defer view.deinit();
            const tbl = view.table(.users);
            for (0..ops_per_thread) |_| {
                const id = rand.intRangeAtMost(u64, 1, ctx.records);
                if (tbl.get(id)) |u| acc +%= u.likes;
            }
            std.mem.doNotOptimizeAway(acc);
        }
    }.run;

    const threads = try raw_gpa.alloc(std.Thread, cfg.threads);
    defer raw_gpa.free(threads);

    tracking.resetWindow();
    const t0 = Io.Clock.awake.now(io);
    for (0..cfg.threads) |i| {
        threads[i] = try std.Thread.spawn(.{}, worker, .{Ctx{
            .db = &db,
            .records = cfg.records,
            .seed = i + 10,
        }});
    }
    for (threads) |*t| t.join();
    const total = elapsedNs(io, t0);
    const total_ops = ops_per_thread * cfg.threads;
    const avg = total / total_ops;
    const snap = tracking.snapshot();
    try report(
        w,
        "get (NT, wait-free RCU)",
        .{
            .ops = total_ops,
            .total_ns = total,
            .p50_ns = avg,
            .p95_ns = avg,
            .p99_ns = avg,
            .allocs = snap.allocs,
            .bytes = snap.bytes,
        },
        "0 locks, pinned epoch",
    );
}

fn benchFile(io: Io, raw_gpa: Allocator, cfg: Config, w: anytype) !void {
    const dir_path = ".zig-cache/zdb-bench";
    Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir_path) catch {};

    var tracking: TrackingAllocator = .init(raw_gpa);
    const gpa = tracking.allocator();

    var storage = try zdb.FileStorage.open(io, Io.Dir.cwd(), dir_path);
    defer storage.close();

    var db = try SharedFileDb.open(io, gpa, &storage, .{});
    defer db.deinit();

    const bio_arr: [200]u8 = @splat('b');
    const bio: []const u8 = &bio_arr;
    var slug_buf: [32]u8 = undefined;

    {
        var tx = try db.begin();
        defer tx.deinit();
        for (1..cfg.records + 1) |i| {
            const slug = std.fmt.bufPrint(&slug_buf, "user-{d}", .{i}) catch unreachable;
            try tx.table(.users).put(.{
                .id = i,
                .slug = slug,
                .role = @fromBackingInt(@as(u8, @intCast(i % 3))),
                .likes = @intCast(i),
                .bio = bio,
            });
        }
        try tx.commit();
    }

    if (cfg.suite == .all or cfg.suite == .file) {
        // 1. checkpoint (streaming 64 KiB)
        {
            tracking.resetWindow();
            const t0 = Io.Clock.awake.now(io);
            try db.checkpoint();
            const ns = elapsedNs(io, t0);
            const snap = tracking.snapshot();
            try report(
                w,
                "checkpoint (file, streaming)",
                .{ .ops = 1, .total_ns = ns, .p50_ns = ns, .p95_ns = ns, .p99_ns = ns, .allocs = snap.allocs, .bytes = snap.bytes },
                "64 KiB stream, non-blocking",
            );
        }

        // 2. put (1 doc + fdatasync)
        {
            const ops: usize = 100;
            const samples = try raw_gpa.alloc(u64, ops);
            defer raw_gpa.free(samples);
            tracking.resetWindow();
            const t_all = Io.Clock.awake.now(io);
            for (0..ops) |i| {
                const id: u64 = (i % cfg.records) + 1;
                const slug = std.fmt.bufPrint(&slug_buf, "user-{d}", .{id}) catch unreachable;
                const t0 = Io.Clock.awake.now(io);
                try db.table(.users).put(.{ .id = id, .slug = slug, .likes = @intCast(i), .bio = bio });
                samples[i] = elapsedNs(io, t0);
            }
            const total = elapsedNs(io, t_all);
            try report(w, "put (1 doc + fdatasync)", computeStats(ops, total, samples, tracking.snapshot()), "disk fdatasync-bound");
        }

        // 3. tx (100 patches + fdatasync)
        {
            const txs: usize = 50;
            const samples = try raw_gpa.alloc(u64, txs);
            defer raw_gpa.free(samples);
            tracking.resetWindow();
            const t_all = Io.Clock.awake.now(io);
            for (0..txs) |batch_i| {
                const t0 = Io.Clock.awake.now(io);
                var tx = try db.begin();
                defer tx.deinit();
                for (0..100) |j| {
                    const id: u64 = ((batch_i * 100 + j) % cfg.records) + 1;
                    _ = try tx.table(.users).patch(id, .{ .likes = @as(u32, @intCast(batch_i)) });
                }
                try tx.commit();
                samples[batch_i] = elapsedNs(io, t0);
            }
            const total = elapsedNs(io, t_all);
            try report(w, "tx (100 patches + fdatasync)", computeStats(txs, total, samples, tracking.snapshot()), "1 fdatasync / 100 ops");
        }

        // 4. mixed (NT, 95% read / 5% group-commit put, file)
        {
            const ops_per_thread: usize = 500;
            const total_ops = ops_per_thread * cfg.threads;
            const all_samples = try raw_gpa.alloc(u64, total_ops);
            defer raw_gpa.free(all_samples);

            const Ctx = struct {
                io: Io,
                db: *SharedFileDb,
                records: u64,
                tid: usize,
                samples: []u64,
            };
            const worker = struct {
                fn run(ctx: Ctx) !void {
                    var prng: std.Random.DefaultPrng = .init(ctx.tid + 500);
                    const rand = prng.random();
                    var local_slug: [32]u8 = undefined;
                    var acc: u64 = 0;
                    for (0..ctx.samples.len) |i| {
                        const id = rand.intRangeAtMost(u64, 1, ctx.records);
                        const t0 = Io.Clock.awake.now(ctx.io);
                        if (i % 20 == 0) {
                            const slug = std.fmt.bufPrint(&local_slug, "user-{d}", .{id}) catch unreachable;
                            try ctx.db.table(.users).put(.{
                                .id = id,
                                .slug = slug,
                                .likes = @intCast(i),
                            });
                        } else {
                            var view = ctx.db.read();
                            defer view.deinit();
                            if (view.table(.users).get(id)) |u| acc +%= u.likes;
                        }
                        ctx.samples[i] = elapsedNs(ctx.io, t0);
                    }
                    std.mem.doNotOptimizeAway(acc);
                }
            }.run;

            const threads = try raw_gpa.alloc(std.Thread, cfg.threads);
            defer raw_gpa.free(threads);

            tracking.resetWindow();
            const t_all = Io.Clock.awake.now(io);
            for (0..cfg.threads) |t| {
                const start = t * ops_per_thread;
                threads[t] = try std.Thread.spawn(.{}, worker, .{Ctx{
                    .io = io,
                    .db = &db,
                    .records = cfg.records,
                    .tid = t,
                    .samples = all_samples[start .. start + ops_per_thread],
                }});
            }
            for (threads) |*t| t.join();
            const total = elapsedNs(io, t_all);
            try report(w, "mixed (NT, 95% read, file)", computeStats(total_ops, total, all_samples, tracking.snapshot()), "group commit + RCU");
        }
    }

    if (cfg.suite == .all or cfg.suite == .contention) {
        const read_ops: usize = 50_000;
        const samples = try raw_gpa.alloc(u64, read_ops);
        defer raw_gpa.free(samples);

        const WriterCtx = struct {
            db: *SharedFileDb,
            records: u64,
            stop: std.atomic.Value(bool) = .init(false),
            writes: std.atomic.Value(u64) = .init(0),
        };
        var wctx: WriterCtx = .{ .db = &db, .records = cfg.records };

        const writerFn = struct {
            fn run(c: *WriterCtx) void {
                var i: u64 = 0;
                while (!c.stop.load(.acquire)) : (i += 1) {
                    const id = (i % c.records) + 1;
                    _ = c.db.table(.users).patch(id, .{ .likes = @as(u32, @intCast(i)) }) catch return;
                    if (i > 0 and i % 30 == 0) c.db.checkpoint() catch return;
                    _ = c.writes.fetchAdd(1, .monotonic);
                }
            }
        }.run;

        var writer_thread = try std.Thread.spawn(.{}, writerFn, .{&wctx});
        var prng: std.Random.DefaultPrng = .init(99);
        const rand = prng.random();
        var acc: u64 = 0;
        tracking.resetWindow();
        const t_all = Io.Clock.awake.now(io);
        for (0..read_ops) |i| {
            const id = rand.intRangeAtMost(u64, 1, cfg.records);
            const t0 = Io.Clock.awake.now(io);
            var view = db.read();
            if (view.table(.users).get(id)) |u| acc +%= u.likes;
            view.deinit();
            samples[i] = elapsedNs(io, t0);
        }
        const total = elapsedNs(io, t_all);
        wctx.stop.store(true, .release);
        writer_thread.join();
        std.mem.doNotOptimizeAway(acc);

        var note_buf: [64]u8 = undefined;
        const note = std.fmt.bufPrint(&note_buf, "during {d} sync writes+ckpt", .{wctx.writes.load(.monotonic)}) catch "";
        try report(w, "read under contention (file)", computeStats(read_ops, total, samples, tracking.snapshot()), note);
    }
}

fn computeStats(ops: usize, total_ns: u64, samples: []u64, snap: @import("tracking.zig").Snapshot) Stats {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    return .{
        .ops = ops,
        .total_ns = total_ns,
        .p50_ns = samples[(ops * 50) / 100],
        .p95_ns = samples[(ops * 95) / 100],
        .p99_ns = samples[(ops * 99) / 100],
        .allocs = snap.allocs,
        .bytes = snap.bytes,
    };
}

fn elapsedNs(io: Io, start: Io.Timestamp) u64 {
    const end = Io.Clock.awake.now(io);
    const dur = start.durationTo(end).toNanoseconds();
    return if (dur > 0) @intCast(dur) else 1;
}

fn fmtLat(buf: []u8, ns: u64) []const u8 {
    const f: f64 = @floatFromInt(ns);
    if (f >= 1e6) return std.fmt.bufPrint(buf, "{d:.2} ms", .{f / 1e6}) catch "";
    if (f >= 1e3) return std.fmt.bufPrint(buf, "{d:.2} us", .{f / 1e3}) catch "";
    return std.fmt.bufPrint(buf, "{d} ns", .{ns}) catch "";
}

fn report(w: anytype, name: []const u8, stats: Stats, note: []const u8) !void {
    const ops_f: f64 = @floatFromInt(stats.ops);
    const sec: f64 = @as(f64, @floatFromInt(stats.total_ns)) / 1e9;
    const ops_per_sec = ops_f / sec;
    const allocs_per_op = @as(f64, @floatFromInt(stats.allocs)) / ops_f;
    const bytes_per_op = @as(f64, @floatFromInt(stats.bytes)) / ops_f;

    var tp_buf: [32]u8 = undefined;
    const tp = if (ops_per_sec >= 1e6)
        std.fmt.bufPrint(&tp_buf, "{d:.2}M/s", .{ops_per_sec / 1e6}) catch ""
    else if (ops_per_sec >= 1e3)
        std.fmt.bufPrint(&tp_buf, "{d:.1}k/s", .{ops_per_sec / 1e3}) catch ""
    else
        std.fmt.bufPrint(&tp_buf, "{d:.1}/s", .{ops_per_sec}) catch "";

    var b50: [24]u8 = undefined;
    var b95: [24]u8 = undefined;
    var b99: [24]u8 = undefined;

    try w.print("{s:<30} {s:>12} {s:>9} {s:>9} {s:>9} {d:>8.2} {d:>8.1}  {s}\n", .{
        name,
        tp,
        fmtLat(&b50, stats.p50_ns),
        fmtLat(&b95, stats.p95_ns),
        fmtLat(&b99, stats.p99_ns),
        allocs_per_op,
        bytes_per_op,
        note,
    });
    try w.flush();
}
