const std = @import("std");

/// Span-Weave Distributed Virtual Storage Engine (Phase 18)
///
/// Independently authored per PROJECT.md (storage plan):
/// - Three data-capable nodes in distinct failure domains (primary / replica / sentinel)
/// - Deterministic rotating role assignment via SHA-256 of canonical extent ID
/// - Monotonic non-wrapping group-wide extent generations (immutable CoW versions)
/// - Two independently flushed & verified full copies + 2-of-3 quorum metadata commit
/// - Canonical SHA-256 data checksums and descriptor audit hashes; sentinel receipts
/// - Single-writer fencing epochs, ordering barriers, and idempotent request outcomes
/// - Corruption detection & quarantine with fail-closed volume freeze
/// - Tension-directed repair with persisted every-8th oldest-first fairness turns
/// - Snapshot reference pinning & safe quorum-gated garbage collection
/// - Joint-consensus safe membership reconfiguration (learner -> joint -> finalize)
pub const MAGIC: u32 = 0x53575645; // 'SWVE'
pub const VERSION: u16 = 1;

pub const MAX_NODES: usize = 4; // 3 active voters + 1 optional learner
pub const MAX_VOLUMES: usize = 8;
pub const MAX_EXTENTS: usize = 64;
pub const MAX_PENDING_WRITES: usize = 16;
pub const MAX_REQUEST_OUTCOMES: usize = 32;
pub const MAX_SNAPSHOTS: usize = 16;
pub const MAX_EXTENTS_PER_VOLUME: usize = 16;
pub const FAIRNESS_INTERVAL: u64 = 8;

pub const ExtentRole = enum(u8) {
    primary = 0,
    replica = 1,
    sentinel = 2,
};

pub const ExtentState = enum(u8) {
    free = 0,
    staged = 1,
    committed_protected = 2,
    committed_degraded = 3,
    quarantined = 4,
    tombstoned = 5,
};

pub const MembershipPhase = enum(u8) {
    steady = 0,
    learner_catchup = 1,
    joint_consensus = 2,
};

pub const NodeDescriptor = struct {
    node_id: u32 = 0,
    domain_id: u32 = 0,
    online: bool = true,
    fenced: bool = false,
    capacity_bytes: u64 = 0,
    used_bytes: u64 = 0,
    highest_epoch: u64 = 0,
};

pub const RoleAssignment = struct {
    primary_node: u32 = 0,
    replica_node: u32 = 0,
    sentinel_node: u32 = 0,
    placement_epoch: u64 = 0,
};

pub const ReplicaReceipt = struct {
    request_id: u64 = 0,
    volume_id: u32 = 0,
    extent_id: u64 = 0,
    generation: u64 = 0,
    data_sha256: [32]u8 = @splat(0),
    node_id: u32 = 0,
    config_epoch: u64 = 0,
    placement_epoch: u64 = 0,
    writer_epoch: u64 = 0,
    flushed_and_verified: bool = false,
};

pub const SentinelReceipt = struct {
    volume_id: u32 = 0,
    extent_id: u64 = 0,
    generation: u64 = 0,
    audit_hash: [32]u8 = @splat(0),
    sentinel_node_id: u32 = 0,
    verified_primary: bool = false,
    verified_replica: bool = false,
};

pub const ExtentVersion = struct {
    volume_id: u32 = 0,
    extent_id: u64 = 0,
    generation: u64 = 0,
    byte_len: u64 = 0,
    data_sha256: [32]u8 = @splat(0),
    audit_hash: [32]u8 = @splat(0),
    primary_node: u32 = 0,
    replica_node: u32 = 0,
    sentinel_node: u32 = 0,
    placement_epoch: u64 = 0,
    config_epoch: u64 = 0,
    writer_epoch: u64 = 0,
    primary_verified: bool = false,
    replica_verified: bool = false,
    sentinel_audit_verified: bool = false,
    state: ExtentState = .free,
    ref_count: u32 = 0,
};

pub const LiveExtentMapping = struct {
    used: bool = false,
    extent_id: u64 = 0,
    extent_slot: u16 = 0,
};

pub const VolumeState = struct {
    active: bool = false,
    volume_id: u32 = 0,
    writer_node_id: u32 = 0,
    writer_epoch: u64 = 0,
    frozen: bool = false,
    mappings: [MAX_EXTENTS_PER_VOLUME]LiveExtentMapping = @splat(.{}),
};

pub const PendingWrite = struct {
    active: bool = false,
    request_id: u64 = 0,
    volume_id: u32 = 0,
    extent_id: u64 = 0,
    generation: u64 = 0,
    byte_len: u64 = 0,
    writer_node_id: u32 = 0,
    writer_epoch: u64 = 0,
    config_epoch: u64 = 0,
    placement: RoleAssignment = .{},
    data_sha256: [32]u8 = @splat(0),
    audit_hash: [32]u8 = @splat(0),
    primary_receipt_ok: bool = false,
    replica_receipt_ok: bool = false,
};

pub const RequestOutcome = struct {
    used: bool = false,
    request_id: u64 = 0,
    volume_id: u32 = 0,
    extent_id: u64 = 0,
    generation: u64 = 0,
    placement: RoleAssignment = .{},
    data_sha256: [32]u8 = @splat(0),
    audit_hash: [32]u8 = @splat(0),
};

pub const SnapshotRecord = struct {
    active: bool = false,
    snapshot_id: u64 = 0,
    volume_id: u32 = 0,
    pin_count: u8 = 0,
    pinned_slots: [MAX_EXTENTS_PER_VOLUME]u16 = @splat(0),
};

pub const PrepareResult = struct {
    reused: bool,
    generation: u64,
    placement: RoleAssignment,
    data_sha256: [32]u8,
    audit_hash: [32]u8,
};

pub const RepairCandidate = struct {
    extent_slot: usize,
    volume_id: u32,
    extent_id: u64,
    generation: u64,
    byte_len: u64,
    source_node: u32,
    dest_node: u32,
    source_tension: u64,
    is_fairness_turn: bool,
};

pub const HealthSummary = struct {
    protected_extents: u32 = 0,
    degraded_extents: u32 = 0,
    quarantined_extents: u32 = 0,
    frozen_volumes: u32 = 0,
    successful_repairs: u64 = 0,
    next_fairness_in: u64 = 0,
    tensions: [3]u64 = @splat(0),
};

pub const SpanWeaveError = error{
    InvalidProtectionGroup,
    NoQuorum,
    NoJointQuorum,
    VolumeNotFound,
    VolumeTableFull,
    VolumeFrozen,
    ExtentNotFound,
    ExtentTableFull,
    VolumeMappingFull,
    UnauthorizedWriter,
    StaleWriterEpoch,
    WriterEpochExhausted,
    GenerationExhausted,
    PlacementEpochExhausted,
    InsufficientEligibleReplicas,
    PendingQueueFull,
    PendingWriteNotFound,
    IdempotencyConflict,
    UnflushedReplica,
    ReceiptMismatch,
    FencedAtDataNode,
    UnauthorizedReplicaNode,
    InsufficientDurableCopies,
    UnresolvedEarlierWrite,
    UnauthorizedSentinel,
    AuditHashMismatch,
    NodeNotHoldingCopy,
    StaleRepairSequence,
    RepairSequenceExhausted,
    RepairTargetInvalid,
    SnapshotTableFull,
    SnapshotNotFound,
    InvalidMembershipTransition,
    InsufficientNewGroupCopies,
};

