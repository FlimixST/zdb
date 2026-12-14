//! Schema-free standalone CLI for zdb.
//!
//! Designed for both humans (aligned TTY tables, key=value patches, REPL) and
//! AI agents (auto-JSON on pipes, NDJSON, --fields/--where/--limit/--dry-run,
//! structured JSON errors on stderr, and predictable exit codes).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const zdb = @import("zdb");
const tlv_json = @import("tlv_json.zig");
const store_mod = @import("store.zig");

const OutputFormat = enum { auto, json, ndjson, table };

const ExitCode = struct {
    const ok: u8 = 0;
    const runtime: u8 = 1;
    const usage: u8 = 2;
    const not_found: u8 = 3;
    const corrupt: u8 = 4;
};

const ParsedArgs = struct {
    dir: ?[]const u8 = null,
    format: OutputFormat = .auto,
    limit: ?usize = null,
    offset: usize = 0,
    tail: usize = 20,
    dry_run: bool = false,
    fields: std.ArrayList([]const u8) = .empty,
    wheres: std.ArrayList([]const u8) = .empty,
    positionals: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *ParsedArgs, gpa: Allocator) void {
        self.fields.deinit(gpa);
        self.wheres.deinit(gpa);
        self.positionals.deinit(gpa);
    }
};

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    const raw_args = init.minimal.args.toSlice(arena) catch return ExitCode.runtime;
    const env_dir = init.environ_map.get("ZDB_DIR");

    const stdout = Io.File.stdout();
    const stderr = Io.File.stderr();
    const is_tty = stdout.isTty(io) catch false;

    var out_buf: [8192]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_writer = stdout.writer(io, &out_buf);
    var err_writer = stderr.writer(io, &err_buf);
    const out = &out_writer.interface;
    const err_out = &err_writer.interface;

    const code = dispatch(io, gpa, raw_args[1..], env_dir, is_tty, out, err_out);
    out.flush() catch {};
    err_out.flush() catch {};
    return code;
}

fn dispatch(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    env_dir: ?[]const u8,
    is_tty: bool,
    out: anytype,
    err_out: anytype,
) u8 {
    var parsed = parseArgs(gpa, args) catch |err| {
        writeError(err_out, !is_tty, @errorName(err), "invalid command-line arguments");
        return ExitCode.usage;
    };
    defer parsed.deinit(gpa);

    const effective_fmt: OutputFormat = switch (parsed.format) {
        .auto => if (is_tty) .table else .json,
        else => |f| f,
    };
    const json_errors = effective_fmt != .table;

    if (parsed.positionals.items.len == 0) {
        printUsage(out) catch {};
        return ExitCode.ok;
    }

    const cmd = parsed.positionals.items[0];
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        printUsage(out) catch {};
        return ExitCode.ok;
    }

    const dir = parsed.dir orelse env_dir orelse {
        writeError(err_out, json_errors, "MissingDir", "pass -d <dir> or set ZDB_DIR");
        return ExitCode.usage;
    };

    const rest = parsed.positionals.items[1..];
    return runCommand(io, gpa, dir, cmd, rest, &parsed, effective_fmt, out, err_out);
}

