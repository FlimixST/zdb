//! Schema-free dynamic reader and writer over zdb snapshot and WAL files.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const zdb = @import("zdb");
const tlv_json = @import("tlv_json.zig");
const WireType = zdb.codec.WireType;

pub const VerifyReport = struct {
    snapshot_present: bool = false,
    snapshot_valid: bool = true,
    snapshot_sequence: u64 = 0,
    snapshot_records: u64 = 0,
    wal_size: u64 = 0,
    wal_valid: bool = true,
    wal_records: u64 = 0,
    wal_truncated_bytes: u64 = 0,
    error_name: ?[]const u8 = null,
};

pub const WalFrameSummary = struct {
    sequence: u64,
    op: zdb.log.Op,
    table: []u8,
    size: usize,
    payload_json: []u8,

    pub fn deinit(self: *WalFrameSummary, gpa: Allocator) void {
        gpa.free(self.table);
        gpa.free(self.payload_json);
    }
};

pub const DynamicTable = struct {
    pk_field: ?[]u8 = null,
    pk_type: ?WireType = null,
    field_types: std.StringArrayHashMapUnmanaged(WireType) = .empty,
    /// Maps plain stringified PK -> owned TLV document bytes.
    rows: std.StringArrayHashMapUnmanaged([]u8) = .empty,

    pub fn deinit(self: *DynamicTable, gpa: Allocator) void {
        if (self.pk_field) |f| gpa.free(f);
        for (self.field_types.keys()) |k| gpa.free(k);
        self.field_types.deinit(gpa);
        for (self.rows.keys(), self.rows.values()) |k, v| {
            gpa.free(k);
            gpa.free(v);
        }
        self.rows.deinit(gpa);
    }

    pub fn recordSchemaFromDoc(self: *DynamicTable, gpa: Allocator, doc_tlv: []const u8) !void {
        var it = try tlv_json.StructIterator.init(doc_tlv);
        var first_name: ?[]const u8 = null;
        var first_wt: ?WireType = null;

        while (try it.next()) |field| {
            if (first_name == null) {
                first_name = field.name;
                first_wt = field.wire_type;
            }
            if (field.wire_type != .null_val) {
                if (!self.field_types.contains(field.name)) {
                    const owned_name = try gpa.dupe(u8, field.name);
                    errdefer gpa.free(owned_name);
                    try self.field_types.put(gpa, owned_name, field.wire_type);
                }
            }
            if (std.mem.eql(u8, field.name, "id") and self.pk_field == null) {
                self.pk_field = try gpa.dupe(u8, "id");
                self.pk_type = field.wire_type;
            }
        }

        if (self.pk_field == null) {
            if (first_name) |name| {
                self.pk_field = try gpa.dupe(u8, name);
                self.pk_type = first_wt;
            }
        }
    }

    pub fn extractPkKey(self: *const DynamicTable, gpa: Allocator, doc_tlv: []const u8) ![]u8 {
        const pk_name = self.pk_field orelse "id";
        var it = try tlv_json.StructIterator.init(doc_tlv);
        while (try it.next()) |field| {
            if (std.mem.eql(u8, field.name, pk_name)) {
                return try tlv_json.formatScalarPlain(gpa, field.tlv);
            }
        }
        return error.MissingPrimaryKey;
    }

    pub fn putRaw(self: *DynamicTable, gpa: Allocator, doc_tlv: []const u8) !void {
        try self.recordSchemaFromDoc(gpa, doc_tlv);
        const pk_key = try self.extractPkKey(gpa, doc_tlv);
        errdefer gpa.free(pk_key);
        const owned_doc = try gpa.dupe(u8, doc_tlv);
        errdefer gpa.free(owned_doc);

        const gop = try self.rows.getOrPut(gpa, pk_key);
        if (gop.found_existing) {
            gpa.free(pk_key);
            gpa.free(gop.value_ptr.*);
            gop.value_ptr.* = owned_doc;
        } else {
            gop.key_ptr.* = pk_key;
            gop.value_ptr.* = owned_doc;
        }
    }

    pub fn patchRaw(self: *DynamicTable, gpa: Allocator, pk_key: []const u8, patch_tlv: []const u8) !bool {
        const existing_ptr = self.rows.getPtr(pk_key) orelse return false;
        const merged = try tlv_json.mergePatchTlv(gpa, existing_ptr.*, patch_tlv);
        errdefer gpa.free(merged);
        try self.recordSchemaFromDoc(gpa, merged);
        gpa.free(existing_ptr.*);
        existing_ptr.* = merged;
        return true;
    }

    pub fn deleteKey(self: *DynamicTable, gpa: Allocator, pk_key: []const u8) bool {
        const kv = self.rows.fetchOrderedRemove(pk_key) orelse return false;
        gpa.free(kv.key);
        gpa.free(kv.value);
        return true;
    }
};