pub fn computeDataChecksum(data: []const u8) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(data);
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub fn computeAuditHash(
    group_id: u64,
    volume_id: u32,
    extent_id: u64,
    generation: u64,
    byte_len: u64,
    data_sha256: [32]u8,
    primary_node: u32,
    replica_node: u32,
    config_epoch: u64,
    placement_epoch: u64,
    writer_epoch: u64,
) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("SW-AUDIT-V1");
    var buf8: [8]u8 = undefined;
    var buf4: [4]u8 = undefined;

    std.mem.writeInt(u64, &buf8, group_id, .big);
    hasher.update(&buf8);
    std.mem.writeInt(u32, &buf4, volume_id, .big);
    hasher.update(&buf4);
    std.mem.writeInt(u64, &buf8, extent_id, .big);
    hasher.update(&buf8);
    std.mem.writeInt(u64, &buf8, generation, .big);
    hasher.update(&buf8);
    std.mem.writeInt(u64, &buf8, byte_len, .big);
    hasher.update(&buf8);
    hasher.update(&data_sha256);
    std.mem.writeInt(u32, &buf4, primary_node, .big);
    hasher.update(&buf4);
    std.mem.writeInt(u32, &buf4, replica_node, .big);
    hasher.update(&buf4);
    std.mem.writeInt(u64, &buf8, config_epoch, .big);
    hasher.update(&buf8);
    std.mem.writeInt(u64, &buf8, placement_epoch, .big);
    hasher.update(&buf8);
    std.mem.writeInt(u64, &buf8, writer_epoch, .big);
    hasher.update(&buf8);

    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

/// Deterministic role rotation per PROJECT.md (Span-Weave model):
/// Sort roster by stable node_id; compute SHA-256 of versioned canonical extent ID;
/// interpret as unsigned big-endian integer h; p = (h + placement_epoch) mod 3.
pub fn assignRoles(roster: [3]u32, extent_id: u64, placement_epoch: u64) RoleAssignment {
    var sorted = roster;
    if (sorted[0] > sorted[1]) {
        const tmp = sorted[0];
        sorted[0] = sorted[1];
        sorted[1] = tmp;
    }
    if (sorted[1] > sorted[2]) {
        const tmp = sorted[1];
        sorted[1] = sorted[2];
        sorted[2] = tmp;
    }
    if (sorted[0] > sorted[1]) {
        const tmp = sorted[0];
        sorted[0] = sorted[1];
        sorted[1] = tmp;
    }

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("SW-EXTENT-V1");
    var ext_be: [8]u8 = undefined;
    std.mem.writeInt(u64, &ext_be, extent_id, .big);
    hasher.update(&ext_be);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);

    const h = std.mem.readInt(u64, digest[0..8], .big);
    const p: usize = @intCast((@as(u128, h) + @as(u128, placement_epoch)) % 3);
    return .{
        .primary_node = sorted[p],
        .replica_node = sorted[(p + 1) % 3],
        .sentinel_node = sorted[(p + 2) % 3],
        .placement_epoch = placement_epoch,
    };
}