fn runCommand(
    io: Io,
    gpa: Allocator,
    dir: []const u8,
    cmd: []const u8,
    rest: []const []const u8,
    opts: *const ParsedArgs,
    fmt: OutputFormat,
    out: anytype,
    err_out: anytype,
) u8 {
    const json_err = fmt != .table;

    if (std.mem.eql(u8, cmd, "verify")) {
        const rep = store_mod.DynamicStore.verifyDir(io, gpa, dir) catch |err| {
            writeError(err_out, json_err, @errorName(err), "failed to open store for verify");
            return ExitCode.runtime;
        };
        const ok = rep.snapshot_valid and rep.wal_valid;
        if (fmt == .table) {
            out.print("status={s} snapshot={any}(seq={d},rows={d}) wal_bytes={d} wal_records={d} truncated={d}\n", .{
                if (ok) "OK" else "CORRUPT",
                rep.snapshot_present,
                rep.snapshot_sequence,
                rep.snapshot_records,
                rep.wal_size,
                rep.wal_records,
                rep.wal_truncated_bytes,
            }) catch {};
        } else {
            out.print(
                "{{\"ok\":{any},\"snapshot_present\":{any},\"snapshot_valid\":{any},\"snapshot_sequence\":{d},\"snapshot_records\":{d},\"wal_bytes\":{d},\"wal_valid\":{any},\"wal_records\":{d},\"wal_truncated_bytes\":{d}}}\n",
                .{
                    ok,
                    rep.snapshot_present,
                    rep.snapshot_valid,
                    rep.snapshot_sequence,
                    rep.snapshot_records,
                    rep.wal_size,
                    rep.wal_valid,
                    rep.wal_records,
                    rep.wal_truncated_bytes,
                },
            ) catch {};
        }
        return if (ok) ExitCode.ok else ExitCode.corrupt;
    }

    // If a live server is listening on `<dir>/zdb.sock`, forward supported commands live.
    if (tryRunLiveSocket(io, gpa, dir, cmd, rest, opts, fmt, out, err_out)) |exit_code| {
        return exit_code;
    }

    var store = store_mod.DynamicStore.open(io, gpa, dir) catch |err| {
        const code: u8 = if (err == error.Corrupted or err == error.SnapshotCorrupted or err == error.SequenceGap)
            ExitCode.corrupt
        else
            ExitCode.runtime;
        writeError(err_out, json_err, @errorName(err), "failed to open store");
        return code;
    };
    defer store.deinit();

    if (std.mem.eql(u8, cmd, "info")) {
        cmdInfo(&store, dir, fmt, out) catch return ExitCode.runtime;
        return ExitCode.ok;
    }
    if (std.mem.eql(u8, cmd, "schema")) {
        const filter_tbl: ?[]const u8 = if (rest.len > 0) rest[0] else null;
        cmdSchema(&store, filter_tbl, fmt, out, err_out) catch return ExitCode.not_found;
        return ExitCode.ok;
    }
    if (std.mem.eql(u8, cmd, "wal")) {
        cmdWal(&store, opts.tail, fmt, out) catch |err| {
            writeError(err_out, json_err, @errorName(err), "failed to read WAL");
            return ExitCode.corrupt;
        };
        return ExitCode.ok;
    }
    if (std.mem.eql(u8, cmd, "get")) {
        if (rest.len < 2) {
            writeError(err_out, json_err, "Usage", "usage: zdb get <table> <pk>");
            return ExitCode.usage;
        }
        return cmdGet(&store, gpa, rest[0], rest[1], opts, fmt, out, err_out);
    }
    if (std.mem.eql(u8, cmd, "list") or std.mem.eql(u8, cmd, "export")) {
        const is_export = std.mem.eql(u8, cmd, "export");
        if (rest.len < 1) {
            writeError(err_out, json_err, "Usage", "usage: zdb list <table>");
            return ExitCode.usage;
        }
        const eff_fmt = if (is_export) OutputFormat.ndjson else fmt;
        const limit = if (is_export) opts.limit else (opts.limit orelse 50);
        return cmdList(&store, gpa, rest[0], opts, limit, eff_fmt, out, err_out);
    }
    if (std.mem.eql(u8, cmd, "put")) {
        if (rest.len < 2) {
            writeError(err_out, json_err, "Usage", "usage: zdb put <table> <json>");
            return ExitCode.usage;
        }
        return cmdPut(&store, gpa, rest[0], rest[1], opts.dry_run, fmt, out, err_out);
    }
    if (std.mem.eql(u8, cmd, "patch")) {
        if (rest.len < 3) {
            writeError(err_out, json_err, "Usage", "usage: zdb patch <table> <pk> (<json> | k=v ...)");
            return ExitCode.usage;
        }
        return cmdPatch(&store, gpa, rest[0], rest[1], rest[2..], opts.dry_run, fmt, out, err_out);
    }
    if (std.mem.eql(u8, cmd, "rm") or std.mem.eql(u8, cmd, "delete")) {
        if (rest.len < 2) {
            writeError(err_out, json_err, "Usage", "usage: zdb rm <table> <pk>");
            return ExitCode.usage;
        }
        return cmdDelete(&store, gpa, rest[0], rest[1], opts.dry_run, fmt, out, err_out);
    }
    if (std.mem.eql(u8, cmd, "batch")) {
        return cmdBatch(io, &store, gpa, opts.dry_run, fmt, out, err_out);
    }
    if (std.mem.eql(u8, cmd, "compact")) {
        const count = store.compact() catch |err| {
            writeError(err_out, json_err, @errorName(err), "compact failed");
            return ExitCode.runtime;
        };
        if (fmt == .table) {
            out.print("compacted {d} records into snapshot.zdb\n", .{count}) catch {};
        } else {
            out.print("{{\"compacted\":true,\"records\":{d}}}\n", .{count}) catch {};
        }
        return ExitCode.ok;
    }
    if (std.mem.eql(u8, cmd, "repl")) {
        cmdRepl(io, gpa, dir, out, err_out) catch return ExitCode.runtime;
        return ExitCode.ok;
    }

    writeError(err_out, json_err, "UnknownCommand", "run `zdb help` to list commands");
    return ExitCode.usage;
}

fn cmdInfo(store: *const store_mod.DynamicStore, dir: []const u8, fmt: OutputFormat, out: anytype) !void {
    if (fmt == .table) {
        try out.print("dir: {s}\nsnapshot: {d} B (seq={d})  wal: {d} B ({d} records, seq_next={d})\n\n", .{
            dir,
            store.snapshot_bytes,
            store.sequence_snapshot,
            store.wal_bytes,
            store.wal_records,
            store.sequence_next,
        });
        try out.print("{s:<20} {s:>8} {s:<12} {s}\n", .{ "TABLE", "ROWS", "PK", "FIELDS" });
        for (store.tables.keys(), store.tables.values()) |tname, tbl| {
            try out.print("{s:<20} {d:>8} {s:<12} ", .{ tname, tbl.rows.count(), tbl.pk_field orelse "-" });
            for (tbl.field_types.keys(), tbl.field_types.values(), 0..) |fname, wt, i| {
                if (i > 0) try out.writeAll(", ");
                try out.print("{s}:{s}", .{ fname, tlv_json.wireTypeName(wt) });
            }
            try out.writeByte('\n');
        }
        return;
    }

    try out.print(
        "{{\"dir\":\"{s}\",\"snapshot_bytes\":{d},\"snapshot_sequence\":{d},\"wal_bytes\":{d},\"wal_records\":{d},\"sequence_next\":{d},\"tables\":[",
        .{
            dir,
            store.snapshot_bytes,
            store.sequence_snapshot,
            store.wal_bytes,
            store.wal_records,
            store.sequence_next,
        },
    );
    for (store.tables.keys(), store.tables.values(), 0..) |tname, tbl, idx| {
        if (idx > 0) try out.writeByte(',');
        try out.print("{{\"name\":\"{s}\",\"rows\":{d},\"pk\":\"{s}\"}}", .{
            tname,
            tbl.rows.count(),
            tbl.pk_field orelse "id",
        });
    }
    try out.writeAll("]}\n");
}

