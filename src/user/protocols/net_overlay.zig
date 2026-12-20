const std = @import("std");
const cluster_keys = @import("cluster_keys.zig");

const ChaCha20Poly1305 = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;

/// Phase 19: Authenticated Multi-Node Guest Overlay, Stateful Flow Engine,
/// Fragment/Extension-Header Guard & Partition-Aware Policy Convergence.
///
/// Implements the proposed design in `PROJECT.md` (virtual guest networking):
/// - AEAD-protected guest Ethernet overlay (`ChaCha20Poly1305` + `HKDF-SHA256`)
/// - 64-bit sliding anti-replay window (updated only after AEAD verification)
/// - Path MTU enforcement supporting >= 1280-byte IPv6 guest payloads
/// - Binding verification of `(cluster_id, src_node_id, segment_id, src_port_id, attachment_gen)`
/// - Bounded stateful flow engine tied to attachment generations and policy revision
/// - Fragment & IPv6 extension-header chain policy guards (overlapping/tiny/excessive)
/// - Partition-aware policy convergence tracking ("committed is not globally enforced")
pub const OVERLAY_MAGIC: u32 = 0x434F564C; // 'COVL'
pub const OVERLAY_VERSION: u16 = 1;

pub const MIN_IPV6_GUEST_MTU: u16 = 1280;
pub const ETH_HEADER_LEN: u16 = 14;
pub const UNDERLAY_IP6_UDP_OVERHEAD: u16 = 48; // 40B IPv6 + 8B UDP
pub const AEAD_TAG_LEN: u16 = 16;
pub const MAX_ETH_FRAME_LEN: usize = 1514;

pub const OverlayHeader = extern struct {
    magic: u32 = OVERLAY_MAGIC,
    version: u16 = OVERLAY_VERSION,
    flags: u16 = 0,
    cluster_id: u64 = 0,
    segment_id: u64 = 0,
    src_node_id: u32 = 0,
    src_port_id: u32 = 0,
    attachment_gen: u64 = 0,
    policy_revision: u64 = 0,
    seq_num: u64 = 0,
    payload_len: u16 = 0,
    _pad: [6]u8 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(OverlayHeader) == 64);
}

pub const MIN_REQUIRED_UNDERLAY_PMTU: u16 =
    MIN_IPV6_GUEST_MTU + ETH_HEADER_LEN + UNDERLAY_IP6_UDP_OVERHEAD + @sizeOf(OverlayHeader) + AEAD_TAG_LEN;

pub const OverlayError = error{
    SessionRevoked,
    PathMtuTooSmall,
    FrameTooLarge,
    BufferTooSmall,
    RekeyRequired,
    InvalidPacket,
    UnsupportedVersion,
    BindingMismatch,
    InvalidSequence,
    ReplayDetected,
    TooOldReplay,
    AuthenticationFailed,
    FlowTableFull,
    ConvergenceTableFull,
};

pub const OverlayCounters = struct {
    tx_ok: u64 = 0,
    rx_ok: u64 = 0,
    auth_failures: u64 = 0,
    replay_drops: u64 = 0,
    pmtu_drops: u64 = 0,
    binding_drops: u64 = 0,
    version_drops: u64 = 0,
};

/// 64-bit sliding anti-replay window.
pub const ReplayWindow = struct {
    highest_seq: u64 = 0,
    bitmap: u64 = 0,
    initialized: bool = false,

    pub fn checkOnly(self: *const ReplayWindow, seq: u64) OverlayError!void {
        if (seq == 0) return error.InvalidSequence;
        if (!self.initialized) return;
        if (seq > self.highest_seq) return;
        const delta = self.highest_seq - seq;
        if (delta >= 64) return error.TooOldReplay;
        const bit: u64 = @as(u64, 1) << @intCast(delta);
        if ((self.bitmap & bit) != 0) return error.ReplayDetected;
    }

    pub fn commit(self: *ReplayWindow, seq: u64) void {
        if (!self.initialized) {
            self.highest_seq = seq;
            self.bitmap = 1;
            self.initialized = true;
            return;
        }
        if (seq > self.highest_seq) {
            const shift = seq - self.highest_seq;
            if (shift >= 64) {
                self.bitmap = 1;
            } else {
                self.bitmap = (self.bitmap << @intCast(shift)) | 1;
            }
            self.highest_seq = seq;
        } else {
            const delta = self.highest_seq - seq;
            if (delta < 64) {
                self.bitmap |= @as(u64, 1) << @intCast(delta);
            }
        }
    }

    pub fn checkAndUpdate(self: *ReplayWindow, seq: u64) OverlayError!void {
        try self.checkOnly(seq);
        self.commit(seq);
    }
};

/// Derive a 32-byte directional overlay session key via HKDF-SHA256 bound to
/// cluster ID, ordered (sender_node_id -> receiver_node_id), and session epoch.
/// Using ordered directional keys prevents bidirectional ChaCha20-Poly1305 nonce reuse
/// when both peers start at (session_epoch=1, seq=1).
pub fn deriveDirectionalSessionKey(
    psk: []const u8,
    cluster_id: u64,
    sender_node_id: u32,
    receiver_node_id: u32,
    session_epoch: u64,
) [32]u8 {
    const prk = HkdfSha256.extract("CATENARY-OVERLAY-SALT-V1", psk);

    var ctx: [20]u8 = undefined;
    std.mem.writeInt(u64, ctx[0..8], cluster_id, .big);
    std.mem.writeInt(u32, ctx[8..12], sender_node_id, .big);
    std.mem.writeInt(u32, ctx[12..16], receiver_node_id, .big);
    std.mem.writeInt(u32, ctx[16..20], @truncate(session_epoch), .big);

    var key: [32]u8 = undefined;
    HkdfSha256.expand(&key, &ctx, prk);
    return key;
}

/// Legacy symmetric helper retained for compatibility; prefer `deriveDirectionalSessionKey`.
pub fn deriveSessionKey(
    psk: []const u8,
    cluster_id: u64,
    local_node_id: u32,
    peer_node_id: u32,
    session_epoch: u64,
) [32]u8 {
    return deriveDirectionalSessionKey(psk, cluster_id, local_node_id, peer_node_id, session_epoch);
}

