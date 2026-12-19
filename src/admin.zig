//! Opt-in local Unix domain socket bridge for live runtime administration.
//!
//! Allows the `zdb` CLI (or local scripts/agents) to query and mutate a running
//! database without stopping the server. All mutations run through the live `Db`
//! instance with full type validation, unique index checks, WAL sync, and instant
//! RCU publication. No background threads are spawned by this module; callers
//! decide when and where to call `serve()` or `serveOne()`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const codec = @import("codec.zig");

pub const default_socket_name = "zdb.sock";

pub fn AdminSocket(comptime DbType: type) type {
    const Schema = DbType.SchemaType;
    const schema_info = @typeInfo(Schema).@"struct";

    return struct {
        io: Io,
        gpa: Allocator,
        db: *DbType,
        path: []u8,
        server: Io.net.Server,
        stopped: std.atomic.Value(bool) = .init(false),

        const Self = @This();

        /// Binds a Unix domain socket at `socket_path` (removing any stale file first).
        pub fn open(io: Io, gpa: Allocator, db: *DbType, socket_path: []const u8) !Self {
            Io.Dir.cwd().deleteFile(io, socket_path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };

            const addr = try Io.net.UnixAddress.init(socket_path);
            var server = try addr.listen(io, .{});
            errdefer server.deinit(io);

            // Restrict socket permissions to owner-only on POSIX platforms.
            if (comptime builtin.target.os.tag != .windows) {
                if (Io.Dir.cwd().openFile(io, socket_path, .{})) |f| {
                    defer f.close(io);
                    f.setPermissions(io, .fromMode(0o600)) catch {};
                } else |_| {}
            }

            const owned_path = try gpa.dupe(u8, socket_path);
            return .{
                .io = io,
                .gpa = gpa,
                .db = db,
                .path = owned_path,
                .server = server,
            };
        }

        /// Stops accepting new connections, closes the socket, and removes the socket file.
        pub fn close(self: *Self) void {
            self.stopped.store(true, .release);
            self.server.deinit(self.io);
            Io.Dir.cwd().deleteFile(self.io, self.path) catch {};
            self.gpa.free(self.path);
            self.* = undefined;
        }

        /// Signals `serve()` to exit by waking `accept()` with a dummy local connect.
        pub fn requestStop(self: *Self) void {
            self.stopped.store(true, .release);
            const addr = Io.net.UnixAddress.init(self.path) catch return;
            if (addr.connect(self.io)) |stream| {
                stream.close(self.io);
            } else |_| {}
        }

        /// Blocking serve loop until `requestStop()` is called.
        pub fn serve(self: *Self) void {
            while (!self.stopped.load(.acquire)) {
                self.serveOne() catch {
                    if (self.stopped.load(.acquire)) break;
                };
            }
        }

        /// Accepts and processes one client connection (one NDJSON request line).
        pub fn serveOne(self: *Self) !void {
            const stream = try self.server.accept(self.io);
            defer stream.close(self.io);
            if (self.stopped.load(.acquire)) return;

            var read_buf: [8192]u8 = undefined;
            var write_buf: [8192]u8 = undefined;
            var reader = stream.reader(self.io, &read_buf);
            var writer = stream.writer(self.io, &write_buf);
            const w = &writer.interface;

            const raw_line = (try reader.interface.takeDelimiter('\n')) orelse return;
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) return;

            self.handleRequest(line, w) catch |err| {
                w.print("{{\"ok\":false,\"error\":\"{s}\",\"code\":1}}\n", .{@errorName(err)}) catch {};
            };
            try w.flush();
        }

        fn handleRequest(self: *Self, line: []const u8, w: anytype) !void {
            var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, line, .{}) catch {
                try w.writeAll("{\"ok\":false,\"error\":\"InvalidJson\",\"code\":2}\n");
                return;
            };
            defer parsed.deinit();
            if (parsed.value != .object) {
                try w.writeAll("{\"ok\":false,\"error\":\"InvalidJson\",\"code\":2}\n");
                return;
            }
            const obj = parsed.value.object;
            const cmd_val = obj.get("cmd") orelse {
                try w.writeAll("{\"ok\":false,\"error\":\"MissingCmd\",\"code\":2}\n");
                return;
            };
            if (cmd_val != .string) {
                try w.writeAll("{\"ok\":false,\"error\":\"InvalidCmd\",\"code\":2}\n");
                return;
            }
            const cmd = cmd_val.string;

            if (std.mem.eql(u8, cmd, "info")) {
                return self.handleInfo(w);
            }
            if (std.mem.eql(u8, cmd, "schema")) {
                const filter: ?[]const u8 = if (obj.get("table")) |v| (if (v == .string) v.string else null) else null;
                return self.handleSchema(filter, w);
            }
            if (std.mem.eql(u8, cmd, "compact")) {
                try self.db.checkpoint();
                try w.writeAll("{\"ok\":true,\"data\":{\"compacted\":true}}\n");
                return;
            }

            const tbl_val = obj.get("table") orelse {
                try w.writeAll("{\"ok\":false,\"error\":\"MissingTable\",\"code\":2}\n");
                return;
            };
            if (tbl_val != .string) {
                try w.writeAll("{\"ok\":false,\"error\":\"InvalidTable\",\"code\":2}\n");
                return;
            }
            const tname = tbl_val.string;

            inline for (schema_info.field_names) |field_name| {
                if (std.mem.eql(u8, tname, field_name)) {
                    const name = comptime @field(DbType.Name, field_name);
                    if (std.mem.eql(u8, cmd, "get")) return self.handleGet(name, obj, w);
                    if (std.mem.eql(u8, cmd, "list")) return self.handleList(name, obj, w);
                    if (std.mem.eql(u8, cmd, "put")) return self.handlePut(name, obj, w);
                    if (std.mem.eql(u8, cmd, "patch")) return self.handlePatch(name, obj, w);
                    if (std.mem.eql(u8, cmd, "delete")) return self.handleDelete(name, obj, w);
                    try w.writeAll("{\"ok\":false,\"error\":\"UnknownCommand\",\"code\":2}\n");
                    return;
                }
            }
            try w.writeAll("{\"ok\":false,\"error\":\"TableNotFound\",\"code\":3}\n");
        }

        fn handleInfo(self: *Self, w: anytype) !void {
            var view = self.db.read();
            defer view.deinit();

            try w.print("{{\"ok\":true,\"data\":{{\"live\":true,\"wal_bytes\":{d},\"sequence\":{d},\"tables\":[", .{
                self.db.logSize(),
                view.sequence(),
            });
            inline for (schema_info.field_names, schema_info.field_types, 0..) |tname, TableDesc, i| {
                if (i > 0) try w.writeByte(',');
                const name = comptime @field(DbType.Name, tname);
                try w.print("{{\"name\":\"{s}\",\"rows\":{d},\"pk\":\"{s}\"}}", .{
                    tname,
                    view.table(name).count(),
                    TableDesc.pk_name,
                });
            }
            try w.writeAll("]}}\n");
        }

        fn handleSchema(self: *Self, filter: ?[]const u8, w: anytype) !void {
            var view = self.db.read();
            defer view.deinit();

            try w.writeAll("{\"ok\":true,\"data\":{");
            var emitted: usize = 0;
            inline for (schema_info.field_names, schema_info.field_types) |tname, TableDesc| {
                if (filter == null or std.mem.eql(u8, filter.?, tname)) {
                    if (emitted > 0) try w.writeByte(',');
                    emitted += 1;
                    const name = comptime @field(DbType.Name, tname);
                    try w.print("\"{s}\":{{\"pk\":\"{s}\",\"rows\":{d},\"fields\":{{", .{
                        tname,
                        TableDesc.pk_name,
                        view.table(name).count(),
                    });
                    const doc_info = @typeInfo(TableDesc.Document).@"struct";
                    inline for (doc_info.field_names, doc_info.field_types, 0..) |fname, F, fi| {
                        if (fi > 0) try w.writeByte(',');
                        try w.print("\"{s}\":\"{s}\"", .{ fname, @typeName(F) });
                    }
                    try w.writeAll("}}");
                }
            }
            try w.writeAll("}}\n");
        }

        fn handleGet(self: *Self, comptime name: DbType.Name, obj: std.json.ObjectMap, w: anytype) !void {
            const Pk = DbType.PkOf(name);
            const pk_val = obj.get("pk") orelse {
                try w.writeAll("{\"ok\":false,\"error\":\"MissingPk\",\"code\":2}\n");
                return;
            };
            const pk = parsePkFromJson(Pk, pk_val) catch {
                try w.writeAll("{\"ok\":false,\"error\":\"InvalidPk\",\"code\":2}\n");
                return;
            };

            var view = self.db.read();
            defer view.deinit();
            const doc = view.table(name).get(pk) orelse {
                try w.writeAll("{\"ok\":false,\"error\":\"NotFound\",\"code\":3}\n");
                return;
            };
            try w.writeAll("{\"ok\":true,\"data\":");
            try w.print("{f}", .{std.json.fmt(doc.*, .{})});
            try w.writeAll("}\n");
        }

        fn handleList(self: *Self, comptime name: DbType.Name, obj: std.json.ObjectMap, w: anytype) !void {
            const limit: usize = if (obj.get("limit")) |v|
                (if (v == .integer and v.integer >= 0) @intCast(v.integer) else 50)
            else
                50;
            const offset: usize = if (obj.get("offset")) |v|
                (if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0)
            else
                0;

            var view = self.db.read();
            defer view.deinit();
            var it = view.table(name).iterator();

            try w.writeAll("{\"ok\":true,\"data\":[");
            var idx: usize = 0;
            var emitted: usize = 0;
            while (it.next()) |doc| : (idx += 1) {
                if (idx < offset) continue;
                if (emitted >= limit) break;
                if (emitted > 0) try w.writeByte(',');
                try w.print("{f}", .{std.json.fmt(doc.*, .{})});
                emitted += 1;
            }
            try w.writeAll("]}\n");
        }

        fn handlePut(self: *Self, comptime name: DbType.Name, obj: std.json.ObjectMap, w: anytype) !void {
            const Doc = DbType.DocOf(name);
            const doc_val = obj.get("doc") orelse {
                try w.writeAll("{\"ok\":false,\"error\":\"MissingDoc\",\"code\":2}\n");
                return;
            };
            const dry_run = if (obj.get("dry_run")) |v| (v == .bool and v.bool) else false;

            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const doc = std.json.parseFromValueLeaky(Doc, arena.allocator(), doc_val, .{}) catch {
                try w.writeAll("{\"ok\":false,\"error\":\"InvalidDoc\",\"code\":2}\n");
                return;
            };

            if (!dry_run) {
                self.db.table(name).put(doc) catch |err| {
                    const code: u8 = if (err == error.UniqueViolation) 4 else 1;
                    try w.print("{{\"ok\":false,\"error\":\"{s}\",\"code\":{d}}}\n", .{ @errorName(err), code });
                    return;
                };
            }

            try w.print("{{\"ok\":true,\"data\":{{\"ok\":true,\"dry_run\":{any},\"doc\":{f}}}}}\n", .{
                dry_run,
                std.json.fmt(doc, .{}),
            });
        }

        fn handlePatch(self: *Self, comptime name: DbType.Name, obj: std.json.ObjectMap, w: anytype) !void {
            const Doc = DbType.DocOf(name);
            const Pk = DbType.PkOf(name);
            const pk_val = obj.get("pk") orelse {
                try w.writeAll("{\"ok\":false,\"error\":\"MissingPk\",\"code\":2}\n");
                return;
            };
            const delta_val = obj.get("delta") orelse {
                try w.writeAll("{\"ok\":false,\"error\":\"MissingDelta\",\"code\":2}\n");
                return;
            };
            if (delta_val != .object) {
                try w.writeAll("{\"ok\":false,\"error\":\"InvalidDelta\",\"code\":2}\n");
                return;
            }
            const dry_run = if (obj.get("dry_run")) |v| (v == .bool and v.bool) else false;
            const pk = parsePkFromJson(Pk, pk_val) catch {
                try w.writeAll("{\"ok\":false,\"error\":\"InvalidPk\",\"code\":2}\n");
                return;
            };

            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();

            var tx = try self.db.begin();
            defer tx.deinit();

            const existing = tx.table(name).get(pk) orelse {
                try w.writeAll("{\"ok\":false,\"error\":\"NotFound\",\"code\":3}\n");
                return;
            };
            var updated = existing.*;
            applyJsonDelta(Doc, arena.allocator(), &updated, delta_val.object) catch {
                try w.writeAll("{\"ok\":false,\"error\":\"InvalidDelta\",\"code\":2}\n");
                return;
            };

            if (!dry_run) {
                tx.table(name).put(updated) catch |err| {
                    const code: u8 = if (err == error.UniqueViolation) 4 else 1;
                    try w.print(
                        "{{\"ok\":false,\"error\":\"{s}\",\"code\":{d}}}\n",
                        .{ @errorName(err), code },
                    );
                    return;
                };
            }

            // Format before commit while untouched slices in updated still point to existing.
            const response = try arena.allocator().print(
                "{{\"ok\":true,\"data\":{{\"ok\":true,\"dry_run\":{any},\"doc\":{f}}}}}\n",
                .{ dry_run, std.json.fmt(updated, .{}) },
            );

            if (!dry_run) {
                try tx.commit();
            }

            try w.writeAll(response);
        }

        fn handleDelete(self: *Self, comptime name: DbType.Name, obj: std.json.ObjectMap, w: anytype) !void {
            const Pk = DbType.PkOf(name);
            const pk_val = obj.get("pk") orelse {
                try w.writeAll("{\"ok\":false,\"error\":\"MissingPk\",\"code\":2}\n");
                return;
            };
            const dry_run = if (obj.get("dry_run")) |v| (v == .bool and v.bool) else false;
            const pk = parsePkFromJson(Pk, pk_val) catch {
                try w.writeAll("{\"ok\":false,\"error\":\"InvalidPk\",\"code\":2}\n");
                return;
            };

            if (dry_run) {
                const exists = self.db.table(name).exists(pk);
                if (!exists) {
                    try w.writeAll("{\"ok\":false,\"error\":\"NotFound\",\"code\":3}\n");
                    return;
                }
                try w.writeAll("{\"ok\":true,\"data\":{\"ok\":true,\"dry_run\":true,\"deleted\":true}}\n");
                return;
            }

            const removed = try self.db.table(name).delete(pk);
            if (!removed) {
                try w.writeAll("{\"ok\":false,\"error\":\"NotFound\",\"code\":3}\n");
                return;
            }
            try w.writeAll("{\"ok\":true,\"data\":{\"ok\":true,\"dry_run\":false,\"deleted\":true}}\n");
        }
    };
}

fn parsePkFromJson(comptime Pk: type, val: std.json.Value) !Pk {
    return switch (@typeInfo(Pk)) {
        .int => switch (val) {
            .integer => |n| std.math.cast(Pk, n) orelse error.InvalidPk,
            .string => |s| std.fmt.parseInt(Pk, s, 10),
            else => error.InvalidPk,
        },
        .pointer => switch (val) {
            .string => |s| s,
            else => error.InvalidPk,
        },
        else => error.InvalidPk,
    };
}

fn applyJsonDelta(comptime Doc: type, arena: Allocator, doc: *Doc, delta: std.json.ObjectMap) !void {
    const info = @typeInfo(Doc).@"struct";
    var it = delta.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        var matched = false;
        inline for (info.field_names, info.field_types) |fname, Field| {
            if (std.mem.eql(u8, key, fname)) {
                matched = true;
                @field(doc, fname) = try std.json.parseFromValueLeaky(
                    Field,
                    arena,
                    entry.value_ptr.*,
                    .{},
                );
            }
        }
        if (!matched) return error.UnknownField;
    }
}
