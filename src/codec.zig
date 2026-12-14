//! Stateless self-describing TLV binary codec for plain Zig types.
//!
//! Structs encode field names and wire types; all composite values are
//! length-prefixed so unknown fields are skipped in O(1). Decoded slices are
//! packed into a single allocation owned by `gpa` and released with `free`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const body_size_max: u32 = 16 * 1024 * 1024;
pub const slice_length_max: u32 = 64 * 1024 * 1024;

pub const WireType = enum(u8) {
    null_val = 0,
    void_val = 1,
    bool_val = 2,
    u8_val = 3,
    u16_val = 4,
    u32_val = 5,
    u64_val = 6,
    u128_val = 7,
    i8_val = 8,
    i16_val = 9,
    i32_val = 10,
    i64_val = 11,
    i128_val = 12,
    f32_val = 13,
    f64_val = 14,
    bytes = 15,
    array = 16,
    struct_val = 17,
    union_val = 18,
};

pub const DecodeError = error{
    EndOfStream,
    TrailingBytes,
    InvalidWireType,
    InvalidBool,
    InvalidEnum,
    InvalidUnion,
    TypeMismatch,
    MissingField,
    LengthTooLarge,
    MigrationFailed,
} || Allocator.Error;

pub const RawField = struct {
    name: []const u8,
    wire_type: WireType,
    payload: []const u8,
};

/// Zero-allocation view over raw TLV struct fields on disk, passed to migrate hooks.
pub const RawDoc = struct {
    bytes: []const u8,
    has_mismatch: bool = false,

    pub fn get(raw: RawDoc, field_name: []const u8) ?RawField {
        var reader: Reader = .{ .bytes = raw.bytes, .offset = 0 };
        const count = reader.readInt(u16) catch return null;
        for (0..count) |_| {
            const name_len = reader.readInt(u8) catch return null;
            const name = reader.readSlice(name_len) catch return null;
            const wt = reader.readWireType() catch return null;
            const payload = reader.readValueBytes(wt) catch return null;
            if (std.mem.eql(u8, name, field_name)) {
                return .{ .name = name, .wire_type = wt, .payload = payload };
            }
        }
        return null;
    }

    pub fn getString(raw: RawDoc, field_name: []const u8) ?[]const u8 {
        const field = raw.get(field_name) orelse return null;
        if (field.wire_type != .bytes) return null;
        if (field.payload.len < 4) return null;
        const len = std.mem.readInt(u32, field.payload[0..4], .little);
        if (4 + len != field.payload.len) return null;
        return field.payload[4..];
    }

    pub fn getBool(raw: RawDoc, field_name: []const u8) ?bool {
        const field = raw.get(field_name) orelse return null;
        if (field.wire_type != .bool_val or field.payload.len != 1) return null;
        return switch (field.payload[0]) {
            0 => false,
            1 => true,
            else => null,
        };
    }

    pub fn getInt(raw: RawDoc, comptime I: type, field_name: []const u8) ?I {
        const field = raw.get(field_name) orelse return null;
        var reader: Reader = .{ .bytes = field.payload, .offset = 0 };
        return readIntCoerced(I, field.wire_type, &reader) catch null;
    }

    pub fn getFloat(raw: RawDoc, comptime F: type, field_name: []const u8) ?F {
        const field = raw.get(field_name) orelse return null;
        var reader: Reader = .{ .bytes = field.payload, .offset = 0 };
        return readFloatCoerced(F, field.wire_type, &reader) catch null;
    }

    pub fn getStruct(raw: RawDoc, field_name: []const u8) ?RawDoc {
        const field = raw.get(field_name) orelse return null;
        if (field.wire_type != .struct_val or field.payload.len < 4) return null;
        const len = std.mem.readInt(u32, field.payload[0..4], .little);
        if (4 + len != field.payload.len) return null;
        return .{ .bytes = field.payload[4..] };
    }
};

pub fn DecodeResult(comptime T: type) type {
    return struct {
        value: T,
        migrated: bool,
    };
}

pub fn assertSupported(comptime T: type) void {
    comptime {
        switch (@typeInfo(T)) {
            .void, .bool => {},
            .int => |info| {
                switch (info.bits) {
                    8, 16, 32, 64, 128 => {},
                    else => @compileError("zdb: ints must be 8/16/32/64/128 bits: " ++ @typeName(T)),
                }
            },
            .float => |info| {
                if (info.bits != 32 and info.bits != 64) {
                    @compileError("zdb: only f32 and f64 are supported: " ++ @typeName(T));
                }
            },
            .@"enum" => |info| assertSupported(info.tag_type),
            .optional => |info| assertSupported(info.child),
            .array => |info| assertSupported(info.child),
            .pointer => |info| {
                if (info.size != .slice or !info.attrs.@"const" or info.sentinel_ptr != null) {
                    @compileError("zdb: only []const T slices are supported: " ++ @typeName(T));
                }
                assertSupported(info.child);
                if (@sizeOf(info.child) == 0) {
                    @compileError("zdb: slice elements must not be zero-sized: " ++ @typeName(T));
                }
            },
            .@"struct" => |info| {
                if (info.layout == .@"packed") {
                    @compileError("zdb: packed structs are not supported: " ++ @typeName(T));
                }
                if (info.field_names.len > std.math.maxInt(u16)) {
                    @compileError("zdb: struct has too many fields: " ++ @typeName(T));
                }
                for (info.field_names, info.field_types) |name, Field| {
                    if (name.len > 255) {
                        @compileError("zdb: field name exceeds 255 bytes: " ++ name);
                    }
                    assertSupported(Field);
                }
            },
            .@"union" => |info| {
                if (info.tag_type == null) {
                    @compileError("zdb: only tagged unions are supported: " ++ @typeName(T));
                }
                for (info.field_names, info.field_types) |name, Field| {
                    if (name.len > 255) {
                        @compileError("zdb: union tag exceeds 255 bytes: " ++ name);
                    }
                    assertSupported(Field);
                }
            },
            else => @compileError("zdb: unsupported type " ++ @typeName(T)),
        }
    }
}

