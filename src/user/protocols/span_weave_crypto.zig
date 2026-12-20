const std = @import("std");
const span_weave = @import("span_weave.zig");

const ChaCha20Poly1305 = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Phase 20: Span-Weave At-Rest Authenticated Encryption, Key Rotation & Verified Backup/Restore.
///
/// Implements the proposed design in `PROJECT.md` (storage, snapshots and keys):
/// - Scoped versioned volume keyring with explicit zeroization on revocation
/// - Deterministic unique nonces bound to immutable `(group_id, volume_id, extent_id, generation)`
/// - Seal once per immutable extent before replication (`ChaCha20Poly1305` + SHA-256 digest)
/// - Key rotation keeping older key versions readable for retained snapshots/backups
/// - Fail-closed rejection when required key versions are absent or revoked
/// - Verified point-in-time backup archive & isolated restore (refusing silent restore into live group)
pub const MAX_KEYS: usize = 16;
pub const MAX_SEALED_PAYLOAD: usize = 512;
pub const MAX_BACKUP_EXTENTS: usize = 8;

pub const CryptoError = error{
    KeyringFull,
    DuplicateKeyVersion,
    KeyUnavailable,
    KeyRevoked,
    PlaintextTooLarge,
    BufferTooSmall,
    DigestMismatch,
    AuthenticationFailed,
    BackupFull,
    BackupManifestInvalid,
    CannotRestoreIntoLiveGroup,
};

pub const KeyEntry = struct {
    used: bool = false,
    volume_id: u32 = 0,
    key_version: u32 = 0,
    key: [32]u8 = @splat(0),
    active_for_writes: bool = false,
    revoked: bool = false,
};

pub const KeyRef = struct {
    key_version: u32,
    key: [32]u8,
};

pub const VolumeKeyring = struct {
    entries: [MAX_KEYS]KeyEntry = @splat(.{}),

    pub fn registerKey(self: *VolumeKeyring, volume_id: u32, key_version: u32, raw_key: [32]u8) CryptoError!void {
        for (&self.entries) |*e| {
            if (e.used and e.volume_id == volume_id and e.key_version == key_version) {
                return error.DuplicateKeyVersion;
            }
        }
        var free_slot: ?*KeyEntry = null;
        for (&self.entries) |*e| {
            if (!e.used) {
                free_slot = e;
                break;
            }
        }
        const slot = free_slot orelse return error.KeyringFull;

        // Demote any prior active write key for this volume (retained for read-only snapshot/backup unseal).
        for (&self.entries) |*e| {
            if (e.used and e.volume_id == volume_id) {
                e.active_for_writes = false;
            }
        }
        slot.* = .{
            .used = true,
            .volume_id = volume_id,
            .key_version = key_version,
            .key = raw_key,
            .active_for_writes = true,
            .revoked = false,
        };
    }

    pub fn rotateKey(self: *VolumeKeyring, volume_id: u32, new_version: u32, new_key: [32]u8) CryptoError!void {
        return self.registerKey(volume_id, new_version, new_key);
    }

    pub fn revokeKey(self: *VolumeKeyring, volume_id: u32, key_version: u32) CryptoError!void {
        for (&self.entries) |*e| {
            if (e.used and e.volume_id == volume_id and e.key_version == key_version) {
                std.crypto.secureZero(u8, &e.key);
                e.active_for_writes = false;
                e.revoked = true;
                return;
            }
        }
        return error.KeyUnavailable;
    }

    pub fn getActiveKey(self: *const VolumeKeyring, volume_id: u32) CryptoError!KeyRef {
        for (&self.entries) |*e| {
            if (e.used and e.volume_id == volume_id and e.active_for_writes and !e.revoked) {
                return .{ .key_version = e.key_version, .key = e.key };
            }
        }
        return error.KeyUnavailable;
    }

    pub fn getKeyVersion(self: *const VolumeKeyring, volume_id: u32, key_version: u32) CryptoError!KeyRef {
        for (&self.entries) |*e| {
            if (e.used and e.volume_id == volume_id and e.key_version == key_version) {
                if (e.revoked) return error.KeyRevoked;
                return .{ .key_version = e.key_version, .key = e.key };
            }
        }
        return error.KeyUnavailable;
    }
};

