//! Schema-free conversion between zdb Stateless TLV bytes and JSON.
//!
//! Operates directly on `zdb.codec.WireType` without compiling against the
//! application's Zig structs. Supports field projection, filtering, delta
//! patch merging, and schema type inference.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zdb = @import("zdb");
const WireType = zdb.codec.WireType;

pub const Error = error{
    InvalidTlv,
    InvalidJson,
    UnsupportedValue,
} || Allocator.Error;

pub const FieldView = struct {
    name: []const u8,
    wire_type: WireType,
    /// Full TLV bytes for this field's value (starting with the 1-byte WireType tag).
    tlv: []const u8,
};

pub const StructIterator = struct {
    bytes: []const u8,
    offset: usize,
    remaining: u16,

    pub fn init(tlv_struct: []const u8) Error!StructIterator {
        if (tlv_struct.len < 7) return error.InvalidTlv;
        const wt = std.enums.fromInt(WireType, tlv_struct[0]) orelse return error.InvalidTlv;
        if (wt != .struct_val) return error.InvalidTlv;
        const body_len = std.mem.readInt(u32, tlv_struct[1..5], .little);
        if (5 + body_len != tlv_struct.len or body_len < 2) return error.InvalidTlv;
        const count = std.mem.readInt(u16, tlv_struct[5..7], .little);
        return .{
            .bytes = tlv_struct,
            .offset = 7,
            .remaining = count,
        };
    }

    pub fn next(it: *StructIterator) Error!?FieldView {
        if (it.remaining == 0) return null;
        if (it.offset >= it.bytes.len) return error.InvalidTlv;
        const name_len = it.bytes[it.offset];
        it.offset += 1;
        if (name_len > it.bytes.len - it.offset) return error.InvalidTlv;
        const name = it.bytes[it.offset .. it.offset + name_len];
        it.offset += name_len;

        const val_start = it.offset;
        const wt = try peekWireType(it.bytes, val_start);
        const val_len = try valueByteLen(it.bytes, val_start);
        it.offset += val_len;
        it.remaining -= 1;

        return .{
            .name = name,
            .wire_type = wt,
            .tlv = it.bytes[val_start .. val_start + val_len],
        };
    }
};

pub fn peekWireType(bytes: []const u8, offset: usize) Error!WireType {
    if (offset >= bytes.len) return error.InvalidTlv;
    return std.enums.fromInt(WireType, bytes[offset]) orelse error.InvalidTlv;
}

/// Returns total byte length (tag + payload) of a TLV value at `offset`.
pub fn valueByteLen(bytes: []const u8, offset: usize) Error!usize {
    const wt = try peekWireType(bytes, offset);
    const payload: usize = switch (wt) {
        .null_val, .void_val => 0,
        .bool_val, .u8_val, .i8_val => 1,
        .u16_val, .i16_val => 2,
        .u32_val, .i32_val, .f32_val => 4,
        .u64_val, .i64_val, .f64_val => 8,
        .u128_val, .i128_val => 16,
        .bytes, .array, .struct_val, .union_val => blk: {
            if (bytes.len - offset < 5) return error.InvalidTlv;
            break :blk 4 + @as(usize, std.mem.readInt(u32, bytes[offset + 1 ..][0..4], .little));
        },
    };
    const total = 1 + payload;
    if (total > bytes.len - offset) return error.InvalidTlv;
    return total;
}

pub fn wireTypeName(wt: WireType) []const u8 {
    return switch (wt) {
        .null_val => "null",
        .void_val => "void",
        .bool_val => "bool",
        .u8_val => "u8",
        .u16_val => "u16",
        .u32_val => "u32",
        .u64_val => "u64",
        .u128_val => "u128",
        .i8_val => "i8",
        .i16_val => "i16",
        .i32_val => "i32",
        .i64_val => "i64",
        .i128_val => "i128",
        .f32_val => "f32",
        .f64_val => "f64",
        .bytes => "bytes",
        .array => "array",
        .struct_val => "struct",
        .union_val => "union",
    };
}