pub const SpanWeaveCluster = struct {
    group_id: u64 = 1,
    config_epoch: u64 = 1,
    next_generation: u64 = 1,
    global_writer_epoch: u64 = 0,
    successful_repairs: u64 = 0,

    nodes: [MAX_NODES]NodeDescriptor = @splat(.{}),
    has_learner: bool = false,
    replacing_slot: usize = 0,
    membership_phase: MembershipPhase = .steady,

    volumes: [MAX_VOLUMES]VolumeState = @splat(.{}),
    extents: [MAX_EXTENTS]ExtentVersion = @splat(.{}),
    pending: [MAX_PENDING_WRITES]PendingWrite = @splat(.{}),
    outcomes: [MAX_REQUEST_OUTCOMES]RequestOutcome = @splat(.{}),
    outcome_cursor: usize = 0,
    snapshots: [MAX_SNAPSHOTS]SnapshotRecord = @splat(.{}),

    pub fn init(group_id: u64, initial_nodes: [3]NodeDescriptor) SpanWeaveError!SpanWeaveCluster {
        // Validate 3 distinct non-zero node IDs and 3 distinct failure domains.
        for (0..3) |i| {
            if (initial_nodes[i].node_id == 0) return error.InvalidProtectionGroup;
            for (i + 1..3) |j| {
                if (initial_nodes[i].node_id == initial_nodes[j].node_id) return error.InvalidProtectionGroup;
                if (initial_nodes[i].domain_id == initial_nodes[j].domain_id) return error.InvalidProtectionGroup;
            }
        }
        var c = SpanWeaveCluster{
            .group_id = group_id,
        };
        c.nodes[0] = initial_nodes[0];
        c.nodes[1] = initial_nodes[1];
        c.nodes[2] = initial_nodes[2];
        return c;
    }

    pub fn activeRoster(self: *const SpanWeaveCluster) [3]u32 {
        return .{ self.nodes[0].node_id, self.nodes[1].node_id, self.nodes[2].node_id };
    }

    pub fn findNode(self: *SpanWeaveCluster, node_id: u32) ?*NodeDescriptor {
        const limit: usize = if (self.has_learner) MAX_NODES else 3;
        for (0..limit) |i| {
            if (self.nodes[i].node_id == node_id) return &self.nodes[i];
        }
        return null;
    }

    pub fn findNodeConst(self: *const SpanWeaveCluster, node_id: u32) ?*const NodeDescriptor {
        const limit: usize = if (self.has_learner) MAX_NODES else 3;
        for (0..limit) |i| {
            if (self.nodes[i].node_id == node_id) return &self.nodes[i];
        }
        return null;
    }

    fn findActiveNodeIndex(self: *const SpanWeaveCluster, node_id: u32) ?usize {
        for (0..3) |i| {
            if (self.nodes[i].node_id == node_id) return i;
        }
        return null;
    }

    fn findOrCreateVolume(self: *SpanWeaveCluster, volume_id: u32) SpanWeaveError!*VolumeState {
        if (volume_id == 0) return error.VolumeNotFound;
        for (&self.volumes) |*v| {
            if (v.active and v.volume_id == volume_id) return v;
        }
        for (&self.volumes) |*v| {
            if (!v.active) {
                v.* = .{ .active = true, .volume_id = volume_id };
                return v;
            }
        }
        return error.VolumeTableFull;
    }

    fn findVolume(self: *SpanWeaveCluster, volume_id: u32) ?*VolumeState {
        for (&self.volumes) |*v| {
            if (v.active and v.volume_id == volume_id) return v;
        }
        return null;
    }

    fn isNodeEligible(node: *const NodeDescriptor, required_bytes: u64) bool {
        if (!node.online or node.fenced) return false;
        if (required_bytes > node.capacity_bytes) return false;
        return node.used_bytes <= node.capacity_bytes - required_bytes;
    }

    pub fn selectEligiblePlacement(
        self: *const SpanWeaveCluster,
        extent_id: u64,
        start_epoch: u64,
        required_bytes: u64,
    ) SpanWeaveError!RoleAssignment {
        const roster = self.activeRoster();
        var offset: u64 = 0;
        while (offset < 3) : (offset += 1) {
            if (start_epoch > std.math.maxInt(u64) - offset) return error.PlacementEpochExhausted;
            const epoch = start_epoch + offset;
            const roles = assignRoles(roster, extent_id, epoch);
            const p = self.findNodeConst(roles.primary_node) orelse continue;
            const r = self.findNodeConst(roles.replica_node) orelse continue;
            if (p.domain_id == r.domain_id) continue;
            if (isNodeEligible(p, required_bytes) and isNodeEligible(r, required_bytes)) {
                return roles;
            }
        }
        return error.InsufficientEligibleReplicas;
    }

    /// Grant exclusive single-writer authority for a volume under quorum.
    pub fn grantWriter(
        self: *SpanWeaveCluster,
        volume_id: u32,
        writer_node_id: u32,
        has_quorum: bool,
    ) SpanWeaveError!u64 {
        if (!has_quorum) return error.NoQuorum;
        const writer_node = self.findNodeConst(writer_node_id) orelse return error.UnauthorizedWriter;
        if (writer_node.fenced or !writer_node.online) return error.UnauthorizedWriter;
        if (self.global_writer_epoch == std.math.maxInt(u64)) return error.WriterEpochExhausted;

        const vol = try self.findOrCreateVolume(volume_id);
        self.global_writer_epoch += 1;
        vol.writer_node_id = writer_node_id;
        vol.writer_epoch = self.global_writer_epoch;

        // Propagate observed fencing epoch to all online data nodes.
        const limit: usize = if (self.has_learner) MAX_NODES else 3;
        for (0..limit) |i| {
            if (self.nodes[i].online and self.nodes[i].highest_epoch < self.global_writer_epoch) {
                self.nodes[i].highest_epoch = self.global_writer_epoch;
            }
        }
        return vol.writer_epoch;
    }

    /// Phase 1 of distributed write: validate quorum, writer fence, deduplication,
    /// reserve monotonic generation, and stage without publishing.
    pub fn prepareWrite(
        self: *SpanWeaveCluster,
        req_id: u64,
        volume_id: u32,
        extent_id: u64,
        writer_node_id: u32,
        writer_epoch: u64,
        payload: []const u8,
        has_quorum: bool,
    ) SpanWeaveError!PrepareResult {
        if (!has_quorum) return error.NoQuorum;
        const vol = self.findVolume(volume_id) orelse return error.VolumeNotFound;
        if (vol.frozen) return error.VolumeFrozen;
        if (vol.writer_epoch != writer_epoch) return error.StaleWriterEpoch;
        if (vol.writer_node_id != writer_node_id) return error.UnauthorizedWriter;

        const data_sha = computeDataChecksum(payload);

        // Deduplicate against durable committed outcomes.
        for (&self.outcomes) |*o| {
            if (o.used and o.request_id == req_id) {
                if (o.volume_id == volume_id and o.extent_id == extent_id and std.mem.eql(u8, &o.data_sha256, &data_sha)) {
                    return .{
                        .reused = true,
                        .generation = o.generation,
                        .placement = o.placement,
                        .data_sha256 = o.data_sha256,
                        .audit_hash = o.audit_hash,
                    };
                }
                return error.IdempotencyConflict;
            }
        }

        // Deduplicate against currently pending writes.
        for (&self.pending) |*pw| {
            if (pw.active and pw.request_id == req_id) {
                if (pw.volume_id == volume_id and pw.extent_id == extent_id and std.mem.eql(u8, &pw.data_sha256, &data_sha)) {
                    return .{
                        .reused = true,
                        .generation = pw.generation,
                        .placement = pw.placement,
                        .data_sha256 = pw.data_sha256,
                        .audit_hash = pw.audit_hash,
                    };
                }
                return error.IdempotencyConflict;
            }
        }

        if (self.next_generation == std.math.maxInt(u64)) return error.GenerationExhausted;

        const placement = try self.selectEligiblePlacement(extent_id, 0, payload.len);

        var free_slot: ?*PendingWrite = null;
        for (&self.pending) |*pw| {
            if (!pw.active) {
                free_slot = pw;
                break;
            }
        }
        const pw = free_slot orelse return error.PendingQueueFull;

        const gen = self.next_generation;
        self.next_generation += 1;

        const audit_hash = computeAuditHash(
            self.group_id,
            volume_id,
            extent_id,
            gen,
            payload.len,
            data_sha,
            placement.primary_node,
            placement.replica_node,
            self.config_epoch,
            placement.placement_epoch,
            writer_epoch,
        );

        pw.* = .{
            .active = true,
            .request_id = req_id,
            .volume_id = volume_id,
            .extent_id = extent_id,
            .generation = gen,
            .byte_len = payload.len,
            .writer_node_id = writer_node_id,
            .writer_epoch = writer_epoch,
            .config_epoch = self.config_epoch,
            .placement = placement,
            .data_sha256 = data_sha,
            .audit_hash = audit_hash,
            .primary_receipt_ok = false,
            .replica_receipt_ok = false,
        };

        return .{
            .reused = false,
            .generation = gen,
            .placement = placement,
            .data_sha256 = data_sha,
            .audit_hash = audit_hash,
        };
    }

    /// Phase 2: record an independently flushed & verified replica receipt from a data node.
    pub fn recordReplicaReceipt(
        self: *SpanWeaveCluster,
        req_id: u64,
        receipt: ReplicaReceipt,
    ) SpanWeaveError!void {
        if (!receipt.flushed_and_verified) return error.UnflushedReplica;

        var target_pw: ?*PendingWrite = null;
        for (&self.pending) |*pw| {
            if (pw.active and pw.request_id == req_id) {
                target_pw = pw;
                break;
            }
        }
        const pw = target_pw orelse return error.PendingWriteNotFound;

        if (receipt.volume_id != pw.volume_id or
            receipt.extent_id != pw.extent_id or
            receipt.generation != pw.generation or
            receipt.placement_epoch != pw.placement.placement_epoch or
            receipt.config_epoch != pw.config_epoch or
            receipt.writer_epoch != pw.writer_epoch or
            !std.mem.eql(u8, &receipt.data_sha256, &pw.data_sha256))
        {
            return error.ReceiptMismatch;
        }

        const node = self.findNodeConst(receipt.node_id) orelse return error.UnauthorizedReplicaNode;
        if (!node.online or node.fenced) return error.UnauthorizedReplicaNode;
        if (node.highest_epoch > receipt.writer_epoch) return error.FencedAtDataNode;

        if (receipt.node_id == pw.placement.primary_node) {
            pw.primary_receipt_ok = true;
        } else if (receipt.node_id == pw.placement.replica_node) {
            pw.replica_receipt_ok = true;
        } else {
            return error.UnauthorizedReplicaNode;
        }
    }

    /// Phase 3 (linearization point): atomically commit mapping after BOTH durable
    /// receipts are present and metadata quorum + current writer fence are verified.
    pub fn commitWrite(
        self: *SpanWeaveCluster,
        req_id: u64,
        has_quorum: bool,
    ) SpanWeaveError!u64 {
        if (!has_quorum) return error.NoQuorum;

        var target_pw: ?*PendingWrite = null;
        for (&self.pending) |*pw| {
            if (pw.active and pw.request_id == req_id) {
                target_pw = pw;
                break;
            }
        }
        const pw = target_pw orelse return error.PendingWriteNotFound;

        if (!pw.primary_receipt_ok or !pw.replica_receipt_ok) return error.InsufficientDurableCopies;

        const vol = self.findVolume(pw.volume_id) orelse return error.VolumeNotFound;
        if (vol.frozen) return error.VolumeFrozen;
        if (vol.writer_epoch != pw.writer_epoch) return error.StaleWriterEpoch;
        if (vol.writer_node_id != pw.writer_node_id) return error.UnauthorizedWriter;

        // Verify both copy holders are still online and eligible at commit time.
        const p_node = self.findNode(pw.placement.primary_node) orelse return error.InsufficientDurableCopies;
        const r_node = self.findNode(pw.placement.replica_node) orelse return error.InsufficientDurableCopies;
        if (!isNodeEligible(p_node, pw.byte_len) or !isNodeEligible(r_node, pw.byte_len)) {
            return error.InsufficientDurableCopies;
        }

        // Allocate ExtentVersion slot.
        var ext_slot: ?usize = null;
        for (&self.extents, 0..) |*e, idx| {
            if (e.state == .free or e.state == .tombstoned) {
                ext_slot = idx;
                break;
            }
        }
        const slot = ext_slot orelse return error.ExtentTableFull;

        // Find or allocate volume mapping slot before mutating state.
        var map_idx: ?usize = null;
        for (&vol.mappings, 0..) |*m, idx| {
            if (m.used and m.extent_id == pw.extent_id) {
                map_idx = idx;
                break;
            }
        }
        if (map_idx == null) {
            for (&vol.mappings, 0..) |*m, idx| {
                if (!m.used) {
                    map_idx = idx;
                    break;
                }
            }
        }
        const m_slot = map_idx orelse return error.VolumeMappingFull;

        // Decrement ref_count on replaced live mapping if any.
        if (vol.mappings[m_slot].used) {
            const old_slot = vol.mappings[m_slot].extent_slot;
            if (self.extents[old_slot].ref_count > 0) {
                self.extents[old_slot].ref_count -= 1;
            }
        }

        self.extents[slot] = .{
            .volume_id = pw.volume_id,
            .extent_id = pw.extent_id,
            .generation = pw.generation,
            .byte_len = pw.byte_len,
            .data_sha256 = pw.data_sha256,
            .audit_hash = pw.audit_hash,
            .primary_node = pw.placement.primary_node,
            .replica_node = pw.placement.replica_node,
            .sentinel_node = pw.placement.sentinel_node,
            .placement_epoch = pw.placement.placement_epoch,
            .config_epoch = pw.config_epoch,
            .writer_epoch = pw.writer_epoch,
            .primary_verified = true,
            .replica_verified = true,
            .sentinel_audit_verified = false,
            .state = .committed_protected,
            .ref_count = 1,
        };

        vol.mappings[m_slot] = .{
            .used = true,
            .extent_id = pw.extent_id,
            .extent_slot = @intCast(slot),
        };

        p_node.used_bytes += pw.byte_len;
        r_node.used_bytes += pw.byte_len;

        self.outcomes[self.outcome_cursor] = .{
            .used = true,
            .request_id = pw.request_id,
            .volume_id = pw.volume_id,
            .extent_id = pw.extent_id,
            .generation = pw.generation,
            .placement = pw.placement,
            .data_sha256 = pw.data_sha256,
            .audit_hash = pw.audit_hash,
        };
        self.outcome_cursor = (self.outcome_cursor + 1) % MAX_REQUEST_OUTCOMES;

        const committed_gen = pw.generation;
        pw.active = false;
        return committed_gen;
    }

    /// Ordering barrier: fails if any earlier write for this volume is unresolved.
    pub fn flushBarrier(
        self: *SpanWeaveCluster,
        volume_id: u32,
        writer_node_id: u32,
        writer_epoch: u64,
        has_quorum: bool,
    ) SpanWeaveError!void {
        if (!has_quorum) return error.NoQuorum;
        const vol = self.findVolume(volume_id) orelse return error.VolumeNotFound;
        if (vol.frozen) return error.VolumeFrozen;
        if (vol.writer_epoch != writer_epoch) return error.StaleWriterEpoch;
        if (vol.writer_node_id != writer_node_id) return error.UnauthorizedWriter;

        for (&self.pending) |*pw| {
            if (pw.active and pw.volume_id == volume_id) {
                return error.UnresolvedEarlierWrite;
            }
        }
    }

    pub fn lookupExtent(self: *SpanWeaveCluster, extent_id: u64, generation: u64) ?*ExtentVersion {
        for (&self.extents) |*e| {
            if (e.state != .free and e.state != .tombstoned and e.extent_id == extent_id and e.generation == generation) {
                return e;
            }
        }
        return null;
    }

    /// Sentinel independent audit receipt. Never counts as a data copy.
    pub fn recordSentinelAudit(self: *SpanWeaveCluster, receipt: SentinelReceipt) SpanWeaveError!void {
        const ext = self.lookupExtent(receipt.extent_id, receipt.generation) orelse return error.ExtentNotFound;
        if (ext.volume_id != receipt.volume_id) return error.ExtentNotFound;
        if (ext.sentinel_node != receipt.sentinel_node_id) return error.UnauthorizedSentinel;
        if (!std.mem.eql(u8, &ext.audit_hash, &receipt.audit_hash)) return error.AuditHashMismatch;

        ext.sentinel_audit_verified = receipt.verified_primary and receipt.verified_replica;
    }

    fn updateExtentHealth(self: *SpanWeaveCluster, ext: *ExtentVersion) void {
        if (ext.state != .committed_protected and ext.state != .committed_degraded and ext.state != .quarantined) return;

        const p_ok = ext.primary_verified and blk: {
            const n = self.findNodeConst(ext.primary_node) orelse break :blk false;
            break :blk n.online and !n.fenced;
        };
        const r_ok = ext.replica_verified and blk: {
            const n = self.findNodeConst(ext.replica_node) orelse break :blk false;
            break :blk n.online and !n.fenced;
        };

        if (p_ok and r_ok) {
            ext.state = .committed_protected;
        } else if (p_ok or r_ok) {
            ext.state = .committed_degraded;
        } else {
            ext.state = .quarantined;
            if (ext.ref_count > 0) {
                if (self.findVolume(ext.volume_id)) |vol| {
                    vol.frozen = true;
                }
            }
        }
    }

    pub fn markNodeOffline(self: *SpanWeaveCluster, node_id: u32) void {
        const node = self.findNode(node_id) orelse return;
        node.online = false;
        for (&self.extents) |*e| {
            if (e.state == .committed_protected or e.state == .committed_degraded) {
                if (e.primary_node == node_id) e.primary_verified = false;
                if (e.replica_node == node_id) e.replica_verified = false;
                self.updateExtentHealth(e);
            }
        }
    }

    pub fn markNodeOnline(self: *SpanWeaveCluster, node_id: u32) void {
        const node = self.findNode(node_id) orelse return;
        node.online = true;
    }

    /// Quarantine a corrupt copy; degrades extent or freezes volume if last copy lost.
    pub fn reportCopyCorruption(
        self: *SpanWeaveCluster,
        extent_id: u64,
        generation: u64,
        corrupt_node_id: u32,
    ) SpanWeaveError!ExtentState {
        const ext = self.lookupExtent(extent_id, generation) orelse return error.ExtentNotFound;
        if (ext.primary_node == corrupt_node_id) {
            ext.primary_verified = false;
        } else if (ext.replica_node == corrupt_node_id) {
            ext.replica_verified = false;
        } else {
            return error.NodeNotHoldingCopy;
        }
        self.updateExtentHealth(ext);
        return ext.state;
    }

    fn survivingCopyNode(self: *const SpanWeaveCluster, ext: *const ExtentVersion) ?u32 {
        if (ext.state != .committed_degraded) return null;
        const p_ok = ext.primary_verified and blk: {
            const n = self.findNodeConst(ext.primary_node) orelse break :blk false;
            break :blk n.online and !n.fenced;
        };
        const r_ok = ext.replica_verified and blk: {
            const n = self.findNodeConst(ext.replica_node) orelse break :blk false;
            break :blk n.online and !n.fenced;
        };
        if (p_ok and !r_ok) return ext.primary_node;
        if (r_ok and !p_ok) return ext.replica_node;
        return null;
    }

    /// Tension of node `node_id` per PROJECT.md (tension-directed repair):
    /// Sum of stored bytes of committed, still-referenced extent generations having
    /// exactly one verified available full copy, and that copy is on `node_id`.
    /// Count each shared snapshot/clone object once, not once per reference.
    pub fn computeNodeTension(self: *const SpanWeaveCluster, node_id: u32) u64 {
        var total: u64 = 0;
        for (&self.extents) |*e| {
            if (e.ref_count == 0) continue;
            if (self.survivingCopyNode(e)) |src| {
                if (src == node_id) total += e.byte_len;
            }
        }
        return total;
    }

    fn pickRepairDestination(self: *const SpanWeaveCluster, source_node: u32, required_bytes: u64) ?u32 {
        const src = self.findNodeConst(source_node) orelse return null;
        var best_dest: ?u32 = null;
        const limit: usize = if (self.has_learner) MAX_NODES else 3;
        for (0..limit) |i| {
            const cand = &self.nodes[i];
            if (cand.node_id == 0 or cand.node_id == source_node) continue;
            if (cand.domain_id == src.domain_id) continue;
            if (!isNodeEligible(cand, required_bytes)) continue;
            if (best_dest == null or cand.node_id < best_dest.?) {
                best_dest = cand.node_id;
            }
        }
        return best_dest;
    }

    /// Deterministic tension-directed repair selection with every-8th oldest-first fairness turn.
    pub fn selectNextRepairCandidate(self: *const SpanWeaveCluster) ?RepairCandidate {
        const is_fairness = ((self.successful_repairs + 1) % FAIRNESS_INTERVAL) == 0;
        var best: ?RepairCandidate = null;

        for (&self.extents, 0..) |*e, slot| {
            if (e.ref_count == 0) continue;
            const src_node = self.survivingCopyNode(e) orelse continue;
            const dst_node = self.pickRepairDestination(src_node, e.byte_len) orelse continue;
            const tension = self.computeNodeTension(src_node);

            const cand = RepairCandidate{
                .extent_slot = slot,
                .volume_id = e.volume_id,
                .extent_id = e.extent_id,
                .generation = e.generation,
                .byte_len = e.byte_len,
                .source_node = src_node,
                .dest_node = dst_node,
                .source_tension = tension,
                .is_fairness_turn = is_fairness,
            };

            if (best == null) {
                best = cand;
            } else if (isBetterRepairCandidate(cand, best.?, is_fairness)) {
                best = cand;
            }
        }
        return best;
    }

    fn isBetterRepairCandidate(a: RepairCandidate, b: RepairCandidate, is_fairness: bool) bool {
        if (!is_fairness) {
            if (a.source_tension != b.source_tension) return a.source_tension > b.source_tension;
            if (a.byte_len != b.byte_len) return a.byte_len > b.byte_len;
        }
        if (a.generation != b.generation) return a.generation < b.generation;
        if (a.volume_id != b.volume_id) return a.volume_id < b.volume_id;
        if (a.extent_id != b.extent_id) return a.extent_id < b.extent_id;
        if (a.source_node != b.source_node) return a.source_node < b.source_node;
        return a.dest_node < b.dest_node;
    }

    /// Conditionally quorum-commit a verified repair copy, advancing placement_epoch
    /// and persisted successful_repairs sequence.
    pub fn commitRepair(
        self: *SpanWeaveCluster,
        candidate: RepairCandidate,
        dest_receipt: ReplicaReceipt,
        expected_repair_seq: u64,
        has_quorum: bool,
    ) SpanWeaveError!void {
        if (!has_quorum) return error.NoQuorum;
        if (expected_repair_seq != self.successful_repairs) return error.StaleRepairSequence;
        if (self.successful_repairs == std.math.maxInt(u64)) return error.RepairSequenceExhausted;
        if (!dest_receipt.flushed_and_verified) return error.UnflushedReplica;
        if (candidate.extent_slot >= MAX_EXTENTS) return error.ExtentNotFound;

        const ext = &self.extents[candidate.extent_slot];
        if (ext.state != .committed_degraded or ext.generation != candidate.generation or ext.extent_id != candidate.extent_id) {
            return error.RepairTargetInvalid;
        }
        if (dest_receipt.node_id != candidate.dest_node or
            dest_receipt.generation != ext.generation or
            dest_receipt.extent_id != ext.extent_id or
            !std.mem.eql(u8, &dest_receipt.data_sha256, &ext.data_sha256))
        {
            return error.ReceiptMismatch;
        }

        const surviving = self.survivingCopyNode(ext) orelse return error.RepairTargetInvalid;
        if (surviving != candidate.source_node) return error.RepairTargetInvalid;

        const src_node = self.findNodeConst(surviving) orelse return error.RepairTargetInvalid;
        const dst_node = self.findNode(candidate.dest_node) orelse return error.RepairTargetInvalid;
        if (dst_node.domain_id == src_node.domain_id) return error.RepairTargetInvalid;
        if (!isNodeEligible(dst_node, ext.byte_len)) return error.RepairTargetInvalid;
        if (ext.placement_epoch == std.math.maxInt(u64)) return error.PlacementEpochExhausted;

        // Replace the unavailable/corrupt slot with the newly flushed destination.
        if (ext.primary_node == surviving) {
            ext.replica_node = candidate.dest_node;
            ext.replica_verified = true;
        } else {
            ext.primary_node = candidate.dest_node;
            ext.primary_verified = true;
        }

        // Update sentinel to the remaining active voter if any.
        for (0..3) |i| {
            const nid = self.nodes[i].node_id;
            if (nid != ext.primary_node and nid != ext.replica_node) {
                ext.sentinel_node = nid;
                break;
            }
        }

        ext.placement_epoch += 1;
        ext.audit_hash = computeAuditHash(
            self.group_id,
            ext.volume_id,
            ext.extent_id,
            ext.generation,
            ext.byte_len,
            ext.data_sha256,
            ext.primary_node,
            ext.replica_node,
            self.config_epoch,
            ext.placement_epoch,
            ext.writer_epoch,
        );
        ext.sentinel_audit_verified = false;
        ext.state = .committed_protected;
        dst_node.used_bytes += ext.byte_len;
        self.successful_repairs += 1;
    }

    /// Quorum-commit an immutable snapshot pinning all current live extent generations.
    pub fn createSnapshot(
        self: *SpanWeaveCluster,
        volume_id: u32,
        snapshot_id: u64,
        has_quorum: bool,
    ) SpanWeaveError!void {
        if (!has_quorum) return error.NoQuorum;
        const vol = self.findVolume(volume_id) orelse return error.VolumeNotFound;
        for (&self.pending) |*pw| {
            if (pw.active and pw.volume_id == volume_id) return error.UnresolvedEarlierWrite;
        }

        var free_snap: ?*SnapshotRecord = null;
        for (&self.snapshots) |*s| {
            if (!s.active) {
                free_snap = s;
                break;
            }
        }
        const snap = free_snap orelse return error.SnapshotTableFull;
        snap.* = .{ .active = true, .snapshot_id = snapshot_id, .volume_id = volume_id };

        for (&vol.mappings) |*m| {
            if (m.used) {
                snap.pinned_slots[snap.pin_count] = m.extent_slot;
                snap.pin_count += 1;
                self.extents[m.extent_slot].ref_count += 1;
            }
        }
    }

    pub fn releaseSnapshot(self: *SpanWeaveCluster, snapshot_id: u64, has_quorum: bool) SpanWeaveError!void {
        if (!has_quorum) return error.NoQuorum;
        for (&self.snapshots) |*s| {
            if (s.active and s.snapshot_id == snapshot_id) {
                for (0..s.pin_count) |i| {
                    const slot = s.pinned_slots[i];
                    if (self.extents[slot].ref_count > 0) {
                        self.extents[slot].ref_count -= 1;
                    }
                }
                s.active = false;
                return;
            }
        }
        return error.SnapshotNotFound;
    }

    /// Safe quorum-gated GC: only tombstone committed extents with ref_count == 0
    /// and no pending transaction referencing them. Generations are never reused.
    pub fn reclaimUnreferencedExtents(self: *SpanWeaveCluster, has_quorum: bool) SpanWeaveError!usize {
        if (!has_quorum) return error.NoQuorum;
        var reclaimed: usize = 0;
        for (&self.extents) |*e| {
            if (e.state != .committed_protected and e.state != .committed_degraded and e.state != .quarantined) continue;
            if (e.ref_count != 0) continue;

            var referenced_by_pending = false;
            for (&self.pending) |*pw| {
                if (pw.active and pw.volume_id == e.volume_id and pw.extent_id == e.extent_id) {
                    referenced_by_pending = true;
                    break;
                }
            }
            if (referenced_by_pending) continue;

            if (self.findNode(e.primary_node)) |pn| {
                pn.used_bytes -|= e.byte_len;
            }
            if (self.findNode(e.replica_node)) |rn| {
                rn.used_bytes -|= e.byte_len;
            }
            e.state = .tombstoned;
            reclaimed += 1;
        }
        return reclaimed;
    }

    /// Joint-consensus membership step 1: add prospective 4th node as non-voting learner.
    pub fn beginLearnerAdd(
        self: *SpanWeaveCluster,
        learner: NodeDescriptor,
        replace_node_id: u32,
        has_quorum: bool,
    ) SpanWeaveError!void {
        if (!has_quorum) return error.NoQuorum;
        if (self.membership_phase != .steady) return error.InvalidMembershipTransition;
        if (learner.node_id == 0 or !learner.online or learner.fenced) return error.InvalidProtectionGroup;

        const rep_slot = self.findActiveNodeIndex(replace_node_id) orelse return error.InvalidMembershipTransition;
        for (0..3) |i| {
            if (self.nodes[i].node_id == learner.node_id) return error.InvalidProtectionGroup;
            if (i != rep_slot and self.nodes[i].domain_id == learner.domain_id) return error.InvalidProtectionGroup;
        }

        self.nodes[3] = learner;
        self.has_learner = true;
        self.replacing_slot = rep_slot;
        self.membership_phase = .learner_catchup;
    }

    /// Joint-consensus membership step 2: require majorities of BOTH old and new voter sets.
    pub fn enterJointConsensus(
        self: *SpanWeaveCluster,
        has_old_quorum: bool,
        has_new_quorum: bool,
    ) SpanWeaveError!void {
        if (self.membership_phase != .learner_catchup or !self.has_learner) return error.InvalidMembershipTransition;
        if (!has_old_quorum or !has_new_quorum) return error.NoJointQuorum;
        self.membership_phase = .joint_consensus;
    }

    /// Joint-consensus membership step 3: finalize only when both majorities hold AND
    /// every retained extent has 2 verified durable copies inside the new 3-node group.
    pub fn finalizeMembership(
        self: *SpanWeaveCluster,
        has_old_quorum: bool,
        has_new_quorum: bool,
    ) SpanWeaveError!void {
        if (self.membership_phase != .joint_consensus or !self.has_learner) return error.InvalidMembershipTransition;
        if (!has_old_quorum or !has_new_quorum) return error.NoJointQuorum;

        var new_roster = self.activeRoster();
        new_roster[self.replacing_slot] = self.nodes[3].node_id;

        for (&self.extents) |*e| {
            if (e.ref_count == 0) continue;
            if (e.state != .committed_protected and e.state != .committed_degraded and e.state != .quarantined) continue;
            const p_in_new = e.primary_verified and (e.primary_node == new_roster[0] or e.primary_node == new_roster[1] or e.primary_node == new_roster[2]);
            const r_in_new = e.replica_verified and (e.replica_node == new_roster[0] or e.replica_node == new_roster[1] or e.replica_node == new_roster[2]);
            if (!p_in_new or !r_in_new) return error.InsufficientNewGroupCopies;
        }

        self.nodes[self.replacing_slot] = self.nodes[3];
        self.nodes[3] = .{};
        self.has_learner = false;
        self.config_epoch += 1;
        self.membership_phase = .steady;
    }

    pub fn getHealthSummary(self: *const SpanWeaveCluster) HealthSummary {
        var h = HealthSummary{
            .successful_repairs = self.successful_repairs,
            .next_fairness_in = FAIRNESS_INTERVAL - (self.successful_repairs % FAIRNESS_INTERVAL),
        };
        for (&self.extents) |*e| {
            if (e.ref_count == 0) continue;
            switch (e.state) {
                .committed_protected => h.protected_extents += 1,
                .committed_degraded => h.degraded_extents += 1,
                .quarantined => h.quarantined_extents += 1,
                else => {},
            }
        }
        for (&self.volumes) |*v| {
            if (v.active and v.frozen) h.frozen_volumes += 1;
        }
        for (0..3) |i| {
            h.tensions[i] = self.computeNodeTension(self.nodes[i].node_id);
        }
        return h;
    }
};

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