fn buildNonce(session_epoch: u64, seq: u64) [12]u8 {
    var nonce: [12]u8 = undefined;
    std.mem.writeInt(u32, nonce[0..4], @truncate(session_epoch), .big);
    std.mem.writeInt(u64, nonce[4..12], seq, .big);
    return nonce;
}

pub const EncapHeaderParams = struct {
    cluster_id: u64,
    segment_id: u64,
    src_node_id: u32,
    src_port_id: u32,
    attachment_gen: u64,
    policy_revision: u64,
    flags: u16 = 0,
};

pub const DecapResult = struct {
    header: OverlayHeader,
    frame_len: usize,
};

pub const OverlaySession = struct {
    tx_key: [32]u8 = @splat(0),
    rx_key: [32]u8 = @splat(0),
    session_epoch: u64 = 1,
    tx_seq: u64 = 0,
    replay: ReplayWindow = .{},
    underlay_pmtu: u16 = 1500,
    revoked: bool = false,
    counters: OverlayCounters = .{},

    pub fn initWithKeys(
        tx_key: [32]u8,
        rx_key: [32]u8,
        session_epoch: u64,
        underlay_pmtu: u16,
    ) OverlaySession {
        return .{
            .tx_key = tx_key,
            .rx_key = rx_key,
            .session_epoch = session_epoch,
            .tx_seq = 0,
            .replay = .{},
            .underlay_pmtu = underlay_pmtu,
            .revoked = false,
            .counters = .{},
        };
    }

    pub fn establishAuthenticatedSession(
        is_initiator: bool,
        cluster_id: u64,
        session_epoch: u64,
        ca_pub: [32]u8,
        local_identity: *const cluster_keys.NodeIdentity,
        remote_cert: *const cluster_keys.NodeCertificate,
        local_ephemeral_secret: [32]u8,
        remote_ephemeral_pub: [32]u8,
        underlay_pmtu: u16,
    ) OverlayError!OverlaySession {
        if (!cluster_keys.verifyNodeCertificate(ca_pub, remote_cert)) {
            return error.AuthenticationFailed;
        }
        const keys = cluster_keys.deriveAuthenticatedOverlayKeys(
            is_initiator,
            cluster_id,
            session_epoch,
            local_identity.dh_kp.secret_key,
            remote_cert.x25519_pub,
            local_ephemeral_secret,
            remote_ephemeral_pub,
        ) catch return error.AuthenticationFailed;
        return initWithKeys(keys.tx_key, keys.rx_key, session_epoch, underlay_pmtu);
    }

    pub fn init(
        psk: []const u8,
        cluster_id: u64,
        local_node_id: u32,
        peer_node_id: u32,
        session_epoch: u64,
        underlay_pmtu: u16,
    ) OverlaySession {
        return .{
            .tx_key = deriveDirectionalSessionKey(psk, cluster_id, local_node_id, peer_node_id, session_epoch),
            .rx_key = deriveDirectionalSessionKey(psk, cluster_id, peer_node_id, local_node_id, session_epoch),
            .session_epoch = session_epoch,
            .underlay_pmtu = underlay_pmtu,
        };
    }

    pub fn rekey(
        self: *OverlaySession,
        psk: []const u8,
        cluster_id: u64,
        local_node_id: u32,
        peer_node_id: u32,
    ) void {
        self.session_epoch +%= 1;
        self.tx_key = deriveDirectionalSessionKey(psk, cluster_id, local_node_id, peer_node_id, self.session_epoch);
        self.rx_key = deriveDirectionalSessionKey(psk, cluster_id, peer_node_id, local_node_id, self.session_epoch);
        self.tx_seq = 0;
        self.replay = .{};
    }

    pub fn encapsulate(
        self: *OverlaySession,
        params: EncapHeaderParams,
        plaintext_frame: []const u8,
        out_buf: []u8,
    ) OverlayError!usize {
        if (self.revoked) return error.SessionRevoked;
        if (self.underlay_pmtu < MIN_REQUIRED_UNDERLAY_PMTU) {
            self.counters.pmtu_drops += 1;
            return error.PathMtuTooSmall;
        }
        if (plaintext_frame.len == 0 or plaintext_frame.len > MAX_ETH_FRAME_LEN) {
            return error.FrameTooLarge;
        }
        if (self.tx_seq == std.math.maxInt(u64)) return error.RekeyRequired;

        const total_len = @sizeOf(OverlayHeader) + plaintext_frame.len + AEAD_TAG_LEN;
        if (total_len + UNDERLAY_IP6_UDP_OVERHEAD > self.underlay_pmtu) {
            self.counters.pmtu_drops += 1;
            return error.PathMtuTooSmall;
        }
        if (out_buf.len < total_len) return error.BufferTooSmall;

        self.tx_seq += 1;
        const hdr = OverlayHeader{
            .magic = OVERLAY_MAGIC,
            .version = OVERLAY_VERSION,
            .flags = params.flags,
            .cluster_id = params.cluster_id,
            .segment_id = params.segment_id,
            .src_node_id = params.src_node_id,
            .src_port_id = params.src_port_id,
            .attachment_gen = params.attachment_gen,
            .policy_revision = params.policy_revision,
            .seq_num = self.tx_seq,
            .payload_len = @intCast(plaintext_frame.len),
        };

        const hdr_bytes = std.mem.asBytes(&hdr);
        @memcpy(out_buf[0..@sizeOf(OverlayHeader)], hdr_bytes);

        const ct_slice = out_buf[@sizeOf(OverlayHeader) .. @sizeOf(OverlayHeader) + plaintext_frame.len];
        var tag: [AEAD_TAG_LEN]u8 = undefined;
        const nonce = buildNonce(self.session_epoch, hdr.seq_num);
        ChaCha20Poly1305.encrypt(ct_slice, &tag, plaintext_frame, hdr_bytes, nonce, self.tx_key);
        @memcpy(out_buf[@sizeOf(OverlayHeader) + plaintext_frame.len .. total_len], &tag);

        self.counters.tx_ok += 1;
        return total_len;
    }

    pub fn decapsulate(
        self: *OverlaySession,
        expected_cluster_id: u64,
        expected_src_node: u32,
        expected_segment: u64,
        expected_port: u32,
        expected_gen: u64,
        packet: []const u8,
        out_frame: []u8,
    ) OverlayError!DecapResult {
        if (self.revoked) return error.SessionRevoked;
        if (packet.len < @sizeOf(OverlayHeader) + AEAD_TAG_LEN + 1) {
            return error.InvalidPacket;
        }

        const hdr_bytes = packet[0..@sizeOf(OverlayHeader)];
        var hdr: OverlayHeader = undefined;
        @memcpy(std.mem.asBytes(&hdr), hdr_bytes);

        if (hdr.magic != OVERLAY_MAGIC) return error.InvalidPacket;
        if (hdr.version != OVERLAY_VERSION) {
            self.counters.version_drops += 1;
            return error.UnsupportedVersion;
        }

        const payload_len: usize = hdr.payload_len;
        if (payload_len == 0 or payload_len > MAX_ETH_FRAME_LEN or
            packet.len != @sizeOf(OverlayHeader) + payload_len + AEAD_TAG_LEN)
        {
            return error.InvalidPacket;
        }
        if (out_frame.len < payload_len) return error.BufferTooSmall;

        if (hdr.cluster_id != expected_cluster_id or
            hdr.src_node_id != expected_src_node or
            hdr.segment_id != expected_segment or
            hdr.src_port_id != expected_port or
            hdr.attachment_gen != expected_gen)
        {
            self.counters.binding_drops += 1;
            return error.BindingMismatch;
        }

        self.replay.checkOnly(hdr.seq_num) catch |err| {
            self.counters.replay_drops += 1;
            return err;
        };

        const ct_slice = packet[@sizeOf(OverlayHeader) .. @sizeOf(OverlayHeader) + payload_len];
        var tag: [AEAD_TAG_LEN]u8 = undefined;
        @memcpy(&tag, packet[@sizeOf(OverlayHeader) + payload_len ..]);

        const nonce = buildNonce(self.session_epoch, hdr.seq_num);
        ChaCha20Poly1305.decrypt(out_frame[0..payload_len], ct_slice, tag, hdr_bytes, nonce, self.rx_key) catch {
            self.counters.auth_failures += 1;
            return error.AuthenticationFailed;
        };

        // Advance replay window only after AEAD tag verification succeeds.
        self.replay.commit(hdr.seq_num);
        self.counters.rx_ok += 1;
        return .{ .header = hdr, .frame_len = payload_len };
    }
};