pub fn encodedSize(comptime T: type, value: T) usize {
    return 1 + payloadSize(T, value);
}

pub fn encode(comptime T: type, value: T, target: []u8) void {
    var writer: Writer = .{ .bytes = target, .offset = 0 };
    writer.writeValue(T, value);
    assert(writer.offset == target.len);
}

pub fn encodeAlloc(comptime T: type, gpa: Allocator, value: T) Allocator.Error![]u8 {
    const size = encodedSize(T, value);
    const buf = try gpa.alloc(u8, size);
    encode(T, value, buf);
    return buf;
}

pub fn decode(comptime T: type, gpa: Allocator, source: []const u8) DecodeError!T {
    const result = try decodeWithEvolution(T, .{}, null, gpa, source);
    return result.value;
}

/// Decodes a document with optional field renames and semantic migrate callback.
pub fn decodeWithEvolution(
    comptime T: type,
    comptime rename: anytype,
    comptime migrate_fn: anytype,
    gpa: Allocator,
    source: []const u8,
) DecodeError!DecodeResult(T) {
    if (source.len > body_size_max) return error.LengthTooLarge;
    var stack_buf: [4096]u8 = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&stack_buf, gpa);
    var arena: std.heap.ArenaAllocator = .init(bfa.allocator());
    defer arena.deinit();
    const scratch = arena.allocator();

    var reader: Reader = .{ .bytes = source, .offset = 0 };
    const wt = try reader.readWireType();
    var mismatch = false;
    var raw_struct_bytes: []const u8 = &.{};

    var doc = if (@typeInfo(T) == .@"struct" and wt == .struct_val) blk: {
        const body_len = try reader.readInt(u32);
        const body = try reader.readSlice(body_len);
        raw_struct_bytes = body;
        var sub: Reader = .{ .bytes = body, .offset = 0 };
        break :blk try readStruct(T, rename, scratch, &sub, null, &mismatch);
    } else try readValue(T, rename, wt, scratch, &reader, &mismatch);

    if (reader.offset != source.len) return error.TrailingBytes;

    var migrated = mismatch;
    if (@TypeOf(migrate_fn) != @TypeOf(null) and mismatch) {
        const raw: RawDoc = .{ .bytes = raw_struct_bytes, .has_mismatch = true };
        const result = migrate_fn(scratch, &doc, raw);
        if (comptime @typeInfo(@TypeOf(result)) == .error_union) {
            result catch |err| {
                if (@as(anyerror, err) == error.OutOfMemory) return error.OutOfMemory;
                return error.MigrationFailed;
            };
        }
        migrated = true;
    }

    const packed_doc = try clone(T, gpa, doc);
    return .{ .value = packed_doc, .migrated = migrated };
}

/// Applies a partial TLV struct payload on top of `base`, returning a newly packed value.
pub fn decodePatch(
    comptime T: type,
    comptime rename: anytype,
    gpa: Allocator,
    base: T,
    source: []const u8,
) DecodeError!T {
    comptime assert(@typeInfo(T) == .@"struct");
    if (source.len > body_size_max) return error.LengthTooLarge;

    var stack_buf: [4096]u8 = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&stack_buf, gpa);
    var arena: std.heap.ArenaAllocator = .init(bfa.allocator());
    defer arena.deinit();
    const scratch = arena.allocator();

    var reader: Reader = .{ .bytes = source, .offset = 0 };
    const wt = try reader.readWireType();
    if (wt != .struct_val) return error.TypeMismatch;
    const body_len = try reader.readInt(u32);
    const body = try reader.readSlice(body_len);
    if (reader.offset != source.len) return error.TrailingBytes;

    var sub: Reader = .{ .bytes = body, .offset = 0 };
    var mismatch = false;
    const patched = try readStruct(T, rename, scratch, &sub, base, &mismatch);
    return try clone(T, gpa, patched);
}

pub fn clone(comptime T: type, gpa: Allocator, value: T) Allocator.Error!T {
    if (comptime !hasAllocations(T)) return value;
    var total_bytes: usize = 0;
    packedSize(T, value, &total_bytes);
    if (total_bytes == 0) {
        var empty_bump: Bump = .{ .buffer = &.{} };
        return cloneInto(T, value, &empty_bump);
    }

    const blob = try gpa.alignedAlloc(u8, comptime maxSliceAlignment(T), total_bytes);
    var bump: Bump = .{ .buffer = blob };
    const result = cloneInto(T, value, &bump);
    assert(bump.offset == total_bytes);
    assert(firstSlicePtr(T, result).? == blob.ptr);
    return result;
}