/// Formats a TLV scalar value as plain text (no JSON quotes on strings) for table cells / PKs.
pub fn formatScalarPlain(gpa: Allocator, tlv: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const wt = try peekWireType(tlv, 0);
    if (wt == .bytes) {
        if (tlv.len < 5) return error.InvalidTlv;
        const len = std.mem.readInt(u32, tlv[1..5], .little);
        if (5 + len != tlv.len) return error.InvalidTlv;
        const raw = tlv[5..];
        if (std.unicode.utf8ValidateSlice(raw)) {
            try out.appendSlice(gpa, raw);
        } else {
            try out.appendSlice(gpa, "0x");
            for (raw) |b| {
                const hex = "0123456789abcdef";
                try out.append(gpa, hex[b >> 4]);
                try out.append(gpa, hex[b & 0x0f]);
            }
        }
        return out.toOwnedSlice(gpa);
    }
    try writeJsonValue(gpa, &out, tlv, null);
    return out.toOwnedSlice(gpa);
}

/// Renders a TLV value as compact JSON into `out`. If `fields` is non-null on a
/// top-level struct, only the listed fields are emitted.
pub fn writeJsonValue(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    tlv: []const u8,
    fields: ?[]const []const u8,
) Error!void {
    const wt = try peekWireType(tlv, 0);
    const total = try valueByteLen(tlv, 0);
    if (total != tlv.len) return error.InvalidTlv;
    const p = tlv[1..];

    switch (wt) {
        .null_val, .void_val => try out.appendSlice(gpa, "null"),
        .bool_val => try out.appendSlice(gpa, if (p[0] != 0) "true" else "false"),
        .u8_val => try appendFmt(gpa, out, "{d}", .{p[0]}),
        .u16_val => try appendFmt(gpa, out, "{d}", .{std.mem.readInt(u16, p[0..2], .little)}),
        .u32_val => try appendFmt(gpa, out, "{d}", .{std.mem.readInt(u32, p[0..4], .little)}),
        .u64_val => try appendFmt(gpa, out, "{d}", .{std.mem.readInt(u64, p[0..8], .little)}),
        .u128_val => try appendFmt(gpa, out, "{d}", .{std.mem.readInt(u128, p[0..16], .little)}),
        .i8_val => try appendFmt(gpa, out, "{d}", .{@as(i8, @bitCast(p[0]))}),
        .i16_val => try appendFmt(gpa, out, "{d}", .{std.mem.readInt(i16, p[0..2], .little)}),
        .i32_val => try appendFmt(gpa, out, "{d}", .{std.mem.readInt(i32, p[0..4], .little)}),
        .i64_val => try appendFmt(gpa, out, "{d}", .{std.mem.readInt(i64, p[0..8], .little)}),
        .i128_val => try appendFmt(gpa, out, "{d}", .{std.mem.readInt(i128, p[0..16], .little)}),
        .f32_val => {
            const val: f32 = @bitCast(std.mem.readInt(u32, p[0..4], .little));
            try appendFmt(gpa, out, "{d}", .{val});
        },
        .f64_val => {
            const val: f64 = @bitCast(std.mem.readInt(u64, p[0..8], .little));
            try appendFmt(gpa, out, "{d}", .{val});
        },
        .bytes => {
            const len = std.mem.readInt(u32, p[0..4], .little);
            const raw = p[4 .. 4 + len];
            try appendJsonString(gpa, out, raw);
        },
        .array => {
            const body_len = std.mem.readInt(u32, p[0..4], .little);
            const body = p[4 .. 4 + body_len];
            if (body.len < 4) return error.InvalidTlv;
            const count = std.mem.readInt(u32, body[0..4], .little);
            var off: usize = 4;
            try out.append(gpa, '[');
            for (0..count) |i| {
                if (i > 0) try out.append(gpa, ',');
                const elem_len = try valueByteLen(body, off);
                try writeJsonValue(gpa, out, body[off .. off + elem_len], null);
                off += elem_len;
            }
            try out.append(gpa, ']');
        },
        .struct_val => {
            var it = try StructIterator.init(tlv);
            try out.append(gpa, '{');
            var emitted: usize = 0;
            while (try it.next()) |field| {
                if (fields) |allowed| {
                    if (!containsName(allowed, field.name)) continue;
                }
                if (emitted > 0) try out.append(gpa, ',');
                try appendJsonString(gpa, out, field.name);
                try out.append(gpa, ':');
                try writeJsonValue(gpa, out, field.tlv, null);
                emitted += 1;
            }
            try out.append(gpa, '}');
        },
        .union_val => {
            const body_len = std.mem.readInt(u32, p[0..4], .little);
            const body = p[4 .. 4 + body_len];
            if (body.len < 2) return error.InvalidTlv;
            const tag_len = body[0];
            if (1 + tag_len >= body.len) return error.InvalidTlv;
            const tag = body[1 .. 1 + tag_len];
            const val_bytes = body[1 + tag_len ..];
            const val_wt = try peekWireType(val_bytes, 0);
            if (val_wt == .void_val) {
                try appendJsonString(gpa, out, tag);
            } else {
                try out.append(gpa, '{');
                try appendJsonString(gpa, out, tag);
                try out.append(gpa, ':');
                try writeJsonValue(gpa, out, val_bytes, null);
                try out.append(gpa, '}');
            }
        },
    }
}