fn cmdSchema(
    store: *const store_mod.DynamicStore,
    filter_tbl: ?[]const u8,
    fmt: OutputFormat,
    out: anytype,
    err_out: anytype,
) !void {
    if (filter_tbl) |tname| {
        if (!store.tables.contains(tname)) {
            writeError(err_out, fmt != .table, "TableNotFound", "run `zdb info` to list tables");
            return error.NotFound;
        }
    }

    if (fmt == .table) {
        for (store.tables.keys(), store.tables.values()) |tname, tbl| {
            if (filter_tbl) |f| if (!std.mem.eql(u8, tname, f)) continue;
            try out.print("table {s} (pk={s}, rows={d}):\n", .{
                tname,
                tbl.pk_field orelse "id",
                tbl.rows.count(),
            });
            for (tbl.field_types.keys(), tbl.field_types.values()) |fname, wt| {
                try out.print("  {s:<20} {s}\n", .{ fname, tlv_json.wireTypeName(wt) });
            }
        }
        return;
    }

    try out.writeByte('{');
    var first_tbl = true;
    for (store.tables.keys(), store.tables.values()) |tname, tbl| {
        if (filter_tbl) |f| if (!std.mem.eql(u8, tname, f)) continue;
        if (!first_tbl) try out.writeByte(',');
        first_tbl = false;
        try out.print("\"{s}\":{{\"pk\":\"{s}\",\"rows\":{d},\"fields\":{{", .{
            tname,
            tbl.pk_field orelse "id",
            tbl.rows.count(),
        });
        for (tbl.field_types.keys(), tbl.field_types.values(), 0..) |fname, wt, i| {
            if (i > 0) try out.writeByte(',');
            try out.print("\"{s}\":\"{s}\"", .{ fname, tlv_json.wireTypeName(wt) });
        }
        try out.writeAll("}}");
    }
    try out.writeAll("}\n");
}

fn cmdWal(store: *store_mod.DynamicStore, limit: usize, fmt: OutputFormat, out: anytype) !void {
    const items = try store.readWalTail(limit);
    defer {
        for (items) |*item| item.deinit(store.gpa);
        store.gpa.free(items);
    }

    if (fmt == .table) {
        try out.print("{s:>6} {s:<8} {s:<16} {s:>6}  {s}\n", .{ "SEQ", "OP", "TABLE", "BYTES", "PAYLOAD" });
        for (items) |item| {
            try out.print("{d:>6} {s:<8} {s:<16} {d:>6}  {s}\n", .{
                item.sequence,
                @tagName(item.op),
                item.table,
                item.size,
                item.payload_json,
            });
        }
        return;
    }

    if (fmt == .ndjson) {
        for (items) |item| {
            try out.print("{{\"seq\":{d},\"op\":\"{s}\",\"table\":\"{s}\",\"bytes\":{d},\"payload\":{s}}}\n", .{
                item.sequence,
                @tagName(item.op),
                item.table,
                item.size,
                item.payload_json,
            });
        }
        return;
    }

    try out.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try out.writeByte(',');
        try out.print("{{\"seq\":{d},\"op\":\"{s}\",\"table\":\"{s}\",\"bytes\":{d},\"payload\":{s}}}", .{
            item.sequence,
            @tagName(item.op),
            item.table,
            item.size,
            item.payload_json,
        });
    }
    try out.writeAll("]\n");
}

fn cmdGet(
    store: *const store_mod.DynamicStore,
    gpa: Allocator,
    table_name: []const u8,
    pk_key: []const u8,
    opts: *const ParsedArgs,
    fmt: OutputFormat,
    out: anytype,
    err_out: anytype,
) u8 {
    const tbl = store.tables.getPtr(table_name) orelse {
        writeError(err_out, fmt != .table, "TableNotFound", "run `zdb info` to list tables");
        return ExitCode.not_found;
    };
    const doc_tlv = tbl.rows.get(pk_key) orelse {
        writeError(err_out, fmt != .table, "NotFound", "document not found");
        return ExitCode.not_found;
    };
    const fields: ?[]const []const u8 = if (opts.fields.items.len > 0) opts.fields.items else null;
    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(gpa);
    tlv_json.writeJsonValue(gpa, &json_buf, doc_tlv, fields) catch {
        writeError(err_out, fmt != .table, "InvalidTlv", "failed to decode document");
        return ExitCode.corrupt;
    };
    out.print("{s}\n", .{json_buf.items}) catch return ExitCode.runtime;
    return ExitCode.ok;
}