// ---------------------------------------------------------------------------
// Bounded Stateful Flow Engine
// ---------------------------------------------------------------------------

pub const MAX_FLOWS: usize = 64;

pub const FlowKey = struct {
    ip_version: u8 = 0,
    protocol: u8 = 0,
    src_ip: [16]u8 = @splat(0),
    dst_ip: [16]u8 = @splat(0),
    src_port: u16 = 0,
    dst_port: u16 = 0,

    pub fn reversed(self: FlowKey) FlowKey {
        return .{
            .ip_version = self.ip_version,
            .protocol = self.protocol,
            .src_ip = self.dst_ip,
            .dst_ip = self.src_ip,
            .src_port = self.dst_port,
            .dst_port = self.src_port,
        };
    }

    pub fn eql(a: FlowKey, b: FlowKey) bool {
        return a.ip_version == b.ip_version and
            a.protocol == b.protocol and
            a.src_port == b.src_port and
            a.dst_port == b.dst_port and
            std.mem.eql(u8, &a.src_ip, &b.src_ip) and
            std.mem.eql(u8, &a.dst_ip, &b.dst_ip);
    }
};

pub const FlowEntry = struct {
    active: bool = false,
    key: FlowKey = .{},
    src_port_id: u32 = 0,
    src_gen: u64 = 0,
    dst_port_id: u32 = 0,
    dst_gen: u64 = 0,
    policy_revision: u64 = 0,
};