pub fn free(comptime T: type, gpa: Allocator, value: T) void {
    if (comptime !hasAllocations(T)) return;
    var total_bytes: usize = 0;
    packedSize(T, value, &total_bytes);
    if (total_bytes == 0) return;

    const base_ptr = firstSlicePtr(T, value).?;
    const align_bytes = comptime maxSliceAlignBytes(T);
    const aligned_ptr: [*]align(align_bytes) u8 = @ptrCast(@alignCast(@constCast(base_ptr)));
    gpa.free(aligned_ptr[0..total_bytes]);
}

/// Allocates a heap `*T` fused with all of its packed slices in a single allocation.
/// Release with `freeBox`.
pub fn allocBox(comptime T: type, gpa: Allocator, value: T) Allocator.Error!*T {
    if (comptime !hasAllocations(T)) {
        const box = try gpa.create(T);
        box.* = value;
        return box;
    }
    const layout = boxLayout(T, value);
    const blob = try gpa.alignedAlloc(u8, comptime boxAlignment(T), layout.total);
    const box: *T = @ptrCast(@alignCast(blob.ptr));
    if (layout.slices_len == 0) {
        var empty_bump: Bump = .{ .buffer = &.{} };
        box.* = cloneInto(T, value, &empty_bump);
        return box;
    }
    var bump: Bump = .{ .buffer = blob[layout.slices_start..layout.total] };
    box.* = cloneInto(T, value, &bump);
    assert(bump.offset == layout.slices_len);
    return box;
}

/// Releases a `*T` created by `allocBox`.
pub fn freeBox(comptime T: type, gpa: Allocator, box: *T) void {
    if (comptime !hasAllocations(T)) {
        gpa.destroy(box);
        return;
    }
    const layout = boxLayout(T, box.*);
    const align_bytes = comptime boxAlignBytes(T);
    const raw: [*]align(align_bytes) u8 = @ptrCast(@alignCast(box));
    gpa.free(raw[0..layout.total]);
}

const BoxLayout = struct {
    slices_start: usize,
    slices_len: usize,
    total: usize,
};

fn boxLayout(comptime T: type, value: T) BoxLayout {
    var slices_len: usize = 0;
    packedSize(T, value, &slices_len);
    if (slices_len == 0) {
        return .{ .slices_start = @sizeOf(T), .slices_len = 0, .total = @sizeOf(T) };
    }
    const slices_start = std.mem.alignForward(usize, @sizeOf(T), comptime maxSliceAlignBytes(T));
    return .{
        .slices_start = slices_start,
        .slices_len = slices_len,
        .total = slices_start + slices_len,
    };
}

fn boxAlignBytes(comptime T: type) usize {
    return @max(@alignOf(T), maxSliceAlignBytes(T));
}

fn boxAlignment(comptime T: type) std.mem.Alignment {
    return comptime std.mem.Alignment.fromByteUnits(boxAlignBytes(T));
}

