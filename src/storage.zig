//! Storage backends: disk-backed FileStorage and fault-injecting MemoryStorage.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const wal_name = "wal.zdb";
const snapshot_name = "snapshot.zdb";
const snapshot_tmp_name = "snapshot.zdb.tmp";

pub fn assertValid(comptime Storage: type) void {
    comptime {
        const required = [_][]const u8{
            "readWal",
            "appendWal",
            "syncWal",
            "truncateWal",
            "readSnapshot",
            "writeSnapshot",
        };
        for (required) |method| {
            if (!@hasDecl(Storage, method)) {
                @compileError("zdb: storage " ++ @typeName(Storage) ++ " is missing `" ++ method ++ "`");
            }
        }
    }
}

pub const FileStorage = struct {
    io: Io,
    dir: Io.Dir,
    wal: Io.File,
    wal_size: u64,

    /// Opens or creates `sub_path` with an exclusive advisory lock on `wal.zdb`.
    pub fn open(io: Io, parent: Io.Dir, sub_path: []const u8) !FileStorage {
        try parent.createDirPath(io, sub_path);
        const dir = try parent.openDir(io, sub_path, .{ .iterate = true });
        errdefer dir.close(io);

        const wal = try dir.createFile(io, wal_name, .{
            .read = true,
            .truncate = false,
            .exclusive = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        });
        errdefer wal.close(io);

        dir.deleteFile(io, snapshot_tmp_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        try syncDirectory(io, dir);
        try syncDirectory(io, parent);

        const wal_size = try wal.length(io);
        return .{ .io = io, .dir = dir, .wal = wal, .wal_size = wal_size };
    }

    pub fn close(self: *FileStorage) void {
        self.wal.close(self.io);
        self.dir.close(self.io);
        self.* = undefined;
    }

    pub fn readWal(self: *FileStorage, gpa: Allocator) ![]u8 {
        self.wal_size = try self.wal.length(self.io);
        const buf = try gpa.alloc(u8, @intCast(self.wal_size));
        errdefer gpa.free(buf);
        const n = try self.wal.readPositionalAll(self.io, buf, 0);
        if (n != buf.len) return error.UnexpectedEndOfFile;
        return buf;
    }

    pub fn appendWal(self: *FileStorage, bytes: []const u8) !void {
        try self.wal.writePositionalAll(self.io, bytes, self.wal_size);
        self.wal_size += bytes.len;
    }

    pub fn syncWal(self: *FileStorage) !void {
        if (comptime builtin.target.os.tag == .linux) {
            try std.posix.fdatasync(self.wal.handle);
        } else {
            try self.wal.sync(self.io);
        }
    }

    pub fn truncateWal(self: *FileStorage, size: u64) !void {
        assert(size <= self.wal_size);
        try self.wal.setLength(self.io, size);
        try self.wal.sync(self.io);
        self.wal_size = size;
    }

    pub fn readSnapshot(self: *FileStorage, gpa: Allocator) !?[]u8 {
        return self.dir.readFileAlloc(self.io, snapshot_name, gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }

    pub fn writeSnapshot(self: *FileStorage, bytes: []const u8) !void {
        const io = self.io;
        {
            const file = try self.dir.createFile(io, snapshot_tmp_name, .{
                .read = false,
                .truncate = true,
                .exclusive = false,
            });
            defer file.close(io);
            try file.writePositionalAll(io, bytes, 0);
            try file.sync(io);
        }
        try Io.Dir.rename(self.dir, snapshot_tmp_name, self.dir, snapshot_name, io);
        try syncDirectory(io, self.dir);
    }

    /// Streams snapshot bytes through a fixed buffer directly into `snapshot.zdb.tmp`,
    /// then syncs and atomically renames over `snapshot.zdb`.
    pub fn writeSnapshotStream(
        self: *FileStorage,
        context: anytype,
        comptime write_fn: anytype,
    ) !void {
        const io = self.io;
        {
            const file = try self.dir.createFile(io, snapshot_tmp_name, .{
                .read = false,
                .truncate = true,
                .exclusive = false,
            });
            defer file.close(io);
            var stream: SnapshotStream = .{ .io = io, .file = file };
            try write_fn(context, &stream);
            try stream.flush();
            try file.sync(io);
        }
        try Io.Dir.rename(self.dir, snapshot_tmp_name, self.dir, snapshot_name, io);
        try syncDirectory(io, self.dir);
    }

    pub const SnapshotStream = struct {
        io: Io,
        file: Io.File,
        file_offset: u64 = 0,
        buffered: usize = 0,
        buffer: [64 * 1024]u8 = undefined,

        pub fn writeAll(stream: *SnapshotStream, bytes: []const u8) !void {
            if (bytes.len <= stream.buffer.len) {
                if (stream.buffered + bytes.len > stream.buffer.len) {
                    try stream.flush();
                }
                @memcpy(stream.buffer[stream.buffered..][0..bytes.len], bytes);
                stream.buffered += bytes.len;
                return;
            }
            try stream.flush();
            try stream.file.writePositionalAll(stream.io, bytes, stream.file_offset);
            stream.file_offset += bytes.len;
        }

        pub fn flush(stream: *SnapshotStream) !void {
            if (stream.buffered == 0) return;
            try stream.file.writePositionalAll(
                stream.io,
                stream.buffer[0..stream.buffered],
                stream.file_offset,
            );
            stream.file_offset += stream.buffered;
            stream.buffered = 0;
        }
    };

    fn syncDirectory(io: Io, dir: Io.Dir) !void {
        const readable = try dir.openDir(io, ".", .{ .iterate = true });
        defer readable.close(io);
        const dir_file: Io.File = .{
            .handle = readable.handle,
            .flags = .{ .nonblocking = false },
        };
        try dir_file.sync(io);
    }
};

/// In-memory storage with optional fault and power-loss simulation for tests.
pub const MemoryStorage = struct {
    gpa: Allocator,
    wal_bytes: std.ArrayList(u8) = .empty,
    size_durable: usize = 0,
    snapshot: ?[]u8 = null,
    faults: Faults = .{},

    pub const Faults = struct {
        random: ?std.Random = null,
        append_failure_percent: u8 = 0,
        sync_failure_percent: u8 = 0,
        snapshot_failure_percent: u8 = 0,
    };

    pub fn init(gpa: Allocator, faults: Faults) MemoryStorage {
        assert(faults.append_failure_percent <= 100);
        assert(faults.sync_failure_percent <= 100);
        assert(faults.snapshot_failure_percent <= 100);
        return .{ .gpa = gpa, .faults = faults };
    }

    pub fn deinit(self: *MemoryStorage) void {
        self.wal_bytes.deinit(self.gpa);
        if (self.snapshot) |snap| self.gpa.free(snap);
        self.* = undefined;
    }

    pub fn readWal(self: *MemoryStorage, gpa: Allocator) ![]u8 {
        return gpa.dupe(u8, self.wal_bytes.items);
    }

    pub fn appendWal(self: *MemoryStorage, bytes: []const u8) !void {
        if (self.roll(self.faults.append_failure_percent)) {
            const random = self.faults.random.?;
            const written = random.uintLessThan(usize, bytes.len + 1);
            try self.wal_bytes.appendSlice(self.gpa, bytes[0..written]);
            return error.InputOutput;
        }
        try self.wal_bytes.appendSlice(self.gpa, bytes);
    }

    pub fn syncWal(self: *MemoryStorage) !void {
        if (self.roll(self.faults.sync_failure_percent)) return error.InputOutput;
        self.size_durable = self.wal_bytes.items.len;
    }

    pub fn truncateWal(self: *MemoryStorage, size: u64) !void {
        assert(size <= self.wal_bytes.items.len);
        if (self.roll(self.faults.sync_failure_percent)) return error.InputOutput;
        self.wal_bytes.shrinkRetainingCapacity(@intCast(size));
        self.size_durable = self.wal_bytes.items.len;
    }

    pub fn readSnapshot(self: *MemoryStorage, gpa: Allocator) !?[]u8 {
        const snap = self.snapshot orelse return null;
        return try gpa.dupe(u8, snap);
    }

    pub fn writeSnapshot(self: *MemoryStorage, bytes: []const u8) !void {
        if (self.roll(self.faults.snapshot_failure_percent)) {
            if (self.faults.random.?.boolean()) try self.installSnapshot(bytes);
            return error.InputOutput;
        }
        try self.installSnapshot(bytes);
    }

    /// Simulates power loss: keeps durable prefix plus a random suffix of unsynced bytes.
    pub fn crash(self: *MemoryStorage, random: std.Random) void {
        const total = self.wal_bytes.items.len;
        assert(self.size_durable <= total);
        const volatile_size = total - self.size_durable;
        const kept_volatile = random.uintAtMost(usize, volatile_size);
        const kept = self.size_durable + kept_volatile;
        self.wal_bytes.shrinkRetainingCapacity(kept);
        if (kept_volatile > 0 and random.boolean()) {
            const idx = self.size_durable + random.uintLessThan(usize, kept_volatile);
            self.wal_bytes.items[idx] ^= random.intRangeAtMost(u8, 1, 255);
        }
        self.size_durable = kept;
    }

    /// Simulates out-of-order sector persistence in the unsynced WAL tail.
    /// Bit `i` of `sector_mask` keeps volatile sector `i` when set and zeroes it when clear.
    pub fn crashSectors(
        self: *MemoryStorage,
        sector_size: usize,
        sector_mask: u64,
        size_kept: usize,
    ) void {
        assert(sector_size > 0);
        assert(size_kept >= self.size_durable);
        assert(size_kept <= self.wal_bytes.items.len);

        self.wal_bytes.shrinkRetainingCapacity(size_kept);
        if (size_kept > self.size_durable) {
            const first_sector = self.size_durable / sector_size;
            const last_sector = (size_kept - 1) / sector_size;
            for (first_sector..last_sector + 1) |sector| {
                const bit = sector - first_sector;
                const persisted = bit < 64 and ((sector_mask >> @intCast(bit)) & 1) != 0;
                if (!persisted) {
                    const start = @max(self.size_durable, sector * sector_size);
                    const end = @min(size_kept, (sector + 1) * sector_size);
                    @memset(self.wal_bytes.items[start..end], 0);
                }
            }
        }
        self.size_durable = size_kept;
    }

    pub fn corruptDurable(self: *MemoryStorage, offset: usize) void {
        assert(offset < self.size_durable);
        self.wal_bytes.items[offset] ^= 0x01;
    }

    fn installSnapshot(self: *MemoryStorage, bytes: []const u8) !void {
        const copy = try self.gpa.dupe(u8, bytes);
        if (self.snapshot) |prev| self.gpa.free(prev);
        self.snapshot = copy;
    }

    fn roll(self: *MemoryStorage, percent: u8) bool {
        if (percent == 0) return false;
        const random = self.faults.random orelse return false;
        return random.uintLessThan(u8, 100) < percent;
    }
};

test {
    comptime assertValid(FileStorage);
    comptime assertValid(MemoryStorage);
}
