//! Unified CRC32C-checksummed framing for WAL batches and snapshot streams.
//!
//! Frame layout (24-byte header + body, little-endian):
//!   0  u32 checksum   crc32c of bytes 4..24 + body
//!   4  u32 magic      "ZDB2"
//!   8  u64 sequence   1-based monotonic sequence
//!  16  u32 body_size
//!  20  u16 op         put / patch / delete / snap_header / snap_end
//!  22  u8  flags      bit 0: batch_end, bit 1: batch_start
//!  23  u8  reserved   0

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const crc = @import("crc.zig");
const codec = @import("codec.zig");

pub const header_size: usize = 24;
pub const magic: u32 = 0x3242_445a; // "ZDB2"
pub const body_size_max: u32 = codec.body_size_max + 512;

const retain_bytes_max: usize = 256 * 1024;
const retain_offsets_max: usize = 4096;

pub const Op = enum(u16) {
    put = 1,
    patch = 2,
    delete = 3,
    snap_header = 4,
    snap_end = 5,
};

pub const Flags = packed struct(u8) {
    batch_end: bool = false,
    batch_start: bool = false,
    reserved: u6 = 0,
};

pub const Frame = struct {
    sequence: u64,
    op: Op,
    flags: Flags,
    body: []const u8,
};

pub const Mutation = struct {
    op: Op,
    table: []const u8,
    payload: []const u8,
};

pub const ReserveError = error{ RecordTooLarge, BatchTooLarge, SequenceExhausted } || Allocator.Error;
pub const RecoverError = error{ Corrupted, SequenceGap } || Allocator.Error;

comptime {
    assert(header_size == 24);
    assert(@bitSizeOf(Flags) == 8);
}

pub fn parseMutation(frame: Frame) error{Corrupted}!Mutation {
    if (frame.body.len == 0) return error.Corrupted;
    const name_len = frame.body[0];
    const prefix = 1 + @as(usize, name_len);
    if (prefix > frame.body.len) return error.Corrupted;
    return .{
        .op = frame.op,
        .table = frame.body[1..prefix],
        .payload = frame.body[prefix..],
    };
}

/// Encodes a single standalone frame into `out`, returning the slice written.
pub fn writeFrame(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    sequence: u64,
    op: Op,
    flags: Flags,
    body: []const u8,
) Allocator.Error!void {
    assert(body.len <= body_size_max);
    const offset = out.items.len;
    try out.ensureUnusedCapacity(gpa, header_size + body.len);
    out.items.len += header_size + body.len;
    const slice = out.items[offset .. offset + header_size + body.len];
    writeHeader(slice[0..header_size], sequence, @intCast(body.len), op, flags);
    @memcpy(slice[header_size..], body);
    sealChecksum(slice);
}

/// Parses and validates all complete batches from a WAL byte buffer.
pub const WalScanner = struct {
    bytes: []const u8,
    offset: usize = 0,
    size_committed: u64 = 0,
    sequence_next: u64,

    pub fn init(bytes: []const u8, expected_first_sequence: u64) WalScanner {
        assert(expected_first_sequence >= 1);
        return .{ .bytes = bytes, .sequence_next = expected_first_sequence };
    }

    pub fn truncated(self: *const WalScanner) u64 {
        return self.bytes.len - self.size_committed;
    }

    /// Collects all committed frames into `frames`, rejecting mid-log corruption.
    pub fn scanAll(
        self: *WalScanner,
        gpa: Allocator,
        frames: *std.ArrayList(Frame),
    ) RecoverError!void {
        var pos: usize = 0;
        var expected_seq = self.sequence_next;

        while (pos < self.bytes.len) {
            const first = parseFrameAt(self.bytes, pos) orelse {
                // Corrupt bytes are only valid if no valid batch follows them.
                if (hasLaterValidFrame(self.bytes, pos + 1)) return error.Corrupted;
                break;
            };
            if (!first.flags.batch_start) {
                if (hasLaterValidFrame(self.bytes, pos + 1)) return error.Corrupted;
                break;
            }
            // Records older than the snapshot can remain if crash hit before truncate.
            if (first.sequence > expected_seq) return error.SequenceGap;

            const batch_start_len = frames.items.len;
            var batch_pos = pos;
            var cur_seq = first.sequence;
            var complete = false;

            while (batch_pos < self.bytes.len) {
                const frame = parseFrameAt(self.bytes, batch_pos) orelse break;
                if (batch_pos != pos and frame.flags.batch_start) break;
                if (frame.sequence != cur_seq) {
                    frames.items.len = batch_start_len;
                    return error.Corrupted;
                }
                try frames.append(gpa, frame);
                batch_pos += header_size + frame.body.len;
                cur_seq += 1;
                if (frame.flags.batch_end) {
                    complete = true;
                    break;
                }
            }

            if (!complete) {
                frames.items.len = batch_start_len;
                if (hasLaterValidFrame(self.bytes, pos + header_size)) return error.Corrupted;
                break;
            }

            pos = batch_pos;
            self.size_committed = pos;
            if (cur_seq > expected_seq) expected_seq = cur_seq;
        }

        self.offset = pos;
        self.sequence_next = expected_seq;
    }
};