fn cmdList(
    store: *const store_mod.DynamicStore,
    gpa: Allocator,
    table_name: []const u8,
    opts: *const ParsedArgs,
    limit: ?usize,
    fmt: OutputFormat,
    out: anytype,
    err_out: anytype,
) u8 {
    const tbl = store.tables.getPtr(table_name) orelse {
        writeError(err_out, fmt != .table, "TableNotFound", "run `zdb info` to list tables");
        return ExitCode.not_found;
    };

    var matched: std.ArrayList([]const u8) = .empty;
    defer matched.deinit(gpa);

    for (tbl.rows.values()) |doc_tlv| {
        var keep = true;
        for (opts.wheres.items) |expr| {
            const ok = tlv_json.matchesWhere(gpa, doc_tlv, expr) catch {
                writeError(err_out, fmt != .table, "InvalidWhere", "expected field=val, !=, >, >=, <, <=, or ~");
                return ExitCode.usage;
            };
            if (!ok) {
                keep = false;
                break;
            }
        }
        if (keep) matched.append(gpa, doc_tlv) catch return ExitCode.runtime;
    }

    const start = @min(opts.offset, matched.items.len);
    const end = if (limit) |lim| @min(start + lim, matched.items.len) else matched.items.len;
    const page = matched.items[start..end];
    const fields: ?[]const []const u8 = if (opts.fields.items.len > 0) opts.fields.items else null;

    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(gpa);

    if (fmt == .ndjson) {
        for (page) |doc_tlv| {
            json_buf.clearRetainingCapacity();
            tlv_json.writeJsonValue(gpa, &json_buf, doc_tlv, fields) catch return ExitCode.corrupt;
            out.print("{s}\n", .{json_buf.items}) catch return ExitCode.runtime;
        }
        return ExitCode.ok;
    }

    if (fmt == .json) {
        out.writeByte('[') catch return ExitCode.runtime;
        for (page, 0..) |doc_tlv, i| {
            if (i > 0) out.writeByte(',') catch return ExitCode.runtime;
            json_buf.clearRetainingCapacity();
            tlv_json.writeJsonValue(gpa, &json_buf, doc_tlv, fields) catch return ExitCode.corrupt;
            out.writeAll(json_buf.items) catch return ExitCode.runtime;
        }
        out.writeAll("]\n") catch return ExitCode.runtime;
        return ExitCode.ok;
    }

    // Table view for TTY.
    const cols: []const []const u8 = fields orelse tbl.field_types.keys();
    for (cols, 0..) |col, i| {
        if (i > 0) out.writeAll("  ") catch {};
        out.print("{s:<14}", .{col}) catch {};
    }
    out.writeByte('\n') catch {};
    for (page) |doc_tlv| {
        for (cols, 0..) |col, i| {
            if (i > 0) out.writeAll("  ") catch {};
            const cell = extractFieldPlain(gpa, doc_tlv, col) catch "";
            defer if (cell.len > 0) gpa.free(cell);
            const shown = if (cell.len > 32) cell[0..32] else cell;
            out.print("{s:<14}", .{shown}) catch {};
        }
        out.writeByte('\n') catch {};
    }
    if (end < matched.items.len) {
        out.print("... showing {d}-{d} of {d} rows (use --limit / --offset)\n", .{
            start + 1,
            end,
            matched.items.len,
        }) catch {};
    }
    return ExitCode.ok;
}

fn cmdPut(
    store: *store_mod.DynamicStore,
    gpa: Allocator,
    table_name: []const u8,
    json_str: []const u8,
    dry_run: bool,
    fmt: OutputFormat,
    out: anytype,
    err_out: anytype,
) u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, json_str, .{}) catch {
        writeError(err_out, fmt != .table, "InvalidJson", "expected a JSON object");
        return ExitCode.usage;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        writeError(err_out, fmt != .table, "InvalidJson", "expected a JSON object");
        return ExitCode.usage;
    }

    const hints = if (store.tables.getPtr(table_name)) |t| &t.field_types else null;
    const doc_tlv = tlv_json.jsonObjectToTlv(gpa, parsed.value.object, hints) catch |err| {
        writeError(err_out, fmt != .table, @errorName(err), "failed to encode JSON to TLV");
        return ExitCode.usage;
    };
    defer gpa.free(doc_tlv);

    if (!dry_run) {
        store.appendPut(table_name, doc_tlv) catch |err| {
            writeError(err_out, fmt != .table, @errorName(err), "failed to write WAL record");
            return ExitCode.runtime;
        };
    }

    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(gpa);
    tlv_json.writeJsonValue(gpa, &json_buf, doc_tlv, null) catch return ExitCode.runtime;
    out.print("{{\"ok\":true,\"dry_run\":{any},\"doc\":{s}}}\n", .{ dry_run, json_buf.items }) catch {};
    return ExitCode.ok;
}