/// Merges fields from `patch_tlv` onto `base_tlv`, returning a new TLV struct.
pub fn mergePatchTlv(gpa: Allocator, base_tlv: []const u8, patch_tlv: []const u8) Error![]u8 {
    var fields: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    defer fields.deinit(gpa);

    var base_it = try StructIterator.init(base_tlv);
    while (try base_it.next()) |f| {
        try fields.put(gpa, f.name, f.tlv);
    }

    var patch_it = try StructIterator.init(patch_tlv);
    while (try patch_it.next()) |f| {
        try fields.put(gpa, f.name, f.tlv);
    }

    return buildStructTlv(gpa, fields.keys(), fields.values());
}

/// Encodes a JSON object into a TLV struct, using `hints` to preserve field wire types.
pub fn jsonObjectToTlv(
    gpa: Allocator,
    obj: std.json.ObjectMap,
    hints: ?*const std.StringArrayHashMapUnmanaged(WireType),
) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.append(gpa, @backingInt(WireType.struct_val));
    const len_pos = out.items.len;
    try out.appendNTimes(gpa, 0, 4);
    const body_start = out.items.len;

    if (obj.count() > std.math.maxInt(u16)) return error.UnsupportedValue;
    var count_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &count_buf, @intCast(obj.count()), .little);
    try out.appendSlice(gpa, &count_buf);

    var it = obj.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (name.len > 255) return error.UnsupportedValue;
        try out.append(gpa, @intCast(name.len));
        try out.appendSlice(gpa, name);
        const hint = if (hints) |h| h.get(name) else null;
        try encodeJsonValue(gpa, &out, entry.value_ptr.*, hint);
    }

    const body_len: u32 = @intCast(out.items.len - body_start);
    std.mem.writeInt(u32, out.items[len_pos..][0..4], body_len, .little);
    return out.toOwnedSlice(gpa);
}