pub const FlowTable = struct {
    entries: [MAX_FLOWS]FlowEntry = @splat(.{}),

    pub fn insertFlow(
        self: *FlowTable,
        key: FlowKey,
        src_port_id: u32,
        src_gen: u64,
        dst_port_id: u32,
        dst_gen: u64,
        policy_revision: u64,
    ) OverlayError!void {
        for (&self.entries) |*e| {
            if (e.active and e.key.eql(key) and e.src_port_id == src_port_id and e.dst_port_id == dst_port_id) {
                e.* = .{
                    .active = true,
                    .key = key,
                    .src_port_id = src_port_id,
                    .src_gen = src_gen,
                    .dst_port_id = dst_port_id,
                    .dst_gen = dst_gen,
                    .policy_revision = policy_revision,
                };
                return;
            }
        }
        for (&self.entries) |*e| {
            if (!e.active) {
                e.* = .{
                    .active = true,
                    .key = key,
                    .src_port_id = src_port_id,
                    .src_gen = src_gen,
                    .dst_port_id = dst_port_id,
                    .dst_gen = dst_gen,
                    .policy_revision = policy_revision,
                };
                return;
            }
        }
        return error.FlowTableFull;
    }

    /// Match stateful return traffic ONLY if the reversed 5-tuple, both attachment
    /// generations, and active policy revision all match.
    pub fn matchReturnFlow(
        self: *const FlowTable,
        reply_key: FlowKey,
        reply_src_port_id: u32,
        reply_src_gen: u64,
        reply_dst_port_id: u32,
        reply_dst_gen: u64,
        active_policy_rev: u64,
    ) bool {
        const expected_fwd = reply_key.reversed();
        for (&self.entries) |*e| {
            if (!e.active) continue;
            if (e.key.eql(expected_fwd) and
                e.dst_port_id == reply_src_port_id and
                e.dst_gen == reply_src_gen and
                e.src_port_id == reply_dst_port_id and
                e.src_gen == reply_dst_gen and
                e.policy_revision == active_policy_rev)
            {
                return true;
            }
        }
        return false;
    }

    pub fn revokePortFlows(self: *FlowTable, port_id: u32) usize {
        var count: usize = 0;
        for (&self.entries) |*e| {
            if (e.active and (e.src_port_id == port_id or e.dst_port_id == port_id)) {
                e.active = false;
                count += 1;
            }
        }
        return count;
    }

    pub fn revokeBelowRevision(self: *FlowTable, min_rev: u64) usize {
        var count: usize = 0;
        for (&self.entries) |*e| {
            if (e.active and e.policy_revision < min_rev) {
                e.active = false;
                count += 1;
            }
        }
        return count;
    }

    pub fn revokeForAttachment(self: *FlowTable, port_id: u32, generation: u64) usize {
        var count: usize = 0;
        for (&self.entries) |*e| {
            if (!e.active) continue;
            if ((e.src_port_id == port_id and e.src_gen != generation) or
                (e.dst_port_id == port_id and e.dst_gen != generation) or
                (generation == 0 and (e.src_port_id == port_id or e.dst_port_id == port_id)))
            {
                e.active = false;
                count += 1;
            }
        }
        return count;
    }

    /// Match return traffic received from the overlay for a locally attached port.
    pub fn matchRemoteReturnForPort(
        self: *const FlowTable,
        reply_key: FlowKey,
        local_port_id: u32,
        local_gen: u64,
        active_policy_rev: u64,
    ) bool {
        const expected_fwd = reply_key.reversed();
        for (&self.entries) |*e| {
            if (!e.active) continue;
            if (e.key.eql(expected_fwd) and
                e.src_port_id == local_port_id and
                e.src_gen == local_gen and
                e.policy_revision == active_policy_rev)
            {
                return true;
            }
        }
        return false;
    }
};

pub fn extractFlowKey(frame: []const u8) ?FlowKey {
    if (frame.len < 14) return null;
    const ethertype = std.mem.readInt(u16, frame[12..14], .big);
    if (ethertype == 0x0800) {
        const p = frame[14..];
        if (p.len < 20 or (p[0] >> 4) != 4) return null;
        const ihl = @as(usize, p[0] & 0x0F) * 4;
        const tot = std.mem.readInt(u16, p[2..4], .big);
        if (ihl < 20 or tot < ihl + 8 or tot > p.len) return null;
        const proto = p[9];
        if (proto != 6 and proto != 17) return null;
        var key = FlowKey{
            .ip_version = 4,
            .protocol = proto,
            .src_port = std.mem.readInt(u16, p[ihl..][0..2], .big),
            .dst_port = std.mem.readInt(u16, p[ihl + 2 ..][0..2], .big),
        };
        @memcpy(key.src_ip[0..4], p[12..16]);
        @memcpy(key.dst_ip[0..4], p[16..20]);
        return key;
    } else if (ethertype == 0x86DD) {
        const p = frame[14..];
        if (p.len < 48 or (p[0] >> 4) != 6) return null;
        const plen = std.mem.readInt(u16, p[4..6], .big);
        if (40 + @as(usize, plen) > p.len or plen < 8) return null;
        const proto = p[6];
        if (proto != 6 and proto != 17) return null;
        var key = FlowKey{
            .ip_version = 6,
            .protocol = proto,
            .src_port = std.mem.readInt(u16, p[40..42], .big),
            .dst_port = std.mem.readInt(u16, p[42..44], .big),
        };
        @memcpy(&key.src_ip, p[8..24]);
        @memcpy(&key.dst_ip, p[24..40]);
        return key;
    }
    return null;
}

pub fn extractFragmentMeta(frame: []const u8) ?FragmentMeta {
    if (frame.len < 14) return null;
    const ethertype = std.mem.readInt(u16, frame[12..14], .big);
    if (ethertype == 0x0806) {
        return .{ .ip_version = 4, .frag_offset = 0, .more_fragments = false, .payload_len = 28, .ext_header_count = 0 };
    } else if (ethertype == 0x0800) {
        const p = frame[14..];
        if (p.len < 20 or (p[0] >> 4) != 4) return null;
        const ihl = @as(usize, p[0] & 0x0F) * 4;
        const tot = std.mem.readInt(u16, p[2..4], .big);
        if (ihl < 20 or tot < ihl or tot > p.len) return null;
        const frag = std.mem.readInt(u16, p[6..8], .big);
        return .{
            .ip_version = 4,
            .frag_offset = frag & 0x1FFF,
            .more_fragments = (frag & 0x2000) != 0,
            .payload_len = @intCast(tot - ihl),
            .ext_header_count = 0,
        };
    } else if (ethertype == 0x86DD) {
        const p = frame[14..];
        if (p.len < 40 or (p[0] >> 4) != 6) return null;
        const plen = std.mem.readInt(u16, p[4..6], .big);
        const end = 40 + @as(usize, plen);
        if (end > p.len) return null;

        var next_hdr: u8 = p[6];
        var off: usize = 40;
        var ext_count: u8 = 0;
        var frag_offset: u16 = 0;
        var more_fragments: bool = false;

        // Walk IPv6 extension headers (Hop-by-Hop=0, Routing=43, Fragment=44, DestOpts=60)
        // with bounded iterations so oversized chains are caught by FragmentGuard.
        var steps: u8 = 0;
        while (steps < MAX_EXT_HEADER_CHAIN + 2) : (steps += 1) {
            if (next_hdr == 44) {
                if (off + 8 > end) return null;
                const frag_field = std.mem.readInt(u16, p[off + 2 ..][0..2], .big);
                frag_offset = (frag_field >> 3) & 0x1FFF;
                more_fragments = (frag_field & 0x0001) != 0;
                next_hdr = p[off];
                off += 8;
                ext_count += 1;
                break;
            } else if (next_hdr == 0 or next_hdr == 43 or next_hdr == 60) {
                if (off + 8 > end) return null;
                const hdr_len = (@as(usize, p[off + 1]) + 1) * 8;
                if (off + hdr_len > end) return null;
                next_hdr = p[off];
                off += hdr_len;
                ext_count += 1;
            } else {
                break;
            }
        }

        return .{
            .ip_version = 6,
            .frag_offset = frag_offset,
            .more_fragments = more_fragments,
            .payload_len = @intCast(end - off),
            .ext_header_count = ext_count,
        };
    }
    return null;
}

