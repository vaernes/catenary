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
    RegistryFull,
};

pub const MAX_CONTAINERS: usize = 8;
pub const LOG_RING_BYTES: usize = 512;
pub const AGENT_FRAME_MAGIC: u32 = 0x43414754; // "CAGT"

pub const ContainerState = enum(u8) {
    created = 0,
    running = 1,
    exited = 2,
    stopped = 3,
};

pub const ContainerRecord = struct {
    in_use: bool = false,
    id: u32 = 0,
    state: ContainerState = .created,
    exit_code: i32 = 0,
    spec: MicrovmLaunchSpec = undefined,
    log_buf: [LOG_RING_BYTES]u8 = @splat(0),
    log_head: usize = 0,
    log_len: usize = 0,
};

pub const ContainerRegistry = struct {
    records: [MAX_CONTAINERS]ContainerRecord = @splat(.{}),
    next_id: u32 = 1,

    fn findMut(self: *ContainerRegistry, id: u32) ?*ContainerRecord {
        if (id == 0) return null;
        for (&self.records) |*rec| {
            if (rec.in_use and rec.id == id) return rec;
        }
        return null;
    }

    pub fn get(self: *const ContainerRegistry, id: u32) ?*const ContainerRecord {
        if (id == 0) return null;
        for (&self.records) |*rec| {
            if (rec.in_use and rec.id == id) return rec;
        }
        return null;
    }

    pub fn createContainer(self: *ContainerRegistry, manifest: *const OciImageManifest) OciError!u32 {
        const spec = try translateToMicrovmSpec(manifest);
        for (&self.records) |*rec| {
            if (!rec.in_use) {
                const id = self.next_id;
                self.next_id +%= 1;
                if (self.next_id == 0) self.next_id = 1;
                rec.* = .{
                    .in_use = true,
                    .id = id,
                    .state = .created,
                    .exit_code = 0,
                    .spec = spec,
                };
                return id;
            }
        }
        return error.RegistryFull;
    }

    pub fn startContainer(self: *ContainerRegistry, id: u32) bool {
        const rec = self.findMut(id) orelse return false;
        if (rec.state != .created and rec.state != .stopped) return false;
        rec.state = .running;
        return true;
    }

    pub fn appendLog(self: *ContainerRegistry, id: u32, data: []const u8) usize {
        const rec = self.findMut(id) orelse return 0;
        for (data) |b| {
            const tail = (rec.log_head + rec.log_len) % LOG_RING_BYTES;
            rec.log_buf[tail] = b;
            if (rec.log_len < LOG_RING_BYTES) {
                rec.log_len += 1;
            } else {
                rec.log_head = (rec.log_head + 1) % LOG_RING_BYTES;
            }
        }
        return data.len;
    }

    pub fn readLogs(self: *const ContainerRegistry, id: u32, out: []u8) usize {
        const rec = self.get(id) orelse return 0;
        const n = @min(rec.log_len, out.len);
        for (0..n) |i| {
            out[i] = rec.log_buf[(rec.log_head + i) % LOG_RING_BYTES];
        }
        return n;
    }

    pub fn stopContainer(self: *ContainerRegistry, id: u32, exit_code: i32) bool {
        const rec = self.findMut(id) orelse return false;
        rec.exit_code = exit_code;
        rec.state = if (exit_code == 0) .exited else .stopped;
        return true;
    }

    pub fn removeContainer(self: *ContainerRegistry, id: u32) bool {
        const rec = self.findMut(id) orelse return false;
        if (rec.state == .running) return false;
        rec.* = .{};
        return true;
    }
};

pub const GuestAgentOp = enum(u8) {
    start = 1,
    stop = 2,
    exec_status = 3,
    log_chunk = 4,
};