/// Encodes a scalar CLI argument (e.g. "42" or "alice") into TLV bytes matching `hint`.
pub fn cliArgToTlv(gpa: Allocator, raw: []const u8, hint: ?WireType) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    if (hint) |wt| {
        switch (wt) {
            .bool_val => {
                if (std.mem.eql(u8, raw, "true")) {
                    try out.appendSlice(gpa, &.{ @backingInt(WireType.bool_val), 1 });
                    return out.toOwnedSlice(gpa);
                }
                if (std.mem.eql(u8, raw, "false")) {
                    try out.appendSlice(gpa, &.{ @backingInt(WireType.bool_val), 0 });
                    return out.toOwnedSlice(gpa);
                }
                return error.InvalidJson;
            },
            .u8_val => try appendIntTlv(gpa, &out, u8, wt, std.fmt.parseInt(u8, raw, 10) catch return error.InvalidJson),
            .u16_val => try appendIntTlv(gpa, &out, u16, wt, std.fmt.parseInt(u16, raw, 10) catch return error.InvalidJson),
            .u32_val => try appendIntTlv(gpa, &out, u32, wt, std.fmt.parseInt(u32, raw, 10) catch return error.InvalidJson),
            .u64_val => try appendIntTlv(gpa, &out, u64, wt, std.fmt.parseInt(u64, raw, 10) catch return error.InvalidJson),
            .u128_val => try appendIntTlv(gpa, &out, u128, wt, std.fmt.parseInt(u128, raw, 10) catch return error.InvalidJson),
            .i8_val => try appendIntTlv(gpa, &out, i8, wt, std.fmt.parseInt(i8, raw, 10) catch return error.InvalidJson),
            .i16_val => try appendIntTlv(gpa, &out, i16, wt, std.fmt.parseInt(i16, raw, 10) catch return error.InvalidJson),
            .i32_val => try appendIntTlv(gpa, &out, i32, wt, std.fmt.parseInt(i32, raw, 10) catch return error.InvalidJson),
            .i64_val => try appendIntTlv(gpa, &out, i64, wt, std.fmt.parseInt(i64, raw, 10) catch return error.InvalidJson),
            .i128_val => try appendIntTlv(gpa, &out, i128, wt, std.fmt.parseInt(i128, raw, 10) catch return error.InvalidJson),
            .f32_val => {
                const v = std.fmt.parseFloat(f32, raw) catch return error.InvalidJson;
                try appendIntTlv(gpa, &out, u32, wt, @bitCast(v));
            },
            .f64_val => {
                const v = std.fmt.parseFloat(f64, raw) catch return error.InvalidJson;
                try appendIntTlv(gpa, &out, u64, wt, @bitCast(v));
            },
            .bytes => try appendBytesTlv(gpa, &out, raw),
            else => {
                if (std.mem.eql(u8, raw, "null")) {
                    try out.append(gpa, @backingInt(WireType.null_val));
                } else {
                    try appendBytesTlv(gpa, &out, raw);
                }
            },
        }
        return out.toOwnedSlice(gpa);
    }

    if (std.mem.eql(u8, raw, "null")) {
        try out.append(gpa, @backingInt(WireType.null_val));
    } else if (std.mem.eql(u8, raw, "true")) {
        try out.appendSlice(gpa, &.{ @backingInt(WireType.bool_val), 1 });
    } else if (std.mem.eql(u8, raw, "false")) {
        try out.appendSlice(gpa, &.{ @backingInt(WireType.bool_val), 0 });
    } else if (std.fmt.parseInt(u64, raw, 10)) |v| {
        try appendIntTlv(gpa, &out, u64, .u64_val, v);
    } else |_| if (std.fmt.parseInt(i64, raw, 10)) |v| {
        try appendIntTlv(gpa, &out, i64, .i64_val, v);
    } else |_| {
        try appendBytesTlv(gpa, &out, raw);
    }
    return out.toOwnedSlice(gpa);
}

/// Evaluates a simple `--where` predicate (`=`, `!=`, `>=`, `<=`, `>`, `<`, `~`) on a TLV doc.
pub fn matchesWhere(gpa: Allocator, tlv_doc: []const u8, expr: []const u8) Error!bool {
    const Op = enum { eq, ne, ge, le, gt, lt, contains };
    const parsed = parseExpr(Op, expr) orelse return error.InvalidJson;

    var it = try StructIterator.init(tlv_doc);
    while (try it.next()) |field| {
        if (!std.mem.eql(u8, field.name, parsed.field)) continue;
        const val_str = try formatScalarPlain(gpa, field.tlv);
        defer gpa.free(val_str);

        return switch (parsed.op) {
            .eq => std.mem.eql(u8, val_str, parsed.rhs),
            .ne => !std.mem.eql(u8, val_str, parsed.rhs),
            .contains => std.mem.indexOf(u8, val_str, parsed.rhs) != null,
            .gt, .ge, .lt, .le => compareNumericOrLex(val_str, parsed.rhs, parsed.op),
        };
    }
    return parsed.op == .ne;
}

