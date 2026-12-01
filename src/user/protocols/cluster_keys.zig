const std = @import("std");

const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;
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