fn cmdPatch(
    store: *store_mod.DynamicStore,
    gpa: Allocator,
    table_name: []const u8,
    pk_key: []const u8,
    patch_args: []const []const u8,
    dry_run: bool,
    fmt: OutputFormat,
    out: anytype,
    err_out: anytype,
) u8 {
    const tbl = store.tables.getPtr(table_name) orelse {
        writeError(err_out, fmt != .table, "TableNotFound", "table does not exist");
        return ExitCode.not_found;
    };
    const existing_tlv = tbl.rows.get(pk_key) orelse {
        writeError(err_out, fmt != .table, "NotFound", "document not found");
        return ExitCode.not_found;
    };

    const patch_tlv = buildPatchTlv(gpa, patch_args, &tbl.field_types) catch |err| {
        writeError(err_out, fmt != .table, @errorName(err), "expected JSON object or key=value pairs");
        return ExitCode.usage;
    };
    defer gpa.free(patch_tlv);

    const pk_tlv = tlv_json.cliArgToTlv(gpa, pk_key, tbl.pk_type) catch {
        writeError(err_out, fmt != .table, "InvalidPk", "primary key does not match table PK type");
        return ExitCode.usage;
    };
    defer gpa.free(pk_tlv);

    const after_tlv = tlv_json.mergePatchTlv(gpa, existing_tlv, patch_tlv) catch return ExitCode.corrupt;
    defer gpa.free(after_tlv);

    if (!dry_run) {
        _ = store.appendPatch(table_name, pk_key, pk_tlv, patch_tlv) catch |err| {
            writeError(err_out, fmt != .table, @errorName(err), "failed to write patch WAL record");
            return ExitCode.runtime;
        };
    }

    var after_json: std.ArrayList(u8) = .empty;
    defer after_json.deinit(gpa);
    tlv_json.writeJsonValue(gpa, &after_json, after_tlv, null) catch return ExitCode.runtime;
    out.print("{{\"ok\":true,\"dry_run\":{any},\"delta_bytes\":{d},\"doc\":{s}}}\n", .{
        dry_run,
        pk_tlv.len + patch_tlv.len,
        after_json.items,
    }) catch {};
    return ExitCode.ok;
}

fn cmdDelete(
    store: *store_mod.DynamicStore,
    gpa: Allocator,
    table_name: []const u8,
    pk_key: []const u8,
    dry_run: bool,
    fmt: OutputFormat,
    out: anytype,
    err_out: anytype,
) u8 {
    const tbl = store.tables.getPtr(table_name) orelse {
        writeError(err_out, fmt != .table, "TableNotFound", "table does not exist");
        return ExitCode.not_found;
    };
    if (!tbl.rows.contains(pk_key)) {
        writeError(err_out, fmt != .table, "NotFound", "document not found");
        return ExitCode.not_found;
    }
    const pk_tlv = tlv_json.cliArgToTlv(gpa, pk_key, tbl.pk_type) catch {
        writeError(err_out, fmt != .table, "InvalidPk", "invalid primary key");
        return ExitCode.usage;
    };
    defer gpa.free(pk_tlv);

    if (!dry_run) {
        _ = store.appendDelete(table_name, pk_key, pk_tlv) catch |err| {
            writeError(err_out, fmt != .table, @errorName(err), "failed to write delete WAL record");
            return ExitCode.runtime;
        };
    }
    out.print("{{\"ok\":true,\"dry_run\":{any},\"deleted\":true}}\n", .{dry_run}) catch {};
    return ExitCode.ok;
}

/// Reads NDJSON operations from stdin and commits them in a single atomic WAL batch.
/// Supported lines:
///   {"op":"put","table":"users","doc":{...}}
///   {"op":"patch","table":"users","pk":1,"delta":{...}}
///   {"op":"delete","table":"users","pk":1}
fn cmdBatch(
    io: Io,
    store: *store_mod.DynamicStore,
    gpa: Allocator,
    dry_run: bool,
    fmt: OutputFormat,
    out: anytype,
    err_out: anytype,
) u8 {
    const stdin_file = Io.File.stdin();
    var read_buf: [8192]u8 = undefined;
    var reader = stdin_file.reader(io, &read_buf);
    const input = reader.interface.allocRemaining(gpa, .unlimited) catch {
        writeError(err_out, fmt != .table, "ReadError", "failed to read stdin");
        return ExitCode.runtime;
    };
    defer gpa.free(input);

    var writer: zdb.log.BatchWriter = .init(store.sequence_next, store.wal_bytes);
    defer writer.deinit(gpa);

    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;

        var parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch {
            writeError(err_out, fmt != .table, "InvalidJson", "invalid NDJSON line in batch");
            return ExitCode.usage;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return ExitCode.usage;
        const obj = parsed.value.object;
        const op_val = obj.get("op") orelse return ExitCode.usage;
        const tbl_val = obj.get("table") orelse return ExitCode.usage;
        if (op_val != .string or tbl_val != .string) return ExitCode.usage;

        const op_str = op_val.string;
        const tname = tbl_val.string;

        if (std.mem.eql(u8, op_str, "put")) {
            const doc_val = obj.get("doc") orelse return ExitCode.usage;
            if (doc_val != .object) return ExitCode.usage;
            const hints = if (store.tables.getPtr(tname)) |t| &t.field_types else null;
            const tlv = tlv_json.jsonObjectToTlv(gpa, doc_val.object, hints) catch return ExitCode.usage;
            defer gpa.free(tlv);
            const payload = writer.reserve(gpa, tname, .put, @intCast(tlv.len)) catch return ExitCode.runtime;
            @memcpy(payload, tlv);
            count += 1;
        } else if (std.mem.eql(u8, op_str, "patch")) {
            const pk_val = obj.get("pk") orelse return ExitCode.usage;
            const delta_val = obj.get("delta") orelse return ExitCode.usage;
            if (delta_val != .object) return ExitCode.usage;
            const tbl = store.tables.getPtr(tname) orelse return ExitCode.not_found;
            const pk_str = jsonScalarToString(gpa, pk_val) catch return ExitCode.usage;
            defer gpa.free(pk_str);
            const pk_tlv = tlv_json.cliArgToTlv(gpa, pk_str, tbl.pk_type) catch return ExitCode.usage;
            defer gpa.free(pk_tlv);
            const delta_tlv = tlv_json.jsonObjectToTlv(gpa, delta_val.object, &tbl.field_types) catch return ExitCode.usage;
            defer gpa.free(delta_tlv);
            const payload = writer.reserve(gpa, tname, .patch, @intCast(pk_tlv.len + delta_tlv.len)) catch return ExitCode.runtime;
            @memcpy(payload[0..pk_tlv.len], pk_tlv);
            @memcpy(payload[pk_tlv.len..], delta_tlv);
            count += 1;
        } else if (std.mem.eql(u8, op_str, "delete")) {
            const pk_val = obj.get("pk") orelse return ExitCode.usage;
            const tbl = store.tables.getPtr(tname) orelse return ExitCode.not_found;
            const pk_str = jsonScalarToString(gpa, pk_val) catch return ExitCode.usage;
            defer gpa.free(pk_str);
            const pk_tlv = tlv_json.cliArgToTlv(gpa, pk_str, tbl.pk_type) catch return ExitCode.usage;
            defer gpa.free(pk_tlv);
            const payload = writer.reserve(gpa, tname, .delete, @intCast(pk_tlv.len)) catch return ExitCode.runtime;
            @memcpy(payload, pk_tlv);
            count += 1;
        } else {
            writeError(err_out, fmt != .table, "InvalidOp", "batch op must be put, patch, or delete");
            return ExitCode.usage;
        }
    }

    if (!dry_run and count > 0) {
        store.commitBatch(&writer) catch |err| {
            writeError(err_out, fmt != .table, @errorName(err), "batch commit failed");
            return ExitCode.runtime;
        };
    }

    out.print("{{\"ok\":true,\"dry_run\":{any},\"ops\":{d}}}\n", .{ dry_run, count }) catch {};
    return ExitCode.ok;
}