fn makeTestCluster() !SpanWeaveCluster {
    return SpanWeaveCluster.init(1, .{
        .{ .node_id = 1, .domain_id = 10, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 2, .domain_id = 20, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 3, .domain_id = 30, .online = true, .capacity_bytes = 64 * 1024 },
    });
}

fn commitHelper(
    c: *SpanWeaveCluster,
    req_id: u64,
    vol_id: u32,
    ext_id: u64,
    writer_id: u32,
    epoch: u64,
    payload: []const u8,
) !u64 {
    const prep = try c.prepareWrite(req_id, vol_id, ext_id, writer_id, epoch, payload, true);
    try c.recordReplicaReceipt(req_id, .{
        .request_id = req_id,
        .volume_id = vol_id,
        .extent_id = ext_id,
        .generation = prep.generation,
        .data_sha256 = prep.data_sha256,
        .node_id = prep.placement.primary_node,
        .config_epoch = c.config_epoch,
        .placement_epoch = prep.placement.placement_epoch,
        .writer_epoch = epoch,
        .flushed_and_verified = true,
    });
    try c.recordReplicaReceipt(req_id, .{
        .request_id = req_id,
        .volume_id = vol_id,
        .extent_id = ext_id,
        .generation = prep.generation,
        .data_sha256 = prep.data_sha256,
        .node_id = prep.placement.replica_node,
        .config_epoch = c.config_epoch,
        .placement_epoch = prep.placement.placement_epoch,
        .writer_epoch = epoch,
        .flushed_and_verified = true,
    });
    return c.commitWrite(req_id, true);
}