fn parseExpr(comptime Op: type, expr: []const u8) ?struct { field: []const u8, op: Op, rhs: []const u8 } {
    const patterns = [_]struct { sym: []const u8, op: Op }{
        .{ .sym = "!=", .op = .ne },
        .{ .sym = ">=", .op = .ge },
        .{ .sym = "<=", .op = .le },
        .{ .sym = "=", .op = .eq },
        .{ .sym = ">", .op = .gt },
        .{ .sym = "<", .op = .lt },
        .{ .sym = "~", .op = .contains },
    };
    for (patterns) |p| {
        if (std.mem.indexOf(u8, expr, p.sym)) |idx| {
            return .{
                .field = expr[0..idx],
                .op = p.op,
                .rhs = expr[idx + p.sym.len ..],
            };
        }
    }
    return null;
}

fn compareNumericOrLex(lhs: []const u8, rhs: []const u8, op: anytype) bool {
    const ord: std.math.Order = blk: {
        if (std.fmt.parseFloat(f64, lhs)) |a| {
            if (std.fmt.parseFloat(f64, rhs)) |b| {
                break :blk std.math.order(a, b);
            } else |_| {}
        } else |_| {}
        break :blk std.mem.order(u8, lhs, rhs);
    };
    return switch (op) {
        .gt => ord == .gt,
        .ge => ord == .gt or ord == .eq,
        .lt => ord == .lt,
        .le => ord == .lt or ord == .eq,
        else => false,
    };
}

fn buildStructTlv(gpa: Allocator, names: []const []const u8, values: []const []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.append(gpa, @backingInt(WireType.struct_val));
    const len_pos = out.items.len;
    try out.appendNTimes(gpa, 0, 4);
    const body_start = out.items.len;

    var count_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &count_buf, @intCast(names.len), .little);
    try out.appendSlice(gpa, &count_buf);

    for (names, values) |name, val| {
        try out.append(gpa, @intCast(name.len));
        try out.appendSlice(gpa, name);
        try out.appendSlice(gpa, val);
    }

    const body_len: u32 = @intCast(out.items.len - body_start);
    std.mem.writeInt(u32, out.items[len_pos..][0..4], body_len, .little);
    return out.toOwnedSlice(gpa);
}

fn encodeJsonValue(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    val: std.json.Value,
    hint: ?WireType,
) Error!void {
    switch (val) {
        .null => try out.append(gpa, @backingInt(WireType.null_val)),
        .bool => |b| try out.appendSlice(gpa, &.{ @backingInt(WireType.bool_val), @intFromBool(b) }),
        .integer => |n| {
            const target = hint orelse if (n >= 0) WireType.u64_val else WireType.i64_val;
            switch (target) {
                .u8_val => try appendIntTlv(gpa, out, u8, target, std.math.cast(u8, n) orelse return error.InvalidJson),
                .u16_val => try appendIntTlv(gpa, out, u16, target, std.math.cast(u16, n) orelse return error.InvalidJson),
                .u32_val => try appendIntTlv(gpa, out, u32, target, std.math.cast(u32, n) orelse return error.InvalidJson),
                .u64_val => try appendIntTlv(gpa, out, u64, target, std.math.cast(u64, n) orelse return error.InvalidJson),
                .u128_val => try appendIntTlv(gpa, out, u128, target, std.math.cast(u128, n) orelse return error.InvalidJson),
                .i8_val => try appendIntTlv(gpa, out, i8, target, std.math.cast(i8, n) orelse return error.InvalidJson),
                .i16_val => try appendIntTlv(gpa, out, i16, target, std.math.cast(i16, n) orelse return error.InvalidJson),
                .i32_val => try appendIntTlv(gpa, out, i32, target, std.math.cast(i32, n) orelse return error.InvalidJson),
                .i64_val => try appendIntTlv(gpa, out, i64, target, n),
                .i128_val => try appendIntTlv(gpa, out, i128, target, n),
                .f32_val => try appendIntTlv(gpa, out, u32, .f32_val, @bitCast(@as(f32, @floatFromInt(n)))),
                .f64_val => try appendIntTlv(gpa, out, u64, .f64_val, @bitCast(@as(f64, @floatFromInt(n)))),
                else => try appendIntTlv(gpa, out, i64, .i64_val, n),
            }
        },
        .float => |f| {
            if (hint == .f32_val) {
                try appendIntTlv(gpa, out, u32, .f32_val, @bitCast(@as(f32, @floatCast(f))));
            } else {
                try appendIntTlv(gpa, out, u64, .f64_val, @bitCast(f));
            }
        },
        .number_string => |s| {
            const f = std.fmt.parseFloat(f64, s) catch return error.InvalidJson;
            try appendIntTlv(gpa, out, u64, .f64_val, @bitCast(f));
        },
        .string => |s| try appendBytesTlv(gpa, out, s),
        .array => |arr| {
            try out.append(gpa, @backingInt(WireType.array));
            const len_pos = out.items.len;
            try out.appendNTimes(gpa, 0, 4);
            const body_start = out.items.len;
            var count_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &count_buf, @intCast(arr.items.len), .little);
            try out.appendSlice(gpa, &count_buf);
            for (arr.items) |elem| {
                try encodeJsonValue(gpa, out, elem, null);
            }
            const body_len: u32 = @intCast(out.items.len - body_start);
            std.mem.writeInt(u32, out.items[len_pos..][0..4], body_len, .little);
        },
        .object => |obj| {
            const nested = try jsonObjectToTlv(gpa, obj, null);
            defer gpa.free(nested);
            try out.appendSlice(gpa, nested);
        },
    }
}

