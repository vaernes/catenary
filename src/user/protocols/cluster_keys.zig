const std = @import("std");

const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;
const Ed25519 = std.crypto.sign.Ed25519;
const X25519 = std.crypto.dh.X25519;
const SALT = "catenary-os-cluster-kdf-salt-v1";

fn deriveDomainKey(secret: []const u8, comptime info: []const u8) [32]u8 {
    const prk = HkdfSha256.extract(SALT, secret);
    var out: [32]u8 = undefined;
    HkdfSha256.expand(&out, info, prk);
    return out;
}

pub fn deriveMgmtKey(secret: []const u8) [32]u8 {
    return deriveDomainKey(secret, "catenary-mgmt-auth-v1");
}

pub fn deriveOverlayPsk(secret: []const u8) [32]u8 {
    return deriveDomainKey(secret, "catenary-overlay-psk-v1");
}

pub fn deriveEnrollmentKey(secret: []const u8) [32]u8 {
    return deriveDomainKey(secret, "catenary-enroll-auth-v1");
}

pub fn deriveStorageKey(secret: []const u8) [32]u8 {
    return deriveDomainKey(secret, "catenary-storage-aead-v1");
}

pub fn deriveMgmtTransportKey(secret: []const u8) [32]u8 {
    return deriveDomainKey(secret, "catenary-mgmt-transport-v1");
}

// ---------------------------------------------------------------------------
// Per-Node Ed25519 PKI & Forward-Secret X25519 Ephemeral Overlay Key Agreement
// ---------------------------------------------------------------------------

pub const NodeCertificate = extern struct {
    node_id: u32,
    key_epoch: u32,
    ed25519_pub: [32]u8,
    x25519_pub: [32]u8,
    ca_signature: [64]u8,
};

fn buildCertTranscript(node_id: u32, key_epoch: u32, ed_pub: [32]u8, x_pub: [32]u8) [93]u8 {
    var msg: [93]u8 = undefined;
    const prefix = "CATENARY-NODE-CERT-V1"; // 21 bytes
    @memcpy(msg[0..21], prefix);
    std.mem.writeInt(u32, msg[21..25], node_id, .big);
    std.mem.writeInt(u32, msg[25..29], key_epoch, .big);
    @memcpy(msg[29..61], &ed_pub);
    @memcpy(msg[61..93], &x_pub);
    return msg;
}

pub const ClusterCa = struct {
    key_pair: Ed25519.KeyPair,

    pub fn fromSeed(seed: [32]u8) !ClusterCa {
        return .{ .key_pair = try Ed25519.KeyPair.generateDeterministic(seed) };
    }

    pub fn publicKeyBytes(self: *const ClusterCa) [32]u8 {
        return self.key_pair.public_key.bytes;
    }

    pub fn issueCertificate(
        self: *const ClusterCa,
        node_id: u32,
        key_epoch: u32,
        ed25519_pub: [32]u8,
        x25519_pub: [32]u8,
    ) !NodeCertificate {
        const msg = buildCertTranscript(node_id, key_epoch, ed25519_pub, x25519_pub);
        const sig = try self.key_pair.sign(&msg, null);
        return .{
            .node_id = node_id,
            .key_epoch = key_epoch,
            .ed25519_pub = ed25519_pub,
            .x25519_pub = x25519_pub,
            .ca_signature = sig.toBytes(),
        };
    }
};

pub fn verifyNodeCertificate(ca_pub_bytes: [32]u8, cert: *const NodeCertificate) bool {
    const ca_pub = Ed25519.PublicKey.fromBytes(ca_pub_bytes) catch return false;
    const sig = Ed25519.Signature.fromBytes(cert.ca_signature);
    const msg = buildCertTranscript(cert.node_id, cert.key_epoch, cert.ed25519_pub, cert.x25519_pub);
    sig.verify(&msg, ca_pub) catch return false;
    return true;
}

pub const NodeIdentity = struct {
    node_id: u32,
    sign_kp: Ed25519.KeyPair,
    dh_kp: X25519.KeyPair,

    pub fn fromSeeds(node_id: u32, ed_seed: [32]u8, dh_seed: [32]u8) !NodeIdentity {
        return .{
            .node_id = node_id,
            .sign_kp = try Ed25519.KeyPair.generateDeterministic(ed_seed),
            .dh_kp = X25519.KeyPair.generateDeterministic(dh_seed),
        };
    }
};

pub const EphemeralSessionKeys = struct {
    tx_key: [32]u8,
    rx_key: [32]u8,
};

