# Testing and Benchmarks

## Quick commands

```sh
zig fmt --check src tests bench build.zig
zig build fmt
zig build test --summary all
zig build test-all --summary all
zig build test-all -Doptimize=ReleaseSafe --summary all
```

## Test suites

| Step | Source | Coverage |
| --- | --- | --- |
| `zig build test-unit` | `src/*.zig`, `src/backend/*.zig` | Hardware/software CRC32C, TLV codec, schema evolution, delta patch, Epoch RCU, CoW B-tree, `MemBTree` indexes, WAL framing |
| `zig build test-integration` | `tests/root.zig` | CRUD, delta WAL size, MVCC isolation, RAII rollback, schema evolution with `RawDoc`, `FileStorage` persistence |
| (included in integration) | `tests/allocation.zig` | Exhaustive `std.testing.checkAllAllocationFailures` on live writes, transactions, checkpoints, and recovery |
| (included in integration) | `tests/corruption.zig` | Mid-log bit flips, torn tails, `strict_recovery`, snapshot corruption, out-of-order sector persistence (`crashSectors`), `unknown_tables` policy |
| (included in integration) | `tests/ledger.zig` | Multi-threaded banking ledger transfers + rollbacks + non-blocking checkpoints + wait-free MVCC reads verifying conserved balance |
| `zig build test-sim` | `tests/simulation.zig` | Reproducible deterministic crash and sector-reordering simulator checked against a reference model |
| `zig build test-fuzz` | `tests/fuzz.zig` | Zig 0.17 `std.testing.Smith` fuzz targets for TLV decode, WAL recovery, and snapshot recovery |

### Running the simulator with custom seed and length

```sh
zig build test-sim -- --seed 42 --operations 20000
```

### Running coverage-guided fuzzing

```sh
zig build test-fuzz --fuzz=10K
zig build test-fuzz -Dfilter="fuzz TLV codec" --fuzz=50K
```

## Benchmarks

`bench/main.zig` measures throughput, `p50`/`p95`/`p99` latencies, and per-op
allocations via `bench/tracking.zig`.

```sh
zig build bench -Doptimize=ReleaseFast
zig build bench -Doptimize=ReleaseFast -- memory --records 50000 --operations 50000
zig build bench -Doptimize=ReleaseFast -- file --records 10000 --threads 4
zig build bench -Doptimize=ReleaseFast -- contention --threads 4
```

Options:
- Positional suite: `all` (default), `memory`, `file`, `contention`
- `--records N`: dataset size (default `10000`)
- `--operations N`: base operation count for memory workloads (default `20000`)
- `--threads N`: worker thread count for concurrent workloads (default `4`)