// ---------------------------------------------------------------------------
// Fragment & IPv6 Extension-Header Policy Guard
// ---------------------------------------------------------------------------

pub const MAX_EXT_HEADER_CHAIN: u8 = 4;
pub const MIN_INITIAL_FRAG_LEN: u16 = 64;

pub const FragmentMeta = struct {
    ip_version: u8,
    frag_offset: u16,
    more_fragments: bool,
    payload_len: u16,
    ext_header_count: u8,
    overlapping: bool = false,
};

pub const FragmentDecision = enum(u8) {
    allow = 0,
    drop_overlapping = 1,
    drop_excessive_ext_headers = 2,
    drop_tiny_fragment = 3,
    drop_ambiguous_non_initial = 4,
};

pub const FragmentGuard = struct {
    allowed: u64 = 0,
    dropped_overlapping: u64 = 0,
    dropped_ext_chain: u64 = 0,
    dropped_tiny: u64 = 0,
    dropped_non_initial: u64 = 0,

    pub fn evaluate(self: *FragmentGuard, meta: FragmentMeta) FragmentDecision {
        if (meta.overlapping) {
            self.dropped_overlapping += 1;
            return .drop_overlapping;
        }
        if (meta.ip_version == 6 and meta.ext_header_count > MAX_EXT_HEADER_CHAIN) {
            self.dropped_ext_chain += 1;
            return .drop_excessive_ext_headers;
        }
        if (meta.frag_offset > 0) {
            self.dropped_non_initial += 1;
            return .drop_ambiguous_non_initial;
        }
        if (meta.more_fragments and meta.payload_len < MIN_INITIAL_FRAG_LEN) {
            self.dropped_tiny += 1;
            return .drop_tiny_fragment;
        }
        // Unfragmented packets and valid IPv6 atomic fragments (offset == 0, !more_fragments, bounded ext chain) pass.
        self.allowed += 1;
        return .allow;
    }

    pub fn inspectFrame(self: *FragmentGuard, frame: []const u8) FragmentDecision {
        const meta = extractFragmentMeta(frame) orelse return .drop_tiny_fragment;
        return self.evaluate(meta);
    }
};

// ---------------------------------------------------------------------------
// Partition-Aware Policy Convergence Tracker
// ---------------------------------------------------------------------------

pub const MAX_CONVERGENCE_ATTACHMENTS: usize = 16;

pub const EnforcementState = enum(u8) {
    idle = 0,
    reconciling = 1,
    globally_enforced = 2,
    blocked_unreachable = 3,
    stale_lease = 4,
};

pub const AttachmentConvergence = struct {
    active: bool = false,
    port_id: u32 = 0,
    node_id: u32 = 0,
    applied_revision: u64 = 0,
    fenced: bool = false,
    reachable: bool = true,
    lease_valid: bool = true,
};

pub const PolicyConvergenceTracker = struct {
    desired_revision: u64 = 0,
    committed_revision: u64 = 0,
    attachments: [MAX_CONVERGENCE_ATTACHMENTS]AttachmentConvergence = @splat(.{}),

    pub fn setDesiredRevision(self: *PolicyConvergenceTracker, rev: u64) void {
        if (rev > self.desired_revision) self.desired_revision = rev;
    }

    pub fn commitRevision(self: *PolicyConvergenceTracker, rev: u64) void {
        if (rev > self.desired_revision) self.desired_revision = rev;
        if (rev > self.committed_revision) self.committed_revision = rev;
    }

    pub fn updateAttachment(
        self: *PolicyConvergenceTracker,
        port_id: u32,
        node_id: u32,
        applied_revision: u64,
        fenced: bool,
        reachable: bool,
        lease_valid: bool,
    ) OverlayError!void {
        for (&self.attachments) |*a| {
            if (a.active and a.port_id == port_id) {
                a.* = .{
                    .active = true,
                    .port_id = port_id,
                    .node_id = node_id,
                    .applied_revision = applied_revision,
                    .fenced = fenced,
                    .reachable = reachable,
                    .lease_valid = lease_valid,
                };
                return;
            }
        }
        for (&self.attachments) |*a| {
            if (!a.active) {
                a.* = .{
                    .active = true,
                    .port_id = port_id,
                    .node_id = node_id,
                    .applied_revision = applied_revision,
                    .fenced = fenced,
                    .reachable = reachable,
                    .lease_valid = lease_valid,
                };
                return;
            }
        }
        return error.ConvergenceTableFull;
    }

    /// Evaluate enforcement status. "Committed is not globally enforced": returns
    /// `.globally_enforced` only when every attachment has applied >= committed_revision or is fenced.
    pub fn status(self: *const PolicyConvergenceTracker) EnforcementState {
        var any_active = false;
        var has_reconciling = false;

        for (&self.attachments) |*a| {
            if (!a.active) continue;
            any_active = true;
            if (a.fenced or a.applied_revision >= self.committed_revision) continue;
            if (!a.reachable) return .blocked_unreachable;
            if (!a.lease_valid) return .stale_lease;
            has_reconciling = true;
        }
        if (!any_active) return .idle;
        return if (has_reconciling) .reconciling else .globally_enforced;
    }
};

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "net_overlay: AEAD encrypt/decrypt, tamper, anti-replay, binding, and PMTU enforcement" {
    const t = std.testing;
    const psk = "catenary-overlay-test-psk-01";
    var tx_sess = OverlaySession.init(psk, 100, 1, 2, 1, 1500);
    var rx_sess = OverlaySession.init(psk, 100, 2, 1, 1, 1500);

    var frame: [128]u8 = @splat(0x5A);
    var wire: [2048]u8 = undefined;
    var out_frame: [2048]u8 = undefined;

    const params = EncapHeaderParams{
        .cluster_id = 100,
        .segment_id = 7,
        .src_node_id = 1,
        .src_port_id = 11,
        .attachment_gen = 3,
        .policy_revision = 5,
    };
    const wire_len = try tx_sess.encapsulate(params, &frame, &wire);
    const dec = try rx_sess.decapsulate(100, 1, 7, 11, 3, wire[0..wire_len], &out_frame);
    try t.expectEqual(frame.len, dec.frame_len);
    try t.expectEqualSlices(u8, &frame, out_frame[0..dec.frame_len]);

    // Replay of identical packet rejected
    try t.expectError(error.ReplayDetected, rx_sess.decapsulate(100, 1, 7, 11, 3, wire[0..wire_len], &out_frame));

    // Tampered ciphertext rejected without advancing replay window
    var wire2: [2048]u8 = undefined;
    const wire2_len = try tx_sess.encapsulate(params, &frame, &wire2);
    wire2[@sizeOf(OverlayHeader) + 4] ^= 0xFF;
    try t.expectError(error.AuthenticationFailed, rx_sess.decapsulate(100, 1, 7, 11, 3, wire2[0..wire2_len], &out_frame));
    wire2[@sizeOf(OverlayHeader) + 4] ^= 0xFF;
    // Original packet 2 still succeeds because failed auth did not poison replay window!
    _ = try rx_sess.decapsulate(100, 1, 7, 11, 3, wire2[0..wire2_len], &out_frame);

    // Forged segment/port/generation binding rejected
    var wire3: [2048]u8 = undefined;
    const wire3_len = try tx_sess.encapsulate(params, &frame, &wire3);
    try t.expectError(error.BindingMismatch, rx_sess.decapsulate(100, 1, 99, 11, 3, wire3[0..wire3_len], &out_frame));
    try t.expectError(error.BindingMismatch, rx_sess.decapsulate(100, 1, 7, 11, 4, wire3[0..wire3_len], &out_frame));

    // PMTU below MIN_REQUIRED_UNDERLAY_PMTU fails closed
    tx_sess.underlay_pmtu = MIN_REQUIRED_UNDERLAY_PMTU - 1;
    try t.expectError(error.PathMtuTooSmall, tx_sess.encapsulate(params, &frame, &wire));
}

