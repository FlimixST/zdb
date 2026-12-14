# zdb

Modular embedded document database for Zig with zero external dependencies.

Tables live in memory inside Copy-on-Write B-trees with Epoch-Based RCU
reclamation. Readers never acquire locks and see consistent MVCC snapshots.
Writes append CRC32C-checksummed stateless TLV frames to a WAL (`wal.zdb`),
with delta records for partial `patch()` updates and automatic group commit
across concurrent writers. Checkpoints stream an atomic snapshot (`snapshot.zdb`)
through a 64 KiB buffer without blocking writers.

Requires **Zig 0.17.1**. Built for and used in production by [setup.moe](https://setup.moe).

## Highlights

- **Zig structs are the schema.** Define tables at comptime with
  `zdb.Table(T, options)`. Any supported field can be the primary key (`.pk`),
  alongside `.unique` and non-unique `.index` B-trees and ordered `range()` /
  `prefix()` scans.
- **Schema evolution without breaking changes.** On-disk records use a
  stateless self-describing TLV format. Adding fields with defaults, dropping
  fields, reordering fields, widening ints/floats, or wrapping `T` into `?T`
  works automatically on reopen. Field renames use `.rename`, table renames use
  `.alias`, and semantic transforms use a single `migrate(arena, *Doc, RawDoc)`
  hook without maintaining `V1`/`V2`/`V3` struct chains.
- **Delta patches.** `patch(pk, .{ .likes = 42 })` logs only the changed fields
  instead of rewriting the full document.
- **Wait-free MVCC reads and non-blocking checkpoints.** `db.read()` pins a
  cache-line-aligned RCU epoch slot with zero locks and zero allocations.
  `checkpoint()` streams from an immutable root snapshot while writers keep
  committing.
- **RAII transactions.** `var tx = try db.begin(); defer tx.deinit();` rolls
  back in O(1) on any error and publishes atomically on `try tx.commit()`.
- **Pluggable storage and backend seams.** Swap `FileStorage` / `MemoryStorage`
  or plug in another backend (for example, a disk-backed B-tree or LSM) while
  reusing the same codec, schema, log framing, and engine API.

## Goals and non-goals

Goals:
- Small, auditable embedded document database in pure Zig with zero external
  dependencies.
- Wait-free MVCC reads, crash-safe CRC32C WAL with delta `patch()` records,
  group commit, and non-blocking streaming checkpoints.
- Forward- and backward-friendly schema evolution via stateless TLV (`.rename`,
  `.alias`, and `RawDoc` hooks) without versioned struct chains.
- Clean comptime seams (`Storage`, `Backend`) so disk-backed or `io_uring`
  backends can plug into the same codec, schema, log format, and API.
- Verification by OOM injection, deterministic crash/sector-reordering
  simulation, concurrent ledger invariants, and fuzzing.

Non-goals (not planned):
- SQL, a query language, or a runtime query planner (queries stay typed Zig
  lookups, `range()`/`prefix()`/`find()` iterators, and normal `for` loops).
- Client-server networking, replication, sharding, or distributed consensus.
- Hidden background threads (callers decide when to run `checkpoint()`).
- External runtime dependencies or C library bindings.
- Schema-coupled code generators or mandatory versioned migration frameworks.

## Installation

Add `zdb` to `build.zig.zon`:

```sh
zig fetch --save git+https://github.com/FlimixST/zdb
```

Wire the module in `build.zig`:

```zig
const zdb_dep = b.dependency("zdb", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("zdb", zdb_dep.module("zdb"));
```

## Quick start

```zig
const std = @import("std");
const zdb = @import("zdb");

const Role = enum(u8) { member, admin };

const User = struct {
    id: u64,
    slug: []const u8,
    role: Role = .member,
    likes: u32 = 0,
    bio: ?[]const u8 = null,
};

const Schema = struct {
    users: zdb.Table(User, .{
        .unique = .{ .slug },
        .index = .{ .role },
    }),
};

const Db = zdb.Db(Schema, .{
    .storage = zdb.FileStorage,
    .concurrency = .shared,
    .durability = .sync,
});

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var storage = try zdb.FileStorage.open(io, std.Io.Dir.cwd(), "data");
    defer storage.close();

    var db = try Db.open(io, gpa, &storage, .{});
    defer db.deinit();

    const users = db.table(.users);
    try users.put(.{ .id = 1, .slug = "alice", .role = .admin, .likes = 1 });

    // Partial delta update (writes only changed fields to the WAL).
    _ = try users.patch(1, .{ .likes = 42, .bio = "hello" });

    // Multi-statement RAII transaction (auto-rolls back on error).
    {
        var tx = try db.begin();
        defer tx.deinit();
        try tx.table(.users).insert(.{ .id = 2, .slug = "bob", .role = .admin });
        try tx.commit();
    }

    // Wait-free MVCC read snapshot (zero locks, zero allocations).
    {
        var view = db.read();
        defer view.deinit();
        const t = view.table(.users);
        if (t.by(.slug, "alice")) |user| {
            std.debug.print("user={s} likes={d}\n", .{ user.slug, user.likes });
        }
        var admins = t.find(.role, .admin);
        while (admins.next()) |admin| {
            std.debug.print("admin id={d}\n", .{admin.id});
        }
        var slice = t.range(1, 10, true);
        while (slice.next()) |u| _ = u;
    }

    // Owned deep copy (release with zdb.free).
    if (try users.getClone(gpa, 1)) |copy| {
        defer zdb.free(User, gpa, copy);
        std.debug.print("cloned id={d}\n", .{copy.id});
    }

    // Non-blocking streaming checkpoint (64 KiB buffer).
    try db.checkpoint();
}
```

## Schema and supported types

A schema is a Zig struct whose fields are `zdb.Table(T, options)` types.

Supported document field types:
- `void`, `bool`
- Signed and unsigned integers of 8, 16, 32, 64, or 128 bits
- `f32`, `f64`
- Exhaustive and non-exhaustive `enum` types backed by 8/16/32/64/128-bit ints
- Optionals (`?T`)
- Fixed arrays (`[N]T`)
- Const slices (`[]const T`, including `[]const u8`)
- Nested structs (non-packed)
- Tagged unions (`union(enum)`)

`Table` options:
- `.pk = .id`: primary key field (defaults to `.id` if present; supports ints,
  enums, `[]const u8`, byte arrays, etc.).
- `.unique = .{ .slug }`: unique B-tree indexes (`error.UniqueViolation` on conflict).
- `.index = .{ .role }`: non-unique B-tree indexes queried via `find(.role, value)`.
- `.rename = .{ .old_field = .new_field }`: maps renamed fields on decode.
- `.alias = "old_table_name"`: maps a renamed table on disk.
- `.migrate = fn (Allocator, *T, zdb.RawDoc) void` (or `!void`): runs when a
  decoded record has mismatched or unknown fields.

## Schema evolution and migrations

1. **Automatic (no code):** adding a field with a default value, removing a
   field, reordering fields, widening numeric types (`u16 -> u32 -> u64`,
   `i32 -> i64`, `f32 -> f64`), or changing `T` to `?T`.
2. **Renames (one line):** use `.rename = .{ .slug = .handle }` on fields or
   `.alias = "users"` on a renamed table.
3. **Semantic transforms:** attach `.migrate` and inspect removed or old-typed
   fields through `zdb.RawDoc`:

```zig
const User = struct {
    id: u64,
    first_name: []const u8 = "",
    last_name: []const u8 = "",
};

fn migrateUser(_: std.mem.Allocator, doc: *User, raw: zdb.RawDoc) void {
    if (raw.getString("full_name")) |full| {
        var it = std.mem.splitScalar(u8, full, ' ');
        doc.first_name = it.next() orelse "";
        doc.last_name = it.rest();
    }
}
```

When recovery detects migrated records, `open()` checkpoints the upgraded state
so disk files settle into the new layout.

## Configuration

`zdb.Db(Schema, config)`:
- `.backend = zdb.backend.MemBTree`
- `.storage = zdb.FileStorage` (or `zdb.MemoryStorage`)
- `.concurrency = .shared` (`.single` or `.shared` with group commit)
- `.durability = .sync` (`.sync`, `.buffered`, or `.none`)

Runtime `Options`:
- `checkpoint_log_size: u64 = 64 * 1024 * 1024`
- `strict_recovery: bool = false` (rejects torn WAL tails instead of truncating)
- `unknown_tables: .error_on_unknown | .ignore = .error_on_unknown`

## On-disk layout

A store directory contains two files sharing the same 24-byte CRC32C frame
header (`"ZDB2"`):
- `wal.zdb`: append-only batches of `put`, `patch`, and `delete` frames with
  batch-start/batch-end markers and an exclusive advisory lock.
- `snapshot.zdb`: streaming snapshot (`snap_header`, `put` frames, `snap_end`)
  written via `snapshot.zdb.tmp` + `fsync` + atomic `rename` + directory `fsync`.

## Standalone CLI and live admin socket

Because records are self-describing TLV, the standalone `zdb` binary (`zig build cli`)
inspects and mutates any store directory without compiling against your schema:

```sh
zdb -d ./data info
zdb -d ./data schema users --json
zdb -d ./data list users --where 'likes>=20' --fields id,slug,likes --limit 20
zdb -d ./data patch users 1 role=admin likes=999 --dry-run
zdb -d ./data wal --tail 20
zdb -d ./data verify
zdb -d ./data compact
```

Output adapts automatically: aligned tables on a TTY, strict JSON on pipes
(or `--json` / `--ndjson` / `--table`), structured JSON errors on `stderr`, and
`ZDB_DIR` support.

To inspect or mutate a running server without stopping it, attach the optional
owner-only (`0600`) Unix socket bridge `zdb.AdminSocket`:

```zig
var admin = try zdb.AdminSocket(Db).open(io, gpa, &db, "data/zdb.sock");
defer admin.close();

var admin_thread = try std.Thread.spawn(.{}, zdb.AdminSocket(Db).serve, .{&admin});
defer {
    admin.requestStop();
    admin_thread.join();
}
```

When `<dir>/zdb.sock` is listening, the `zdb` CLI automatically forwards
commands live to the running `Db` (with full type checks, unique index
validation, WAL sync, and instant RCU visibility). When the server is stopped,
the same command falls back to offline file access.

## Testing and benchmarks

```sh
zig build fmt
zig build test --summary all
zig build test-all --summary all
zig build test-sim -- --seed 42 --operations 20000
zig build test-fuzz --fuzz=10K
zig build bench -Doptimize=ReleaseFast
```

Sample numbers from `zig build bench -Doptimize=ReleaseFast`
(10,000 records, 4 threads, Linux x86_64, NVMe SSD, Zig 0.17.1):

| Workload | Throughput | p50 | p99 | alloc/op | Notes |
| --- | --- | --- | --- | --- | --- |
| `get` (by `id`, memory) | 5.77M/s | 128 ns | 493 ns | 0.00 | CoW B-tree |
| `by` (unique `slug`, memory) | 4.41M/s | 185 ns | 517 ns | 0.00 | ordered string B-tree |
| `range` (100 docs, MVCC) | 2.75M/s | 310 ns | 655 ns | 0.00 | ordered scan |
| `get` (4T, wait-free RCU) | 60.87M/s | 16 ns | 16 ns | 0.00 | 0 locks, pinned epoch |
| `put` (1 doc, memory) | 1.38M/s | 583 ns | 1.60 us | 6.00 | TLV + CoW + CRC32C |
| `patch` (1 field, memory) | 1.51M/s | 564 ns | 1.20 us | 6.00 | WAL delta: 57 B/op |
| `checkpoint` (10k docs, file) | 85.3/s | 11.72 ms | 11.72 ms | 3.00 | 64 KiB stream, non-blocking |
| `put` (1 doc + `fdatasync`) | 384.9/s | 2.46 ms | 5.31 ms | 10.43 | disk `fdatasync`-bound |
| `tx` (100 patches + `fdatasync`) | 353.8/s | 2.70 ms | 4.11 ms | 111.60 | 1 `fdatasync` / 100 ops |
| `mixed` (4T, 95% read, file) | 16.5k/s | 465 ns | 5.78 ms | 0.41 | group commit + RCU |
| `read` under write contention | 6.00M/s | 131 ns | 457 ns | 0.00 | during sync writes + checkpoint |

See [API.md](API.md) for the full Zig API, storage contract, admin socket
protocol, and CLI reference, and [TESTING.md](TESTING.md) for all test suites
and benchmark flags.

## License

MIT. See [LICENSE](LICENSE).