pub const DynamicStore = struct {
    gpa: Allocator,
    storage: zdb.FileStorage,
    tables: std.StringArrayHashMapUnmanaged(DynamicTable) = .empty,
    sequence_snapshot: u64 = 0,
    sequence_next: u64 = 1,
    snapshot_bytes: u64 = 0,
    wal_bytes: u64 = 0,
    wal_records: u64 = 0,
    truncated_bytes: u64 = 0,

    pub fn open(io: Io, gpa: Allocator, dir_path: []const u8) !DynamicStore {
        var storage = try zdb.FileStorage.open(io, Io.Dir.cwd(), dir_path);
        errdefer storage.close();

        var store: DynamicStore = .{
            .gpa = gpa,
            .storage = storage,
        };
        errdefer store.deinit();

        if (try store.storage.readSnapshot(gpa)) |snap| {
            defer gpa.free(snap);
            store.snapshot_bytes = snap.len;
            var reader = try zdb.log.SnapshotReader.init(snap);
            store.sequence_snapshot = reader.sequence;
            while (try reader.next()) |mutation| {
                try store.applyMutation(mutation);
            }
            store.sequence_next = store.sequence_snapshot + 1;
        }

        const wal_raw = try store.storage.readWal(gpa);
        defer gpa.free(wal_raw);
        store.wal_bytes = wal_raw.len;

        var scanner: zdb.log.WalScanner = .init(wal_raw, store.sequence_snapshot + 1);
        var frames: std.ArrayList(zdb.log.Frame) = .empty;
        defer frames.deinit(gpa);
        try scanner.scanAll(gpa, &frames);

        store.truncated_bytes = scanner.truncated();
        for (frames.items) |frame| {
            if (frame.sequence <= store.sequence_snapshot) continue;
            const mutation = try zdb.log.parseMutation(frame);
            try store.applyMutation(mutation);
            store.wal_records += 1;
        }
        store.sequence_next = scanner.sequence_next;
        return store;
    }

    pub fn deinit(self: *DynamicStore) void {
        for (self.tables.keys(), self.tables.values()) |k, *t| {
            self.gpa.free(k);
            t.deinit(self.gpa);
        }
        self.tables.deinit(self.gpa);
        self.storage.close();
        self.* = undefined;
    }

    pub fn getOrCreateTable(self: *DynamicStore, name: []const u8) !*DynamicTable {
        if (self.tables.getPtr(name)) |ptr| return ptr;
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        try self.tables.put(self.gpa, owned, .{});
        return self.tables.getPtr(owned).?;
    }

    pub fn appendPut(self: *DynamicStore, table_name: []const u8, doc_tlv: []const u8) !void {
        var writer: zdb.log.BatchWriter = .init(self.sequence_next, self.wal_bytes);
        defer writer.deinit(self.gpa);
        const payload = try writer.reserve(self.gpa, table_name, .put, @intCast(doc_tlv.len));
        @memcpy(payload, doc_tlv);
        try self.commitBatch(&writer);
        const tbl = try self.getOrCreateTable(table_name);
        try tbl.putRaw(self.gpa, doc_tlv);
    }

    pub fn appendPatch(
        self: *DynamicStore,
        table_name: []const u8,
        pk_key: []const u8,
        pk_tlv: []const u8,
        patch_tlv: []const u8,
    ) !bool {
        const tbl = self.tables.getPtr(table_name) orelse return false;
        if (!tbl.rows.contains(pk_key)) return false;

        var writer: zdb.log.BatchWriter = .init(self.sequence_next, self.wal_bytes);
        defer writer.deinit(self.gpa);
        const payload = try writer.reserve(
            self.gpa,
            table_name,
            .patch,
            @intCast(pk_tlv.len + patch_tlv.len),
        );
        @memcpy(payload[0..pk_tlv.len], pk_tlv);
        @memcpy(payload[pk_tlv.len..], patch_tlv);
        try self.commitBatch(&writer);
        _ = try tbl.patchRaw(self.gpa, pk_key, patch_tlv);
        return true;
    }

    pub fn appendDelete(
        self: *DynamicStore,
        table_name: []const u8,
        pk_key: []const u8,
        pk_tlv: []const u8,
    ) !bool {
        const tbl = self.tables.getPtr(table_name) orelse return false;
        if (!tbl.rows.contains(pk_key)) return false;

        var writer: zdb.log.BatchWriter = .init(self.sequence_next, self.wal_bytes);
        defer writer.deinit(self.gpa);
        const payload = try writer.reserve(self.gpa, table_name, .delete, @intCast(pk_tlv.len));
        @memcpy(payload, pk_tlv);
        try self.commitBatch(&writer);
        _ = tbl.deleteKey(self.gpa, pk_key);
        return true;
    }

    pub fn compact(self: *DynamicStore) !u64 {
        const snap_seq = self.sequence_next - 1;
        const Ctx = struct {
            store: *DynamicStore,
            seq: u64,
            count: *u64,
        };
        var total_records: u64 = 0;
        try self.storage.writeSnapshotStream(
            Ctx{ .store = self, .seq = snap_seq, .count = &total_records },
            struct {
                fn run(ctx: Ctx, stream: anytype) !void {
                    const gpa = ctx.store.gpa;
                    var frame_buf: std.ArrayList(u8) = .empty;
                    defer frame_buf.deinit(gpa);
                    var body_buf: std.ArrayList(u8) = .empty;
                    defer body_buf.deinit(gpa);

                    var hdr_body: [8]u8 = undefined;
                    std.mem.writeInt(u64, &hdr_body, ctx.seq, .little);
                    try zdb.log.writeFrame(&frame_buf, gpa, ctx.seq, .snap_header, .{}, &hdr_body);
                    try stream.writeAll(frame_buf.items);

                    for (ctx.store.tables.keys(), ctx.store.tables.values()) |tname, tbl| {
                        for (tbl.rows.values()) |doc_tlv| {
                            body_buf.clearRetainingCapacity();
                            try body_buf.ensureUnusedCapacity(gpa, 1 + tname.len + doc_tlv.len);
                            body_buf.appendAssumeCapacity(@intCast(tname.len));
                            body_buf.appendSliceAssumeCapacity(tname);
                            body_buf.appendSliceAssumeCapacity(doc_tlv);
                            frame_buf.clearRetainingCapacity();
                            try zdb.log.writeFrame(&frame_buf, gpa, ctx.seq, .put, .{}, body_buf.items);
                            try stream.writeAll(frame_buf.items);
                            ctx.count.* += 1;
                        }
                    }

                    var end_body: [8]u8 = undefined;
                    std.mem.writeInt(u64, &end_body, ctx.count.*, .little);
                    frame_buf.clearRetainingCapacity();
                    try zdb.log.writeFrame(&frame_buf, gpa, ctx.seq, .snap_end, .{}, &end_body);
                    try stream.writeAll(frame_buf.items);
                }
            }.run,
        );
        try self.storage.truncateWal(0);
        self.sequence_snapshot = snap_seq;
        self.wal_bytes = 0;
        self.wal_records = 0;
        return total_records;
    }

    pub fn readWalTail(self: *DynamicStore, limit: usize) ![]WalFrameSummary {
        const wal_raw = try self.storage.readWal(self.gpa);
        defer self.gpa.free(wal_raw);

        var scanner: zdb.log.WalScanner = .init(wal_raw, self.sequence_snapshot + 1);
        var frames: std.ArrayList(zdb.log.Frame) = .empty;
        defer frames.deinit(self.gpa);
        try scanner.scanAll(self.gpa, &frames);

        const total = frames.items.len;
        const start = if (limit == 0 or total <= limit) 0 else total - limit;
        const slice = frames.items[start..];

        var result = try self.gpa.alloc(WalFrameSummary, slice.len);
        var built: usize = 0;
        errdefer {
            for (result[0..built]) |*item| item.deinit(self.gpa);
            self.gpa.free(result);
        }

        for (slice, 0..) |frame, idx| {
            const mut = try zdb.log.parseMutation(frame);
            var json_buf: std.ArrayList(u8) = .empty;
            defer json_buf.deinit(self.gpa);

            switch (mut.op) {
                .put => try tlv_json.writeJsonValue(self.gpa, &json_buf, mut.payload, null),
                .patch => {
                    const pk_len = try tlv_json.valueByteLen(mut.payload, 0);
                    try json_buf.appendSlice(self.gpa, "{\"pk\":");
                    try tlv_json.writeJsonValue(self.gpa, &json_buf, mut.payload[0..pk_len], null);
                    try json_buf.appendSlice(self.gpa, ",\"delta\":");
                    try tlv_json.writeJsonValue(self.gpa, &json_buf, mut.payload[pk_len..], null);
                    try json_buf.append(self.gpa, '}');
                },
                .delete => {
                    try json_buf.appendSlice(self.gpa, "{\"pk\":");
                    try tlv_json.writeJsonValue(self.gpa, &json_buf, mut.payload, null);
                    try json_buf.append(self.gpa, '}');
                },
                else => try json_buf.appendSlice(self.gpa, "null"),
            }

            result[idx] = .{
                .sequence = frame.sequence,
                .op = mut.op,
                .table = try self.gpa.dupe(u8, mut.table),
                .size = zdb.log.header_size + frame.body.len,
                .payload_json = try json_buf.toOwnedSlice(self.gpa),
            };
            built = idx + 1;
        }
        return result;
    }

    pub fn verifyDir(io: Io, gpa: Allocator, dir_path: []const u8) !VerifyReport {
        var storage = try zdb.FileStorage.open(io, Io.Dir.cwd(), dir_path);
        defer storage.close();

        var report: VerifyReport = .{};
        if (try storage.readSnapshot(gpa)) |snap| {
            defer gpa.free(snap);
            report.snapshot_present = true;
            if (zdb.log.SnapshotReader.init(snap)) |init_reader| {
                var reader = init_reader;
                report.snapshot_sequence = reader.sequence;
                while (true) {
                    const next_mut = reader.next() catch |err| {
                        report.snapshot_valid = false;
                        report.error_name = @errorName(err);
                        break;
                    };
                    if (next_mut == null) break;
                    report.snapshot_records += 1;
                }
            } else |err| {
                report.snapshot_valid = false;
                report.error_name = @errorName(err);
            }
        }

        const wal_raw = try storage.readWal(gpa);
        defer gpa.free(wal_raw);
        report.wal_size = wal_raw.len;

        var scanner: zdb.log.WalScanner = .init(wal_raw, report.snapshot_sequence + 1);
        var frames: std.ArrayList(zdb.log.Frame) = .empty;
        defer frames.deinit(gpa);
        scanner.scanAll(gpa, &frames) catch |err| {
            report.wal_valid = false;
            report.error_name = @errorName(err);
            return report;
        };

        report.wal_records = frames.items.len;
        report.wal_truncated_bytes = scanner.truncated();
        return report;
    }

    pub fn commitBatch(self: *DynamicStore, writer: *zdb.log.BatchWriter) !void {
        const bytes = writer.seal();
        try self.storage.appendWal(bytes);
        try self.storage.syncWal();
        writer.markCommitted(self.gpa);
        self.sequence_next = writer.sequence_next;
        self.wal_bytes = writer.log_size;
    }

    fn applyMutation(self: *DynamicStore, mut: zdb.log.Mutation) !void {
        const tbl = try self.getOrCreateTable(mut.table);
        switch (mut.op) {
            .put => try tbl.putRaw(self.gpa, mut.payload),
            .patch => {
                const pk_len = try tlv_json.valueByteLen(mut.payload, 0);
                const pk_key = try tlv_json.formatScalarPlain(self.gpa, mut.payload[0..pk_len]);
                defer self.gpa.free(pk_key);
                _ = try tbl.patchRaw(self.gpa, pk_key, mut.payload[pk_len..]);
            },
            .delete => {
                const pk_key = try tlv_json.formatScalarPlain(self.gpa, mut.payload);
                defer self.gpa.free(pk_key);
                _ = tbl.deleteKey(self.gpa, pk_key);
            },
            else => {},
        }
    }
};