test "span_weave: deterministic rotating role assignment and domain validation" {
    const t = std.testing;

    // Duplicate domain rejected
    try t.expectError(error.InvalidProtectionGroup, SpanWeaveCluster.init(1, .{
        .{ .node_id = 1, .domain_id = 10, .capacity_bytes = 4096 },
        .{ .node_id = 2, .domain_id = 10, .capacity_bytes = 4096 },
        .{ .node_id = 3, .domain_id = 30, .capacity_bytes = 4096 },
    }));

    // Order of roster input does not change assignment; placement_epoch rotates roles
    const r0 = assignRoles(.{ 3, 1, 2 }, 42, 0);
    const r0_alt = assignRoles(.{ 1, 2, 3 }, 42, 0);
    try t.expectEqual(r0.primary_node, r0_alt.primary_node);
    try t.expectEqual(r0.replica_node, r0_alt.replica_node);
    try t.expectEqual(r0.sentinel_node, r0_alt.sentinel_node);

    const r1 = assignRoles(.{ 1, 2, 3 }, 42, 1);
    const r2 = assignRoles(.{ 1, 2, 3 }, 42, 2);
    try t.expect(r0.primary_node != r1.primary_node);
    try t.expect(r1.primary_node != r2.primary_node);
    try t.expect(r0.primary_node != r2.primary_node);
}

