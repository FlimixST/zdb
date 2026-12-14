const std = @import("std");
const builtin = @import("builtin");

const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const Hasher = struct {
    state: State,

    const use_x86_sse42 = builtin.target.cpu.arch == .x86_64 and
        std.Target.x86.featureSetHas(builtin.target.cpu.features, .sse4_2);
    const use_aarch64_crc = builtin.target.cpu.arch == .aarch64 and
        std.Target.aarch64.featureSetHas(builtin.target.cpu.features, .crc);

    const State = if (use_x86_sse42 or use_aarch64_crc) u32 else Crc32c;

    pub fn init() Hasher {
        if (comptime use_x86_sse42 or use_aarch64_crc) {
            return .{ .state = 0xffff_ffff };
        }
        return .{ .state = Crc32c.init() };
    }

    pub fn update(hasher: *Hasher, bytes: []const u8) void {
        if (comptime use_x86_sse42) {
            hasher.state = x86Sse42Update(hasher.state, bytes);
        } else if (comptime use_aarch64_crc) {
            hasher.state = aarch64Update(hasher.state, bytes);
        } else {
            hasher.state.update(bytes);
        }
    }

    pub fn final(hasher: *const Hasher) u32 {
        if (comptime use_x86_sse42 or use_aarch64_crc) {
            return ~hasher.state;
        }
        return hasher.state.final();
    }
};

pub fn checksum(bytes: []const u8) u32 {
    var hasher: Hasher = .init();
    hasher.update(bytes);
    return hasher.final();
}

fn softwareChecksum(bytes: []const u8) u32 {
    var hasher = Crc32c.init();
    hasher.update(bytes);
    return hasher.final();
}

fn x86Sse42Update(initial: u32, bytes: []const u8) u32 {
    var crc: u64 = initial;
    var index: usize = 0;

    while (index + 8 <= bytes.len) : (index += 8) {
        const chunk = std.mem.readInt(u64, bytes[index..][0..8], .little);
        crc = asm ("crc32q %[chunk], %[crc]"
            : [crc] "=r" (-> u64),
            : [crc_in] "0" (crc),
              [chunk] "r" (chunk),
        );
    }

    var crc32: u32 = @truncate(crc);
    while (index < bytes.len) : (index += 1) {
        const byte = bytes[index];
        crc32 = asm ("crc32b %[byte], %[crc]"
            : [crc] "=r" (-> u32),
            : [crc_in] "0" (crc32),
              [byte] "r" (byte),
        );
    }

    return crc32;
}

fn aarch64Update(initial: u32, bytes: []const u8) u32 {
    var crc: u32 = initial;
    var index: usize = 0;

    while (index + 8 <= bytes.len) : (index += 8) {
        const chunk = std.mem.readInt(u64, bytes[index..][0..8], .little);
        crc = asm ("crc32cx %w[crc], %w[crc], %x[chunk]"
            : [crc] "=r" (-> u32),
            : [crc_in] "0" (crc),
              [chunk] "r" (chunk),
        );
    }

    while (index < bytes.len) : (index += 1) {
        const byte: u32 = bytes[index];
        crc = asm ("crc32cb %w[crc], %w[crc], %w[byte]"
            : [crc] "=r" (-> u32),
            : [crc_in] "0" (crc),
              [byte] "r" (byte),
        );
    }

    return crc;
}

test "crc32c matches software reference across lengths and chunks" {
    var buffer: [512]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(0xc3c32c);
    prng.random().bytes(&buffer);

    for (0..buffer.len + 1) |length| {
        const slice = buffer[0..length];
        try std.testing.expectEqual(softwareChecksum(slice), checksum(slice));
    }

    var streamed: Hasher = .init();
    var offset: usize = 0;
    const steps = [_]usize{ 1, 3, 7, 8, 13, 31, 64 };
    var step_index: usize = 0;
    while (offset < buffer.len) {
        const step = @min(steps[step_index % steps.len], buffer.len - offset);
        streamed.update(buffer[offset .. offset + step]);
        offset += step;
        step_index += 1;
    }
    try std.testing.expectEqual(softwareChecksum(&buffer), streamed.final());
}