fn cmdRepl(io: Io, gpa: Allocator, dir: []const u8, out: anytype, err_out: anytype) !void {
    try out.print("zdb repl ({s}) -- type `help` or `exit`\n", .{dir});
    try out.flush();

    const stdin_file = Io.File.stdin();
    var read_buf: [4096]u8 = undefined;
    var reader = stdin_file.reader(io, &read_buf);

    while (true) {
        try out.writeAll("zdb> ");
        try out.flush();
        const maybe_line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => continue,
            else => return err,
        };
        const raw_line = maybe_line orelse break;
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.eql(u8, line, "exit") or std.mem.eql(u8, line, "quit")) break;

        var tokens: std.ArrayList([]const u8) = .empty;
        defer tokens.deinit(gpa);
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        while (it.next()) |tok| try tokens.append(gpa, tok);
        if (tokens.items.len == 0) continue;

        _ = dispatch(io, gpa, tokens.items, dir, true, out, err_out);
        try out.flush();
        try err_out.flush();
    }
}

fn buildPatchTlv(
    gpa: Allocator,
    patch_args: []const []const u8,
    hints: *const std.StringArrayHashMapUnmanaged(zdb.codec.WireType),
) ![]u8 {
    if (patch_args.len == 1 and patch_args[0].len > 0 and patch_args[0][0] == '{') {
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, patch_args[0], .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidJson;
        return try tlv_json.jsonObjectToTlv(gpa, parsed.value.object, hints);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, @backingInt(zdb.codec.WireType.struct_val));
    const len_pos = out.items.len;
    try out.appendNTimes(gpa, 0, 4);
    const body_start = out.items.len;

    var count_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &count_buf, @intCast(patch_args.len), .little);
    try out.appendSlice(gpa, &count_buf);

    for (patch_args) |arg| {
        const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return error.InvalidJson;
        const name = arg[0..eq];
        const raw_val = arg[eq + 1 ..];
        try out.append(gpa, @intCast(name.len));
        try out.appendSlice(gpa, name);
        const val_tlv = try tlv_json.cliArgToTlv(gpa, raw_val, hints.get(name));
        defer gpa.free(val_tlv);
        try out.appendSlice(gpa, val_tlv);
    }

    const body_len: u32 = @intCast(out.items.len - body_start);
    std.mem.writeInt(u32, out.items[len_pos..][0..4], body_len, .little);
    return out.toOwnedSlice(gpa);
}

fn extractFieldPlain(gpa: Allocator, doc_tlv: []const u8, target: []const u8) ![]u8 {
    var it = try tlv_json.StructIterator.init(doc_tlv);
    while (try it.next()) |field| {
        if (std.mem.eql(u8, field.name, target)) {
            return try tlv_json.formatScalarPlain(gpa, field.tlv);
        }
    }
    return &.{};
}

fn jsonScalarToString(gpa: Allocator, val: std.json.Value) ![]u8 {
    return switch (val) {
        .string => |s| gpa.dupe(u8, s),
        .integer => |n| gpa.print("{d}", .{n}),
        .bool => |b| gpa.dupe(u8, if (b) "true" else "false"),
        else => error.InvalidJson,
    };
}

