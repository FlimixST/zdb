# zdb API Reference

Complete reference for the public Zig API, storage contract, live admin socket,
and standalone CLI.

## Schema definition

```zig
zdb.Table(comptime T: type, comptime options: anytype) type
```

`T` must be a non-packed Zig struct composed of supported types: `void`, `bool`,
8/16/32/64/128-bit ints, `f32`/`f64`, integer-backed `enum`s, `?T`, `[N]T`,
`[]const T`, nested structs, and `union(enum)`.

Options fields (all optional):

| Option | Default | Description |
| --- | --- | --- |
| `.pk` | `.id` | Enum literal naming the primary key field (`int`, `enum`, `bool`, `float`, `[]const u8`, `[N]u8`, or `?K`). |
| `.unique` | `.{}` | Tuple of enum literals for unique B-tree indexes (e.g. `.{ .slug, .email }`). |
| `.index` | `.{}` | Tuple of enum literals for non-unique B-tree indexes (e.g. `.{ .role }`). |
| `.rename` | `.{}` | Field rename map for schema evolution (e.g. `.{ .old_name = .new_name }`). |
| `.alias` | `null` | Optional `?[]const u8` previous table name on disk. |
| `.migrate` | `null` | Optional `fn (Allocator, *T, zdb.RawDoc) void` or `!void`, called when decoded records differ from `T`. |

## Database configuration and lifecycle

```zig
pub const DbConfig = struct {
    backend: type = zdb.backend.MemBTree,
    storage: type = zdb.FileStorage,
    concurrency: enum { single, shared } = .shared,
    durability: enum { sync, buffered, none } = .sync,
};

pub const Options = struct {
    checkpoint_log_size: u64 = 64 * 1024 * 1024,
    strict_recovery: bool = false,
    unknown_tables: enum { error_on_unknown, ignore } = .error_on_unknown,
};

const MyDb = zdb.Db(Schema, config);
```

Methods on `MyDb`:

| Method | Description |
| --- | --- |
| `open(io, gpa, storage, options) !MyDb` | Recovers snapshot + WAL and returns an open handle. Pass `{}` for `io` when `.concurrency == .single`, and `{}` for `storage` when `.durability == .none`. |
| `deinit(*MyDb) void` | Releases all memory. All `Read` views and `Tx` handles must be closed first. |
| `read(*MyDb) Read` | Acquires a wait-free MVCC snapshot pinned to an RCU epoch. Release with `view.deinit()`. |
| `begin(*MyDb) !Tx` | Starts a read-write transaction. Always pair with `defer tx.deinit();`. |
| `table(*MyDb, comptime .name) TableHandle` | Returns a typed handle for single-statement operations on one table. |
| `checkpoint(*MyDb) !void` | Streams a consistent MVCC snapshot without holding the write lock and truncates the WAL if no newer writes landed. |
| `maybeCheckpoint(*MyDb) !bool` | Runs `checkpoint()` only when `logSize() >= options.checkpoint_log_size`. |
| `logSize(*const MyDb) u64` | Current WAL size in bytes since the last checkpoint. |
| `recoveryInfo(*const MyDb) RecoveryInfo` | Reports `snapshot_loaded`, `records_replayed`, `bytes_truncated`, `schema_migrated`. |

## TableHandle (`db.table(.name)`)

In `.shared` mode, concurrent `put` and `delete` calls are automatically batched
into a single WAL append + `fdatasync` (group commit).

| Method | Description |
| --- | --- |
| `count() u32` | Number of documents in the table. |
| `exists(pk) bool` | Returns `true` if `pk` is present. |
| `getClone(gpa, pk) !?Doc` | Returns an owned deep copy; release with `zdb.free(Doc, gpa, copy)`. |
| `byClone(gpa, .field, key) !?Doc` | Unique index lookup returning an owned deep copy. |
| `put(doc) !void` | Inserts or replaces by primary key. |
| `insert(doc) !void` | Inserts only; returns `error.AlreadyExists` if `pk` exists. |
| `replace(doc) !void` | Replaces only; returns `error.NotFound` if `pk` is missing. |
| `putMany(docs) !void` | Upserts a slice in one atomic WAL batch and sync. |
| `patch(pk, delta) !bool` | Applies a partial struct update and logs only changed fields to the WAL. Cannot modify the primary key. Returns `false` if `pk` is absent. |
| `delete(pk) !bool` | Removes by `pk`; returns `false` without touching the WAL if absent. |
| `get(pk) ?*const Doc` | `.single` mode only. Zero-copy pointer valid until the next write. |
| `by(.field, key) ?*const Doc` | `.single` mode only. Zero-copy unique index lookup. |

## Wait-free MVCC reads (`var view = db.read(); defer view.deinit();`)

All borrowed `*const Doc` pointers and iterators stay valid until `view.deinit()`.

| Method | Description |
| --- | --- |
| `view.sequence() u64` | WAL sequence visible to this snapshot. |
| `view.table(.name).count() u32` | Document count in this snapshot. |
| `view.table(.name).exists(pk) bool` | Primary key membership check. |
| `view.table(.name).get(pk) ?*const Doc` | Zero-copy primary key lookup. |
| `view.table(.name).getClone(gpa, pk) !?Doc` | Owned deep copy (free with `zdb.free`). |
| `view.table(.name).by(.field, key) ?*const Doc` | Zero-copy unique index lookup. |
| `view.table(.name).find(.field, key)` | Iterator yielding `?*const Doc` for all rows matching a non-unique `.index`. |
| `view.table(.name).iterator()` | Ordered iterator over all documents by primary key. |
| `view.table(.name).range(start, end, inclusive_end)` | Ordered primary key range scan (`start` and `end` are `?Pk`). |
| `view.table(.name).prefix(str_prefix)` | Prefix scan (available when `Pk == []const u8`). |