test "net_overlay: stateful flow matching, generation/policy revocation, and fragment guards" {
    const t = std.testing;
    var flows = FlowTable{};
    const fwd = FlowKey{
        .ip_version = 6,
        .protocol = 17,
        .src_ip = .{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 },
        .dst_ip = .{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 },
        .src_port = 40000,
        .dst_port = 8080,
    };
    try flows.insertFlow(fwd, 1, 10, 2, 20, 5);
    try t.expect(flows.matchReturnFlow(fwd.reversed(), 2, 20, 1, 10, 5));
    // Stale generation or changed policy revision blocks return traffic immediately
    try t.expect(!flows.matchReturnFlow(fwd.reversed(), 2, 21, 1, 10, 5));
    try t.expect(!flows.matchReturnFlow(fwd.reversed(), 2, 20, 1, 10, 6));
    try t.expectEqual(@as(usize, 1), flows.revokeBelowRevision(6));
    try t.expect(!flows.matchReturnFlow(fwd.reversed(), 2, 20, 1, 10, 5));

    // Fragment & IPv6 extension-header chain checks
    var fg = FragmentGuard{};
    try t.expectEqual(FragmentDecision.allow, fg.evaluate(.{
        .ip_version = 6,
        .frag_offset = 0,
        .more_fragments = false,
        .payload_len = 128,
        .ext_header_count = 2,
    }));
    try t.expectEqual(FragmentDecision.drop_overlapping, fg.evaluate(.{
        .ip_version = 6,
        .frag_offset = 0,
        .more_fragments = true,
        .payload_len = 128,
        .ext_header_count = 1,
        .overlapping = true,
    }));
    try t.expectEqual(FragmentDecision.drop_excessive_ext_headers, fg.evaluate(.{
        .ip_version = 6,
        .frag_offset = 0,
        .more_fragments = false,
        .payload_len = 128,
        .ext_header_count = 6,
    }));
    try t.expectEqual(FragmentDecision.drop_tiny_fragment, fg.evaluate(.{
        .ip_version = 4,
        .frag_offset = 0,
        .more_fragments = true,
        .payload_len = 24,
        .ext_header_count = 0,
    }));
    try t.expectEqual(FragmentDecision.drop_ambiguous_non_initial, fg.evaluate(.{
        .ip_version = 4,
        .frag_offset = 64,
        .more_fragments = false,
        .payload_len = 128,
        .ext_header_count = 0,
    }));
}

test "net_overlay: partition-aware policy convergence requires apply or verified fence" {
    const t = std.testing;
    var conv = PolicyConvergenceTracker{};
    conv.commitRevision(7);
    try conv.updateAttachment(1, 1, 7, false, true, true);
    try conv.updateAttachment(2, 2, 6, false, true, true);
    try t.expectEqual(EnforcementState.reconciling, conv.status());

    // Node 2 partitions before applying revision 7 -> blocked_unreachable, NOT globally_enforced
    try conv.updateAttachment(2, 2, 6, false, false, true);
    try t.expectEqual(EnforcementState.blocked_unreachable, conv.status());

    // Verifiably fencing node 2 satisfies global enforcement
    try conv.updateAttachment(2, 2, 6, true, false, false);
    try t.expectEqual(EnforcementState.globally_enforced, conv.status());
}