/// Parses a framed snapshot buffer: snap_header + put records + snap_end.
pub const SnapshotReader = struct {
    bytes: []const u8,
    offset: usize = 0,
    sequence: u64 = 0,
    expected_records: u64 = 0,
    records_read: u64 = 0,
    finished: bool = false,

    pub fn init(bytes: []const u8) error{SnapshotCorrupted}!SnapshotReader {
        const hdr = parseFrameAt(bytes, 0) orelse return error.SnapshotCorrupted;
        if (hdr.op != .snap_header or hdr.body.len != 8) return error.SnapshotCorrupted;
        const seq = std.mem.readInt(u64, hdr.body[0..8], .little);
        if (seq == std.math.maxInt(u64)) return error.SnapshotCorrupted;
        return .{
            .bytes = bytes,
            .offset = header_size + hdr.body.len,
            .sequence = seq,
        };
    }

    pub fn next(self: *SnapshotReader) error{SnapshotCorrupted}!?Mutation {
        if (self.finished) return null;
        if (self.offset >= self.bytes.len) return error.SnapshotCorrupted;

        const frame = parseFrameAt(self.bytes, self.offset) orelse return error.SnapshotCorrupted;
        self.offset += header_size + frame.body.len;

        if (frame.op == .snap_end) {
            if (frame.body.len != 8 or self.offset != self.bytes.len) {
                return error.SnapshotCorrupted;
            }
            const total = std.mem.readInt(u64, frame.body[0..8], .little);
            if (total != self.records_read) return error.SnapshotCorrupted;
            self.expected_records = total;
            self.finished = true;
            return null;
        }

        if (frame.op != .put) return error.SnapshotCorrupted;
        const mutation = parseMutation(frame) catch return error.SnapshotCorrupted;
        self.records_read += 1;
        return mutation;
    }
};

/// Reusable WAL batch builder with single append + optional sync.
pub const BatchWriter = struct {
    sequence_next: u64,
    log_size: u64,
    buffer: std.ArrayList(u8) = .empty,
    offsets: std.ArrayList(u32) = .empty,

    pub fn init(sequence_next: u64, log_size: u64) BatchWriter {
        assert(sequence_next >= 1);
        return .{ .sequence_next = sequence_next, .log_size = log_size };
    }

    pub fn deinit(self: *BatchWriter, gpa: Allocator) void {
        self.buffer.deinit(gpa);
        self.offsets.deinit(gpa);
        self.* = undefined;
    }

    pub fn count(self: *const BatchWriter) usize {
        return self.offsets.items.len;
    }

    pub fn reserve(
        self: *BatchWriter,
        gpa: Allocator,
        table: []const u8,
        op: Op,
        payload_size: u32,
    ) ReserveError![]u8 {
        assert(table.len <= 255);
        if (self.offsets.items.len >= std.math.maxInt(u64) - self.sequence_next) {
            return error.SequenceExhausted;
        }
        const prefix: u32 = @intCast(1 + table.len);
        const body_size = prefix + payload_size;
        if (body_size > body_size_max) return error.RecordTooLarge;

        const offset = self.buffer.items.len;
        const record_size = header_size + body_size;
        if (record_size > std.math.maxInt(u32) - offset) return error.BatchTooLarge;

        try self.offsets.ensureUnusedCapacity(gpa, 1);
        try self.buffer.ensureUnusedCapacity(gpa, record_size);
        self.offsets.appendAssumeCapacity(@intCast(offset));
        self.buffer.items.len += record_size;

        const is_first = self.offsets.items.len == 1;
        const seq = self.sequence_next + self.offsets.items.len - 1;
        const slice = self.buffer.items[offset .. offset + record_size];
        writeHeader(slice[0..header_size], seq, body_size, op, .{ .batch_start = is_first });
        slice[header_size] = @intCast(table.len);
        @memcpy(slice[header_size + 1 .. header_size + prefix], table);
        return slice[header_size + prefix ..];
    }

    /// Seals CRC32C checksums on all staged records and returns the batch bytes.
    pub fn seal(self: *BatchWriter) []const u8 {
        const offsets = self.offsets.items;
        assert(offsets.len > 0);
        const last_offset = offsets[offsets.len - 1];
        const last_flags: Flags = .{
            .batch_end = true,
            .batch_start = offsets.len == 1,
        };
        self.buffer.items[last_offset + 22] = @bitCast(last_flags);
        for (offsets) |off| {
            const body_size = std.mem.readInt(u32, self.buffer.items[off + 16 ..][0..4], .little);
            sealChecksum(self.buffer.items[off .. off + header_size + body_size]);
        }
        return self.buffer.items;
    }

    pub fn markCommitted(self: *BatchWriter, gpa: Allocator) void {
        self.sequence_next += self.offsets.items.len;
        self.log_size += self.buffer.items.len;
        self.discard(gpa);
    }

    pub fn discard(self: *BatchWriter, gpa: Allocator) void {
        if (self.buffer.capacity > retain_bytes_max) {
            self.buffer.clearAndFree(gpa);
        } else {
            self.buffer.clearRetainingCapacity();
        }
        if (self.offsets.capacity > retain_offsets_max) {
            self.offsets.clearAndFree(gpa);
        } else {
            self.offsets.clearRetainingCapacity();
        }
    }
};

