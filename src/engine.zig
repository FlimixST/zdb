//! Core database engine: MVCC reads, RAII transactions, group commit,
//! delta patches, non-blocking checkpoints, and fail-safe recovery.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const codec = @import("codec.zig");
const schema_mod = @import("schema.zig");
const log_mod = @import("log.zig");
const storage_mod = @import("storage.zig");
const mem_btree = @import("backend/mem_btree.zig");

pub const Concurrency = enum { single, shared };
pub const Durability = enum { sync, buffered, none };
pub const UnknownTablePolicy = enum { error_on_unknown, ignore };

pub const DbConfig = struct {
    backend: type = mem_btree,
    storage: type = storage_mod.FileStorage,
    concurrency: Concurrency = .shared,
    durability: Durability = .sync,
};

pub const Options = struct {
    checkpoint_log_size: u64 = 64 * 1024 * 1024,
    strict_recovery: bool = false,
    unknown_tables: UnknownTablePolicy = .error_on_unknown,
};

pub const RecoveryInfo = struct {
    snapshot_loaded: bool = false,
    records_replayed: u64 = 0,
    bytes_truncated: u64 = 0,
    schema_migrated: bool = false,
};

const group_commit_max: usize = 64;

pub fn Db(comptime Schema: type, comptime config: DbConfig) type {
    comptime {
        schema_mod.assertValidSchema(Schema);
        if (config.durability != .none) {
            storage_mod.assertValid(config.storage);
        }
    }

    const Backend = config.backend;
    const Storage = config.storage;
    const is_shared = config.concurrency == .shared;
    const schema_info = @typeInfo(Schema).@"struct";
    const TableName = std.meta.FieldEnum(Schema);
    const TablesStruct = TablesStateType(Schema, Backend);

    return struct {
        io: if (is_shared) Io else void,
        gpa: Allocator,
        storage: if (config.durability == .none) void else *Storage,
        options: Options,
        wal: log_mod.BatchWriter,
        epoch: Backend.Epoch,
        tx_tracker: Backend.Tracker = .init(1),
        current: std.atomic.Value(*Root),
        next_tx_id: u64,
        sequence_snapshot: u64,
        recovery: RecoveryInfo,
        failed: bool = false,
        tx_active: bool = false,
        log_size_atomic: std.atomic.Value(u64),
        write_lock: if (is_shared) Io.Mutex else void = if (is_shared) .init else {},
        group_lock: if (is_shared) Io.Mutex else void = if (is_shared) .init else {},
        group_cond: if (is_shared) Io.Condition else void = if (is_shared) .init else {},
        group_head: ?*Waiter = null,
        group_tail: ?*Waiter = null,
        group_leader_active: bool = false,

        const Self = @This();
        pub const SchemaType = Schema;
        pub const Name = TableName;
        pub const zero_copy = Backend.zero_copy;

        const Root = struct {
            tables: TablesStruct,
            sequence: u64,

            fn destroy(gpa: Allocator, ptr: *anyopaque) void {
                const self: *Root = @ptrCast(@alignCast(ptr));
                gpa.destroy(self);
            }
        };

        const DocUnion = DocumentUnionType(Schema, Name);
        const PkUnion = PkUnionType(Schema, Name);
        const WriteOp = union(enum) {
            put: DocUnion,
            delete: PkUnion,
        };
        const Waiter = struct {
            op: WriteOp,
            next: ?*Waiter = null,
            done: bool = false,
            deleted: bool = false,
            err: ?anyerror = null,
        };

        pub fn TableDescOf(comptime name: Name) type {
            return @FieldType(Schema, @tagName(name));
        }

        pub fn DocOf(comptime name: Name) type {
            return TableDescOf(name).Document;
        }

        pub fn PkOf(comptime name: Name) type {
            return TableDescOf(name).Pk;
        }

        pub fn TableStateOf(comptime name: Name) type {
            return Backend.TableState(TableDescOf(name));
        }

        /// Wait-free MVCC read snapshot pinned to an RCU epoch.
        /// Call `deinit()` when done so writers can reclaim old tree nodes.
        pub const Read = struct {
            guard: Backend.Guard,
            root: *const Root,

            pub fn table(view: *const Read, comptime name: Name) ReadTable(name) {
                return .{ .state = &@field(view.root.tables, @tagName(name)) };
            }

            pub fn sequence(view: *const Read) u64 {
                return view.root.sequence;
            }

            pub fn deinit(view: *Read) void {
                view.guard.exit();
                view.* = undefined;
            }
        };

        pub fn ReadTable(comptime name: Name) type {
            const State = TableStateOf(name);
            const Desc = TableDescOf(name);
            const Doc = Desc.Document;
            const Pk = Desc.Pk;

            return struct {
                state: *const State,

                pub fn count(t: @This()) u32 {
                    return t.state.count();
                }

                pub fn exists(t: @This(), pk: Pk) bool {
                    return t.state.get(pk) != null;
                }

                pub fn get(t: @This(), pk: Pk) ?*const Doc {
                    return t.state.get(pk);
                }

                pub fn getClone(t: @This(), gpa: Allocator, pk: Pk) Allocator.Error!?Doc {
                    const doc = t.state.get(pk) orelse return null;
                    return try codec.clone(Doc, gpa, doc.*);
                }

                pub fn by(
                    t: @This(),
                    comptime field: Desc.Field,
                    key: @FieldType(Doc, @tagName(field)),
                ) ?*const Doc {
                    return t.state.by(field, key);
                }

                pub fn find(
                    t: @This(),
                    comptime field: Desc.Field,
                    key: @FieldType(Doc, @tagName(field)),
                ) State.IndexIterator(field) {
                    return t.state.find(field, key);
                }

                pub fn iterator(t: @This()) State.RangeIterator {
                    return t.state.iterator();
                }

                pub fn range(
                    t: @This(),
                    start_pk: ?Pk,
                    end_pk: ?Pk,
                    inclusive_end: bool,
                ) State.RangeIterator {
                    return t.state.range(start_pk, end_pk, inclusive_end);
                }

                pub fn prefix(t: @This(), key_prefix: []const u8) State.PrefixIterator {
                    return t.state.prefix(key_prefix);
                }
            };
        }

        /// Scoped read-write transaction. Rolls back automatically in `deinit()`
        /// unless `commit()` succeeded.
        pub const Tx = struct {
            db: *Self,
            working: TablesStruct,
            tracker: *Backend.Tracker,
            committed: bool = false,
            closed: bool = false,

            pub fn table(tx: *Tx, comptime name: Name) TxTable(name) {
                return .{ .tx = tx };
            }

            pub fn commit(tx: *Tx) !void {
                assert(!tx.closed);
                defer {
                    tx.closed = true;
                    tx.db.tx_active = false;
                    tx.db.unlockWrite();
                }

                if (tx.db.wal.count() == 0) {
                    tx.tracker.rollback(tx.db.gpa);
                    tx.committed = true;
                    return;
                }

                errdefer {
                    tx.db.wal.discard(tx.db.gpa);
                    tx.tracker.rollback(tx.db.gpa);
                }

                // Reserve RCU retire slots before WAL sync so publication is infallible.
                try tx.db.epoch.reserve(tx.db.gpa, tx.tracker.replaced.items.len + 1);
                const new_root = try tx.db.gpa.create(Root);
                errdefer tx.db.gpa.destroy(new_root);

                try tx.db.flushWalBatch();
                new_root.* = .{
                    .tables = tx.working,
                    .sequence = tx.db.wal.sequence_next - 1,
                };

                const old_root = tx.db.current.swap(new_root, .acq_rel);
                tx.tracker.commitAssumeCapacity(&tx.db.epoch);
                tx.db.epoch.retireAssumeCapacity(old_root, Root.destroy);
                tx.db.epoch.advanceAndReclaim(tx.db.gpa);
                tx.committed = true;
            }

            pub fn deinit(tx: *Tx) void {
                if (tx.closed) return;
                tx.closed = true;
                tx.db.wal.discard(tx.db.gpa);
                tx.tracker.rollback(tx.db.gpa);
                tx.db.tx_active = false;
                tx.db.unlockWrite();
                tx.* = undefined;
            }
        };

        pub fn TxTable(comptime name: Name) type {
            const State = TableStateOf(name);
            const Desc = TableDescOf(name);
            const Doc = Desc.Document;
            const Pk = Desc.Pk;

            return struct {
                tx: *Tx,

                fn statePtr(t: @This()) *State {
                    return &@field(t.tx.working, @tagName(name));
                }

                pub fn count(t: @This()) u32 {
                    return t.statePtr().count();
                }

                pub fn exists(t: @This(), pk: Pk) bool {
                    return t.statePtr().get(pk) != null;
                }

                pub fn get(t: @This(), pk: Pk) ?*const Doc {
                    return t.statePtr().get(pk);
                }

                pub fn by(
                    t: @This(),
                    comptime field: Desc.Field,
                    key: @FieldType(Doc, @tagName(field)),
                ) ?*const Doc {
                    return t.statePtr().by(field, key);
                }

                pub fn find(
                    t: @This(),
                    comptime field: Desc.Field,
                    key: @FieldType(Doc, @tagName(field)),
                ) State.IndexIterator(field) {
                    return t.statePtr().find(field, key);
                }

                pub fn range(
                    t: @This(),
                    start_pk: ?Pk,
                    end_pk: ?Pk,
                    inclusive_end: bool,
                ) State.RangeIterator {
                    return t.statePtr().range(start_pk, end_pk, inclusive_end);
                }

                pub fn put(t: @This(), doc: Doc) !void {
                    try t.tx.db.stagePut(&t.tx.working, t.tx.tracker, name, doc);
                }

                pub fn insert(t: @This(), doc: Doc) !void {
                    if (t.exists(Desc.pkOf(&doc))) return error.AlreadyExists;
                    try t.put(doc);
                }

                pub fn replace(t: @This(), doc: Doc) !void {
                    if (!t.exists(Desc.pkOf(&doc))) return error.NotFound;
                    try t.put(doc);
                }

                /// Applies a partial struct update and logs only the changed fields to WAL.
                pub fn patch(t: @This(), pk: Pk, delta: anytype) !bool {
                    return t.tx.db.stagePatch(&t.tx.working, t.tx.tracker, name, pk, delta);
                }

                pub fn delete(t: @This(), pk: Pk) !bool {
                    return t.tx.db.stageDelete(&t.tx.working, t.tx.tracker, name, pk);
                }
            };
        }

        /// Direct table handle returned by `db.table(.users)`.
        pub fn TableHandle(comptime name: Name) type {
            const Desc = TableDescOf(name);
            const Doc = Desc.Document;
            const Pk = Desc.Pk;

            return struct {
                db: *Self,

                pub fn count(t: @This()) u32 {
                    var view = t.db.read();
                    defer view.deinit();
                    return view.table(name).count();
                }

                pub fn exists(t: @This(), pk: Pk) bool {
                    var view = t.db.read();
                    defer view.deinit();
                    return view.table(name).exists(pk);
                }

                pub fn getClone(t: @This(), gpa: Allocator, pk: Pk) Allocator.Error!?Doc {
                    var view = t.db.read();
                    defer view.deinit();
                    return view.table(name).getClone(gpa, pk);
                }

                pub fn byClone(
                    t: @This(),
                    gpa: Allocator,
                    comptime field: Desc.Field,
                    key: @FieldType(Doc, @tagName(field)),
                ) Allocator.Error!?Doc {
                    var view = t.db.read();
                    defer view.deinit();
                    const doc = view.table(name).by(field, key) orelse return null;
                    return try codec.clone(Doc, gpa, doc.*);
                }

                pub fn put(t: @This(), doc: Doc) !void {
                    if (comptime is_shared) {
                        var waiter: Waiter = .{
                            .op = .{ .put = @unionInit(DocUnion, @tagName(name), doc) },
                        };
                        t.db.submitGrouped(&waiter);
                        if (waiter.err) |err| return err;
                        return;
                    }
                    var tx = try t.db.begin();
                    defer tx.deinit();
                    try tx.table(name).put(doc);
                    try tx.commit();
                }

                pub fn insert(t: @This(), doc: Doc) !void {
                    var tx = try t.db.begin();
                    defer tx.deinit();
                    try tx.table(name).insert(doc);
                    try tx.commit();
                }

                pub fn replace(t: @This(), doc: Doc) !void {
                    var tx = try t.db.begin();
                    defer tx.deinit();
                    try tx.table(name).replace(doc);
                    try tx.commit();
                }

                pub fn putMany(t: @This(), docs: []const Doc) !void {
                    if (docs.len == 0) return;
                    var tx = try t.db.begin();
                    defer tx.deinit();
                    const tbl = tx.table(name);
                    for (docs) |doc| try tbl.put(doc);
                    try tx.commit();
                }

                pub fn patch(t: @This(), pk: Pk, delta: anytype) !bool {
                    var tx = try t.db.begin();
                    defer tx.deinit();
                    const found = try tx.table(name).patch(pk, delta);
                    if (found) try tx.commit();
                    return found;
                }

                pub fn delete(t: @This(), pk: Pk) !bool {
                    if (comptime is_shared) {
                        var waiter: Waiter = .{
                            .op = .{ .delete = @unionInit(PkUnion, @tagName(name), pk) },
                        };
                        t.db.submitGrouped(&waiter);
                        if (waiter.err) |err| return err;
                        return waiter.deleted;
                    }
                    var tx = try t.db.begin();
                    defer tx.deinit();
                    const removed = try tx.table(name).delete(pk);
                    if (removed) try tx.commit();
                    return removed;
                }

                /// Direct zero-copy read for single-threaded databases.
                pub fn get(t: @This(), pk: Pk) ?*const Doc {
                    comptime if (is_shared) {
                        @compileError("zdb: use `var r = db.read(); defer r.deinit(); r.table(...).get(...)` on shared Db");
                    };
                    return @field(t.db.current.load(.monotonic).tables, @tagName(name)).get(pk);
                }

                pub fn by(
                    t: @This(),
                    comptime field: Desc.Field,
                    key: @FieldType(Doc, @tagName(field)),
                ) ?*const Doc {
                    comptime if (is_shared) {
                        @compileError("zdb: use `db.read()` for zero-copy reads on shared Db");
                    };
                    return @field(t.db.current.load(.monotonic).tables, @tagName(name)).by(field, key);
                }
            };
        }

        pub fn open(
            io: if (is_shared) Io else void,
            gpa: Allocator,
            storage: if (config.durability == .none) void else *Storage,
            options: Options,
        ) !Self {
            var collector: Backend.Epoch = .init();
            errdefer collector.deinit(gpa);

            var tables = initTables(TablesStruct);
            var recovery_committed = false;
            errdefer if (recovery_committed) deinitTables(TablesStruct, &tables, gpa);

            var info: RecoveryInfo = .{};
            var seq_snap: u64 = 0;
            var seq_next: u64 = 1;
            var wal_size: u64 = 0;

            if (comptime config.durability != .none) {
                var rec_tracker: Backend.Tracker = .init(1);
                defer rec_tracker.deinit(gpa);
                errdefer if (!recovery_committed) rec_tracker.rollback(gpa);

                if (try storage.readSnapshot(gpa)) |snap_bytes| {
                    defer gpa.free(snap_bytes);
                    info.snapshot_loaded = true;
                    var reader = try log_mod.SnapshotReader.init(snap_bytes);
                    seq_snap = reader.sequence;
                    while (try reader.next()) |mutation| {
                        const migrated = try replayMutation(
                            gpa,
                            &tables,
                            &rec_tracker,
                            mutation,
                            options.unknown_tables,
                        );
                        if (migrated) info.schema_migrated = true;
                    }
                    seq_next = seq_snap + 1;
                }

                const wal_bytes = try storage.readWal(gpa);
                defer gpa.free(wal_bytes);

                var scanner: log_mod.WalScanner = .init(wal_bytes, seq_snap + 1);
                var frames: std.ArrayList(log_mod.Frame) = .empty;
                defer frames.deinit(gpa);
                try scanner.scanAll(gpa, &frames);

                info.bytes_truncated = scanner.truncated();
                if (options.strict_recovery and info.bytes_truncated > 0) {
                    return error.Corrupted;
                }

                for (frames.items) |frame| {
                    if (frame.sequence <= seq_snap) continue;
                    const mutation = try log_mod.parseMutation(frame);
                    const migrated = try replayMutation(
                        gpa,
                        &tables,
                        &rec_tracker,
                        mutation,
                        options.unknown_tables,
                    );
                    if (migrated) info.schema_migrated = true;
                    info.records_replayed += 1;
                }

                rec_tracker.commitImmediate(gpa);
                recovery_committed = true;

                seq_next = scanner.sequence_next;
                wal_size = scanner.size_committed;
                if (info.bytes_truncated > 0) {
                    try storage.truncateWal(wal_size);
                }
            }

            const root = try gpa.create(Root);
            root.* = .{
                .tables = tables,
                .sequence = seq_next - 1,
            };

            var db: Self = .{
                .io = io,
                .gpa = gpa,
                .storage = storage,
                .options = options,
                .wal = .init(seq_next, wal_size),
                .epoch = collector,
                .current = .init(root),
                .next_tx_id = 2,
                .sequence_snapshot = seq_snap,
                .recovery = info,
                .log_size_atomic = .init(wal_size),
            };
            errdefer db.deinit();

            if (comptime config.durability != .none) {
                if (db.recovery.schema_migrated) {
                    try db.checkpoint();
                }
            }
            return db;
        }

        pub fn deinit(self: *Self) void {
            assert(!self.tx_active);
            const root = self.current.load(.acquire);
            deinitTables(TablesStruct, &root.tables, self.gpa);
            self.gpa.destroy(root);
            self.tx_tracker.deinit(self.gpa);
            self.epoch.deinit(self.gpa);
            self.wal.deinit(self.gpa);
            self.* = undefined;
        }

        pub fn table(self: *Self, comptime name: Name) TableHandle(name) {
            return .{ .db = self };
        }

        /// Wait-free MVCC read snapshot. Safe to call concurrently from any thread.
        pub fn read(self: *Self) Read {
            const guard = self.epoch.enter();
            const root = self.current.load(.acquire);
            return .{ .guard = guard, .root = root };
        }

        /// Starts a read-write transaction. Always pair with `defer tx.deinit();`.
        pub fn begin(self: *Self) !Tx {
            self.lockWrite();
            errdefer self.unlockWrite();

            if (self.failed) return error.DatabaseFailed;
            if (self.tx_active) return error.TransactionActive;

            self.tx_active = true;
            const tx_id = self.next_tx_id;
            self.next_tx_id += 1;
            self.tx_tracker.tx_id = tx_id;
            assert(self.tx_tracker.allocated.items.len == 0);
            assert(self.tx_tracker.replaced.items.len == 0);

            return .{
                .db = self,
                .working = self.current.load(.acquire).tables,
                .tracker = &self.tx_tracker,
            };
        }

        /// Non-blocking checkpoint: streams a consistent MVCC snapshot without
        /// holding the write lock, installs it atomically, and truncates the WAL
        /// if no newer writes landed while streaming.
        pub fn checkpoint(self: *Self) !void {
            if (comptime config.durability == .none) return;
            if (self.failed) return error.DatabaseFailed;

            const snap_seq = blk: {
                var view = self.read();
                defer view.deinit();

                if (comptime @hasDecl(Storage, "writeSnapshotStream")) {
                    const StreamCtx = struct {
                        gpa: Allocator,
                        root: *const Root,
                    };
                    try self.storage.writeSnapshotStream(
                        StreamCtx{ .gpa = self.gpa, .root = view.root },
                        struct {
                            fn run(ctx: StreamCtx, stream: anytype) !void {
                                try streamSnapshot(ctx.gpa, ctx.root, stream);
                            }
                        }.run,
                    );
                } else {
                    var snap_buf: std.ArrayList(u8) = .empty;
                    defer snap_buf.deinit(self.gpa);
                    const MemSink = struct {
                        gpa: Allocator,
                        buf: *std.ArrayList(u8),
                        pub fn writeAll(sink: *@This(), bytes: []const u8) !void {
                            try sink.buf.appendSlice(sink.gpa, bytes);
                        }
                    };
                    var sink: MemSink = .{ .gpa = self.gpa, .buf = &snap_buf };
                    try streamSnapshot(self.gpa, view.root, &sink);
                    try self.storage.writeSnapshot(snap_buf.items);
                }
                break :blk view.root.sequence;
            };

            self.lockWrite();
            defer self.unlockWrite();
            if (snap_seq > self.sequence_snapshot) {
                self.sequence_snapshot = snap_seq;
            }
            if (self.wal.sequence_next - 1 == snap_seq) {
                self.storage.truncateWal(0) catch |err| {
                    self.failed = true;
                    return err;
                };
                self.wal.log_size = 0;
                self.log_size_atomic.store(0, .monotonic);
            }
        }

        fn streamSnapshot(gpa: Allocator, root: *const Root, sink: anytype) !void {
            var frame_buf: std.ArrayList(u8) = .empty;
            defer frame_buf.deinit(gpa);

            var hdr_body: [8]u8 = undefined;
            std.mem.writeInt(u64, &hdr_body, root.sequence, .little);
            try log_mod.writeFrame(&frame_buf, gpa, root.sequence, .snap_header, .{}, &hdr_body);
            try sink.writeAll(frame_buf.items);

            var total_records: u64 = 0;
            var body_scratch: std.ArrayList(u8) = .empty;
            defer body_scratch.deinit(gpa);

            inline for (schema_info.field_names, schema_info.field_types) |tname, TableDesc| {
                const Doc = TableDesc.Document;
                const state = &@field(root.tables, tname);
                var it = state.iterator();
                while (it.next()) |doc| {
                    const doc_size = codec.encodedSize(Doc, doc.*);
                    const body_len = 1 + tname.len + doc_size;
                    body_scratch.clearRetainingCapacity();
                    try body_scratch.resize(gpa, body_len);
                    body_scratch.items[0] = @intCast(tname.len);
                    @memcpy(body_scratch.items[1 .. 1 + tname.len], tname);
                    codec.encode(Doc, doc.*, body_scratch.items[1 + tname.len ..]);

                    frame_buf.clearRetainingCapacity();
                    try log_mod.writeFrame(&frame_buf, gpa, root.sequence, .put, .{}, body_scratch.items);
                    try sink.writeAll(frame_buf.items);
                    total_records += 1;
                }
            }

            var end_body: [8]u8 = undefined;
            std.mem.writeInt(u64, &end_body, total_records, .little);
            frame_buf.clearRetainingCapacity();
            try log_mod.writeFrame(&frame_buf, gpa, root.sequence, .snap_end, .{}, &end_body);
            try sink.writeAll(frame_buf.items);
        }

        pub fn maybeCheckpoint(self: *Self) !bool {
            if (self.logSize() < self.options.checkpoint_log_size) return false;
            try self.checkpoint();
            return true;
        }

        pub fn logSize(self: *const Self) u64 {
            return self.log_size_atomic.load(.monotonic);
        }

        pub fn recoveryInfo(self: *const Self) RecoveryInfo {
            return self.recovery;
        }

        fn lockWrite(self: *Self) void {
            if (comptime is_shared) self.write_lock.lockUncancelable(self.io);
        }

        fn unlockWrite(self: *Self) void {
            if (comptime is_shared) self.write_lock.unlock(self.io);
        }

        fn flushWalBatch(self: *Self) !void {
            const batch_bytes = self.wal.seal();
            if (comptime config.durability != .none) {
                self.storage.appendWal(batch_bytes) catch |err| {
                    self.failed = true;
                    self.wal.discard(self.gpa);
                    return err;
                };
                if (comptime config.durability == .sync) {
                    self.storage.syncWal() catch |err| {
                        self.failed = true;
                        self.wal.discard(self.gpa);
                        return err;
                    };
                }
            }
            self.wal.markCommitted(self.gpa);
            self.log_size_atomic.store(self.wal.log_size, .monotonic);
        }

        fn stagePut(
            self: *Self,
            working: *TablesStruct,
            tracker: *Backend.Tracker,
            comptime name: Name,
            doc: DocOf(name),
        ) !void {
            const Doc = DocOf(name);
            const state = &@field(working, @tagName(name));
            const doc_size = codec.encodedSize(Doc, doc);
            if (doc_size > codec.body_size_max) return error.RecordTooLarge;

            try state.put(self.gpa, tracker, doc);
            const payload = try self.wal.reserve(self.gpa, @tagName(name), .put, @intCast(doc_size));
            codec.encode(Doc, doc, payload);
        }

        fn stagePatch(
            self: *Self,
            working: *TablesStruct,
            tracker: *Backend.Tracker,
            comptime name: Name,
            pk: PkOf(name),
            delta: anytype,
        ) !bool {
            const Desc = TableDescOf(name);
            const Doc = Desc.Document;
            const Pk = Desc.Pk;
            const Patch = @TypeOf(delta);
            comptime schema_mod.assertValidPatch(Doc, Desc.pk_name, Patch);

            const state = &@field(working, @tagName(name));
            const existing = state.get(pk) orelse return false;

            const TypedPatch = TypedPatchType(Doc, Patch);
            var typed_delta: TypedPatch = undefined;
            var updated = existing.*;
            inline for (@typeInfo(Patch).@"struct".field_names) |fname| {
                const coerced: @FieldType(Doc, fname) = @field(delta, fname);
                @field(typed_delta, fname) = coerced;
                @field(updated, fname) = coerced;
            }

            const pk_size = codec.encodedSize(Pk, pk);
            const delta_size = codec.encodedSize(TypedPatch, typed_delta);
            if (pk_size + delta_size > codec.body_size_max) return error.RecordTooLarge;

            try state.put(self.gpa, tracker, updated);
            const payload = try self.wal.reserve(
                self.gpa,
                @tagName(name),
                .patch,
                @intCast(pk_size + delta_size),
            );
            codec.encode(Pk, pk, payload[0..pk_size]);
            codec.encode(TypedPatch, typed_delta, payload[pk_size..]);
            return true;
        }

        fn stageDelete(
            self: *Self,
            working: *TablesStruct,
            tracker: *Backend.Tracker,
            comptime name: Name,
            pk: PkOf(name),
        ) !bool {
            const Pk = PkOf(name);
            const state = &@field(working, @tagName(name));
            if (!try state.delete(self.gpa, tracker, pk)) return false;

            const pk_size = codec.encodedSize(Pk, pk);
            const payload = try self.wal.reserve(
                self.gpa,
                @tagName(name),
                .delete,
                @intCast(pk_size),
            );
            codec.encode(Pk, pk, payload);
            return true;
        }

        fn submitGrouped(self: *Self, waiter: *Waiter) void {
            assert(is_shared);
            self.group_lock.lockUncancelable(self.io);
            defer self.group_lock.unlock(self.io);

            if (self.group_tail) |tail| {
                tail.next = waiter;
                self.group_tail = waiter;
            } else {
                self.group_head = waiter;
                self.group_tail = waiter;
            }

            while (!waiter.done) {
                if (!self.group_leader_active) {
                    self.group_leader_active = true;
                    self.group_lock.unlock(self.io);

                    self.runGroupLeader();

                    self.group_lock.lockUncancelable(self.io);
                    self.group_leader_active = false;
                    if (self.group_head != null) {
                        self.group_cond.broadcast(self.io);
                    }
                } else {
                    self.group_cond.waitUncancelable(self.io, &self.group_lock);
                }
            }
        }

        fn runGroupLeader(self: *Self) void {
            var batch: [group_commit_max]*Waiter = undefined;
            var batch_len: usize = 0;

            {
                self.group_lock.lockUncancelable(self.io);
                defer self.group_lock.unlock(self.io);
                while (batch_len < group_commit_max) {
                    const item = self.group_head orelse break;
                    self.group_head = item.next;
                    if (self.group_head == null) self.group_tail = null;
                    item.next = null;
                    batch[batch_len] = item;
                    batch_len += 1;
                }
            }

            if (batch_len == 0) return;
            self.executeGroupBatch(batch[0..batch_len]);

            self.group_lock.lockUncancelable(self.io);
            defer self.group_lock.unlock(self.io);
            for (batch[0..batch_len]) |w| w.done = true;
            self.group_cond.broadcast(self.io);
        }

        fn executeGroupBatch(self: *Self, batch: []*Waiter) void {
            var tx = self.begin() catch |err| {
                for (batch) |w| w.err = err;
                return;
            };
            defer tx.deinit();

            for (batch) |w| {
                switch (w.op) {
                    .put => |payload| switch (payload) {
                        inline else => |doc, name| {
                            tx.table(name).put(doc) catch |err| {
                                w.err = err;
                            };
                        },
                    },
                    .delete => |payload| switch (payload) {
                        inline else => |pk, name| {
                            w.deleted = tx.table(name).delete(pk) catch |err| {
                                w.err = err;
                                continue;
                            };
                        },
                    },
                }
            }

            tx.commit() catch |err| {
                for (batch) |w| {
                    if (w.err == null) {
                        w.deleted = false;
                        w.err = err;
                    }
                }
            };
        }

        fn replayMutation(
            gpa: Allocator,
            tables: *TablesStruct,
            tracker: *Backend.Tracker,
            mutation: log_mod.Mutation,
            unknown_policy: UnknownTablePolicy,
        ) !bool {
            inline for (schema_info.field_names, schema_info.field_types) |tname, TableDesc| {
                const matched = std.mem.eql(u8, mutation.table, tname) or
                    (TableDesc.alias != null and std.mem.eql(u8, mutation.table, TableDesc.alias.?));
                if (matched) {
                    const Doc = TableDesc.Document;
                    const Pk = TableDesc.Pk;
                    const state = &@field(tables, tname);
                    switch (mutation.op) {
                        .put => {
                            const res = codec.decodeWithEvolution(
                                Doc,
                                TableDesc.rename,
                                TableDesc.migrate,
                                gpa,
                                mutation.payload,
                            ) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                error.MigrationFailed => return error.MigrationFailed,
                                else => return error.Corrupted,
                            };
                            try state.putOwned(gpa, tracker, res.value);
                            const aliased = !std.mem.eql(u8, mutation.table, tname);
                            return res.migrated or aliased;
                        },
                        .patch => {
                            const pk_split = try splitFirstValue(mutation.payload);
                            const pk = codec.decode(Pk, gpa, pk_split.first) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                else => return error.Corrupted,
                            };
                            defer codec.free(Pk, gpa, pk);
                            const existing = state.get(pk) orelse return error.Corrupted;
                            const patched = codec.decodePatch(
                                Doc,
                                TableDesc.rename,
                                gpa,
                                existing.*,
                                pk_split.rest,
                            ) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                else => return error.Corrupted,
                            };
                            try state.putOwned(gpa, tracker, patched);
                            return false;
                        },
                        .delete => {
                            const pk = codec.decode(Pk, gpa, mutation.payload) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                else => return error.Corrupted,
                            };
                            defer codec.free(Pk, gpa, pk);
                            if (!try state.delete(gpa, tracker, pk)) return error.Corrupted;
                            return false;
                        },
                        else => return error.Corrupted,
                    }
                }
            }
            return switch (unknown_policy) {
                .ignore => false,
                .error_on_unknown => error.UnknownTable,
            };
        }
    };
}