test "span_weave: 2-copy durability gate, unflushed rejection, quorum gate, and sentinel tolerance" {
    const t = std.testing;
    var c = try makeTestCluster();

    // Minority cannot grant writer
    try t.expectError(error.NoQuorum, c.grantWriter(1, 1, false));
    const epoch = try c.grantWriter(1, 1, true);
    try t.expectEqual(@as(u64, 1), epoch);

    const payload = "span-weave-block-payload-v1";
    const prep = try c.prepareWrite(100, 1, 10, 1, epoch, payload, true);

    // Cannot commit with 0 receipts
    try t.expectError(error.InsufficientDurableCopies, c.commitWrite(100, true));

    // Unflushed receipt rejected
    try t.expectError(error.UnflushedReplica, c.recordReplicaReceipt(100, .{
        .request_id = 100,
        .volume_id = 1,
        .extent_id = 10,
        .generation = prep.generation,
        .data_sha256 = prep.data_sha256,
        .node_id = prep.placement.primary_node,
        .config_epoch = c.config_epoch,
        .placement_epoch = prep.placement.placement_epoch,
        .writer_epoch = epoch,
        .flushed_and_verified = false,
    }));

    // 1 flushed receipt is still insufficient (quorum alone != durability)
    try c.recordReplicaReceipt(100, .{
        .request_id = 100,
        .volume_id = 1,
        .extent_id = 10,
        .generation = prep.generation,
        .data_sha256 = prep.data_sha256,
        .node_id = prep.placement.primary_node,
        .config_epoch = c.config_epoch,
        .placement_epoch = prep.placement.placement_epoch,
        .writer_epoch = epoch,
        .flushed_and_verified = true,
    });
    try t.expectError(error.InsufficientDurableCopies, c.commitWrite(100, true));

    // Flush barrier rejects while write 100 is unresolved
    try t.expectError(error.UnresolvedEarlierWrite, c.flushBarrier(1, 1, epoch, true));

    // Record second flushed receipt
    try c.recordReplicaReceipt(100, .{
        .request_id = 100,
        .volume_id = 1,
        .extent_id = 10,
        .generation = prep.generation,
        .data_sha256 = prep.data_sha256,
        .node_id = prep.placement.replica_node,
        .config_epoch = c.config_epoch,
        .placement_epoch = prep.placement.placement_epoch,
        .writer_epoch = epoch,
        .flushed_and_verified = true,
    });

    // Minority cannot commit even with 2 receipts
    try t.expectError(error.NoQuorum, c.commitWrite(100, false));

    // Quorum + 2 durable copies succeeds
    const gen = try c.commitWrite(100, true);
    try t.expectEqual(@as(u64, 1), gen);
    try c.flushBarrier(1, 1, epoch, true);

    // Idempotent retry returns same generation; conflicting payload rejected
    const retry = try c.prepareWrite(100, 1, 10, 1, epoch, payload, true);
    try t.expect(retry.reused);
    try t.expectEqual(gen, retry.generation);
    try t.expectError(error.IdempotencyConflict, c.prepareWrite(100, 1, 10, 1, epoch, "tampered-payload", true));

    // Sentinel audit receipt accepted for matching hash
    try c.recordSentinelAudit(.{
        .volume_id = 1,
        .extent_id = 10,
        .generation = gen,
        .audit_hash = prep.audit_hash,
        .sentinel_node_id = prep.placement.sentinel_node,
        .verified_primary = true,
        .verified_replica = true,
    });
    try t.expect(c.lookupExtent(10, gen).?.sentinel_audit_verified);

    // Offline sentinel does NOT block a new 2-copy write on the 2 surviving nodes
    c.markNodeOffline(3);
    const gen2 = try commitHelper(&c, 101, 1, 11, 1, epoch, "write-with-sentinel-down");
    try t.expectEqual(@as(u64, 2), gen2);
}

