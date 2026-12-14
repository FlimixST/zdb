//! zdb: modular embedded document database for Zig.

pub const crc = @import("crc.zig");
pub const codec = @import("codec.zig");
pub const schema = @import("schema.zig");
pub const log = @import("log.zig");
pub const storage = @import("storage.zig");
pub const engine = @import("engine.zig");
pub const admin = @import("admin.zig");

pub const backend = struct {
    pub const epoch = @import("backend/epoch.zig");
    pub const btree = @import("backend/btree.zig");
    pub const MemBTree = @import("backend/mem_btree.zig");
};

pub const Table = schema.Table;
pub const Db = engine.Db;
pub const AdminSocket = admin.AdminSocket;
pub const DbConfig = engine.DbConfig;
pub const Options = engine.Options;
pub const RecoveryInfo = engine.RecoveryInfo;
pub const Concurrency = engine.Concurrency;
pub const Durability = engine.Durability;
pub const UnknownTablePolicy = engine.UnknownTablePolicy;
pub const RawDoc = codec.RawDoc;
pub const FileStorage = storage.FileStorage;
pub const MemoryStorage = storage.MemoryStorage;
pub const clone = codec.clone;
pub const free = codec.free;

test {
    _ = crc;
    _ = codec;
    _ = schema;
    _ = log;
    _ = storage;
    _ = backend.epoch;
    _ = backend.btree;
    _ = backend.MemBTree;
}