const SplitResult = struct { first: []const u8, rest: []const u8 };

/// Splits a concatenated `[tlv_value_1][tlv_value_2]` patch payload into two slices.
fn splitFirstValue(bytes: []const u8) error{Corrupted}!SplitResult {
    if (bytes.len == 0) return error.Corrupted;
    const wt = std.enums.fromInt(codec.WireType, bytes[0]) orelse return error.Corrupted;
    const payload_len: usize = switch (wt) {
        .null_val, .void_val => 0,
        .bool_val, .u8_val, .i8_val => 1,
        .u16_val, .i16_val => 2,
        .u32_val, .i32_val, .f32_val => 4,
        .u64_val, .i64_val, .f64_val => 8,
        .u128_val, .i128_val => 16,
        .bytes, .array, .struct_val, .union_val => blk: {
            if (bytes.len < 5) return error.Corrupted;
            break :blk 4 + @as(usize, std.mem.readInt(u32, bytes[1..5], .little));
        },
    };
    const total = 1 + payload_len;
    if (total > bytes.len) return error.Corrupted;
    return .{ .first = bytes[0..total], .rest = bytes[total..] };
}

fn TablesStateType(comptime Schema: type, comptime Backend: type) type {
    const info = @typeInfo(Schema).@"struct";
    var types: [info.field_types.len]type = undefined;
    for (info.field_types, 0..) |TableDesc, i| {
        types[i] = Backend.TableState(TableDesc);
    }
    const final_types = types;
    return @Struct(.auto, null, info.field_names, &final_types, &@splat(.{}));
}