test "span_weave: writer fencing race rejects stale commit" {
    const t = std.testing;
    var c = try makeTestCluster();
    const epoch1 = try c.grantWriter(1, 1, true);
    const prep = try c.prepareWrite(200, 1, 1, 1, epoch1, "stale-writer-data", true);

    // Both receipts arrive before fence
    try c.recordReplicaReceipt(200, .{
        .request_id = 200,
        .volume_id = 1,
        .extent_id = 1,
        .generation = prep.generation,
        .data_sha256 = prep.data_sha256,
        .node_id = prep.placement.primary_node,
        .config_epoch = c.config_epoch,
        .placement_epoch = prep.placement.placement_epoch,
        .writer_epoch = epoch1,
        .flushed_and_verified = true,
    });
    try c.recordReplicaReceipt(200, .{
        .request_id = 200,
        .volume_id = 1,
        .extent_id = 1,
        .generation = prep.generation,
        .data_sha256 = prep.data_sha256,
        .node_id = prep.placement.replica_node,
        .config_epoch = c.config_epoch,
        .placement_epoch = prep.placement.placement_epoch,
        .writer_epoch = epoch1,
        .flushed_and_verified = true,
    });

    // New writer takes over at epoch2 -> old writer's commit MUST fail closed
    const epoch2 = try c.grantWriter(1, 2, true);
    try t.expect(epoch2 > epoch1);
    try t.expectError(error.StaleWriterEpoch, c.commitWrite(200, true));
}

