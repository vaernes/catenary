const std = @import("std");
const pmm = @import("../kernel/pmm.zig");

pub const Ipv6Addr = extern struct {
    bytes: [16]u8,

    pub fn eql(a: Ipv6Addr, b: Ipv6Addr) bool {
        var i: usize = 0;
        while (i < 16) : (i += 1) {
            if (a.bytes[i] != b.bytes[i]) return false;
        }
        return true;
    }

    pub fn loopback() Ipv6Addr {
        var out: Ipv6Addr = .{ .bytes = @splat(0) };
        out.bytes[15] = 1;
        return out;
    }
};

pub const EndpointId = u64;

pub const Address = extern struct {
    node: Ipv6Addr,
    endpoint: EndpointId,
};

pub const WireVersion: u16 = 1;
pub const WireMagic: u32 = 0x44495043; // 'DIPC'

pub const PageHeader = extern struct {
    magic: u32,
    version: u16,
    header_len: u16,
    payload_len: u32,
    auth_tag: u64,
    src: Address,
    dst: Address,
};

pub const HEADER_SIZE: usize = @sizeOf(PageHeader);
pub const MAX_PAYLOAD: usize = pmm.PAGE_SIZE - HEADER_SIZE;

pub const AllocError = error{ OutOfMemory, PayloadTooLarge };

var auth_key: u64 = 0x7F91_52CD_44A2_E193;

fn u64le(value: u64) [8]u8 {
    return .{
        @as(u8, @truncate(value & 0xFF)),
        @as(u8, @truncate((value >> 8) & 0xFF)),
        @as(u8, @truncate((value >> 16) & 0xFF)),
        @as(u8, @truncate((value >> 24) & 0xFF)),
        @as(u8, @truncate((value >> 32) & 0xFF)),
        @as(u8, @truncate((value >> 40) & 0xFF)),
        @as(u8, @truncate((value >> 48) & 0xFF)),
        @as(u8, @truncate((value >> 56) & 0xFF)),
    };
}

fn u32le(value: u32) [4]u8 {
    return .{
        @as(u8, @truncate(value & 0xFF)),
        @as(u8, @truncate((value >> 8) & 0xFF)),
        @as(u8, @truncate((value >> 16) & 0xFF)),
        @as(u8, @truncate((value >> 24) & 0xFF)),
    };
}

pub fn setAuthKey(seed: u64) void {
    auth_key = if (seed == 0) 1 else seed;
}

/// Cluster-wide key shared by all nodes; authenticates DIPC traffic that
/// crosses the wire. Unlike `auth_key` (per-boot random, node-local) it is the
/// same on every node of a cluster.
var cluster_key: [32]u8 = @splat(0);
var cluster_key_set: bool = false;

pub fn setClusterSecret(secret: []const u8) void {
    const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
    Hmac.create(&cluster_key, "DIPC-CLUSTER-V1", secret);
    cluster_key_set = true;
}

/// Tag for a page crossing the wire. Binds the sender node/endpoint, the
/// destination endpoint and the payload. dst.node is deliberately excluded:
/// netd rewrites it on receive (multicast -> own address) and the receiving
/// kernel routes by its own identity.
pub fn computeClusterTag(src: Address, dst_endpoint: EndpointId, payload: []const u8) u64 {
    const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
    var mac = Hmac.init(&cluster_key);
    mac.update("DIPC-WIRE-V1");
    mac.update(std.mem.asBytes(&src));
    const dst_ep_wide: u64 = @intCast(dst_endpoint);
    const ep_bytes = u64le(dst_ep_wide);
    mac.update(&ep_bytes);
    const len_bytes = u32le(@as(u32, @intCast(payload.len)));
    mac.update(&len_bytes);
    mac.update(payload);
    var digest: [32]u8 = undefined;
    mac.final(&digest);
    return std.mem.readInt(u64, digest[0..8], .little);
}

pub fn verifyClusterTag(hhdm_offset: u64, page_phys: u64) bool {
    if (!cluster_key_set) return false;
    const hdr = headerFromPage(hhdm_offset, page_phys);
    if (hdr.magic != WireMagic or hdr.version != WireVersion) return false;
    if (@as(usize, hdr.header_len) != HEADER_SIZE) return false;
    if (@as(usize, hdr.payload_len) > MAX_PAYLOAD) return false;
    const payload_ptr: [*]const u8 = @ptrFromInt(page_phys + hhdm_offset + HEADER_SIZE);
    const payload = payload_ptr[0..@as(usize, hdr.payload_len)];
    const expected = computeClusterTag(hdr.src, hdr.dst.endpoint, payload);
    return std.crypto.timing_safe.eql([8]u8, u64le(hdr.auth_tag), u64le(expected));
}

pub fn computeAuthTag(src: Address, dst: Address, payload: []const u8) u64 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    const key_bytes = u64le(auth_key);
    const payload_len_bytes = u32le(@as(u32, @intCast(payload.len)));

    hasher.update("DIPC-AUTH-V1");
    hasher.update(&key_bytes);
    hasher.update(std.mem.asBytes(&src));
    hasher.update(std.mem.asBytes(&dst));
    hasher.update(&payload_len_bytes);
    hasher.update(payload);

    var digest: [32]u8 = undefined;
    hasher.final(&digest);

    const a = std.mem.readInt(u64, digest[0..8], .little);
    const b = std.mem.readInt(u64, digest[24..32], .little);
    return a ^ b;
}