pub fn sameSlices(comptime T: type, a: T, b: T) bool {
    if (comptime !hasAllocations(T)) return true;
    switch (@typeInfo(T)) {
        .pointer => return a.len == b.len and a.ptr == b.ptr,
        .optional => |info| {
            if (a) |left| return b != null and sameSlices(info.child, left, b.?);
            return b == null;
        },
        .array => |info| {
            for (a, b) |left, right| if (!sameSlices(info.child, left, right)) return false;
            return true;
        },
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types) |name, Field| {
                if (!sameSlices(Field, @field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        .@"union" => |info| {
            if (@backingInt(a) != @backingInt(b)) return false;
            switch (a) {
                inline else => |a_val, tag| {
                    const Field = @FieldType(T, @tagName(tag));
                    return sameSlices(Field, a_val, @field(b, @tagName(tag)));
                },
            }
            _ = info;
        },
        else => return true,
    }
}

pub fn eql(comptime T: type, a: T, b: T) bool {
    switch (@typeInfo(T)) {
        .void => return true,
        .bool, .int, .@"enum" => return a == b,
        .float => return @as(UnsignedOf(T), @bitCast(a)) == @as(UnsignedOf(T), @bitCast(b)),
        .optional => |info| {
            if (a) |al| {
                if (b) |bl| return eql(info.child, al, bl);
                return false;
            }
            return b == null;
        },
        .array => |info| {
            for (a, b) |al, bl| if (!eql(info.child, al, bl)) return false;
            return true;
        },
        .pointer => |info| {
            if (a.len != b.len) return false;
            if (comptime info.child == u8) return std.mem.eql(u8, a, b);
            for (a, b) |al, bl| if (!eql(info.child, al, bl)) return false;
            return true;
        },
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types) |name, Field| {
                if (!eql(Field, @field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        .@"union" => {
            if (@backingInt(a) != @backingInt(b)) return false;
            switch (a) {
                inline else => |a_val, tag| {
                    const Field = @FieldType(T, @tagName(tag));
                    return eql(Field, a_val, @field(b, @tagName(tag)));
                },
            }
        },
        else => comptime unreachable,
    }
}

/// Deterministic total ordering for B-tree keys.
pub fn order(comptime T: type, a: T, b: T) std.math.Order {
    switch (@typeInfo(T)) {
        .void => return .eq,
        .bool => return std.math.order(@intFromBool(a), @intFromBool(b)),
        .int => return std.math.order(a, b),
        .@"enum" => return std.math.order(@backingInt(a), @backingInt(b)),
        .float => return std.math.order(floatOrderBits(T, a), floatOrderBits(T, b)),
        .optional => |info| {
            if (a) |al| {
                if (b) |bl| return order(info.child, al, bl);
                return .gt;
            }
            return if (b == null) .eq else .lt;
        },
        .array => |info| {
            if (comptime info.child == u8) return std.mem.order(u8, &a, &b);
            for (a, b) |al, bl| {
                const cmp = order(info.child, al, bl);
                if (cmp != .eq) return cmp;
            }
            return .eq;
        },
        .pointer => |info| {
            if (comptime info.child == u8) return std.mem.order(u8, a, b);
            const min_len = @min(a.len, b.len);
            for (0..min_len) |i| {
                const cmp = order(info.child, a[i], b[i]);
                if (cmp != .eq) return cmp;
            }
            return std.math.order(a.len, b.len);
        },
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types) |name, Field| {
                const cmp = order(Field, @field(a, name), @field(b, name));
                if (cmp != .eq) return cmp;
            }
            return .eq;
        },
        else => comptime unreachable,
    }
}

fn floatOrderBits(comptime F: type, val: F) UnsignedOf(F) {
    const U = UnsignedOf(F);
    const bits: U = @bitCast(val);
    const sign_mask: U = @as(U, 1) << (@bitSizeOf(U) - 1);
    if ((bits & sign_mask) != 0) return ~bits;
    return bits ^ sign_mask;
}

pub fn hasAllocations(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |info| hasAllocations(info.child),
        .array => |info| hasAllocations(info.child),
        .@"struct" => |info| blk: {
            for (info.field_types) |Field| {
                if (hasAllocations(Field)) break :blk true;
            }
            break :blk false;
        },
        .@"union" => |info| blk: {
            for (info.field_types) |Field| {
                if (hasAllocations(Field)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn UnsignedOf(comptime F: type) type {
    return switch (F) {
        f32 => u32,
        f64 => u64,
        else => comptime unreachable,
    };
}

fn wireTypeOf(comptime T: type, value: T) WireType {
    return switch (@typeInfo(T)) {
        .void => .void_val,
        .bool => .bool_val,
        .int => |info| intWireType(info.signedness, info.bits),
        .float => |info| if (info.bits == 32) .f32_val else .f64_val,
        .@"enum" => |info| wireTypeOf(info.tag_type, @backingInt(value)),
        .optional => |info| if (value) |child| wireTypeOf(info.child, child) else .null_val,
        .array => |info| if (info.child == u8) .bytes else .array,
        .pointer => |info| if (info.child == u8) .bytes else .array,
        .@"struct" => .struct_val,
        .@"union" => .union_val,
        else => comptime unreachable,
    };
}

fn intWireType(comptime signedness: std.lang.Signedness, comptime bits: u16) WireType {
    return switch (signedness) {
        .unsigned => switch (bits) {
            8 => .u8_val,
            16 => .u16_val,
            32 => .u32_val,
            64 => .u64_val,
            128 => .u128_val,
            else => comptime unreachable,
        },
        .signed => switch (bits) {
            8 => .i8_val,
            16 => .i16_val,
            32 => .i32_val,
            64 => .i64_val,
            128 => .i128_val,
            else => comptime unreachable,
        },
    };
}

fn payloadSize(comptime T: type, value: T) usize {
    return switch (@typeInfo(T)) {
        .void => 0,
        .bool => 1,
        .int => @sizeOf(T),
        .float => @sizeOf(T),
        .@"enum" => |info| @sizeOf(info.tag_type),
        .optional => |info| if (value) |child| payloadSize(info.child, child) else 0,
        .array => |info| {
            if (comptime info.child == u8) return 4 + info.len;
            var body: usize = 4;
            for (value) |elem| body += encodedSize(info.child, elem);
            return 4 + body;
        },
        .pointer => |info| {
            if (comptime info.child == u8) return 4 + value.len;
            var body: usize = 4;
            for (value) |elem| body += encodedSize(info.child, elem);
            return 4 + body;
        },
        .@"struct" => |info| {
            var body: usize = 2;
            inline for (info.field_names, info.field_types) |name, Field| {
                body += 1 + name.len + encodedSize(Field, @field(value, name));
            }
            return 4 + body;
        },
        .@"union" => {
            switch (value) {
                inline else => |payload, tag| {
                    const tag_name = @tagName(tag);
                    const Field = @FieldType(T, tag_name);
                    return 4 + 1 + tag_name.len + encodedSize(Field, payload);
                },
            }
        },
        else => comptime unreachable,
    };
}

const Writer = struct {
    bytes: []u8,
    offset: usize,

    fn writeInt(w: *Writer, comptime I: type, value: I) void {
        const size = @sizeOf(I);
        std.mem.writeInt(I, w.bytes[w.offset..][0..size], value, .little);
        w.offset += size;
    }

    fn writeBytes(w: *Writer, slice: []const u8) void {
        @memcpy(w.bytes[w.offset..][0..slice.len], slice);
        w.offset += slice.len;
    }

    fn writeValue(w: *Writer, comptime T: type, value: T) void {
        const wt = wireTypeOf(T, value);
        w.writeInt(u8, @backingInt(wt));
        w.writePayload(T, value);
    }

    fn writePayload(w: *Writer, comptime T: type, value: T) void {
        switch (@typeInfo(T)) {
            .void => {},
            .bool => w.writeInt(u8, @intFromBool(value)),
            .int => w.writeInt(T, value),
            .float => w.writeInt(UnsignedOf(T), @bitCast(value)),
            .@"enum" => |info| w.writeInt(info.tag_type, @backingInt(value)),
            .optional => |info| if (value) |child| w.writePayload(info.child, child),
            .array => |info| {
                if (comptime info.child == u8) {
                    w.writeInt(u32, info.len);
                    w.writeBytes(&value);
                } else {
                    const len_pos = w.offset;
                    w.offset += 4;
                    const body_start = w.offset;
                    w.writeInt(u32, info.len);
                    for (value) |elem| w.writeValue(info.child, elem);
                    std.mem.writeInt(
                        u32,
                        w.bytes[len_pos..][0..4],
                        @intCast(w.offset - body_start),
                        .little,
                    );
                }
            },
            .pointer => |info| {
                assert(value.len <= slice_length_max);
                if (comptime info.child == u8) {
                    w.writeInt(u32, @intCast(value.len));
                    w.writeBytes(value);
                } else {
                    const len_pos = w.offset;
                    w.offset += 4;
                    const body_start = w.offset;
                    w.writeInt(u32, @intCast(value.len));
                    for (value) |elem| w.writeValue(info.child, elem);
                    std.mem.writeInt(
                        u32,
                        w.bytes[len_pos..][0..4],
                        @intCast(w.offset - body_start),
                        .little,
                    );
                }
            },
            .@"struct" => |info| {
                const len_pos = w.offset;
                w.offset += 4;
                const body_start = w.offset;
                w.writeInt(u16, @intCast(info.field_names.len));
                inline for (info.field_names, info.field_types) |name, Field| {
                    w.writeInt(u8, @intCast(name.len));
                    w.writeBytes(name);
                    w.writeValue(Field, @field(value, name));
                }
                std.mem.writeInt(
                    u32,
                    w.bytes[len_pos..][0..4],
                    @intCast(w.offset - body_start),
                    .little,
                );
            },
            .@"union" => {
                const len_pos = w.offset;
                w.offset += 4;
                const body_start = w.offset;
                switch (value) {
                    inline else => |payload, tag| {
                        const tag_name = @tagName(tag);
                        const Field = @FieldType(T, tag_name);
                        w.writeInt(u8, @intCast(tag_name.len));
                        w.writeBytes(tag_name);
                        w.writeValue(Field, payload);
                    },
                }
                std.mem.writeInt(
                    u32,
                    w.bytes[len_pos..][0..4],
                    @intCast(w.offset - body_start),
                    .little,
                );
            },
            else => comptime unreachable,
        }
    }
};

const Reader = struct {
    bytes: []const u8,
    offset: usize,

    fn readInt(r: *Reader, comptime I: type) DecodeError!I {
        const size = @sizeOf(I);
        const slice = try r.readSlice(size);
        return std.mem.readInt(I, slice[0..size], .little);
    }

    fn readSlice(r: *Reader, len: usize) DecodeError![]const u8 {
        if (len > r.bytes.len - r.offset) return error.EndOfStream;
        const result = r.bytes[r.offset..][0..len];
        r.offset += len;
        return result;
    }

    fn readWireType(r: *Reader) DecodeError!WireType {
        const raw = try r.readInt(u8);
        return std.enums.fromInt(WireType, raw) orelse error.InvalidWireType;
    }

    fn readValueBytes(r: *Reader, wt: WireType) DecodeError![]const u8 {
        const start = r.offset;
        try r.skipValue(wt);
        return r.bytes[start..r.offset];
    }

    fn skipValue(r: *Reader, wt: WireType) DecodeError!void {
        switch (wt) {
            .null_val, .void_val => {},
            .bool_val, .u8_val, .i8_val => _ = try r.readSlice(1),
            .u16_val, .i16_val => _ = try r.readSlice(2),
            .u32_val, .i32_val, .f32_val => _ = try r.readSlice(4),
            .u64_val, .i64_val, .f64_val => _ = try r.readSlice(8),
            .u128_val, .i128_val => _ = try r.readSlice(16),
            .bytes, .array, .struct_val, .union_val => {
                const len = try r.readInt(u32);
                _ = try r.readSlice(len);
            },
        }
    }
};

fn readStruct(
    comptime T: type,
    comptime rename: anytype,
    scratch: Allocator,
    reader: *Reader,
    base: ?T,
    mismatch: *bool,
) DecodeError!T {
    const info = @typeInfo(T).@"struct";
    const field_count = info.field_names.len;
    var result: T = undefined;
    var seen: [field_count]bool = @splat(false);

    if (base) |b| {
        result = b;
        seen = @splat(true);
    }

    const wire_count = try reader.readInt(u16);
    for (0..wire_count) |_| {
        const name_len = try reader.readInt(u8);
        const raw_name = try reader.readSlice(name_len);
        const wt = try reader.readWireType();
        const target_name = resolveRename(rename, raw_name);
        if (!std.mem.eql(u8, raw_name, target_name)) mismatch.* = true;

        var matched = false;
        inline for (info.field_names, info.field_types, 0..) |fname, Field, idx| {
            if (std.mem.eql(u8, target_name, fname)) {
                matched = true;
                const val_start = reader.offset;
                if (readValue(Field, .{}, wt, scratch, reader, mismatch)) |val| {
                    @field(result, fname) = val;
                    seen[idx] = true;
                } else |err| switch (err) {
                    error.TypeMismatch => {
                        reader.offset = val_start;
                        try reader.skipValue(wt);
                        mismatch.* = true;
                    },
                    else => return err,
                }
            }
        }
        if (!matched) {
            try reader.skipValue(wt);
            mismatch.* = true;
        }
    }

    if (reader.offset != reader.bytes.len) return error.TrailingBytes;

    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |fname, Field, attrs, idx| {
        if (!seen[idx]) {
            if (attrs.default_value_ptr) |default_ptr| {
                const typed: *const Field = @ptrCast(@alignCast(default_ptr));
                @field(result, fname) = typed.*;
                mismatch.* = true;
            } else {
                return error.MissingField;
            }
        }
    }
    return result;
}

fn resolveRename(comptime rename: anytype, raw_name: []const u8) []const u8 {
    const R = @TypeOf(rename);
    const info = @typeInfo(R).@"struct";
    inline for (info.field_names) |old_name| {
        if (std.mem.eql(u8, raw_name, old_name)) {
            return @tagName(@field(rename, old_name));
        }
    }
    return raw_name;
}

fn readValue(
    comptime T: type,
    comptime rename: anytype,
    wt: WireType,
    scratch: Allocator,
    reader: *Reader,
    mismatch: *bool,
) DecodeError!T {
    switch (@typeInfo(T)) {
        .void => {
            if (wt != .void_val) return error.TypeMismatch;
            return {};
        },
        .bool => {
            if (wt != .bool_val) return error.TypeMismatch;
            return switch (try reader.readInt(u8)) {
                0 => false,
                1 => true,
                else => error.InvalidBool,
            };
        },
        .int => return readIntCoerced(T, wt, reader),
        .float => return readFloatCoerced(T, wt, reader),
        .@"enum" => |info| {
            const raw = try readIntCoerced(info.tag_type, wt, reader);
            if (comptime info.mode == .exhaustive) {
                return std.enums.fromInt(T, raw) orelse error.InvalidEnum;
            }
            return @fromBackingInt(raw);
        },
        .optional => |info| {
            if (wt == .null_val) return null;
            return try readValue(info.child, rename, wt, scratch, reader, mismatch);
        },
        .array => |info| {
            if (comptime info.child == u8) {
                if (wt != .bytes) return error.TypeMismatch;
                const len = try reader.readInt(u32);
                if (len != info.len) return error.TypeMismatch;
                const slice = try reader.readSlice(len);
                return slice[0..info.len].*;
            }
            if (wt != .array) return error.TypeMismatch;
            const body_len = try reader.readInt(u32);
            const body = try reader.readSlice(body_len);
            var sub: Reader = .{ .bytes = body, .offset = 0 };
            const count = try sub.readInt(u32);
            if (count != info.len) return error.TypeMismatch;
            var result: T = undefined;
            for (0..info.len) |i| {
                const elem_wt = try sub.readWireType();
                result[i] = try readValue(info.child, .{}, elem_wt, scratch, &sub, mismatch);
            }
            if (sub.offset != sub.bytes.len) return error.TrailingBytes;
            return result;
        },
        .pointer => |info| {
            if (comptime info.child == u8) {
                if (wt != .bytes) return error.TypeMismatch;
                const len = try reader.readInt(u32);
                if (len > slice_length_max) return error.LengthTooLarge;
                return try reader.readSlice(len);
            }
            if (wt != .array) return error.TypeMismatch;
            const body_len = try reader.readInt(u32);
            const body = try reader.readSlice(body_len);
            var sub: Reader = .{ .bytes = body, .offset = 0 };
            const count = try sub.readInt(u32);
            if (count > slice_length_max or count > body.len) return error.LengthTooLarge;
            if (count == 0) {
                if (sub.offset != sub.bytes.len) return error.TrailingBytes;
                return &.{};
            }
            const items = try scratch.alloc(info.child, count);
            for (0..count) |i| {
                const elem_wt = try sub.readWireType();
                items[i] = try readValue(info.child, .{}, elem_wt, scratch, &sub, mismatch);
            }
            if (sub.offset != sub.bytes.len) return error.TrailingBytes;
            return items;
        },
        .@"struct" => {
            if (wt != .struct_val) return error.TypeMismatch;
            const body_len = try reader.readInt(u32);
            const body = try reader.readSlice(body_len);
            var sub: Reader = .{ .bytes = body, .offset = 0 };
            return try readStruct(T, rename, scratch, &sub, null, mismatch);
        },
        .@"union" => |info| {
            if (wt != .union_val) return error.TypeMismatch;
            const body_len = try reader.readInt(u32);
            const body = try reader.readSlice(body_len);
            var sub: Reader = .{ .bytes = body, .offset = 0 };
            const tag_len = try sub.readInt(u8);
            const tag_name = try sub.readSlice(tag_len);
            const payload_wt = try sub.readWireType();
            inline for (info.field_names, info.field_types) |name, Field| {
                if (std.mem.eql(u8, tag_name, name)) {
                    const payload = try readValue(Field, .{}, payload_wt, scratch, &sub, mismatch);
                    if (sub.offset != sub.bytes.len) return error.TrailingBytes;
                    return @unionInit(T, name, payload);
                }
            }
            return error.InvalidUnion;
        },
        else => comptime unreachable,
    }
}

fn readIntCoerced(comptime I: type, wt: WireType, reader: *Reader) DecodeError!I {
    const info = @typeInfo(I).int;
    return switch (info.signedness) {
        .unsigned => switch (wt) {
            .u8_val => try reader.readInt(u8),
            .u16_val => std.math.cast(I, try reader.readInt(u16)) orelse error.TypeMismatch,
            .u32_val => std.math.cast(I, try reader.readInt(u32)) orelse error.TypeMismatch,
            .u64_val => std.math.cast(I, try reader.readInt(u64)) orelse error.TypeMismatch,
            .u128_val => std.math.cast(I, try reader.readInt(u128)) orelse error.TypeMismatch,
            else => error.TypeMismatch,
        },
        .signed => switch (wt) {
            .i8_val => try reader.readInt(i8),
            .i16_val => std.math.cast(I, try reader.readInt(i16)) orelse error.TypeMismatch,
            .i32_val => std.math.cast(I, try reader.readInt(i32)) orelse error.TypeMismatch,
            .i64_val => std.math.cast(I, try reader.readInt(i64)) orelse error.TypeMismatch,
            .i128_val => std.math.cast(I, try reader.readInt(i128)) orelse error.TypeMismatch,
            else => error.TypeMismatch,
        },
    };
}

fn readFloatCoerced(comptime F: type, wt: WireType, reader: *Reader) DecodeError!F {
    return switch (wt) {
        .f32_val => blk: {
            const val: f32 = @bitCast(try reader.readInt(u32));
            break :blk if (F == f32) val else @as(f64, val);
        },
        .f64_val => blk: {
            if (F != f64) return error.TypeMismatch;
            break :blk @bitCast(try reader.readInt(u64));
        },
        else => error.TypeMismatch,
    };
}

const Bump = struct {
    buffer: []u8,
    offset: usize = 0,

    fn alloc(bump: *Bump, comptime Child: type, length: usize) []Child {
        if (length == 0) return &.{};
        const aligned = std.mem.alignForward(usize, bump.offset, @alignOf(Child));
        const end = aligned + length * @sizeOf(Child);
        assert(end <= bump.buffer.len);
        bump.offset = end;
        const ptr: [*]Child = @ptrCast(@alignCast(bump.buffer[aligned..end].ptr));
        return ptr[0..length];
    }
};

fn cloneInto(comptime T: type, value: T, bump: *Bump) T {
    if (comptime !hasAllocations(T)) return value;
    switch (@typeInfo(T)) {
        .optional => |info| return if (value) |c| cloneInto(info.child, c, bump) else null,
        .array => |info| {
            var result: T = undefined;
            for (value, 0..) |elem, i| result[i] = cloneInto(info.child, elem, bump);
            return result;
        },
        .pointer => |info| {
            if (value.len == 0) return &.{};
            const dst = bump.alloc(info.child, value.len);
            if (comptime !hasAllocations(info.child)) {
                @memcpy(dst, value);
                return dst;
            }
            for (value, 0..) |elem, i| dst[i] = cloneInto(info.child, elem, bump);
            return dst;
        },
        .@"struct" => |info| {
            var result: T = undefined;
            inline for (info.field_names, info.field_types) |name, Field| {
                @field(result, name) = cloneInto(Field, @field(value, name), bump);
            }
            return result;
        },
        .@"union" => {
            switch (value) {
                inline else => |payload, tag| {
                    const Field = @FieldType(T, @tagName(tag));
                    return @unionInit(T, @tagName(tag), cloneInto(Field, payload, bump));
                },
            }
        },
        else => comptime unreachable,
    }
}

fn packedSize(comptime T: type, value: T, offset: *usize) void {
    if (comptime !hasAllocations(T)) return;
    switch (@typeInfo(T)) {
        .optional => |info| if (value) |c| packedSize(info.child, c, offset),
        .array => |info| for (value) |elem| packedSize(info.child, elem, offset),
        .pointer => |info| {
            if (value.len == 0) return;
            offset.* = std.mem.alignForward(usize, offset.*, @alignOf(info.child)) +
                value.len * @sizeOf(info.child);
            if (comptime hasAllocations(info.child)) {
                for (value) |elem| packedSize(info.child, elem, offset);
            }
        },
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types) |name, Field| {
                packedSize(Field, @field(value, name), offset);
            }
        },
        .@"union" => {
            switch (value) {
                inline else => |payload, tag| {
                    packedSize(@FieldType(T, @tagName(tag)), payload, offset);
                },
            }
        },
        else => comptime unreachable,
    }
}

fn firstSlicePtr(comptime T: type, value: T) ?[*]const u8 {
    if (comptime !hasAllocations(T)) return null;
    switch (@typeInfo(T)) {
        .optional => |info| return if (value) |c| firstSlicePtr(info.child, c) else null,
        .array => |info| {
            for (value) |elem| if (firstSlicePtr(info.child, elem)) |p| return p;
            return null;
        },
        .pointer => return if (value.len > 0) @ptrCast(value.ptr) else null,
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types) |name, Field| {
                if (firstSlicePtr(Field, @field(value, name))) |p| return p;
            }
            return null;
        },
        .@"union" => {
            switch (value) {
                inline else => |payload, tag| {
                    return firstSlicePtr(@FieldType(T, @tagName(tag)), payload);
                },
            }
        },
        else => comptime unreachable,
    }
}

fn maxSliceAlignBytes(comptime T: type) usize {
    return switch (@typeInfo(T)) {
        .optional => |info| maxSliceAlignBytes(info.child),
        .array => |info| maxSliceAlignBytes(info.child),
        .pointer => |info| @max(@alignOf(info.child), maxSliceAlignBytes(info.child)),
        .@"struct" => |info| blk: {
            var m: usize = 1;
            inline for (info.field_types) |Field| m = @max(m, maxSliceAlignBytes(Field));
            break :blk m;
        },
        .@"union" => |info| blk: {
            var m: usize = 1;
            inline for (info.field_types) |Field| m = @max(m, maxSliceAlignBytes(Field));
            break :blk m;
        },
        else => 1,
    };
}

fn maxSliceAlignment(comptime T: type) std.mem.Alignment {
    return comptime std.mem.Alignment.fromByteUnits(maxSliceAlignBytes(T));
}

const testing = std.testing;

test "tlv roundtrip with nested struct, slice, optional, and tagged union" {
    const Meta = union(enum) {
        none,
        note: []const u8,
        score: i32,
    };
    const User = struct {
        id: u64,
        slug: []const u8,
        tags: []const []const u8,
        bio: ?[]const u8 = null,
        meta: Meta = .none,
    };

    const original: User = .{
        .id = 42,
        .slug = "alice",
        .tags = &.{ "admin", "zig" },
        .bio = "hello",
        .meta = .{ .note = "vip" },
    };

    const bytes = try encodeAlloc(User, testing.allocator, original);
    defer testing.allocator.free(bytes);

    const decoded = try decode(User, testing.allocator, bytes);
    defer free(User, testing.allocator, decoded);

    try testing.expect(eql(User, original, decoded));
}

test "schema evolution: add default, drop field, reorder, widen int, rename, and migrate" {
    const OldUser = struct {
        id: u32,
        slug: []const u8,
        full_name: []const u8,
        removed_blob: []const u8,
    };
    const NewUser = struct {
        likes: u64 = 7,
        handle: []const u8,
        id: u64,
        first_name: []const u8 = "",
        last_name: []const u8 = "",
        bio: ?[]const u8 = null,
    };

    const migrate = struct {
        fn run(_: Allocator, doc: *NewUser, raw: RawDoc) void {
            if (raw.getString("full_name")) |full| {
                var it = std.mem.splitScalar(u8, full, ' ');
                doc.first_name = it.next() orelse "";
                doc.last_name = it.rest();
            }
        }
    }.run;

    const old_bytes = try encodeAlloc(OldUser, testing.allocator, .{
        .id = 9,
        .slug = "bob",
        .full_name = "Bob Smith",
        .removed_blob = "ignored",
    });
    defer testing.allocator.free(old_bytes);

    const res = try decodeWithEvolution(
        NewUser,
        .{ .slug = .handle },
        migrate,
        testing.allocator,
        old_bytes,
    );
    defer free(NewUser, testing.allocator, res.value);

    try testing.expect(res.migrated);
    try testing.expectEqual(@as(u64, 9), res.value.id);
    try testing.expectEqualStrings("bob", res.value.handle);
    try testing.expectEqual(@as(u64, 7), res.value.likes);
    try testing.expectEqualStrings("Bob", res.value.first_name);
    try testing.expectEqualStrings("Smith", res.value.last_name);
    try testing.expect(res.value.bio == null);
}

test "delta patch applies only changed fields" {
    const User = struct {
        id: u64,
        slug: []const u8,
        likes: u32 = 0,
    };
    const base = try clone(User, testing.allocator, .{ .id = 1, .slug = "alice", .likes = 5 });
    defer free(User, testing.allocator, base);

    const Patch = struct { likes: u32 };
    const patch_bytes = try encodeAlloc(Patch, testing.allocator, .{ .likes = 99 });
    defer testing.allocator.free(patch_bytes);

    const updated = try decodePatch(User, .{}, testing.allocator, base, patch_bytes);
    defer free(User, testing.allocator, updated);

    try testing.expectEqual(@as(u64, 1), updated.id);
    try testing.expectEqualStrings("alice", updated.slug);
    try testing.expectEqual(@as(u32, 99), updated.likes);
}