fn parseArgs(gpa: Allocator, args: []const []const u8) !ParsedArgs {
    var parsed: ParsedArgs = .{};
    errdefer parsed.deinit(gpa);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if ((std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--dir")) and i + 1 < args.len) {
            i += 1;
            parsed.dir = args[i];
        } else if (std.mem.eql(u8, arg, "--json")) {
            parsed.format = .json;
        } else if (std.mem.eql(u8, arg, "--ndjson")) {
            parsed.format = .ndjson;
        } else if (std.mem.eql(u8, arg, "--table")) {
            parsed.format = .table;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            parsed.dry_run = true;
        } else if (std.mem.eql(u8, arg, "--limit") and i + 1 < args.len) {
            i += 1;
            parsed.limit = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--offset") and i + 1 < args.len) {
            i += 1;
            parsed.offset = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--tail") and i + 1 < args.len) {
            i += 1;
            parsed.tail = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--fields") and i + 1 < args.len) {
            i += 1;
            var it = std.mem.splitScalar(u8, args[i], ',');
            while (it.next()) |f| {
                if (f.len > 0) try parsed.fields.append(gpa, f);
            }
        } else if (std.mem.eql(u8, arg, "--where") and i + 1 < args.len) {
            i += 1;
            try parsed.wheres.append(gpa, args[i]);
        } else {
            try parsed.positionals.append(gpa, arg);
        }
    }
    return parsed;
}

fn tryRunLiveSocket(
    io: Io,
    gpa: Allocator,
    dir: []const u8,
    cmd: []const u8,
    rest: []const []const u8,
    opts: *const ParsedArgs,
    fmt: OutputFormat,
    out: anytype,
    err_out: anytype,
) ?u8 {
    // Only forward commands handled by AdminSocket.
    const supported = std.mem.eql(u8, cmd, "info") or
        std.mem.eql(u8, cmd, "schema") or
        std.mem.eql(u8, cmd, "get") or
        std.mem.eql(u8, cmd, "list") or
        std.mem.eql(u8, cmd, "put") or
        std.mem.eql(u8, cmd, "patch") or
        std.mem.eql(u8, cmd, "rm") or
        std.mem.eql(u8, cmd, "delete") or
        std.mem.eql(u8, cmd, "compact");
    if (!supported) return null;

    const sock_path = gpa.print("{s}/{s}", .{ dir, zdb.admin.default_socket_name }) catch return null;
    defer gpa.free(sock_path);

    const addr = Io.net.UnixAddress.init(sock_path) catch return null;
    const stream = addr.connect(io) catch return null;
    defer stream.close(io);

    const json_err = fmt != .table;
    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(gpa);

    if (std.mem.eql(u8, cmd, "info") or std.mem.eql(u8, cmd, "compact")) {
        req.print(gpa, "{{\"cmd\":\"{s}\"}}\n", .{cmd}) catch return ExitCode.runtime;
    } else if (std.mem.eql(u8, cmd, "schema")) {
        if (rest.len > 0) {
            req.print(gpa, "{{\"cmd\":\"schema\",\"table\":\"{s}\"}}\n", .{rest[0]}) catch return ExitCode.runtime;
        } else {
            req.appendSlice(gpa, "{\"cmd\":\"schema\"}\n") catch return ExitCode.runtime;
        }
    } else if (std.mem.eql(u8, cmd, "get")) {
        if (rest.len < 2) {
            writeError(err_out, json_err, "Usage", "usage: zdb get <table> <pk>");
            return ExitCode.usage;
        }
        req.print(gpa, "{{\"cmd\":\"get\",\"table\":\"{s}\",\"pk\":\"{s}\"}}\n", .{ rest[0], rest[1] }) catch return ExitCode.runtime;
    } else if (std.mem.eql(u8, cmd, "list")) {
        if (rest.len < 1) {
            writeError(err_out, json_err, "Usage", "usage: zdb list <table>");
            return ExitCode.usage;
        }
        const limit = opts.limit orelse 50;
        req.print(gpa, "{{\"cmd\":\"list\",\"table\":\"{s}\",\"limit\":{d},\"offset\":{d}}}\n", .{
            rest[0],
            limit,
            opts.offset,
        }) catch return ExitCode.runtime;
    } else if (std.mem.eql(u8, cmd, "put")) {
        if (rest.len < 2) {
            writeError(err_out, json_err, "Usage", "usage: zdb put <table> <json>");
            return ExitCode.usage;
        }
        req.print(gpa, "{{\"cmd\":\"put\",\"table\":\"{s}\",\"doc\":{s},\"dry_run\":{any}}}\n", .{
            rest[0],
            rest[1],
            opts.dry_run,
        }) catch return ExitCode.runtime;
    } else if (std.mem.eql(u8, cmd, "patch")) {
        if (rest.len < 3) {
            writeError(err_out, json_err, "Usage", "usage: zdb patch <table> <pk> (<json> | k=v ...)");
            return ExitCode.usage;
        }
        const delta_json = patchArgsToJson(gpa, rest[2..]) catch {
            writeError(err_out, json_err, "InvalidDelta", "expected JSON object or key=value pairs");
            return ExitCode.usage;
        };
        defer gpa.free(delta_json);
        req.print(gpa, "{{\"cmd\":\"patch\",\"table\":\"{s}\",\"pk\":\"{s}\",\"delta\":{s},\"dry_run\":{any}}}\n", .{
            rest[0],
            rest[1],
            delta_json,
            opts.dry_run,
        }) catch return ExitCode.runtime;
    } else if (std.mem.eql(u8, cmd, "rm") or std.mem.eql(u8, cmd, "delete")) {
        if (rest.len < 2) {
            writeError(err_out, json_err, "Usage", "usage: zdb rm <table> <pk>");
            return ExitCode.usage;
        }
        req.print(gpa, "{{\"cmd\":\"delete\",\"table\":\"{s}\",\"pk\":\"{s}\",\"dry_run\":{any}}}\n", .{
            rest[0],
            rest[1],
            opts.dry_run,
        }) catch return ExitCode.runtime;
    }

    var wbuf: [4096]u8 = undefined;
    var rbuf: [8192]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    var sr = stream.reader(io, &rbuf);
    sw.interface.writeAll(req.items) catch return ExitCode.runtime;
    sw.interface.flush() catch return ExitCode.runtime;

    const resp_line = (sr.interface.takeDelimiter('\n') catch return ExitCode.runtime) orelse return ExitCode.runtime;
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, resp_line, .{}) catch {
        writeError(err_out, json_err, "InvalidResponse", "malformed response from live socket");
        return ExitCode.runtime;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return ExitCode.runtime;

    const ok_val = parsed.value.object.get("ok") orelse return ExitCode.runtime;
    if (ok_val != .bool or !ok_val.bool) {
        const err_name = if (parsed.value.object.get("error")) |e| (if (e == .string) e.string else "Error") else "Error";
        const code: u8 = if (parsed.value.object.get("code")) |c| (if (c == .integer) @intCast(c.integer) else 1) else 1;
        writeError(err_out, json_err, err_name, "live server rejected request");
        return code;
    }

    if (parsed.value.object.get("data")) |data| {
        out.print("{f}\n", .{std.json.fmt(data, .{})}) catch return ExitCode.runtime;
    }
    return ExitCode.ok;
}