test "net_overlay: phase23 full cross-node vSwitch + AEAD + flow + fragment pipeline" {
    const vs = @import("virtual_switch.zig");
    const t = std.testing;

    var sw_a: vs.Switch = .{};
    var sw_b: vs.Switch = .{};
    const mac_a = [_]u8{ 0x02, 0xCA, 0, 0, 0, 1 };
    const mac_b = [_]u8{ 0x02, 0xCA, 0, 0, 0, 2 };
    const ip4_a = [_]u8{ 10, 77, 0, 1 };
    const ip4_b = [_]u8{ 10, 77, 0, 2 };
    var wide_a: [16]u8 = @splat(0);
    var wide_b: [16]u8 = @splat(0);
    @memcpy(wide_a[0..4], &ip4_a);
    @memcpy(wide_b[0..4], &ip4_b);

    var pol_a: vs.Policy = .{};
    pol_a.egress[0] = .{ .ip_version = .ipv4, .protocol = 17, .destination = wide_b, .destination_port_first = 53, .destination_port_last = 53 };
    pol_a.egress_count = 1;
    var pol_b: vs.Policy = .{};
    pol_b.ingress[0] = .{ .ip_version = .ipv4, .protocol = 17, .destination = wide_b, .destination_port_first = 53, .destination_port_last = 53 };
    pol_b.ingress_count = 1;

    const gen_a = sw_a.attach(.{
        .id = 1,
        .segment = 1,
        .mac = mac_a,
        .ipv4_addresses = .{ ip4_a, @splat(0), @splat(0), @splat(0) },
        .ipv4_count = 1,
        .policy = pol_a,
    }) orelse return error.TestUnexpectedResult;
    _ = sw_b.attach(.{
        .id = 2,
        .segment = 1,
        .mac = mac_b,
        .ipv4_addresses = .{ ip4_b, @splat(0), @splat(0), @splat(0) },
        .ipv4_count = 1,
        .policy = pol_b,
    }) orelse return error.TestUnexpectedResult;

    // Build UDP Ethernet frame from A to B
    var frame: [64]u8 = @splat(0);
    @memcpy(frame[0..6], &mac_b);
    @memcpy(frame[6..12], &mac_a);
    std.mem.writeInt(u16, frame[12..14], 0x0800, .big);
    frame[14] = 0x45;
    std.mem.writeInt(u16, frame[16..18], 32, .big);
    frame[23] = 17;
    @memcpy(frame[26..30], &ip4_a);
    @memcpy(frame[30..34], &ip4_b);
    std.mem.writeInt(u16, frame[34..36], 40000, .big);
    std.mem.writeInt(u16, frame[36..38], 53, .big);
    std.mem.writeInt(u16, frame[38..40], 12, .big);

    var fg = FragmentGuard{};
    var flows_a = FlowTable{};
    const psk = "catenary-cross-node-psk";
    var sess_a = OverlaySession.init(psk, 1, 1, 2, 1, 1500);
    var sess_b = OverlaySession.init(psk, 1, 2, 1, 1, 1500);

    // 1. Node A egress check + fragment guard + flow insert + AEAD encapsulate
    const egress = sw_a.validateEgressForOverlay(1, gen_a, frame[0..46]);
    try t.expect(egress == .allow);
    try t.expectEqual(FragmentDecision.allow, fg.inspectFrame(frame[0..46]));
    const fwd_key = extractFlowKey(frame[0..46]).?;
    try flows_a.insertFlow(fwd_key, 1, gen_a, 0, 0, egress.allow.policy_revision);

    var wire: [2048]u8 = undefined;
    const wire_len = try sess_a.encapsulate(.{
        .cluster_id = 1,
        .segment_id = egress.allow.segment,
        .src_node_id = 1,
        .src_port_id = 1,
        .attachment_gen = gen_a,
        .policy_revision = egress.allow.policy_revision,
    }, frame[0..46], &wire);

    // 2. Node B AEAD decapsulate + fragment guard + vSwitch remote ingress delivery
    var plain: [2048]u8 = undefined;
    const dec = try sess_b.decapsulate(1, 1, egress.allow.segment, 1, gen_a, wire[0..wire_len], &plain);
    try t.expectEqual(FragmentDecision.allow, fg.inspectFrame(plain[0..dec.frame_len]));
    const ing = sw_b.decideRemoteIngress(dec.header.segment_id, plain[0..dec.frame_len], false);
    try t.expectEqual(@as(usize, 1), ing.count);
    try t.expectEqual(@as(u32, 2), ing.deliveries[0].port_id);

    // 3. Return packet matches stateful FlowTable on Node A even without explicit ingress rule on A
    var rev_frame: [64]u8 = @splat(0);
    @memcpy(rev_frame[0..6], &mac_a);
    @memcpy(rev_frame[6..12], &mac_b);
    std.mem.writeInt(u16, rev_frame[12..14], 0x0800, .big);
    rev_frame[14] = 0x45;
    std.mem.writeInt(u16, rev_frame[16..18], 32, .big);
    rev_frame[23] = 17;
    @memcpy(rev_frame[26..30], &ip4_b);
    @memcpy(rev_frame[30..34], &ip4_a);
    std.mem.writeInt(u16, rev_frame[34..36], 53, .big);
    std.mem.writeInt(u16, rev_frame[36..38], 40000, .big);
    std.mem.writeInt(u16, rev_frame[38..40], 12, .big);
    const rev_key = extractFlowKey(rev_frame[0..46]).?;
    const stateful = flows_a.matchRemoteReturnForPort(rev_key, 1, gen_a, sw_a.policyRevision(1, gen_a).?);
    try t.expect(stateful);
    try t.expectEqual(@as(usize, 1), sw_a.decideRemoteIngress(1, rev_frame[0..46], stateful).count);
}