pub fn deriveExtentNonce(group_id: u64, volume_id: u32, extent_id: u64, generation: u64) [12]u8 {
    var hasher = Sha256.init(.{});
    hasher.update("SW-NONCE-V1");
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
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest[0..12].*;
}

pub fn computeExtentAad(group_id: u64, volume_id: u32, extent_id: u64, generation: u64, key_version: u32) [32]u8 {
    var hasher = Sha256.init(.{});
    hasher.update("SW-AAD-V1");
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
    std.mem.writeInt(u32, &buf4, key_version, .big);
    hasher.update(&buf4);
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub const SealedExtent = struct {
    group_id: u64 = 0,
    volume_id: u32 = 0,
    key_version: u32 = 0,
    extent_id: u64 = 0,
    generation: u64 = 0,
    ciphertext_len: u16 = 0,
    tag: [16]u8 = @splat(0),
    sealed_sha256: [32]u8 = @splat(0),
    ciphertext: [MAX_SEALED_PAYLOAD]u8 = @splat(0),

    pub fn computeSealedDigest(self: *const SealedExtent) [32]u8 {
        var hasher = Sha256.init(.{});
        hasher.update("SW-SEALED-BYTES-V1");
        hasher.update(self.ciphertext[0..self.ciphertext_len]);
        hasher.update(&self.tag);
        var out: [32]u8 = undefined;
        hasher.final(&out);
        return out;
    }
};

/// Seal an immutable extent generation once before replication across Span-Weave data nodes.
pub fn sealExtent(
    keyring: *const VolumeKeyring,
    group_id: u64,
    volume_id: u32,
    extent_id: u64,
    generation: u64,
    plaintext: []const u8,
) CryptoError!SealedExtent {
    if (plaintext.len == 0 or plaintext.len > MAX_SEALED_PAYLOAD) return error.PlaintextTooLarge;
    const key_ref = try keyring.getActiveKey(volume_id);

    var sealed = SealedExtent{
        .group_id = group_id,
        .volume_id = volume_id,
        .key_version = key_ref.key_version,
        .extent_id = extent_id,
        .generation = generation,
        .ciphertext_len = @intCast(plaintext.len),
    };
    const nonce = deriveExtentNonce(group_id, volume_id, extent_id, generation);
    const aad = computeExtentAad(group_id, volume_id, extent_id, generation, key_ref.key_version);
    ChaCha20Poly1305.encrypt(sealed.ciphertext[0..plaintext.len], &sealed.tag, plaintext, &aad, nonce, key_ref.key);
    sealed.sealed_sha256 = sealed.computeSealedDigest();
    return sealed;
}

/// Verify digest and unseal an immutable extent using its recorded `key_version`.
pub fn unsealExtent(
    keyring: *const VolumeKeyring,
    sealed: *const SealedExtent,
    out_buf: []u8,
) CryptoError![]u8 {
    if (sealed.ciphertext_len == 0 or sealed.ciphertext_len > MAX_SEALED_PAYLOAD) {
        return error.DigestMismatch;
    }
    if (out_buf.len < sealed.ciphertext_len) return error.BufferTooSmall;
    const expected_digest = sealed.computeSealedDigest();
    if (!std.mem.eql(u8, &expected_digest, &sealed.sealed_sha256)) {
        return error.DigestMismatch;
    }

    const key_ref = try keyring.getKeyVersion(sealed.volume_id, sealed.key_version);
    const nonce = deriveExtentNonce(sealed.group_id, sealed.volume_id, sealed.extent_id, sealed.generation);
    const aad = computeExtentAad(sealed.group_id, sealed.volume_id, sealed.extent_id, sealed.generation, sealed.key_version);

    const out_slice = out_buf[0..sealed.ciphertext_len];
    ChaCha20Poly1305.decrypt(out_slice, sealed.ciphertext[0..sealed.ciphertext_len], sealed.tag, &aad, nonce, key_ref.key) catch {
        return error.AuthenticationFailed;
    };
    return out_slice;
}

pub const BackupArchive = struct {
    backup_id: u64 = 0,
    source_group_id: u64 = 0,
    source_volume_id: u32 = 0,
    count: u16 = 0,
    extents: [MAX_BACKUP_EXTENTS]SealedExtent = @splat(.{}),
    manifest_sha256: [32]u8 = @splat(0),

    pub fn computeManifestHash(self: *const BackupArchive) [32]u8 {
        var hasher = Sha256.init(.{});
        hasher.update("SW-BACKUP-MANIFEST-V1");
        var buf8: [8]u8 = undefined;
        var buf4: [4]u8 = undefined;
        var buf2: [2]u8 = undefined;
        std.mem.writeInt(u64, &buf8, self.backup_id, .big);
        hasher.update(&buf8);
        std.mem.writeInt(u64, &buf8, self.source_group_id, .big);
        hasher.update(&buf8);
        std.mem.writeInt(u32, &buf4, self.source_volume_id, .big);
        hasher.update(&buf4);
        std.mem.writeInt(u16, &buf2, self.count, .big);
        hasher.update(&buf2);
        for (0..self.count) |i| {
            const e = &self.extents[i];
            std.mem.writeInt(u64, &buf8, e.extent_id, .big);
            hasher.update(&buf8);
            std.mem.writeInt(u64, &buf8, e.generation, .big);
            hasher.update(&buf8);
            std.mem.writeInt(u32, &buf4, e.key_version, .big);
            hasher.update(&buf4);
            hasher.update(&e.sealed_sha256);
        }
        var out: [32]u8 = undefined;
        hasher.final(&out);
        return out;
    }
};

pub fn exportVerifiedBackup(
    backup_id: u64,
    group_id: u64,
    volume_id: u32,
    sealed_extents: []const SealedExtent,
) CryptoError!BackupArchive {
    if (sealed_extents.len > MAX_BACKUP_EXTENTS) return error.BackupFull;
    var archive = BackupArchive{
        .backup_id = backup_id,
        .source_group_id = group_id,
        .source_volume_id = volume_id,
        .count = @intCast(sealed_extents.len),
    };
    for (sealed_extents, 0..) |ext, i| {
        const expected = ext.computeSealedDigest();
        if (!std.mem.eql(u8, &expected, &ext.sealed_sha256)) return error.DigestMismatch;
        archive.extents[i] = ext;
    }
    archive.manifest_sha256 = archive.computeManifestHash();
    return archive;
}

pub fn verifyBackupManifest(archive: *const BackupArchive) bool {
    if (archive.count > MAX_BACKUP_EXTENTS) return false;
    const expected_manifest = archive.computeManifestHash();
    if (!std.mem.eql(u8, &expected_manifest, &archive.manifest_sha256)) return false;
    for (0..archive.count) |i| {
        const expected_ext = archive.extents[i].computeSealedDigest();
        if (!std.mem.eql(u8, &expected_ext, &archive.extents[i].sealed_sha256)) return false;
    }
    return true;
}

/// Restore a verified encrypted backup into an isolated target Span-Weave group.
/// Refuses silent restore into the originating live group and verifies every object
/// and decryption key before committing 2 durable copies in `target_cluster`.
pub fn restoreIntoIsolatedGroup(
    archive: *const BackupArchive,
    keyring: *const VolumeKeyring,
    target_cluster: *span_weave.SpanWeaveCluster,
    target_volume_id: u32,
    writer_node_id: u32,
    has_quorum: bool,
) !usize {
    if (target_cluster.group_id == archive.source_group_id) {
        return error.CannotRestoreIntoLiveGroup;
    }
    if (!verifyBackupManifest(archive)) return error.BackupManifestInvalid;

    const writer_epoch = try target_cluster.grantWriter(target_volume_id, writer_node_id, has_quorum);
    var scratch: [MAX_SEALED_PAYLOAD]u8 = undefined;
    var restored: usize = 0;

    for (0..archive.count) |i| {
        const src_ext = &archive.extents[i];
        // Verify full decryption & authentication of the backed-up object first.
        _ = try unsealExtent(keyring, src_ext, &scratch);

        const req_id: u64 = archive.backup_id *% 1000 +% @as(u64, i) +% 1;
        const sealed_bytes = src_ext.ciphertext[0..src_ext.ciphertext_len];
        const prep = try target_cluster.prepareWrite(
            req_id,
            target_volume_id,
            src_ext.extent_id,
            writer_node_id,
            writer_epoch,
            sealed_bytes,
            has_quorum,
        );
        try target_cluster.recordReplicaReceipt(req_id, .{
            .request_id = req_id,
            .volume_id = target_volume_id,
            .extent_id = src_ext.extent_id,
            .generation = prep.generation,
            .data_sha256 = prep.data_sha256,
            .node_id = prep.placement.primary_node,
            .config_epoch = target_cluster.config_epoch,
            .placement_epoch = prep.placement.placement_epoch,
            .writer_epoch = writer_epoch,
            .flushed_and_verified = true,
        });
        try target_cluster.recordReplicaReceipt(req_id, .{
            .request_id = req_id,
            .volume_id = target_volume_id,
            .extent_id = src_ext.extent_id,
            .generation = prep.generation,
            .data_sha256 = prep.data_sha256,
            .node_id = prep.placement.replica_node,
            .config_epoch = target_cluster.config_epoch,
            .placement_epoch = prep.placement.placement_epoch,
            .writer_epoch = writer_epoch,
            .flushed_and_verified = true,
        });
        _ = try target_cluster.commitWrite(req_id, has_quorum);
        restored += 1;
    }
    return restored;
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "span_weave_crypto: AEAD seal/unseal, tamper rejection, key rotation, and revocation" {
    const t = std.testing;
    var kr = VolumeKeyring{};
    const key_v1: [32]u8 = @splat(0x11);
    const key_v2: [32]u8 = @splat(0x22);

    try kr.registerKey(1, 1, key_v1);
    const pt1 = "immutable-extent-gen1-secret";
    var sealed1 = try sealExtent(&kr, 10, 1, 5, 1, pt1);

    var out: [MAX_SEALED_PAYLOAD]u8 = undefined;
    const dec1 = try unsealExtent(&kr, &sealed1, &out);
    try t.expectEqualStrings(pt1, dec1);

    // Tampering with ciphertext fails digest/auth check
    sealed1.ciphertext[0] ^= 0xAA;
    try t.expectError(error.DigestMismatch, unsealExtent(&kr, &sealed1, &out));
    sealed1.ciphertext[0] ^= 0xAA;

    // Rotate to v2: new writes use v2, old v1 snapshot remains readable
    try kr.rotateKey(1, 2, key_v2);
    const pt2 = "immutable-extent-gen2-rotated";
    const sealed2 = try sealExtent(&kr, 10, 1, 5, 2, pt2);
    try t.expectEqual(@as(u32, 2), sealed2.key_version);
    try t.expectEqualStrings(pt1, try unsealExtent(&kr, &sealed1, &out));
    try t.expectEqualStrings(pt2, try unsealExtent(&kr, &sealed2, &out));

    // Revoking v1 zeroizes key and fails closed on v1 unseal
    try kr.revokeKey(1, 1);
    try t.expectError(error.KeyRevoked, unsealExtent(&kr, &sealed1, &out));
    try t.expectEqualStrings(pt2, try unsealExtent(&kr, &sealed2, &out));
}

test "span_weave_crypto: verified backup export and isolated group restore" {
    const t = std.testing;
    var kr = VolumeKeyring{};
    const key_v1: [32]u8 = @splat(0x33);
    try kr.registerKey(1, 1, key_v1);

    const s1 = try sealExtent(&kr, 10, 1, 1, 1, "backup-extent-one");
    const s2 = try sealExtent(&kr, 10, 1, 2, 2, "backup-extent-two");
    const archive = try exportVerifiedBackup(501, 10, 1, &.{ s1, s2 });
    try t.expect(verifyBackupManifest(&archive));

    // Refuses silent restore into the live originating group (group_id == 10)
    var live_cluster = try span_weave.SpanWeaveCluster.init(10, .{
        .{ .node_id = 1, .domain_id = 10, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 2, .domain_id = 20, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 3, .domain_id = 30, .online = true, .capacity_bytes = 64 * 1024 },
    });
    try t.expectError(error.CannotRestoreIntoLiveGroup, restoreIntoIsolatedGroup(&archive, &kr, &live_cluster, 1, 1, true));

    // Isolated new group (group_id == 99) restores both extents with 2 durable copies
    var isolated_cluster = try span_weave.SpanWeaveCluster.init(99, .{
        .{ .node_id = 11, .domain_id = 100, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 12, .domain_id = 200, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 13, .domain_id = 300, .online = true, .capacity_bytes = 64 * 1024 },
    });
    const count = try restoreIntoIsolatedGroup(&archive, &kr, &isolated_cluster, 2, 11, true);
    try t.expectEqual(@as(usize, 2), count);
    try t.expectEqual(@as(u32, 2), isolated_cluster.getHealthSummary().protected_extents);
}