/// Derive mutually authenticated, forward-secret directional overlay keys using
/// static-static X25519 (`DH(s_local, s_remote)`) + ephemeral-ephemeral X25519
/// (`DH(e_local, e_remote)`) mixed via HKDF-SHA256.
/// Initiator's `tx_key` equals Responder's `rx_key`, and vice versa.
pub fn deriveAuthenticatedOverlayKeys(
    is_initiator: bool,
    cluster_id: u64,
    session_epoch: u64,
    local_static_secret: [32]u8,
    remote_static_pub: [32]u8,
    local_ephemeral_secret: [32]u8,
    remote_ephemeral_pub: [32]u8,
) !EphemeralSessionKeys {
    const ss_static = try X25519.scalarmult(local_static_secret, remote_static_pub);
    const ss_ephemeral = try X25519.scalarmult(local_ephemeral_secret, remote_ephemeral_pub);

    var ikm: [64]u8 = undefined;
    @memcpy(ikm[0..32], &ss_ephemeral);
    @memcpy(ikm[32..64], &ss_static);

    var salt: [16]u8 = undefined;
    std.mem.writeInt(u64, salt[0..8], cluster_id, .big);
    std.mem.writeInt(u64, salt[8..16], session_epoch, .big);

    const prk = HkdfSha256.extract(&salt, &ikm);
    var i2r: [32]u8 = undefined;
    var r2i: [32]u8 = undefined;
    HkdfSha256.expand(&i2r, "catenary-overlay-x25519-i2r-v1", prk);
    HkdfSha256.expand(&r2i, "catenary-overlay-x25519-r2i-v1", prk);

    return if (is_initiator)
        .{ .tx_key = i2r, .rx_key = r2i }
    else
        .{ .tx_key = r2i, .rx_key = i2r };
}

test "cluster_keys: domain-separated HKDF keys are deterministic and distinct" {
    const t = std.testing;
    const s1 = "catenary-prod-acceptance-key-2026";
    const s2 = "catenary-other-key";

    const m1 = deriveMgmtKey(s1);
    const m1_again = deriveMgmtKey(s1);
    const o1 = deriveOverlayPsk(s1);
    const e1 = deriveEnrollmentKey(s1);
    const st1 = deriveStorageKey(s1);
    const tr1 = deriveMgmtTransportKey(s1);
    const m2 = deriveMgmtKey(s2);

    try t.expectEqualSlices(u8, &m1, &m1_again);
    try t.expect(!std.mem.eql(u8, &m1, &o1));
    try t.expect(!std.mem.eql(u8, &m1, &e1));
    try t.expect(!std.mem.eql(u8, &m1, &st1));
    try t.expect(!std.mem.eql(u8, &m1, &tr1));
    try t.expect(!std.mem.eql(u8, &o1, &e1));
    try t.expect(!std.mem.eql(u8, &st1, &e1));
    try t.expect(!std.mem.eql(u8, &tr1, &st1));
    try t.expect(!std.mem.eql(u8, &m1, &m2));
}

test "cluster_keys: Ed25519 node PKI verification and forward-secret X25519 overlay agreement" {
    const t = std.testing;
    const ca = try ClusterCa.fromSeed(@splat(0x11));
    const other_ca = try ClusterCa.fromSeed(@splat(0x22));

    const node1 = try NodeIdentity.fromSeeds(1, @splat(0x31), @splat(0x41));
    const node2 = try NodeIdentity.fromSeeds(2, @splat(0x32), @splat(0x42));

    var cert1 = try ca.issueCertificate(1, 1, node1.sign_kp.public_key.bytes, node1.dh_kp.public_key);
    const cert2 = try ca.issueCertificate(2, 1, node2.sign_kp.public_key.bytes, node2.dh_kp.public_key);

    try t.expect(verifyNodeCertificate(ca.publicKeyBytes(), &cert1));
    try t.expect(verifyNodeCertificate(ca.publicKeyBytes(), &cert2));
    try t.expect(!verifyNodeCertificate(other_ca.publicKeyBytes(), &cert1));

    // Tampered certificate must fail verification
    cert1.key_epoch = 2;
    try t.expect(!verifyNodeCertificate(ca.publicKeyBytes(), &cert1));

    // Forward-secret ephemeral X25519 session key agreement
    const eph1 = X25519.KeyPair.generateDeterministic(@splat(0x51));
    const eph2 = X25519.KeyPair.generateDeterministic(@splat(0x52));

    const k1 = try deriveAuthenticatedOverlayKeys(
        true,
        0xC4A7_0001,
        1,
        node1.dh_kp.secret_key,
        node2.dh_kp.public_key,
        eph1.secret_key,
        eph2.public_key,
    );
    const k2 = try deriveAuthenticatedOverlayKeys(
        false,
        0xC4A7_0001,
        1,
        node2.dh_kp.secret_key,
        node1.dh_kp.public_key,
        eph2.secret_key,
        eph1.public_key,
    );

    try t.expectEqualSlices(u8, &k1.tx_key, &k2.rx_key);
    try t.expectEqualSlices(u8, &k1.rx_key, &k2.tx_key);
    try t.expect(!std.mem.eql(u8, &k1.tx_key, &k1.rx_key));

    // Different epoch yields completely distinct keys
    const k1_next = try deriveAuthenticatedOverlayKeys(
        true,
        0xC4A7_0001,
        2,
        node1.dh_kp.secret_key,
        node2.dh_kp.public_key,
        eph1.secret_key,
        eph2.public_key,
    );
    try t.expect(!std.mem.eql(u8, &k1.tx_key, &k1_next.tx_key));
}