test "net_overlay: directional session keys prevent bidirectional nonce reuse" {
    const t = std.testing;
    var a = OverlaySession.init("test-psk-directional-key-material", 7, 1, 2, 1, 1500);
    var b = OverlaySession.init("test-psk-directional-key-material", 7, 2, 1, 1, 1500);

    // A->B and B->A must use distinct keys so seq=1 in both directions never reuses (key, nonce).
    try t.expect(!std.mem.eql(u8, &a.tx_key, &b.tx_key));
    try t.expectEqualSlices(u8, &a.tx_key, &b.rx_key);
    try t.expectEqualSlices(u8, &b.tx_key, &a.rx_key);

    var wire_ab: [256]u8 = undefined;
    var wire_ba: [256]u8 = undefined;
    const msg = "same-plaintext-both-directions";
    const len_ab = try a.encapsulate(.{
        .cluster_id = 7,
        .segment_id = 1,
        .src_node_id = 1,
        .src_port_id = 1,
        .attachment_gen = 1,
        .policy_revision = 1,
    }, msg, &wire_ab);
    const len_ba = try b.encapsulate(.{
        .cluster_id = 7,
        .segment_id = 1,
        .src_node_id = 2,
        .src_port_id = 2,
        .attachment_gen = 1,
        .policy_revision = 1,
    }, msg, &wire_ba);

    // Ciphertexts at seq=1 must differ even for identical plaintexts.
    try t.expect(!std.mem.eql(u8, wire_ab[@sizeOf(OverlayHeader)..len_ab], wire_ba[@sizeOf(OverlayHeader)..len_ba]));

    var out: [256]u8 = undefined;
    const dec_ab = try b.decapsulate(7, 1, 1, 1, 1, wire_ab[0..len_ab], &out);
    try t.expectEqualSlices(u8, msg, out[0..dec_ab.frame_len]);
    const dec_ba = try a.decapsulate(7, 2, 1, 2, 1, wire_ba[0..len_ba], &out);
    try t.expectEqualSlices(u8, msg, out[0..dec_ba.frame_len]);
}

test "net_overlay: IPv6 FragmentGuard detects fragment header 44 and excessive extension chains" {
    const t = std.testing;
    var fg = FragmentGuard{};

    // 1. IPv6 packet with Fragment header (next_hdr = 44), non-zero fragment offset -> drop_ambiguous_non_initial
    var frag_frame: [14 + 40 + 8 + 16]u8 = @splat(0);
    std.mem.writeInt(u16, frag_frame[12..14], 0x86DD, .big);
    frag_frame[14] = 0x60; // IPv6
    std.mem.writeInt(u16, frag_frame[18..20], 8 + 16, .big); // payload len
    frag_frame[20] = 44; // Fragment header
    frag_frame[54] = 17; // Next header: UDP
    std.mem.writeInt(u16, frag_frame[56..58], (8 << 3) | 1, .big); // offset=8, M=1
    try t.expectEqual(FragmentDecision.drop_ambiguous_non_initial, fg.inspectFrame(&frag_frame));

    // 2. IPv6 packet with 5 Hop-by-Hop/DestOpts extension headers (> MAX_EXT_HEADER_CHAIN=4) -> drop_excessive_ext_headers
    var chain_frame: [14 + 40 + 5 * 8 + 8]u8 = @splat(0);
    std.mem.writeInt(u16, chain_frame[12..14], 0x86DD, .big);
    chain_frame[14] = 0x60;
    std.mem.writeInt(u16, chain_frame[18..20], 5 * 8 + 8, .big);
    chain_frame[20] = 0; // Hop-by-Hop
    for (0..5) |i| {
        const off = 54 + i * 8;
        chain_frame[off] = if (i + 1 < 5) 60 else 17; // chain DestOpts -> UDP
        chain_frame[off + 1] = 0; // 8 bytes each
    }
    try t.expectEqual(FragmentDecision.drop_excessive_ext_headers, fg.inspectFrame(&chain_frame));
}

test "net_overlay: establishAuthenticatedSession verifies Ed25519 cert and provides forward-secret AEAD" {
    const t = std.testing;
    const ca = try cluster_keys.ClusterCa.fromSeed(@splat(0x41));
    const ca_pub = ca.publicKeyBytes();

    const id_a = try cluster_keys.NodeIdentity.fromSeeds(1, @splat(0x11), @splat(0x21));
    const id_b = try cluster_keys.NodeIdentity.fromSeeds(2, @splat(0x12), @splat(0x22));
    const cert_a = try ca.issueCertificate(1, 1, id_a.sign_kp.public_key.toBytes(), id_a.dh_kp.public_key);
    const cert_b = try ca.issueCertificate(2, 1, id_b.sign_kp.public_key.toBytes(), id_b.dh_kp.public_key);

    const eph_a = std.crypto.dh.X25519.KeyPair.generateDeterministic(@splat(0xA1));
    const eph_b = std.crypto.dh.X25519.KeyPair.generateDeterministic(@splat(0xB2));

    var sess_a = try OverlaySession.establishAuthenticatedSession(
        true,
        0xCAFE_BEEF,
        5,
        ca_pub,
        &id_a,
        &cert_b,
        eph_a.secret_key,
        eph_b.public_key,
        1500,
    );
    var sess_b = try OverlaySession.establishAuthenticatedSession(
        false,
        0xCAFE_BEEF,
        5,
        ca_pub,
        &id_b,
        &cert_a,
        eph_b.secret_key,
        eph_a.public_key,
        1500,
    );

    var wire: [256]u8 = undefined;
    const msg = "forward-secret-authenticated-overlay";
    const wire_len = try sess_a.encapsulate(.{
        .cluster_id = 0xCAFE_BEEF,
        .segment_id = 3,
        .src_node_id = 1,
        .src_port_id = 10,
        .attachment_gen = 1,
        .policy_revision = 1,
    }, msg, &wire);
    var out: [256]u8 = undefined;
    const dec = try sess_b.decapsulate(0xCAFE_BEEF, 1, 3, 10, 1, wire[0..wire_len], &out);
    try t.expectEqualSlices(u8, msg, out[0..dec.frame_len]);

    var forged_cert = cert_b;
    forged_cert.ca_signature[0] ^= 0xFF;
    try t.expectError(error.AuthenticationFailed, OverlaySession.establishAuthenticatedSession(
        true,
        0xCAFE_BEEF,
        5,
        ca_pub,
        &id_a,
        &forged_cert,
        eph_a.secret_key,
        eph_b.public_key,
        1500,
    ));
}