## RAII transactions (`var tx = try db.begin(); defer tx.deinit();`)

Reads inside `tx` observe uncommitted writes from the same transaction while
concurrent `db.read()` callers continue seeing the last committed root.

| Method | Description |
| --- | --- |
| `tx.commit() !void` | Syncs the WAL batch, swaps the root atomically, and retires replaced CoW nodes. |
| `tx.deinit() void` | Rolls back in O(1) if `commit()` was not called, and releases the write lock. |
| `tx.table(.name).get / by / find / range / exists / count` | Read-your-writes queries. |
| `tx.table(.name).put / insert / replace / patch / delete` | Staged mutations committed together on `tx.commit()`. |

## Memory ownership and `RawDoc`

- `zdb.clone(comptime T: type, gpa: Allocator, value: T) !T`: packs all slices
  into one contiguous allocation.
- `zdb.free(comptime T: type, gpa: Allocator, value: T) void`: frees a value
  returned by `zdb.clone`, `getClone`, or `byClone`.
- `zdb.RawDoc` (passed to `.migrate` hooks):
  - `has_mismatch: bool`
  - `get(field_name) ?RawField`
  - `getString(field_name) ?[]const u8`
  - `getBool(field_name) ?bool`
  - `getInt(comptime I: type, field_name) ?I`
  - `getFloat(comptime F: type, field_name) ?F`
  - `getStruct(field_name) ?RawDoc`

## Storage backends

Built-in backends:
- `zdb.FileStorage.open(io, parent_dir, sub_path) !FileStorage` / `close()`
- `zdb.MemoryStorage.init(gpa, faults) MemoryStorage` / `deinit()` / `crash(rand)` /
  `crashSectors(sector_size, mask, size_kept)` / `corruptDurable(offset)`

Custom `Storage` types must expose:
- `readWal(*Self, gpa) ![]u8`
- `appendWal(*Self, bytes) !void`
- `syncWal(*Self) !void`
- `truncateWal(*Self, size: u64) !void`
- `readSnapshot(*Self, gpa) !?[]u8`
- `writeSnapshot(*Self, bytes) !void`
- Optional: `writeSnapshotStream(*Self, ctx, write_fn) !void` for 64 KiB streaming checkpoints.

## Live admin socket (`zdb.AdminSocket(Db)`)

| Method | Description |
| --- | --- |
| `open(io, gpa, db, socket_path) !Self` | Unlinks stale socket, binds `socket_path` with `0600` permissions on POSIX. |
| `serve(*Self) void` | Blocking accept loop until `requestStop()` is called. |
| `serveOne(*Self) !void` | Handles one client connection (one NDJSON request line). |
| `requestStop(*Self) void` | Signals `serve()` to exit and unblocks `accept()`. |
| `close(*Self) void` | Closes and removes the socket file. |

NDJSON request protocol (one JSON object per line):
- `{"cmd":"info"}`
- `{"cmd":"schema","table":"users"}` (`table` optional)
- `{"cmd":"get","table":"users","pk":"1"}`
- `{"cmd":"list","table":"users","limit":50,"offset":0}`
- `{"cmd":"put","table":"users","doc":{...},"dry_run":false}`
- `{"cmd":"patch","table":"users","pk":"1","delta":{...},"dry_run":false}`
- `{"cmd":"delete","table":"users","pk":"1","dry_run":false}`
- `{"cmd":"compact"}`

Responses are single-line JSON: `{"ok":true,"data":...}` or
`{"ok":false,"error":"<ErrorName>","code":<u8>}`.

## Standalone CLI (`zig build cli`)

Usage: `zdb -d <dir> <command> [args...] [flags]` (or set `ZDB_DIR=<dir>`).
Automatically connects to `<dir>/zdb.sock` when a server is listening, and falls
back to offline file access when stopped.

Commands: `info`, `schema [table]`, `verify`, `wal [--tail N]`,
`get <table> <pk>`, `list <table>`, `put <table> <json>`,
`patch <table> <pk> (<json> | k=v ...)`, `rm <table> <pk>`, `batch`,
`compact`, `export <table>`, `repl`.

Flags: `-d/--dir`, `--json`, `--ndjson`, `--table`, `--fields f1,f2`,
`--where expr` (`=`, `!=`, `>`, `>=`, `<`, `<=`, `~`), `--limit N`,
`--offset N`, `--tail N`, `--dry-run`.

Exit codes: `0` ok, `1` runtime/IO error, `2` invalid arguments/JSON,
`3` not found, `4` corruption or unique/validation error.

## Common errors

| Error | Meaning |
| --- | --- |
| `AlreadyExists` | `insert()` called for an existing primary key. |
| `NotFound` | `replace()` called for a missing primary key. |
| `UniqueViolation` | Document conflicts with an existing `.unique` key. |
| `DatabaseFailed` | Previous WAL append, sync, or truncate failed; close and reopen to recover. |
| `TransactionActive` | Nested `begin()` attempted on the same handle. |
| `RecordTooLarge` | Encoded document or patch exceeds `codec.body_size_max` (16 MiB). |
| `Corrupted` / `SnapshotCorrupted` / `SequenceGap` | Checksum mismatch, mid-log damage, missing records, or torn tail in `strict_recovery`. |
| `UnknownTable` | Disk file contains a table not present in `Schema` (`unknown_tables == .error_on_unknown`). |
| `MissingField` / `MigrationFailed` | New required field without default on old record, or `.migrate` returned an error. |
