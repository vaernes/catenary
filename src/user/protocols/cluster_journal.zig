const std = @import("std");

pub const CHECKPOINT_MAGIC: u64 = 0x434C_5354_4A52_4E4C; // "CLSTJRNL"
pub const CHECKPOINT_VERSION: u32 = 1;
pub const MAX_FENCED_RECORDS: usize = 8;
pub const MAX_AUDIT_RECORDS: usize = 6;

pub const ClusterFenceEntry = extern struct {
    node_id: u32 = 0,
    _pad: u32 = 0,
    epoch: u64 = 0,
};

pub const ClusterAuditRecord = extern struct {
    seq: u64 = 0,
    actor_id: u32 = 0,
    target_node_id: u32 = 0,
    revision: u64 = 0,
    action: u16 = 0,
    role: u8 = 0,
    status: u8 = 0,
    _pad: u32 = 0,
};

pub const ClusterCheckpoint = extern struct {
    magic: u64 = CHECKPOINT_MAGIC,
    version: u32 = CHECKPOINT_VERSION,
    checksum: u32 = 0,
    generation: u64 = 0,
    current_term: u64 = 0,
    fencing_epoch: u64 = 0,
    desired_revision: u64 = 0,
    observed_revision: u64 = 0,
    audit_next_seq: u64 = 1,
    voted_for: u32 = 0,
    commit_index: u32 = 0,
    key_epoch: u32 = 1,
    sw_committed_count: u32 = 0,
    cluster_initialized: u8 = 0,
    self_fenced: u8 = 0,
    fenced_count: u8 = 0,
    audit_count: u8 = 0,
    _pad: u32 = 0,
    fenced_nodes: [MAX_FENCED_RECORDS]ClusterFenceEntry = @splat(.{}),
    audit_tail: [MAX_AUDIT_RECORDS]ClusterAuditRecord = @splat(.{}),
};

comptime {
    if (@sizeOf(ClusterFenceEntry) != 16) @compileError("ClusterFenceEntry must remain 16 bytes");
    if (@sizeOf(ClusterAuditRecord) != 32) @compileError("ClusterAuditRecord must remain 32 bytes");
    if (@sizeOf(ClusterCheckpoint) > 512) @compileError("ClusterCheckpoint must fit within a 512-byte sector");
}

pub fn computeChecksum(cp: *const ClusterCheckpoint) u32 {
    var copy = cp.*;
    copy.checksum = 0;
    var crc: u32 = 0xFFFF_FFFF;
    for (std.mem.asBytes(&copy)) |byte| {
        crc ^= byte;
        for (0..8) |_| {
            const mask = @as(u32, 0) -% (crc & 1);
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    return ~crc;
}

pub fn encodeToSector(cp: *const ClusterCheckpoint) [512]u8 {
    var sector: [512]u8 = @splat(0);
    var copy = cp.*;
    copy.magic = CHECKPOINT_MAGIC;
    copy.version = CHECKPOINT_VERSION;
    copy.checksum = 0;
    copy.checksum = computeChecksum(&copy);
    @memcpy(sector[0..@sizeOf(ClusterCheckpoint)], std.mem.asBytes(&copy));
    return sector;
}

pub fn decodeFromSector(bytes: []const u8) ?ClusterCheckpoint {
    if (bytes.len < 512) return null;
    var cp: ClusterCheckpoint = undefined;
    @memcpy(std.mem.asBytes(&cp), bytes[0..@sizeOf(ClusterCheckpoint)]);
    if (cp.magic != CHECKPOINT_MAGIC or cp.version != CHECKPOINT_VERSION or cp.generation == 0) {
        return null;
    }
    if (cp.fenced_count > MAX_FENCED_RECORDS or cp.audit_count > MAX_AUDIT_RECORDS) {
        return null;
    }
    if (cp.checksum != computeChecksum(&cp)) {
        return null;
    }
    for (bytes[@sizeOf(ClusterCheckpoint)..512]) |tail_byte| {
        if (tail_byte != 0) return null;
    }
    return cp;
}

pub fn selectNewestValid(slot_a: []const u8, slot_b: []const u8) ?ClusterCheckpoint {
    const a = decodeFromSector(slot_a);
    const b = decodeFromSector(slot_b);
    if (a) |va| {
        if (b) |vb| {
            return if (vb.generation > va.generation) vb else va;
        }
        return va;
    }
    return b;
}

test "cluster_journal: encode/decode round-trip, bit-flip rejection, and ping-pong recovery" {
    const t = std.testing;
    var cp1 = ClusterCheckpoint{
        .generation = 1,
        .current_term = 2,
        .fencing_epoch = 3,
        .desired_revision = 4,
        .observed_revision = 4,
        .audit_next_seq = 5,
        .voted_for = 1,
        .commit_index = 2,
        .key_epoch = 7,
        .sw_committed_count = 1,
        .cluster_initialized = 1,
        .fenced_count = 1,
        .audit_count = 1,
    };
    cp1.fenced_nodes[0] = .{ .node_id = 3, .epoch = 3 };
    cp1.audit_tail[0] = .{ .seq = 4, .actor_id = 100, .target_node_id = 1, .revision = 4, .action = 8, .role = 3, .status = 0 };

    const sec_a = encodeToSector(&cp1);
    const dec1 = decodeFromSector(&sec_a) orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(u64, 1), dec1.generation);
    try t.expectEqual(@as(u32, 7), dec1.key_epoch);
    try t.expectEqual(@as(u32, 3), dec1.fenced_nodes[0].node_id);

    // Generation 2 written to slot B
    var cp2 = cp1;
    cp2.generation = 2;
    cp2.key_epoch = 8;
    var sec_b = encodeToSector(&cp2);

    // Ping-pong picks newer generation 2
    const newest = selectNewestValid(&sec_a, &sec_b) orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(u64, 2), newest.generation);
    try t.expectEqual(@as(u32, 8), newest.key_epoch);

    // Bit-flip on slot B (simulating torn/corrupt write) falls back safely to intact slot A!
    sec_b[24] ^= 0x01;
    try t.expectEqual(@as(?ClusterCheckpoint, null), decodeFromSector(&sec_b));
    const fallback = selectNewestValid(&sec_a, &sec_b) orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(u64, 1), fallback.generation);
    try t.expectEqual(@as(u32, 7), fallback.key_epoch);
}
