const std = @import("std");

/// OCI Image Manifest Verifier & MicroVM Launch Specification Translator.
/// Provides strict SHA-256 digest parsing (`"sha256:<64-hex>"`), constant-time
/// layer verification, and bounded translation from OCI image manifests to
/// Catenary MicroVM resource/entrypoint specifications.

pub const MAX_LAYERS: usize = 8;
pub const MAX_ENTRYPOINT_LEN: usize = 128;

pub const OciError = error{
    InvalidManifest,
    NoLayers,
    EmptyEntrypoint,
    MemoryOutOfBounds,
    VcpuOutOfBounds,
    DigestMismatch,
};

pub const OciLayerDescriptor = struct {
    digest: [32]u8 = @splat(0),
    size: u64 = 0,
};

pub const OciImageManifest = struct {
    config_digest: [32]u8 = @splat(0),
    layers: [MAX_LAYERS]OciLayerDescriptor = @splat(.{}),
    layer_count: usize = 0,
    entrypoint: [MAX_ENTRYPOINT_LEN]u8 = @splat(0),
    entrypoint_len: usize = 0,
    memory_mib: u32 = 128,
    vcpus: u32 = 1,
};

pub const MicrovmLaunchSpec = struct {
    memory_mib: u32,
    vcpus: u32,
    layer_count: usize,
    total_layer_bytes: u64,
    config_digest: [32]u8,
    entrypoint: [MAX_ENTRYPOINT_LEN]u8,
    entrypoint_len: usize,
};

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Strictly parse a `"sha256:<64 hex chars>"` OCI digest string.
pub fn parseHexDigest(text: []const u8) ?[32]u8 {
    const prefix = "sha256:";
    if (text.len != prefix.len + 64) return null;
    if (!std.mem.eql(u8, text[0..prefix.len], prefix)) return null;
    var out: [32]u8 = undefined;
    const hex = text[prefix.len..];
    for (0..32) |i| {
        const hi = hexNibble(hex[i * 2]) orelse return null;
        const lo = hexNibble(hex[i * 2 + 1]) orelse return null;
        out[i] = (hi << 4) | lo;
    }
    return out;
}

/// Verify OCI layer payload bytes against `expected_digest` using constant-time equality.
pub fn verifyLayerBytes(expected_digest: [32]u8, layer_bytes: []const u8) bool {
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(layer_bytes, &actual, .{});
    return std.crypto.timing_safe.eql([32]u8, actual, expected_digest);
}

/// Validate an OCI image manifest and translate it into a bounded MicroVM launch spec.
pub fn translateToMicrovmSpec(manifest: *const OciImageManifest) OciError!MicrovmLaunchSpec {
    if (manifest.layer_count == 0 or manifest.layer_count > MAX_LAYERS) {
        return error.NoLayers;
    }
    if (manifest.entrypoint_len == 0 or manifest.entrypoint_len > MAX_ENTRYPOINT_LEN) {
        return error.EmptyEntrypoint;
    }
    if (manifest.memory_mib < 32 or manifest.memory_mib > 4096) {
        return error.MemoryOutOfBounds;
    }
    if (manifest.vcpus < 1 or manifest.vcpus > 8) {
        return error.VcpuOutOfBounds;
    }

    var total_bytes: u64 = 0;
    for (manifest.layers[0..manifest.layer_count]) |layer| {
        total_bytes = std.math.add(u64, total_bytes, layer.size) catch return error.InvalidManifest;
    }

    return .{
        .memory_mib = manifest.memory_mib,
        .vcpus = manifest.vcpus,
        .layer_count = manifest.layer_count,
        .total_layer_bytes = total_bytes,
        .config_digest = manifest.config_digest,
        .entrypoint = manifest.entrypoint,
        .entrypoint_len = manifest.entrypoint_len,
    };
}

test "oci_runtime: digest parsing, constant-time layer verification, and MicroVM spec bounds" {
    const payload = "catenary-oci-layer-payload-v1";
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload, &expected, .{});

    // Format sha256:<64 hex>
    const hex_chars = "0123456789abcdef";
    var digest_str: [71]u8 = undefined;
    @memcpy(digest_str[0..7], "sha256:");
    for (expected, 0..) |b, i| {
        digest_str[7 + i * 2] = hex_chars[b >> 4];
        digest_str[7 + i * 2 + 1] = hex_chars[b & 0xF];
    }

    const parsed = parseHexDigest(&digest_str) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &expected, &parsed);
    try std.testing.expectEqual(@as(?[32]u8, null), parseHexDigest("sha256:short"));
    try std.testing.expectEqual(@as(?[32]u8, null), parseHexDigest("sha512:00"));

    try std.testing.expect(verifyLayerBytes(parsed, payload));
    try std.testing.expect(!verifyLayerBytes(parsed, "catenary-oci-layer-tampered!"));

    var manifest = OciImageManifest{
        .config_digest = parsed,
        .layer_count = 1,
        .memory_mib = 256,
        .vcpus = 2,
    };
    manifest.layers[0] = .{ .digest = parsed, .size = payload.len };
    const cmd = "/sbin/app --serve";
    @memcpy(manifest.entrypoint[0..cmd.len], cmd);
    manifest.entrypoint_len = cmd.len;

    const spec = try translateToMicrovmSpec(&manifest);
    try std.testing.expectEqual(@as(u32, 256), spec.memory_mib);
    try std.testing.expectEqual(@as(u32, 2), spec.vcpus);
    try std.testing.expectEqual(@as(u64, payload.len), spec.total_layer_bytes);

    // Reject out-of-bounds memory / vCPU / missing layers
    var bad_mem = manifest;
    bad_mem.memory_mib = 8192;
    try std.testing.expectError(error.MemoryOutOfBounds, translateToMicrovmSpec(&bad_mem));

    var bad_vcpu = manifest;
    bad_vcpu.vcpus = 16;
    try std.testing.expectError(error.VcpuOutOfBounds, translateToMicrovmSpec(&bad_vcpu));

    var no_layers = manifest;
    no_layers.layer_count = 0;
    try std.testing.expectError(error.NoLayers, translateToMicrovmSpec(&no_layers));
}