fn appendIntTlv(gpa: Allocator, out: *std.ArrayList(u8), comptime I: type, wt: WireType, val: I) Allocator.Error!void {
    try out.append(gpa, @backingInt(wt));
    var buf: [@sizeOf(I)]u8 = undefined;
    std.mem.writeInt(I, &buf, val, .little);
    try out.appendSlice(gpa, &buf);
}

fn appendBytesTlv(gpa: Allocator, out: *std.ArrayList(u8), bytes: []const u8) Allocator.Error!void {
    try out.append(gpa, @backingInt(WireType.bytes));
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(bytes.len), .little);
    try out.appendSlice(gpa, &len_buf);
    try out.appendSlice(gpa, bytes);
}

fn appendFmt(gpa: Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const str = try gpa.print(fmt, args);
    defer gpa.free(str);
    try out.appendSlice(gpa, str);
}

fn appendJsonString(gpa: Allocator, out: *std.ArrayList(u8), bytes: []const u8) Allocator.Error!void {
    try out.append(gpa, '"');
    for (bytes) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => {
                if (c < 0x20) {
                    try appendFmt(gpa, out, "\\u{x:0>4}", .{c});
                } else {
                    try out.append(gpa, c);
                }
            },
        }
    }
    try out.append(gpa, '"');
}

fn containsName(list: []const []const u8, target: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, target)) return true;
    return false;
}

const testing = std.testing;

test "tlv_json roundtrip, projection, where filter, and delta merge" {
    const User = struct { id: u64, slug: []const u8, likes: u32 = 0 };
    const tlv = try zdb.codec.encodeAlloc(User, testing.allocator, .{
        .id = 7,
        .slug = "alice",
        .likes = 42,
    });
    defer testing.allocator.free(tlv);

    var json_out: std.ArrayList(u8) = .empty;
    defer json_out.deinit(testing.allocator);
    try writeJsonValue(testing.allocator, &json_out, tlv, &.{ "id", "likes" });
    try testing.expectEqualStrings("{\"id\":7,\"likes\":42}", json_out.items);

    try testing.expect(try matchesWhere(testing.allocator, tlv, "likes>=40"));
    try testing.expect(try matchesWhere(testing.allocator, tlv, "slug~lic"));
    try testing.expect(!try matchesWhere(testing.allocator, tlv, "likes<10"));

    const Patch = struct { likes: u32 };
    const patch_tlv = try zdb.codec.encodeAlloc(Patch, testing.allocator, .{ .likes = 99 });
    defer testing.allocator.free(patch_tlv);

    const merged = try mergePatchTlv(testing.allocator, tlv, patch_tlv);
    defer testing.allocator.free(merged);

    const decoded = try zdb.codec.decode(User, testing.allocator, merged);
    defer zdb.free(User, testing.allocator, decoded);
    try testing.expectEqual(@as(u64, 7), decoded.id);
    try testing.expectEqualStrings("alice", decoded.slug);
    try testing.expectEqual(@as(u32, 99), decoded.likes);
}