fn patchArgsToJson(gpa: Allocator, patch_args: []const []const u8) ![]u8 {
    if (patch_args.len == 1 and patch_args[0].len > 0 and patch_args[0][0] == '{') {
        return gpa.dupe(u8, patch_args[0]);
    }
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.append(gpa, '{');
    for (patch_args, 0..) |arg, i| {
        const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return error.InvalidJson;
        if (i > 0) try buf.append(gpa, ',');
        const k = arg[0..eq];
        const v = arg[eq + 1 ..];
        try buf.print(gpa, "\"{s}\":", .{k});
        if (std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "null")) {
            try buf.appendSlice(gpa, v);
        } else if (std.fmt.parseInt(i64, v, 10)) |_| {
            try buf.appendSlice(gpa, v);
        } else |_| if (std.fmt.parseFloat(f64, v)) |_| {
            try buf.appendSlice(gpa, v);
        } else |_| {
            try buf.print(gpa, "{f}", .{std.json.fmt(v, .{})});
        }
    }
    try buf.append(gpa, '}');
    return buf.toOwnedSlice(gpa);
}

fn writeError(err_out: anytype, as_json: bool, code: []const u8, hint: []const u8) void {
    if (as_json) {
        err_out.print("{{\"error\":\"{s}\",\"hint\":\"{s}\"}}\n", .{ code, hint }) catch {};
    } else {
        err_out.print("error({s}): {s}\n", .{ code, hint }) catch {};
    }
}

fn printUsage(out: anytype) !void {
    try out.writeAll(
        \\zdb - schema-free CLI for zdb databases
        \\
        \\Usage:
        \\  zdb -d <dir> <command> [args...] [flags]
        \\  (or set ZDB_DIR=<dir>)
        \\
        \\Commands:
        \\  info                           Database overview, sizes, and tables
        \\  schema [table]                 Inferred field names and wire types
        \\  verify                         Verify CRC32C checksums of snapshot and WAL
        \\  wal [--tail N]                 Inspect recent WAL frames and deltas
        \\  get <table> <pk>               Fetch one document by primary key
        \\  list <table>                   List documents (default --limit 50)
        \\  put <table> <json>             Insert or replace a document
        \\  patch <table> <pk> <args...>   Delta update via JSON or key=value pairs
        \\  rm <table> <pk>                Delete a document by primary key
        \\  batch                          Apply NDJSON ops from stdin in one WAL batch
        \\  compact                        Write streaming snapshot and truncate WAL
        \\  export <table>                 Stream table rows as NDJSON
        \\  repl                           Interactive REPL
        \\
        \\Flags:
        \\  -d, --dir <path>               Database directory (or ZDB_DIR)
        \\  --json | --ndjson | --table    Output format (auto: table on TTY, json on pipe)
        \\  --fields f1,f2                 Project specific fields
        \\  --where expr                   Filter (=, !=, >, >=, <, <=, ~)
        \\  --limit N  --offset N          Pagination
        \\  --dry-run                      Preview write without modifying disk
        \\
    );
}

test {
    _ = tlv_json;
    _ = store_mod;
}