fn writeHeader(target: *[header_size]u8, seq: u64, body_size: u32, op: Op, flags: Flags) void {
    std.mem.writeInt(u32, target[0..4], 0, .little);
    std.mem.writeInt(u32, target[4..8], magic, .little);
    std.mem.writeInt(u64, target[8..16], seq, .little);
    std.mem.writeInt(u32, target[16..20], body_size, .little);
    std.mem.writeInt(u16, target[20..22], @backingInt(op), .little);
    target[22] = @bitCast(flags);
    target[23] = 0;
}

fn sealChecksum(frame_bytes: []u8) void {
    const sum = crc.checksum(frame_bytes[4..]);
    std.mem.writeInt(u32, frame_bytes[0..4], sum, .little);
}

fn parseFrameAt(bytes: []const u8, offset: usize) ?Frame {
    if (offset > bytes.len or bytes.len - offset < header_size) return null;
    const hdr = bytes[offset..][0..header_size];
    if (std.mem.readInt(u32, hdr[4..8], .little) != magic) return null;
    if (hdr[23] != 0) return null;

    const body_size = std.mem.readInt(u32, hdr[16..20], .little);
    if (body_size > body_size_max or body_size > bytes.len - offset - header_size) return null;

    const op = std.enums.fromInt(Op, std.mem.readInt(u16, hdr[20..22], .little)) orelse return null;
    const flags: Flags = @bitCast(hdr[22]);
    if (flags.reserved != 0) return null;

    const total = header_size + body_size;
    const stored_crc = std.mem.readInt(u32, hdr[0..4], .little);
    if (stored_crc != crc.checksum(bytes[offset + 4 .. offset + total])) return null;

    return .{
        .sequence = std.mem.readInt(u64, hdr[8..16], .little),
        .op = op,
        .flags = flags,
        .body = bytes[offset + header_size .. offset + total],
    };
}

fn hasLaterValidFrame(bytes: []const u8, start: usize) bool {
    var pos = start;
    while (pos + header_size <= bytes.len) : (pos += 1) {
        if (std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little) == magic) {
            if (parseFrameAt(bytes, pos) != null) return true;
        }
    }
    return false;
}

const testing = std.testing;

test "wal batch sealing, torn tail truncation, and mid-log corruption detection" {
    var writer: BatchWriter = .init(1, 0);
    defer writer.deinit(testing.allocator);

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(testing.allocator);

    // Batch 1: 2 records.
    const p1 = try writer.reserve(testing.allocator, "users", .put, 3);
    @memcpy(p1, "abc");
    const p2 = try writer.reserve(testing.allocator, "users", .patch, 2);
    @memcpy(p2, "xy");
    try raw.appendSlice(testing.allocator, writer.seal());
    writer.markCommitted(testing.allocator);

    const committed_len = raw.items.len;

    // Append a torn tail (half of a second batch).
    const p3 = try writer.reserve(testing.allocator, "users", .delete, 4);
    @memcpy(p3, "1234");
    const batch2 = writer.seal();
    try raw.appendSlice(testing.allocator, batch2[0 .. batch2.len - 3]);
    writer.discard(testing.allocator);

    var scanner: WalScanner = .init(raw.items, 1);
    var frames: std.ArrayList(Frame) = .empty;
    defer frames.deinit(testing.allocator);
    try scanner.scanAll(testing.allocator, &frames);

    try testing.expectEqual(@as(usize, 2), frames.items.len);
    try testing.expectEqual(@as(u64, committed_len), scanner.size_committed);
    try testing.expectEqual(@as(u64, batch2.len - 3), scanner.truncated());

    // Flip a bit in batch 1 followed by a valid batch 2 -> must return Corrupted.
    var corrupt: std.ArrayList(u8) = .empty;
    defer corrupt.deinit(testing.allocator);
    try corrupt.appendSlice(testing.allocator, raw.items[0..committed_len]);
    try corrupt.appendSlice(testing.allocator, batch2);
    corrupt.items[10] ^= 0x01;

    var bad_scanner: WalScanner = .init(corrupt.items, 1);
    frames.clearRetainingCapacity();
    try testing.expectError(error.Corrupted, bad_scanner.scanAll(testing.allocator, &frames));
}