test "span_weave: tension-directed repair, every-8th fairness turn, snapshots and safe GC" {
    const t = std.testing;
    var c = try makeTestCluster();
    const epoch = try c.grantWriter(1, 1, true);

    // Write 9 extents so we can degrade and test tension + 8th-repair fairness turn
    const small_buf: [128]u8 = @splat(0xAA);
    const large_buf: [512]u8 = @splat(0xBB);

    var gens: [9]u64 = undefined;
    for (0..9) |i| {
        const buf: []const u8 = if (i == 0) &small_buf else &large_buf;
        gens[i] = try commitHelper(&c, 300 + i, 1, 100 + i, 1, epoch, buf);
    }

    // Snapshot volume 1 (pins all 9 extents -> ref_count becomes 2)
    try c.createSnapshot(1, 9001, true);
    // Overwrite extent 100 -> old gen[0] still has ref_count == 1 due to snapshot pin
    _ = try commitHelper(&c, 350, 1, 100, 1, epoch, "updated-extent-100");
    try t.expectEqual(@as(usize, 0), try c.reclaimUnreferencedExtents(true));

    // Degrade all 9 initial extents by corrupting one copy on each
    for (0..9) |i| {
        const ext = c.lookupExtent(100 + i, gens[i]).?;
        const new_state = try c.reportCopyCorruption(100 + i, gens[i], ext.replica_node);
        try t.expectEqual(ExtentState.committed_degraded, new_state);
    }

    // Normal turn 1: selects highest-tension / largest-byte_len (NOT the small oldest gen[0])
    const first_cand = c.selectNextRepairCandidate().?;
    try t.expect(!first_cand.is_fairness_turn);
    try t.expectEqual(@as(u64, 512), first_cand.byte_len);

    // Execute 7 normal repairs (sequences 0..6)
    var step: u64 = 0;
    while (step < 7) : (step += 1) {
        const cand = c.selectNextRepairCandidate().?;
        try t.expect(!cand.is_fairness_turn);
        const ext = &c.extents[cand.extent_slot];
        // Stale repair sequence must be rejected
        try t.expectError(error.StaleRepairSequence, c.commitRepair(cand, .{
            .volume_id = cand.volume_id,
            .extent_id = cand.extent_id,
            .generation = cand.generation,
            .data_sha256 = ext.data_sha256,
            .node_id = cand.dest_node,
            .flushed_and_verified = true,
        }, step + 99, true));

        try c.commitRepair(cand, .{
            .volume_id = cand.volume_id,
            .extent_id = cand.extent_id,
            .generation = cand.generation,
            .data_sha256 = ext.data_sha256,
            .node_id = cand.dest_node,
            .flushed_and_verified = true,
        }, step, true);
    }

    // 8th repair (successful_repairs == 7 -> 7+1 == 8) MUST be fairness turn picking oldest gen[0] (128 bytes)
    const fair_cand = c.selectNextRepairCandidate().?;
    try t.expect(fair_cand.is_fairness_turn);
    try t.expectEqual(gens[0], fair_cand.generation);
    try t.expectEqual(@as(u64, 128), fair_cand.byte_len);

    // Release snapshot -> old gen[0] ref_count drops to 0 and GC safely reclaims it
    try c.releaseSnapshot(9001, true);
    const reclaimed = try c.reclaimUnreferencedExtents(true);
    try t.expectEqual(@as(usize, 1), reclaimed);
}

test "span_weave: corruption quarantine freeze and joint-consensus membership transition" {
    const t = std.testing;
    var c = try makeTestCluster();
    const epoch = try c.grantWriter(1, 1, true);
    const gen = try commitHelper(&c, 400, 1, 50, 1, epoch, "membership-extent-data");

    const ext = c.lookupExtent(50, gen).?;
    const old_primary = ext.primary_node;
    const old_replica = ext.replica_node;

    // Add node 4 as learner replacing old_replica
    try c.beginLearnerAdd(.{ .node_id = 4, .domain_id = 40, .online = true, .capacity_bytes = 64 * 1024 }, old_replica, true);
    try t.expectError(error.NoJointQuorum, c.enterJointConsensus(true, false));
    try c.enterJointConsensus(true, true);

    // Finalizing before moving extent copy off old_replica MUST fail closed
    try t.expectError(error.InsufficientNewGroupCopies, c.finalizeMembership(true, true));

    // Mark old_replica offline and repair extent onto node 4 (or other eligible node in new group)
    c.markNodeOffline(old_replica);
    const cand = c.selectNextRepairCandidate().?;
    const ext_ref = &c.extents[cand.extent_slot];
    try c.commitRepair(cand, .{
        .volume_id = cand.volume_id,
        .extent_id = cand.extent_id,
        .generation = cand.generation,
        .data_sha256 = ext_ref.data_sha256,
        .node_id = cand.dest_node,
        .flushed_and_verified = true,
    }, c.successful_repairs, true);

    // Now both verified copies reside in the new 3-node group -> finalize succeeds
    try c.finalizeMembership(true, true);
    try t.expectEqual(MembershipPhase.steady, c.membership_phase);
    try t.expectEqual(@as(u64, 2), c.config_epoch);

    // Corrupting both remaining copies quarantines extent and freezes volume writes
    const post_ext = c.lookupExtent(50, gen).?;
    const other_node = if (post_ext.primary_node == old_primary) post_ext.replica_node else post_ext.primary_node;
    try t.expectEqual(ExtentState.committed_degraded, try c.reportCopyCorruption(50, gen, old_primary));
    try t.expectEqual(ExtentState.quarantined, try c.reportCopyCorruption(50, gen, other_node));
    try t.expectError(error.VolumeFrozen, c.prepareWrite(401, 1, 51, 1, epoch, "blocked-after-freeze", true));
}

test "span_weave: CoW extent allocation drives 2-copy primary+replica commit and digest persistence" {
    const t = std.testing;
    const cow_volume = @import("cow_volume.zig");

    var pool = cow_volume.CowPool{};
    const cow_vol_id = pool.createVolume(8) orelse return error.TestUnexpectedResult;
    const wr = try pool.writeExtent(cow_vol_id, 0);

    var meta_page: [cow_volume.METADATA_PAGE_BYTES]u8 = undefined;
    pool.serializeMetadata(&meta_page);
    var restored = cow_volume.CowPool{};
    try t.expect(restored.deserializeMetadata(&meta_page));
    try t.expectEqual(@as(?u16, wr.phys_extent), restored.readExtent(cow_vol_id, 0));

    var c = try makeTestCluster();
    const epoch = try c.grantWriter(cow_vol_id, 1, true);
    const gen = try commitHelper(&c, 501, cow_vol_id, wr.phys_extent, 1, epoch, meta_page[0..128]);
    const committed = c.lookupExtent(wr.phys_extent, gen).?;
    try t.expectEqual(gen, committed.generation);
    try t.expectEqual(cow_vol_id, committed.volume_id);
}
