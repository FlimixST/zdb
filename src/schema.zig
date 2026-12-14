//! Compile-time table schema descriptors and validation.

const std = @import("std");
const codec = @import("codec.zig");

/// Defines a typed table in a database schema struct.
///
/// Options struct fields (all optional):
/// - `pk`: enum literal naming the primary key field (defaults to `.id`).
/// - `unique`: tuple of enum literals for unique indexes (e.g. `.{ .slug }`).
/// - `index`: tuple of enum literals for non-unique indexes (e.g. `.{ .role }`).
/// - `rename`: struct mapping old field names to new enum literals (e.g. `.{ .old = .new }`).
/// - `alias`: optional old table name on disk (`?[]const u8`).
/// - `migrate`: optional `fn (Allocator, *T, codec.RawDoc) void` or `!void`.
pub fn Table(comptime T: type, comptime options: anytype) type {
    comptime {
        if (@typeInfo(T) != .@"struct") {
            @compileError("zdb: table document must be a struct: " ++ @typeName(T));
        }
        codec.assertSupported(T);
    }

    const Opts = @TypeOf(options);
    const pk_field_name: []const u8 = comptime blk: {
        if (@hasField(Opts, "pk")) {
            break :blk @tagName(@field(options, "pk"));
        }
        if (@hasField(T, "id")) break :blk "id";
        @compileError("zdb: document " ++ @typeName(T) ++ " has no `id` field; specify `.pk`");
    };

    const unique_names = comptime extractFieldNames(T, options, "unique");
    const index_names = comptime extractFieldNames(T, options, "index");
    const rename_map = comptime if (@hasField(Opts, "rename")) @field(options, "rename") else .{};
    const table_alias: ?[]const u8 = comptime if (@hasField(Opts, "alias"))
        @field(options, "alias")
    else
        null;
    const migrate_fn = comptime if (@hasField(Opts, "migrate")) @field(options, "migrate") else null;

    comptime {
        if (!@hasField(T, pk_field_name)) {
            @compileError("zdb: primary key `" ++ pk_field_name ++ "` is not in " ++ @typeName(T));
        }
        assertKeyType(@FieldType(T, pk_field_name));
        for (unique_names) |name| {
            assertKeyType(@FieldType(T, name));
            if (std.mem.eql(u8, name, pk_field_name)) {
                @compileError("zdb: primary key `" ++ name ++ "` is already unique");
            }
        }
        for (index_names) |name| {
            assertKeyType(@FieldType(T, name));
        }
        validateRename(T, rename_map);
    }

    return struct {
        pub const is_zdb_table = true;
        pub const Document = T;
        pub const Field = std.meta.FieldEnum(T);
        pub const pk_name = pk_field_name;
        pub const Pk = @FieldType(T, pk_field_name);
        pub const unique_fields: []const []const u8 = unique_names;
        pub const index_fields: []const []const u8 = index_names;
        pub const rename = rename_map;
        pub const alias = table_alias;
        pub const migrate = migrate_fn;

        pub fn pkOf(doc: *const T) Pk {
            return @field(doc, pk_name);
        }

        pub fn isUnique(comptime field: Field) bool {
            const name = @tagName(field);
            for (unique_fields) |u| if (std.mem.eql(u8, u, name)) return true;
            return false;
        }

        pub fn isIndexed(comptime field: Field) bool {
            const name = @tagName(field);
            for (index_fields) |idx| if (std.mem.eql(u8, idx, name)) return true;
            return false;
        }
    };
}

pub fn assertValidSchema(comptime Schema: type) void {
    comptime {
        if (@typeInfo(Schema) != .@"struct") {
            @compileError("zdb: schema must be a struct");
        }
        const info = @typeInfo(Schema).@"struct";
        if (info.field_names.len == 0) {
            @compileError("zdb: schema has no tables");
        }
        if (info.field_names.len > std.math.maxInt(u16)) {
            @compileError("zdb: schema has too many tables");
        }
        for (info.field_names, info.field_types) |name, TableType| {
            if (name.len > 255) {
                @compileError("zdb: table name exceeds 255 bytes: " ++ name);
            }
            if (!@hasDecl(TableType, "is_zdb_table")) {
                @compileError("zdb: schema field `" ++ name ++ "` must be zdb.Table(...)");
            }
        }
    }
}

/// Validates a partial patch struct against document `T` at comptime.
pub fn assertValidPatch(comptime T: type, comptime pk_name: []const u8, comptime Patch: type) void {
    comptime {
        if (@typeInfo(Patch) != .@"struct") {
            @compileError("zdb: patch must be a struct");
        }
        const info = @typeInfo(Patch).@"struct";
        for (info.field_names) |fname| {
            if (!@hasField(T, fname)) {
                @compileError("zdb: patch field `" ++ fname ++ "` is not in " ++ @typeName(T));
            }
            if (std.mem.eql(u8, fname, pk_name)) {
                @compileError("zdb: patch cannot modify primary key `" ++ pk_name ++ "`");
            }
        }
    }
}

fn extractFieldNames(
    comptime T: type,
    comptime options: anytype,
    comptime opt_name: []const u8,
) []const []const u8 {
    const Opts = @TypeOf(options);
    if (!@hasField(Opts, opt_name)) return &.{};
    const list = @field(options, opt_name);
    const L = @TypeOf(list);
    const info = @typeInfo(L).@"struct";
    var result: [info.field_names.len][]const u8 = undefined;
    for (info.field_names, 0..) |tuple_field, i| {
        const val = @field(list, tuple_field);
        const name: []const u8 = switch (@typeInfo(@TypeOf(val))) {
            .enum_literal, .@"enum" => @tagName(val),
            else => @compileError("zdb: index fields must be enum literals like `.slug`"),
        };
        if (!@hasField(T, name)) {
            @compileError("zdb: index field `" ++ name ++ "` is not in " ++ @typeName(T));
        }
        result[i] = name;
    }
    const final = result;
    return &final;
}

fn validateRename(comptime T: type, comptime rename: anytype) void {
    const R = @TypeOf(rename);
    const info = @typeInfo(R).@"struct";
    for (info.field_names) |old_name| {
        const target = @tagName(@field(rename, old_name));
        if (!@hasField(T, target)) {
            @compileError("zdb: rename target `" ++ target ++ "` is not in " ++ @typeName(T));
        }
    }
}

fn assertKeyType(comptime K: type) void {
    switch (@typeInfo(K)) {
        .bool, .int, .float, .@"enum" => {},
        .array => |info| assertKeyType(info.child),
        .pointer => |info| {
            if (info.size != .slice or !info.attrs.@"const" or info.child != u8) {
                @compileError("zdb: unsupported key type " ++ @typeName(K));
            }
        },
        .optional => |info| assertKeyType(info.child),
        else => @compileError("zdb: unsupported key type " ++ @typeName(K)),
    }
}

test "schema table metadata and validation" {
    const User = struct {
        id: u64,
        slug: []const u8,
        role: enum(u8) { member, admin } = .member,
    };
    const Users = Table(User, .{
        .unique = .{.slug},
        .index = .{.role},
        .rename = .{ .handle = .slug },
        .alias = "old_users",
    });

    try std.testing.expectEqualStrings("id", Users.pk_name);
    try std.testing.expect(Users.isUnique(.slug));
    try std.testing.expect(!Users.isUnique(.role));
    try std.testing.expect(Users.isIndexed(.role));
    try std.testing.expectEqualStrings("old_users", Users.alias.?);
}