fn initTables(comptime Tables: type) Tables {
    var result: Tables = undefined;
    inline for (@typeInfo(Tables).@"struct".field_names) |fname| {
        @field(result, fname) = .{};
    }
    return result;
}

fn deinitTables(comptime Tables: type, tables: *Tables, gpa: Allocator) void {
    inline for (@typeInfo(Tables).@"struct".field_names) |fname| {
        @field(tables, fname).deinitAll(gpa);
    }
}

fn DocumentUnionType(comptime Schema: type, comptime Name: type) type {
    const info = @typeInfo(Schema).@"struct";
    var types: [info.field_types.len]type = undefined;
    for (info.field_types, 0..) |TableDesc, i| types[i] = TableDesc.Document;
    const final_types = types;
    return @Union(.auto, Name, info.field_names, &final_types, &@splat(.{}));
}

fn PkUnionType(comptime Schema: type, comptime Name: type) type {
    const info = @typeInfo(Schema).@"struct";
    var types: [info.field_types.len]type = undefined;
    for (info.field_types, 0..) |TableDesc, i| types[i] = TableDesc.Pk;
    const final_types = types;
    return @Union(.auto, Name, info.field_names, &final_types, &@splat(.{}));
}

fn TypedPatchType(comptime Doc: type, comptime Patch: type) type {
    const info = @typeInfo(Patch).@"struct";
    var types: [info.field_names.len]type = undefined;
    for (info.field_names, 0..) |fname, i| {
        types[i] = @FieldType(Doc, fname);
    }
    const final_types = types;
    return @Struct(.auto, null, info.field_names, &final_types, &@splat(.{}));
}
