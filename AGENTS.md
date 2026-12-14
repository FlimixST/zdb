# AGENTS.md

Instructions for coding agents working in `zdb`.

## Toolchain

- Zig **0.17.1** (exact minimum in `build.zig.zon`). Zero external dependencies.
- Use Zig 0.17 idioms: `@backingInt`/`@fromBackingInt`, `@splat`, `allocator.print`,
  SoA `@typeInfo` (`field_names`, `field_types`, `field_attrs`), `std.heap.SafeAllocator`,
  `std.heap.BufferFirstAllocator`, `std.testing.Smith`, `run.addPassthruArgs()`, and
  `b.pathList(...)` in `build.zig`.

## Common commands

```sh
zig fmt --check src tests bench build.zig
zig build fmt
zig build test --summary all
zig build test-all --summary all
zig build test-all -Doptimize=ReleaseSafe --summary all
zig build test-sim -- --seed 42 --operations 20000
zig build test-fuzz --fuzz=10K
zig build bench -Doptimize=ReleaseFast -- memory --records 200 --operations 50
```

Run `zig build fmt` and `zig build test-all` before finishing any non-trivial change.

## Repository layout

- `src/root.zig`: public module exports.
- `src/crc.zig`: hardware CRC32C (x86_64 SSE4.2, aarch64 CRC) with software fallback.
- `src/codec.zig`: stateless self-describing TLV codec, schema evolution, `RawDoc`,
  delta `patch` decoding, packed `clone`/`free`, and fused `allocBox`/`freeBox`.
- `src/schema.zig`: comptime `Table(T, options)` descriptors and validation.
- `src/log.zig`: unified 24-byte CRC32C framing for WAL batches and snapshot streams.
- `src/storage.zig`: `Storage` interface, `FileStorage` (`wal.zdb`, `snapshot.zdb`,
  64 KiB streaming snapshot), and fault-injecting `MemoryStorage`.
- `src/engine.zig`: `Db(Schema, config)`, wait-free MVCC `Read`, RAII `Tx`,
  delta `patch`, group commit, non-blocking `checkpoint()`, and recovery.
- `src/admin.zig`: optional `AdminSocket(Db)` Unix domain socket bridge (`zdb.sock`).
- `src/backend/epoch.zig`: lock-free Epoch-Based Reclamation for RCU readers.
- `src/backend/btree.zig`: Copy-on-Write B-tree with transaction tracking and range scans.
- `src/backend/mem_btree.zig`: RAM backend (primary, unique, and composite non-unique
  B-tree indexes over `btree.zig` and `epoch.zig`).
- `cli/`: schema-free standalone `zdb` binary (`tlv_json.zig`, `store.zig`, `main.zig`).
- `tests/`: integration (`root.zig`), OOM (`allocation.zig`), corruption (`corruption.zig`),
  concurrency (`ledger.zig`), deterministic simulator (`simulation.zig`), and fuzz (`fuzz.zig`).
- `bench/`: `main.zig` and thread-safe `tracking.zig`.

## Architectural invariants

- **Wait-free MVCC reads + durable WAL:** readers pin an RCU epoch and traverse immutable
  CoW B-trees without locks; mutations sync to the CRC32C WAL before swapping the root.
- **Infallible publication:** reserve all RCU retire slots and allocate the new `Root`
  before `flushWalBatch()`; no allocation may occur after WAL sync.
- **No hidden threads:** never spawn background threads inside `src/`. Callers control
  `checkpoint()`.
- **No external dependencies:** keep `build.zig.zon` dependency-free and `build.zig`
  configure-pure.
- **Fail-safe recovery:** never apply a partial batch or accept corrupted data. If a WAL
  append, sync, or truncate fails, poison the handle (`failed = true`) until reopen.
- **Stateless TLV compatibility:** keep all composite wire types length-prefixed so unknown
  fields are skipped in O(1) and schema evolution requires no version chains.

## Coding standards

- Plain ASCII English in all code, comments, docs, and commits.
- Keep lines <= 100 columns and format with `zig fmt`.
- Handle all errors explicitly; never discard errors silently.
- Assert preconditions and critical invariants (`std.debug.assert` / `comptime assert`).
- Keep all tests memory-leak free (`std.testing.allocator` / `SafeAllocator`).