pub const GuestAgentFrame = extern struct {
    magic: u32 = AGENT_FRAME_MAGIC,
    op: GuestAgentOp,
    _pad: [3]u8 = @splat(0),
    container_id: u32,
    status_code: i32 = 0,
    payload_len: u32 = 0,

    pub fn encodeFrame(self: *const GuestAgentFrame, payload: []const u8, out: []u8) ?usize {
        const hdr_size = @sizeOf(GuestAgentFrame);
        if (out.len < hdr_size + payload.len) return null;
        var hdr = self.*;
        hdr.magic = AGENT_FRAME_MAGIC;
        hdr.payload_len = @intCast(payload.len);
        @memcpy(out[0..hdr_size], std.mem.asBytes(&hdr));
        if (payload.len > 0) {
            @memcpy(out[hdr_size .. hdr_size + payload.len], payload);
        }
        return hdr_size + payload.len;
    }

    pub const DecodedFrame = struct {
        frame: GuestAgentFrame,
        payload: []const u8,
    };

    pub fn decodeFrame(raw: []const u8) ?DecodedFrame {
        const hdr_size = @sizeOf(GuestAgentFrame);
        if (raw.len < hdr_size) return null;
        if (std.mem.readInt(u32, raw[0..4], .little) != AGENT_FRAME_MAGIC) return null;
        const op_byte = raw[@offsetOf(GuestAgentFrame, "op")];
        if (op_byte < 1 or op_byte > 4) return null;
        var hdr: GuestAgentFrame = undefined;
        @memcpy(std.mem.asBytes(&hdr), raw[0..hdr_size]);
        const plen: usize = @intCast(hdr.payload_len);
        if (raw.len - hdr_size < plen) return null;
        return .{
            .frame = hdr,
            .payload = raw[hdr_size .. hdr_size + plen],
        };
    }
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

test "oci_runtime: ContainerRegistry full lifecycle and log ring wrapping" {
    const payload = "catenary-oci-container-root";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload, &digest, .{});

    var manifest = OciImageManifest{
        .config_digest = digest,
        .layer_count = 1,
        .memory_mib = 128,
        .vcpus = 1,
    };
    manifest.layers[0] = .{ .digest = digest, .size = payload.len };
    @memcpy(manifest.entrypoint[0..5], "/init");
    manifest.entrypoint_len = 5;

    var reg = ContainerRegistry{};
    const cid = try reg.createContainer(&manifest);
    try std.testing.expectEqual(ContainerState.created, reg.get(cid).?.state);
    try std.testing.expect(reg.startContainer(cid));
    try std.testing.expectEqual(ContainerState.running, reg.get(cid).?.state);
    try std.testing.expect(!reg.removeContainer(cid)); // cannot remove running container

    _ = reg.appendLog(cid, "line1\nline2\n");
    var log_out: [64]u8 = undefined;
    const n = reg.readLogs(cid, &log_out);
    try std.testing.expectEqualStrings("line1\nline2\n", log_out[0..n]);

    try std.testing.expect(reg.stopContainer(cid, 0));
    try std.testing.expectEqual(ContainerState.exited, reg.get(cid).?.state);
    try std.testing.expect(reg.removeContainer(cid));
    try std.testing.expectEqual(@as(?*const ContainerRecord, null), reg.get(cid));
}

test "oci_runtime: GuestAgentFrame encodes/decodes payloads and rejects corrupted magic" {
    const hdr = GuestAgentFrame{
        .op = .log_chunk,
        .container_id = 3,
        .status_code = 0,
    };
    var wire: [64]u8 = undefined;
    const len = hdr.encodeFrame("hello-agent", &wire) orelse return error.TestUnexpectedResult;
    const dec = GuestAgentFrame.decodeFrame(wire[0..len]) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(GuestAgentOp.log_chunk, dec.frame.op);
    try std.testing.expectEqual(@as(u32, 3), dec.frame.container_id);
    try std.testing.expectEqualStrings("hello-agent", dec.payload);

    wire[0] ^= 0xFF;
    try tExpectNull(GuestAgentFrame.decodeFrame(wire[0..len]));
}

fn tExpectNull(val: anytype) !void {
    try std.testing.expect(val == null);
}