pub fn verifyPageAuth(hhdm_offset: u64, page_phys: u64) bool {
    const hdr = headerFromPage(hhdm_offset, page_phys);
    if (hdr.magic != WireMagic or hdr.version != WireVersion) return false;
    if (@as(usize, hdr.header_len) != HEADER_SIZE) return false;
    if (@as(usize, hdr.payload_len) > MAX_PAYLOAD) return false;

    const payload_ptr: [*]const u8 = @ptrFromInt(page_phys + hhdm_offset + HEADER_SIZE);
    const payload = payload_ptr[0..@as(usize, hdr.payload_len)];
    const expected = computeAuthTag(hdr.src, hdr.dst, payload);
    return std.crypto.timing_safe.eql([8]u8, u64le(hdr.auth_tag), u64le(expected));
}

pub const EmptyPageMessage = struct {
    page_phys: u64,
    payload: []u8,
};

pub fn allocEmptyPageMessage(hhdm_offset: u64, src: Address, dst: Address, payload_len: usize) AllocError!EmptyPageMessage {
    if (payload_len > MAX_PAYLOAD) return error.PayloadTooLarge;

    const page_phys = pmm.allocPage() orelse return error.OutOfMemory;
    const page_virt = page_phys + hhdm_offset;
    const hdr: *PageHeader = @ptrFromInt(page_virt);
    hdr.* = .{
        .magic = WireMagic,
        .version = WireVersion,
        .header_len = @as(u16, @intCast(HEADER_SIZE)),
        .payload_len = @as(u32, @intCast(payload_len)),
        .auth_tag = 0,
        .src = src,
        .dst = dst,
    };
    const payload_dst: [*]u8 = @ptrFromInt(page_virt + HEADER_SIZE);
    return .{
        .page_phys = page_phys,
        .payload = payload_dst[0..payload_len],
    };
}

pub fn finalizePageMessage(hhdm_offset: u64, page_phys: u64) void {
    const page_virt = page_phys + hhdm_offset;
    const hdr: *PageHeader = @ptrFromInt(page_virt);
    const payload_ptr: [*]const u8 = @ptrFromInt(page_virt + HEADER_SIZE);
    hdr.auth_tag = computeAuthTag(hdr.src, hdr.dst, payload_ptr[0..@as(usize, hdr.payload_len)]);
}

pub fn allocPageMessage(hhdm_offset: u64, src: Address, dst: Address, payload: []const u8) AllocError!u64 {
    const msg = try allocEmptyPageMessage(hhdm_offset, src, dst, payload.len);
    @memcpy(msg.payload, payload);
    finalizePageMessage(hhdm_offset, msg.page_phys);
    return msg.page_phys;
}

pub fn headerFromPage(hhdm_offset: u64, page_phys: u64) *const PageHeader {
    const page_virt = page_phys + hhdm_offset;
    return @ptrFromInt(page_virt);
}

pub fn checkedPayloadSliceFromPage(hhdm_offset: u64, page_phys: u64) ?[]const u8 {
    const hdr = headerFromPage(hhdm_offset, page_phys);
    if (hdr.magic != WireMagic) return null;
    if (hdr.version != WireVersion) return null;
    if (@as(usize, hdr.header_len) != HEADER_SIZE) return null;

    const payload_len = @as(usize, hdr.payload_len);
    if (payload_len > MAX_PAYLOAD) return null;
    if (!verifyPageAuth(hhdm_offset, page_phys)) return null;

    const payload_ptr: [*]const u8 = @ptrFromInt(page_phys + hhdm_offset + HEADER_SIZE);
    return payload_ptr[0..payload_len];
}

pub fn payloadFromPage(hhdm_offset: u64, page_phys: u64) []const u8 {
    const hdr = headerFromPage(hhdm_offset, page_phys);
    const payload_len = @as(usize, hdr.payload_len);
    if (payload_len > MAX_PAYLOAD) return &[_]u8{};
    const payload_ptr: [*]const u8 = @ptrFromInt(page_phys + hhdm_offset + HEADER_SIZE);
    return payload_ptr[0..payload_len];
}

pub fn payloadSliceFromPage(hhdm_offset: u64, page_phys: u64) []const u8 {
    return checkedPayloadSliceFromPage(hhdm_offset, page_phys) orelse &[_]u8{};
}

pub fn freePageMessage(page_phys: u64) void {
    pmm.freePage(page_phys);
}

test "cluster tags reject altered payload and source identity" {
    const previous_key = cluster_key;
    const previous_set = cluster_key_set;
    defer {
        cluster_key = previous_key;
        cluster_key_set = previous_set;
    }

    var page: [pmm.PAGE_SIZE]u8 align(@alignOf(PageHeader)) = @splat(0);
    const header: *PageHeader = @ptrCast(@alignCast(&page));
    var remote = Ipv6Addr.loopback();
    remote.bytes[0] = 0xFE;
    remote.bytes[1] = 0x80;
    header.* = .{
        .magic = WireMagic,
        .version = WireVersion,
        .header_len = @intCast(HEADER_SIZE),
        .payload_len = 4,
        .auth_tag = 0,
        .src = .{ .node = remote, .endpoint = 7 },
        .dst = .{ .node = Ipv6Addr.loopback(), .endpoint = 10 },
    };
    @memcpy(page[HEADER_SIZE..][0..4], "test");
    cluster_key_set = false;
    try std.testing.expect(!verifyClusterTag(0, @intFromPtr(&page)));
    setClusterSecret("cluster-test-key");
    header.auth_tag = computeClusterTag(header.src, header.dst.endpoint, page[HEADER_SIZE..][0..4]);
    try std.testing.expect(verifyClusterTag(0, @intFromPtr(&page)));
    page[HEADER_SIZE] ^= 1;
    try std.testing.expect(!verifyClusterTag(0, @intFromPtr(&page)));
    page[HEADER_SIZE] ^= 1;
    header.src.endpoint = 8;
    try std.testing.expect(!verifyClusterTag(0, @intFromPtr(&page)));
}
