const std = @import("std");
const build_options = @import("build_options");
const lib = @import("lib.zig");
const clusterd_proto = @import("protocols/clusterd_protocol.zig");
const netd_proto = @import("protocols/netd_protocol.zig");
const dashd_proto = @import("protocols/dashd_protocol.zig");
const span_weave = @import("protocols/span_weave.zig");
const partition_metadata = @import("protocols/partition_metadata.zig");
const storage_protocol = @import("protocols/storaged_protocol.zig");
const cluster_journal = @import("protocols/cluster_journal.zig");
const http_mgmt = @import("protocols/http_mgmt.zig");
const cluster_keys = @import("protocols/cluster_keys.zig");

const SYS_REGISTER = lib.SYS_REGISTER;
const SYS_RECV = lib.SYS_RECV;
const SYS_FREE_PAGE = lib.SYS_FREE_PAGE;
const SYS_ALLOC_DMA = lib.SYS_ALLOC_DMA;
const SYS_SEND_PAGE = lib.SYS_SEND_PAGE;
const SYS_MAP_RECV = lib.SYS_MAP_RECV;
const SYS_YIELD = lib.SYS_YIELD;

const DMA_BASE_VA: u64 = lib.DMA_BASE_VA;
const DIPC_RECV_VA: u64 = lib.DIPC_RECV_VA;

const BootstrapDescriptor = lib.BootstrapDescriptor;

const USER_BOOTSTRAP_VADDR: usize = 0x0000_7FFF_FFFB_0000;

const EP_CLUSTERD: u64 = @backingInt(lib.ReservedEndpoint.clusterd);
const MAX_PEERS: usize = clusterd_proto.MAX_RESOURCE_SNAPSHOT_ENTRIES;
const DEFAULT_VM_MEM_PAGES: u32 = 16384;
const DEFAULT_VM_VCPUS: u32 = 1;
const IPV6_ALL_NODES_MULTICAST = lib.Ipv6Addr{ .bytes = .{ 0xff, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 } };

const PeerState = struct {
    used: bool = false,
    node: lib.Ipv6Addr = lib.Ipv6Addr{ .bytes = @splat(0) },
    node_id: u32 = 0,
    role: clusterd_proto.NodeRole = .unassigned,
    current_epoch: u64 = 0,
    last_seq: u64 = 0,
    last_seen_tick: u32 = 0,
    fenced: bool = false,
    authenticated: bool = false,
    has_resources: bool = false,
    resources: clusterd_proto.ResourceAdvertisement = zeroResources(),
    announced: bool = false,
    snapshot_requested: bool = false,
    launch_requested: bool = false,
    enroll_sent: bool = false,
    overlay_kex_sent: bool = false,
    overlay_kex_done: bool = false,
    snapshot_sent: bool = false,
};

const PendingInboundLaunch = struct {
    active: bool = false,
    request_id: u64 = 0,
    requester_node: lib.Ipv6Addr = lib.Ipv6Addr{ .bytes = @splat(0) },
    mem_pages: u32 = 0,
    vcpus: u32 = 0,
};

var g_local_node: lib.Ipv6Addr = lib.Ipv6Addr{ .bytes = @splat(0) };
var g_local_resources: clusterd_proto.ResourceAdvertisement = zeroResources();
var g_peers: [MAX_PEERS]PeerState = @splat(.{});
var g_next_request_id: u64 = 1;
var g_pending_launch_request_id: u64 = 0;
var g_pending_launch_node: lib.Ipv6Addr = lib.Ipv6Addr{ .bytes = @splat(0) };
var g_remote_launch_complete: bool = false;
var g_pending_inbound_launch: PendingInboundLaunch = .{};
var g_local_netd_ready: bool = false;
var g_netd_node_query_sent: bool = false;
var g_netd_peer_snapshot_sent: bool = false;
var g_discovery_ticks: u32 = 0;
var g_local_node_id: u32 = 1;
var g_consensus: clusterd_proto.ConsensusState = .{
    .cluster_size = 3,
};
var g_rsm: clusterd_proto.ReplicatedStateMachine = .{};
var g_lease: clusterd_proto.LeaseState = .{ .lease_duration_ticks = 600 };
var g_fences: clusterd_proto.FenceTable = .{};
var g_audit: clusterd_proto.AuditLog = .{};
var g_mgmt_key: [32]u8 = @splat(0);
var g_enroll_key: [32]u8 = @splat(0);
var g_mgmt_transport_key: [32]u8 = @splat(0);
var g_node_identity: ?cluster_keys.NodeIdentity = null;
var g_node_cert: ?cluster_keys.NodeCertificate = null;
var g_ca_pub: [32]u8 = @splat(0);
var g_ephemeral_dh: ?std.crypto.dh.X25519.KeyPair = null;

fn sendOverlayKeyExchange(scratch_phys: u64, scratch_va: u64, token: u64, dst_node: lib.Ipv6Addr) void {
    const ident = g_node_identity orelse return;
    const eph = g_ephemeral_dh orelse return;
    var cert = g_node_cert orelse return;
    if (cert.node_id != g_local_node_id) {
        if (cluster_keys.ClusterCa.fromSeed(g_enroll_key)) |ca| {
            if (ca.issueCertificate(g_local_node_id, 1, ident.sign_kp.public_key.toBytes(), ident.dh_kp.public_key)) |updated| {
                cert = updated;
                g_node_cert = updated;
            } else |_| return;
        } else |_| return;
    }
    const payload = clusterd_proto.OverlayKeyExchangePayload{
        .node_id = g_local_node_id,
        .session_epoch = 1,
        .cert_node_id = cert.node_id,
        .cert_key_epoch = cert.key_epoch,
        .ed25519_pub = cert.ed25519_pub,
        .x25519_pub = cert.x25519_pub,
        .ca_signature = cert.ca_signature,
        .ephemeral_x25519_pub = eph.public_key,
    };
    _ = sendClusterdMessage(scratch_phys, scratch_va, token, dst_node, .overlay_key_exchange, std.mem.asBytes(&payload));
}

fn syncPeerRaftLog(scratch_phys: u64, scratch_va: u64, token: u64, peer: *PeerState) void {
    if (g_consensus.role != .leader or !peer.used or !peer.authenticated or peer.fenced or peer.node_id == 0) return;
    if (g_rsm.needsInstallSnapshot(peer.node_id)) {
        if (g_rsm.buildInstallSnapshot(g_consensus.current_term, g_local_node_id)) |snap_val| {
            var snap = snap_val;
            signRpc(clusterd_proto.InstallSnapshotPayload, "CATENARY-RAFT-SNAP-V1", &snap);
            _ = sendClusterdMessage(scratch_phys, scratch_va, token, peer.node, .install_snapshot, std.mem.asBytes(&snap));
            if (!peer.snapshot_sent) {
                peer.snapshot_sent = true;
                lib.serialWrite("clusterd: leader sent Raft InstallSnapshot to lagging peer\n");
            }
        }
        return;
    }
    const slot = peer.node_id % 16;
    if (g_rsm.log_len > g_rsm.peer_match_index[slot]) {
        const next_idx = g_rsm.peer_match_index[slot] + 1;
        if (g_rsm.entryAt(next_idx)) |entry_ptr| {
            var ae = clusterd_proto.AppendEntriesPayload{
                .term = g_consensus.current_term,
                .leader_node_id = g_local_node_id,
                .prev_log_index = next_idx - 1,
                .prev_log_term = g_rsm.termAt(next_idx - 1) orelse 0,
                .leader_commit = g_rsm.commit_index,
                .entry_count = 1,
                .entry = entry_ptr.*,
                .signature = @splat(0),
            };
            signRpc(clusterd_proto.AppendEntriesPayload, "CATENARY-RAFT-AE-V1", &ae);
            _ = sendClusterdMessage(scratch_phys, scratch_va, token, peer.node, .append_entries, std.mem.asBytes(&ae));
        }
    }
}
var g_election_initiated: bool = false;
var g_consensus_ticks: u32 = 0;
var g_follower_silent_ticks: u32 = 0;
var g_candidate_ticks: u32 = 0;
var g_auth_seq: u64 = 0;
var g_sw_replicated: bool = false;
var g_sw_pending_req_id: u64 = 0;
var g_sw_pending_gen: u64 = 0;
var g_sw_pending_sha: [32]u8 = @splat(0);
var g_sw_pending_audit: [32]u8 = @splat(0);
var g_sw_pending_primary: u32 = 0;
var g_sw_pending_replica: u32 = 0;
var g_sw_committed_count: u32 = 0;
var g_sw_committed_gen: u64 = 0;
var g_sw_last_primary: u32 = 0;
var g_sw_last_replica: u32 = 0;
var g_sw_last_commit: clusterd_proto.SwExtentCommitPayload = std.mem.zeroes(clusterd_proto.SwExtentCommitPayload);
var g_sw_last_commit_target: lib.Ipv6Addr = .{ .bytes = @splat(0) };
var g_sw_commit_resends: u8 = 0;
var g_sw_repair_initiated: bool = false;
var g_sw_repair_completed: bool = false;
var g_sw_repair_commit: clusterd_proto.SwExtentCommitPayload = std.mem.zeroes(clusterd_proto.SwExtentCommitPayload);
var g_sw_repair_resends: u8 = 0;
var g_cluster_initialized: bool = false;
var g_key_epoch: u32 = 1;
var g_mgmt_ops_dirty: bool = false;

const JournalState = enum {
    unstarted,
    reading_a,
    reading_b,
    ready,
    writing,
};
var g_journal_state: JournalState = .unstarted;
var g_journal_a_phys: u64 = 0;
var g_journal_b_phys: u64 = 0;
var g_journal_req_seq: u16 = 0;
var g_journal_pending_id: u16 = 0;
var g_journal_gen: u64 = 0;
var g_journal_wait_ticks: u32 = 0;
var g_journal_retries: u32 = 0;

const JOURNAL_BUF_A_VA: u64 = DMA_BASE_VA + 1 * lib.PAGE_SIZE;
const JOURNAL_BUF_B_VA: u64 = DMA_BASE_VA + 2 * lib.PAGE_SIZE;
const JOURNAL_RETRY_TICKS: u32 = 400;
const JOURNAL_MAX_RETRIES: u32 = 12;

var g_http_listen_requested: bool = false;
var g_http_listening: bool = false;
var g_http_listen_socket_id: u32 = 0;
var g_http_probe_sent: bool = false;
var g_http_probe_socket_id: u32 = 0;
var g_http_probe_verified: bool = false;
var g_http_probe_ticks: u32 = 0;
var g_http_resp_buf: [16384]u8 = @splat(0);
var g_http_tx_buf: [1280]u8 = @splat(0);
var g_http_enc_last_seq: u64 = 0;

const HTTP_RX_SLOTS: usize = 4;
const HttpRxSlot = struct {
    sock_id: u32 = 0,
    len: usize = 0,
    buf: [2048]u8 = @splat(0),
};
var g_http_rx_slots: [HTTP_RX_SLOTS]HttpRxSlot = @splat(.{});
var g_http_rx_cursor: usize = 0;

fn findOrAllocHttpRxSlot(sock_id: u32) *HttpRxSlot {
    for (&g_http_rx_slots) |*slot| {
        if (slot.sock_id == sock_id) return slot;
    }
    for (&g_http_rx_slots) |*slot| {
        if (slot.sock_id == 0) {
            slot.sock_id = sock_id;
            slot.len = 0;
            return slot;
        }
    }
    const idx = g_http_rx_cursor % HTTP_RX_SLOTS;
    g_http_rx_cursor +%= 1;
    g_http_rx_slots[idx].sock_id = sock_id;
    g_http_rx_slots[idx].len = 0;
    return &g_http_rx_slots[idx];
}

fn releaseHttpRxSlot(sock_id: u32) void {
    if (sock_id == 0) return;
    for (&g_http_rx_slots) |*slot| {
        if (slot.sock_id == sock_id) {
            slot.sock_id = 0;
            slot.len = 0;
        }
    }
}

fn buildHtmlViewContext() http_mgmt.HtmlViewContext {
    var ctx = http_mgmt.HtmlViewContext{
        .snap = buildMgmtSnapshotReply(.ok),
        .local_ipv6 = g_local_node.bytes,
        .os_version = build_options.os_version_str,
        .commit_id = build_options.commit_id,
    };

    var any_overlay = false;
    for (&g_peers) |*p| {
        if (p.used and p.overlay_kex_done) {
            any_overlay = true;
            break;
        }
    }

    var ncount: usize = 0;
    ctx.nodes[ncount] = .{
        .node_id = g_local_node_id,
        .is_local = true,
        .role = if (g_consensus.role == .leader) .primary else if (g_lease.self_fenced) .fenced else .follower,
        .authenticated = true,
        .fenced = g_lease.self_fenced,
        .overlay_x25519 = any_overlay,
        .active_vms = g_local_resources.active_vms,
        .total_mem_pages = g_local_resources.total_mem_pages,
        .free_mem_pages = g_local_resources.free_mem_pages,
        .cpu_total = g_local_resources.logical_cpu_total,
        .cpu_avail = g_local_resources.logical_cpu_available,
        .ipv6 = g_local_node.bytes,
    };
    ncount += 1;

    for (&g_peers) |*p| {
        if (!p.used or ncount >= clusterd_proto.MGMT_SNAPSHOT_MAX_NODES) continue;
        ctx.nodes[ncount] = .{
            .node_id = if (p.node_id != 0) p.node_id else @as(u32, p.node.bytes[15]),
            .is_local = false,
            .role = p.role,
            .authenticated = p.authenticated,
            .fenced = p.fenced,
            .overlay_x25519 = p.overlay_kex_done,
            .active_vms = p.resources.active_vms,
            .total_mem_pages = p.resources.total_mem_pages,
            .free_mem_pages = p.resources.free_mem_pages,
            .cpu_total = p.resources.logical_cpu_total,
            .cpu_avail = p.resources.logical_cpu_available,
            .ipv6 = p.node.bytes,
        };
        ncount += 1;
    }
    ctx.node_count = ncount;
    return ctx;
}

fn dispatchParsedHttpMgmt(
    bs: *const BootstrapDescriptor,
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    parsed: http_mgmt.ParsedHttpRequest,
    out_buf: []u8,
) []const u8 {
    if (!parsed.valid) {
        return http_mgmt.formatError(out_buf, .bad_request, "malformed_http");
    } else if (parsed.route == .dashboard_html) {
        const ctx = buildHtmlViewContext();
        return http_mgmt.formatDashboardHtmlWithContext(out_buf, &ctx);
    } else if (parsed.route == .node_html) {
        const ctx = buildHtmlViewContext();
        return http_mgmt.formatNodePageHtml(out_buf, &ctx, parsed.path_node_id orelse g_local_node_id);
    } else if (parsed.route == .favicon_svg) {
        return http_mgmt.formatFaviconSvg(out_buf);
    } else if (parsed.route == .not_found) {
        return http_mgmt.formatError(out_buf, .not_found, "unknown_route");
    }

    const tok = parsed.auth_token orelse {
        lib.serialWrite("clusterd: HTTP management unauthorized rejected\n");
        return http_mgmt.formatError(out_buf, .unauthorized, "missing_or_invalid_token");
    };

    const action: clusterd_proto.MgmtAction = switch (parsed.route) {
        .api_status => .get_cluster_status,
        .api_nodes, .api_node_detail => .list_nodes,
        .api_audit => .get_audit_log,
        .api_cluster_init => .init_cluster,
        .api_node_admit => .admit_node,
        .api_node_fence => .fence_node,
        .api_key_rotate => .rotate_key,
        .api_vm_create => .create_vm,
        .api_vm_stop => .stop_vm,
        else => .get_cluster_status,
    };

    const mreq = clusterd_proto.MgmtRequest{
        .action = action,
        .token = tok,
        .idempotency = .{
            .caller_id = tok.actor_id,
            .client_seq = parsed.idempotency_seq,
            .body_hash = (@as(u64, @intFromEnum(action)) << 32) ^ parsed.target_node_id ^ parsed.idempotency_seq,
        },
        .target_node_id = parsed.target_node_id,
        .vm_id = parsed.vm_id,
    };

    const mresp = executeMgmtRequest(bs, scratch_phys, scratch_va, token, &mreq);
    if (parsed.route == .api_node_detail and mresp.status == .ok) {
        const ctx = buildHtmlViewContext();
        return http_mgmt.formatNodeJson(out_buf, &ctx, parsed.path_node_id orelse g_local_node_id);
    }
    if ((parsed.route == .api_status or parsed.route == .api_nodes or parsed.route == .api_audit) and mresp.status == .ok) {
        const snap = buildMgmtSnapshotReply(.ok);
        return http_mgmt.formatStatusJson(out_buf, &snap);
    }
    if (mresp.status == .unauthorized or mresp.status == .forbidden) {
        lib.serialWrite("clusterd: HTTP management unauthorized rejected\n");
    }
    return http_mgmt.formatMgmtResponseJson(out_buf, &mresp);
}

fn currentMgmtSeq() u64 {
    return @as(u64, g_consensus_ticks / 1000);
}

fn signRpc(comptime T: type, comptime domain: []const u8, msg: *T) void {
    const sig_off = @offsetOf(T, "signature");
    const raw = std.mem.asBytes(msg);
    msg.signature = clusterd_proto.computeRpcMac(&g_enroll_key, domain, raw[0..sig_off]);
}

fn verifyRpc(comptime T: type, comptime domain: []const u8, msg: *align(1) const T) bool {
    const sig_off = @offsetOf(T, "signature");
    const raw: [*]const u8 = @ptrCast(msg);
    return clusterd_proto.verifyRpcMac(&g_enroll_key, domain, raw[0..sig_off], msg.signature);
}

fn sendStorageSpanWeaveOp(
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    req_type: lib.BlkReqType,
    sector: u64,
) void {
    const loopback = lib.Ipv6Addr.loopback();
    const header: *align(1) lib.PageHeader = @ptrFromInt(scratch_va);
    header.* = .{
        .magic = lib.WireMagic,
        .version = lib.WireVersion,
        .header_len = @intCast(lib.DIPC_HEADER_SIZE),
        .payload_len = @sizeOf(lib.BlkRequest),
        .auth_tag = 0,
        .src = .{ .node = loopback, .endpoint = EP_CLUSTERD },
        .dst = .{ .node = loopback, .endpoint = @backingInt(lib.ReservedEndpoint.storaged) },
    };
    const req: *align(1) lib.BlkRequest = @ptrFromInt(scratch_va + lib.DIPC_HEADER_SIZE);
    req.* = .{
        .req_type = @backingInt(req_type),
        .sector = sector,
        .vmid = 0,
        .chain_head = 0,
        .data_len = 0,
        .data_hpa = 0,
    };
    _ = lib.syscall(SYS_SEND_PAGE, scratch_phys, 0, token);
}

fn sendStorageFence(
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    epoch: u64,
) void {
    const loopback = lib.Ipv6Addr.loopback();
    const header: *align(1) lib.PageHeader = @ptrFromInt(scratch_va);
    header.* = .{
        .magic = lib.WireMagic,
        .version = lib.WireVersion,
        .header_len = @intCast(lib.DIPC_HEADER_SIZE),
        .payload_len = @sizeOf(lib.BlkRequest),
        .auth_tag = 0,
        .src = .{ .node = loopback, .endpoint = EP_CLUSTERD },
        .dst = .{ .node = loopback, .endpoint = @backingInt(lib.ReservedEndpoint.storaged) },
    };
    const req: *align(1) lib.BlkRequest = @ptrFromInt(scratch_va + lib.DIPC_HEADER_SIZE);
    req.* = .{
        .req_type = @backingInt(lib.BlkReqType.fence_storage),
        .sector = epoch,
        .vmid = 0,
        .chain_head = 0,
        .data_len = 0,
        .data_hpa = 0,
    };
    _ = lib.syscall(SYS_SEND_PAGE, scratch_phys, 0, token);
}

fn zeroResources() clusterd_proto.ResourceAdvertisement {
    return .{
        .generation = 1,
        .total_mem_pages = 65536,
        .free_mem_pages = 32768,
        .logical_cpu_total = 4,
        .logical_cpu_available = 4,
        .active_vms = 0,
        .service_mask = 0xFF,
        .flags = 0,
    };
}

fn seedLocalResources() void {
    g_local_resources = .{
        .generation = 1,
        .total_mem_pages = DEFAULT_VM_MEM_PAGES * 4,
        .free_mem_pages = DEFAULT_VM_MEM_PAGES * 4,
        .logical_cpu_total = 1,
        .logical_cpu_available = 1,
        .active_vms = 0,
        .service_mask = (@as(u32, 1) << @as(u5, @intCast(@backingInt(lib.ServiceKind.clusterd)))) |
            (@as(u32, 1) << @as(u5, @intCast(@backingInt(lib.ServiceKind.netd)))),
        .flags = lib.NODE_FLAG_CLUSTER_CAPABLE,
    };
}

fn ipv6Eq(a: lib.Ipv6Addr, b: lib.Ipv6Addr) bool {
    for (0..16) |i| {
        if (a.bytes[i] != b.bytes[i]) return false;
    }
    return true;
}

fn isLoopback(addr: lib.Ipv6Addr) bool {
    const all_zero: [16]u8 = @splat(0);
    if (std.mem.eql(u8, &addr.bytes, &all_zero)) return true;
    const loopback = lib.Ipv6Addr.loopback().bytes;
    return std.mem.eql(u8, &addr.bytes, &loopback);
}

fn isRemoteNode(addr: lib.Ipv6Addr) bool {
    return !ipv6Eq(addr, g_local_node) and !isLoopback(addr);
}

fn ensurePeer(node: lib.Ipv6Addr) ?*PeerState {
    if (!isRemoteNode(node)) return null;

    for (&g_peers) |*peer| {
        if (peer.used and ipv6Eq(peer.node, node)) return peer;
    }
    for (&g_peers) |*peer| {
        if (!peer.used) {
            peer.* = .{
                .used = true,
                .node = node,
                .last_seen_tick = g_consensus_ticks,
            };
            return peer;
        }
    }
    return null;
}

fn findPeer(node: lib.Ipv6Addr) ?*PeerState {
    for (&g_peers) |*peer| {
        if (peer.used and ipv6Eq(peer.node, node)) return peer;
    }
    return null;
}

fn isNodeIdHealthy(node_id: u32) bool {
    if (node_id == 0) return false;
    if (node_id == g_local_node_id) {
        return !g_lease.self_fenced and g_consensus.role != .quarantined;
    }
    for (&g_peers) |*peer| {
        if (peer.used and peer.node_id == node_id) {
            if (!peer.authenticated or peer.fenced) return false;
            return (g_consensus_ticks -| peer.last_seen_tick) < 350;
        }
    }
    return false;
}

fn fenceStalePeersAtEpoch(epoch: u64) void {
    for (&g_peers) |*p| {
        if (!p.used or p.node_id == 0) continue;
        if ((g_consensus_ticks -| p.last_seen_tick) > 240 or g_fences.isNodeFenced(p.node_id)) {
            if (!p.fenced) {
                p.fenced = true;
                p.role = .fenced;
            }
            g_fences.fenceNode(p.node_id, epoch, true);
        }
    }
}

fn broadcastClusterdAllPeers(
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    op: clusterd_proto.Op,
    payload: []const u8,
) void {
    for (&g_peers) |*p| {
        if (!p.used or !p.authenticated or p.fenced) continue;
        _ = sendClusterdMessage(scratch_phys, scratch_va, token, p.node, op, payload);
    }
}

fn peerCanHost(peer: *const PeerState, mem_pages: u32, vcpus: u32) bool {
    if (!peer.used or !peer.has_resources) return false;
    if (peer.resources.free_mem_pages < mem_pages) return false;
    if (peer.resources.logical_cpu_available < vcpus) return false;
    return true;
}

fn selectLaunchPeer(mem_pages: u32, vcpus: u32) ?*PeerState {
    var best: ?*PeerState = null;
    for (&g_peers) |*peer| {
        if (!peerCanHost(peer, mem_pages, vcpus)) continue;
        if (peer.launch_requested) continue;
        if (best == null or peer.resources.free_mem_pages > best.?.resources.free_mem_pages) {
            best = peer;
        }
    }
    if (best != null) return best;

    for (&g_peers) |*peer| {
        if (!peer.used or peer.launch_requested) continue;
        return peer;
    }
    return best;
}

fn sendClusterdReplyTo(
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    dst_node: lib.Ipv6Addr,
    dst_endpoint: u64,
    op: clusterd_proto.Op,
    payload: []const u8,
) bool {
    const total_payload_len = @sizeOf(clusterd_proto.ClusterdHeader) + payload.len;
    if (lib.DIPC_HEADER_SIZE + total_payload_len > lib.PAGE_SIZE) return false;

    const scratch: [*]u8 = lib.ptrFrom([*]u8, scratch_va);
    const head: *align(1) lib.PageHeader = @ptrFromInt(@intFromPtr(scratch));
    head.* = .{
        .magic = lib.WireMagic,
        .version = lib.WireVersion,
        .header_len = @as(u16, @intCast(lib.DIPC_HEADER_SIZE)),
        .payload_len = @as(u32, @intCast(total_payload_len)),
        .auth_tag = 0,
        .src = .{ .node = g_local_node, .endpoint = EP_CLUSTERD },
        .dst = .{ .node = dst_node, .endpoint = dst_endpoint },
    };

    const msg_hdr: *align(1) clusterd_proto.ClusterdHeader = @ptrFromInt(@intFromPtr(scratch) + lib.DIPC_HEADER_SIZE);
    msg_hdr.* = .{
        .op = op,
        .payload_len = @as(u32, @intCast(payload.len)),
    };

    if (payload.len > 0) {
        @memcpy(
            scratch[lib.DIPC_HEADER_SIZE + @sizeOf(clusterd_proto.ClusterdHeader) ..][0..payload.len],
            payload,
        );
    }

    return lib.syscall(SYS_SEND_PAGE, scratch_phys, 0, token) == 0;
}

fn sendClusterdMessage(
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    dst_node: lib.Ipv6Addr,
    op: clusterd_proto.Op,
    payload: []const u8,
) bool {
    return sendClusterdReplyTo(scratch_phys, scratch_va, token, dst_node, EP_CLUSTERD, op, payload);
}

fn sendNetdMessage(
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    op: netd_proto.Op,
    payload: []const u8,
) bool {
    const total_payload_len = @sizeOf(netd_proto.NetdHeader) + payload.len;
    if (lib.DIPC_HEADER_SIZE + total_payload_len > lib.PAGE_SIZE) return false;

    const scratch: [*]u8 = lib.ptrFrom([*]u8, scratch_va);
    const head: *align(1) lib.PageHeader = @ptrFromInt(@intFromPtr(scratch));
    head.* = .{
        .magic = lib.WireMagic,
        .version = lib.WireVersion,
        .header_len = @as(u16, @intCast(lib.DIPC_HEADER_SIZE)),
        .payload_len = @as(u32, @intCast(total_payload_len)),
        .auth_tag = 0,
        .src = .{ .node = g_local_node, .endpoint = EP_CLUSTERD },
        .dst = .{ .node = lib.Ipv6Addr.loopback(), .endpoint = @backingInt(lib.ReservedEndpoint.netd) },
    };

    const msg_hdr: *align(1) netd_proto.NetdHeader = @ptrFromInt(@intFromPtr(scratch) + lib.DIPC_HEADER_SIZE);
    msg_hdr.* = .{
        .op = op,
    };

    if (payload.len > 0) {
        @memcpy(
            scratch[lib.DIPC_HEADER_SIZE + @sizeOf(netd_proto.NetdHeader) ..][0..payload.len],
            payload,
        );
    }

    return lib.syscall(SYS_SEND_PAGE, scratch_phys, 0, token) == 0;
}

fn sendDashdClusterTelemetry(
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    sample: *const dashd_proto.ClusterTelemetryUpdate,
) void {
    const body_len = @sizeOf(dashd_proto.DashdHeader) + @sizeOf(dashd_proto.ClusterTelemetryUpdate);
    const scratch: [*]u8 = lib.ptrFrom([*]u8, scratch_va);
    const head: *align(1) lib.PageHeader = @ptrFromInt(@intFromPtr(scratch));
    head.* = .{
        .magic = lib.WireMagic,
        .version = lib.WireVersion,
        .header_len = @as(u16, @intCast(lib.DIPC_HEADER_SIZE)),
        .payload_len = @as(u32, @intCast(body_len)),
        .auth_tag = 0,
        .src = .{ .node = g_local_node, .endpoint = EP_CLUSTERD },
        .dst = .{ .node = lib.Ipv6Addr.loopback(), .endpoint = @backingInt(lib.ReservedEndpoint.dashd) },
    };
    const dh: *align(1) dashd_proto.DashdHeader = @ptrFromInt(@intFromPtr(scratch) + lib.DIPC_HEADER_SIZE);
    dh.* = .{ .op = .cluster_telemetry_update, .payload_len = @sizeOf(dashd_proto.ClusterTelemetryUpdate) };
    const body: *align(1) dashd_proto.ClusterTelemetryUpdate = @ptrFromInt(@intFromPtr(scratch) + lib.DIPC_HEADER_SIZE + @sizeOf(dashd_proto.DashdHeader));
    body.* = sample.*;
    _ = lib.syscall(SYS_SEND_PAGE, scratch_phys, 0, token);
}

fn sendControlRequest(
    bs: *const BootstrapDescriptor,
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    op: lib.ControlOp,
    extra_payload: []const u8,
) bool {
    const scratch: [*]u8 = lib.ptrFrom([*]u8, scratch_va);
    const total_payload_len = lib.CONTROL_HEADER_SIZE + extra_payload.len;
    if (lib.DIPC_HEADER_SIZE + total_payload_len > lib.PAGE_SIZE) return false;

    const head: *align(1) lib.PageHeader = @ptrFromInt(@intFromPtr(scratch));
    head.* = .{
        .magic = lib.WireMagic,
        .version = lib.WireVersion,
        .header_len = @as(u16, @intCast(lib.DIPC_HEADER_SIZE)),
        .payload_len = @as(u32, @intCast(total_payload_len)),
        .auth_tag = 0,
        .src = .{ .node = g_local_node, .endpoint = EP_CLUSTERD },
        .dst = .{ .node = g_local_node, .endpoint = bs.reserved_kernel_control_endpoint },
    };

    const ctrl: *align(1) lib.ControlHeader = @ptrFromInt(@intFromPtr(scratch) + lib.DIPC_HEADER_SIZE);
    ctrl.* = .{
        .op = op,
        .payload_len = @as(u32, @intCast(extra_payload.len)),
    };

    if (extra_payload.len > 0) {
        @memcpy(
            scratch[lib.DIPC_HEADER_SIZE + lib.CONTROL_HEADER_SIZE ..][0..extra_payload.len],
            extra_payload,
        );
    }

    return lib.syscall(SYS_SEND_PAGE, scratch_phys, 0, token) == 0;
}

fn queryLocalNodeStatus(
    bs: *const BootstrapDescriptor,
    token: u64,
    scratch_phys: u64,
    scratch_va: u64,
) ?lib.NodeStatusResult {
    if (!sendControlRequest(bs, scratch_phys, scratch_va, token, .get_node_status, &[_]u8{})) return null;

    const page_phys = lib.syscall(SYS_RECV, 0, 0, token);
    if (page_phys == 0) return null;
    const recv_va = lib.syscall(SYS_MAP_RECV, page_phys, 0, token);
    if (recv_va == 0) {
        _ = lib.syscall(SYS_FREE_PAGE, page_phys, 0, token);
        return null;
    }

    const result: *align(1) const lib.NodeStatusResult = @ptrFromInt(recv_va + lib.DIPC_HEADER_SIZE);
    const copy = result.*;
    _ = lib.syscall(SYS_FREE_PAGE, DIPC_RECV_VA, 0, token);
    return copy;
}

fn refreshLocalResources(
    bs: *const BootstrapDescriptor,
    token: u64,
    scratch_phys: u64,
    scratch_va: u64,
) void {
    const status = queryLocalNodeStatus(bs, token, scratch_phys, scratch_va) orelse return;
    g_local_resources.generation +%= 1;
    g_local_resources.total_mem_pages = status.total_mem_pages;
    g_local_resources.free_mem_pages = status.free_mem_pages;
    g_local_resources.logical_cpu_total = status.logical_cpu_total;
    g_local_resources.logical_cpu_available = status.logical_cpu_available;
    g_local_resources.active_vms = status.active_vms;
    g_local_resources.service_mask = status.service_mask;
    g_local_resources.flags = status.flags;
}

fn reserveLocalResources(mem_pages: u32, vcpus: u32) void {
    g_local_resources.generation +%= 1;
    if (g_local_resources.free_mem_pages > mem_pages) {
        g_local_resources.free_mem_pages -= mem_pages;
    } else {
        g_local_resources.free_mem_pages = 0;
    }
    g_local_resources.active_vms += 1;
    if (g_local_resources.logical_cpu_available > vcpus) {
        g_local_resources.logical_cpu_available -= vcpus;
    } else {
        g_local_resources.logical_cpu_available = 0;
    }
}

fn sendLocalResourceAdvertisement(scratch_phys: u64, scratch_va: u64, token: u64, dst_node: lib.Ipv6Addr) void {
    g_local_resources.generation +%= 1;
    _ = sendClusterdMessage(scratch_phys, scratch_va, token, dst_node, .resource_advertisement, std.mem.asBytes(&g_local_resources));
}

fn sendResourceSnapshotRequest(scratch_phys: u64, scratch_va: u64, token: u64, dst_node: lib.Ipv6Addr) void {
    const req = clusterd_proto.ResourceSnapshotRequest{};
    _ = sendClusterdMessage(scratch_phys, scratch_va, token, dst_node, .resource_snapshot_request, std.mem.asBytes(&req));
}

fn sendResourceSnapshotReply(scratch_phys: u64, scratch_va: u64, token: u64, dst_node: lib.Ipv6Addr) void {
    var reply = clusterd_proto.ResourceSnapshotReply{ .count = 1 };
    reply.entries[0] = .{
        .node_addr = g_local_node.bytes,
        .resources = g_local_resources,
    };
    _ = sendClusterdMessage(scratch_phys, scratch_va, token, dst_node, .resource_snapshot_reply, std.mem.asBytes(&reply));
}

fn nextRequestId() u64 {
    const id = g_next_request_id;
    g_next_request_id +%= 1;
    return if (id == 0) 1 else id;
}

fn mapControlStatus(status: lib.ControlStatus) clusterd_proto.LaunchVmStatus {
    return switch (status) {
        .ok => .ok,
        .unauthorized => .unauthorized,
        .busy => .busy,
        .no_capacity => .no_capacity,
        .invalid_payload => .invalid_payload,
        else => .internal_error,
    };
}

fn sendLaunchAck(
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    dst_node: lib.Ipv6Addr,
    request_id: u64,
    result: lib.CreateMicrovmResult,
) void {
    const ack = clusterd_proto.LaunchVmAck{
        .request_id = request_id,
        .instance_id = result.instance_id,
        .status = mapControlStatus(result.status),
    };
    _ = sendClusterdMessage(scratch_phys, scratch_va, token, dst_node, .launch_vm_ack, std.mem.asBytes(&ack));
}

var g_local_launch_attempted: bool = false;

fn maybeRequestLocalLaunch(
    bs: *const BootstrapDescriptor,
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
) void {
    if (g_remote_launch_complete or g_pending_launch_request_id != 0 or g_local_launch_attempted) return;
    g_local_launch_attempted = true;

    lib.serialWrite("clusterd: requesting local MicroVM launch\n");
    var create = lib.CreateMicrovmPayload{
        .mem_pages = DEFAULT_VM_MEM_PAGES,
        .vcpus = DEFAULT_VM_VCPUS,
        .kernel_phys = bs.linux_bzimage_phys,
        .kernel_size = bs.linux_bzimage_size,
        .initramfs_phys = bs.initramfs_phys,
        .initramfs_size = bs.initramfs_size,
        .name = @splat(0),
        .container = @splat(0),
    };
    @memcpy(create.name[0..7], "default");
    _ = sendControlRequest(bs, scratch_phys, scratch_va, token, .create_microvm, std.mem.asBytes(&create));
}

fn maybeRequestRemoteLaunch(
    bs: *const BootstrapDescriptor,
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
) void {
    if (isLoopback(g_local_node)) return;
    if (g_remote_launch_complete or g_pending_launch_request_id != 0) return;

    const peer = selectLaunchPeer(DEFAULT_VM_MEM_PAGES, DEFAULT_VM_VCPUS) orelse {
        var has_remote_peers = false;
        for (g_peers) |p| {
            if (p.used and isRemoteNode(p.node)) {
                has_remote_peers = true;
                break;
            }
        }
        if (!has_remote_peers) {
            // Wait a short window (3 ticks = 15 main-loop iters) for peer
            // discovery before falling back to a local MicroVM launch.
            if (g_discovery_ticks < 3) {
                g_discovery_ticks += 1;
                return;
            }
            maybeRequestLocalLaunch(bs, scratch_phys, scratch_va, token);
        }
        return;
    };
    const request_id = nextRequestId();
    var req = clusterd_proto.LaunchVmRequest{
        .request_id = request_id,
        .mem_pages = DEFAULT_VM_MEM_PAGES,
        .vcpus = DEFAULT_VM_VCPUS,
        .kernel_phys = bs.linux_bzimage_phys,
        .kernel_size = bs.linux_bzimage_size,
        .initramfs_phys = bs.initramfs_phys,
        .initramfs_size = bs.initramfs_size,
        .name = @splat(0),
        .container = @splat(0),
    };
    @memcpy(req.name[0..13], "remote-micron");

    lib.serialWrite("clusterd: discovered remote node via registry_sync, requesting remote MicroVM launch\n");
    if (sendClusterdMessage(scratch_phys, scratch_va, token, IPV6_ALL_NODES_MULTICAST, .launch_vm_request, std.mem.asBytes(&req))) {
        peer.launch_requested = true;
        g_pending_launch_request_id = request_id;
        g_pending_launch_node = peer.node;
    }
}

fn handleRegistrySync(
    bs: *const BootstrapDescriptor,
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    recv_va: u64,
) void {
    const hdr: *align(1) const lib.PageHeader = @ptrFromInt(recv_va);
    const payload: *align(1) const lib.RegistrySyncPayload = @ptrFromInt(recv_va + lib.DIPC_HEADER_SIZE + lib.CONTROL_HEADER_SIZE);
    const remote_node = hdr.src.node;

    if (!isRemoteNode(remote_node)) {
        if (payload.service_kind == @backingInt(lib.ServiceKind.netd)) {
            g_local_netd_ready = true;
            if (!g_netd_node_query_sent) {
                _ = sendNetdMessage(scratch_phys, scratch_va, token, .get_node_addr, &[_]u8{});
                g_netd_node_query_sent = true;
            }
            if (!g_netd_peer_snapshot_sent) {
                const req = netd_proto.PeerSnapshotRequest{};
                _ = sendNetdMessage(scratch_phys, scratch_va, token, .peer_snapshot_request, std.mem.asBytes(&req));
                g_netd_peer_snapshot_sent = true;
            }
            maybeRequestRemoteLaunch(bs, scratch_phys, scratch_va, token);
        }
        return;
    }

    const peer = ensurePeer(remote_node) orelse return;

    if (!peer.announced) {
        sendLocalResourceAdvertisement(scratch_phys, scratch_va, token, remote_node);
        peer.announced = true;
    }
    if (!peer.snapshot_requested) {
        sendResourceSnapshotRequest(scratch_phys, scratch_va, token, remote_node);
        peer.snapshot_requested = true;
    }

    maybeRequestRemoteLaunch(bs, scratch_phys, scratch_va, token);
}

fn sendNetdMessageReliable(
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    op: netd_proto.Op,
    payload: []const u8,
) bool {
    var attempts: usize = 0;
    while (attempts < 256) : (attempts += 1) {
        if (sendNetdMessage(scratch_phys, scratch_va, token, op, payload)) return true;
        _ = lib.syscall(SYS_YIELD, 0, 0, token);
        lib.cpuRelax();
    }
    return false;
}

fn sendTcpDataChunked(
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    socket_id: u32,
    bytes: []const u8,
) void {
    var off: usize = 0;
    const chunk_max: usize = 1024;
    while (off < bytes.len) {
        const chunk_len = @min(chunk_max, bytes.len - off);
        const hdr: *align(1) netd_proto.TcpSendPayload = @ptrCast(&g_http_tx_buf);
        hdr.* = .{
            .socket_id = socket_id,
            .data_len = @intCast(chunk_len),
        };
        @memcpy(g_http_tx_buf[@sizeOf(netd_proto.TcpSendPayload)..][0..chunk_len], bytes[off .. off + chunk_len]);
        _ = sendNetdMessageReliable(
            scratch_phys,
            scratch_va,
            token,
            .tcp_send,
            g_http_tx_buf[0 .. @sizeOf(netd_proto.TcpSendPayload) + chunk_len],
        );
        off += chunk_len;
        if (bytes.len > chunk_max and off < bytes.len) {
            lib.sleepNs(1_000_000, token);
        }
    }
}

fn handleHttpManagementRequest(
    bs: *const BootstrapDescriptor,
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    socket_id: u32,
    raw: []const u8,
) void {
    const parsed = http_mgmt.parseRequest(raw);
    var resp_bytes: []const u8 = "";

    if (parsed.valid and parsed.route == .api_encrypted) {
        const body = http_mgmt.extractBody(raw);
        var inner_plain: [512]u8 = undefined;
        if (http_mgmt.decryptEnvelope(&g_mgmt_transport_key, body, &g_http_enc_last_seq, &inner_plain)) |dec| {
            lib.serialWrite("clusterd: encrypted HTTP management request verified\n");
            const inner_parsed = http_mgmt.parseRequest(dec.plaintext);
            var inner_http_buf: [1536]u8 = undefined;
            const inner_http = dispatchParsedHttpMgmt(bs, scratch_phys, scratch_va, token, inner_parsed, &inner_http_buf);
            const plain_json = http_mgmt.extractBody(inner_http);
            if (plain_json.len > 0 and plain_json.len <= 512) {
                resp_bytes = http_mgmt.formatEncryptedResponseJson(&g_http_resp_buf, &g_mgmt_transport_key, dec.seq, &dec.nonce, plain_json);
            } else {
                resp_bytes = http_mgmt.formatError(&g_http_resp_buf, .internal_server_error, "encrypted_response_overflow");
            }
        } else {
            lib.serialWrite("clusterd: encrypted HTTP management replay/auth rejected\n");
            resp_bytes = http_mgmt.formatError(&g_http_resp_buf, .forbidden, "encrypted_auth_or_replay_rejected");
        }
    } else {
        resp_bytes = dispatchParsedHttpMgmt(bs, scratch_phys, scratch_va, token, parsed, &g_http_resp_buf);
    }

    if (resp_bytes.len > 0) {
        sendTcpDataChunked(scratch_phys, scratch_va, token, socket_id, resp_bytes);
        lib.serialWrite("clusterd: HTTP management request served\n");
        if (resp_bytes.len > 1024) {
            lib.sleepNs(2_000_000, token);
        } else {
            _ = lib.syscall(SYS_YIELD, 0, 0, token);
        }
    }
    const close_req = netd_proto.TcpClosePayload{ .socket_id = socket_id };
    _ = sendNetdMessageReliable(scratch_phys, scratch_va, token, .tcp_close, std.mem.asBytes(&close_req));
}

fn handleNetdProtocol(
    bs: *const BootstrapDescriptor,
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    recv_va: u64,
) void {
    const hdr: *align(1) const lib.PageHeader = @ptrFromInt(recv_va);
    const msg_hdr: *align(1) const netd_proto.NetdHeader = @ptrFromInt(recv_va + lib.DIPC_HEADER_SIZE);
    const msg_payload_len = @as(usize, hdr.payload_len) - @sizeOf(netd_proto.NetdHeader);
    const msg_payload_va = recv_va + lib.DIPC_HEADER_SIZE + @sizeOf(netd_proto.NetdHeader);

    switch (msg_hdr.op) {
        .node_addr_reply => {
            lib.serialWrite("clusterd: received node_addr_reply\n");
            if (msg_payload_len != @sizeOf(netd_proto.NodeAddrReply)) return;
            const reply: *align(1) const netd_proto.NodeAddrReply = @ptrFromInt(msg_payload_va);
            g_local_node = .{ .bytes = reply.addr };
            g_local_node_id = @as(u32, g_local_node.bytes[15]);
            g_local_resources.flags |= lib.NODE_FLAG_NODE_ADDR_CONFIGURED;
            if (!g_http_listen_requested) {
                g_http_listen_requested = true;
                const listen_req = netd_proto.TcpListenPayload{ .port = http_mgmt.MGMT_HTTP_PORT, .backlog = 4 };
                _ = sendNetdMessage(scratch_phys, scratch_va, token, .tcp_listen, std.mem.asBytes(&listen_req));
            }
            const req = netd_proto.PeerSnapshotRequest{};
            _ = sendNetdMessage(scratch_phys, scratch_va, token, .peer_snapshot_request, std.mem.asBytes(&req));
            g_netd_peer_snapshot_sent = true;
            // Fast-path single-node boot: if no remote peers are known at the
            // time we get our own address, try local launch immediately.
            // If remote peers later respond, g_remote_launch_complete will
            // prevent a duplicate launch.
            maybeRequestLocalLaunch(bs, scratch_phys, scratch_va, token);
        },
        .tcp_listen_ack => {
            if (msg_payload_len != @sizeOf(netd_proto.TcpListenAckPayload)) return;
            const ack: *align(1) const netd_proto.TcpListenAckPayload = @ptrFromInt(msg_payload_va);
            if (ack.port == http_mgmt.MGMT_HTTP_PORT and ack.status == 0) {
                g_http_listening = true;
                g_http_listen_socket_id = ack.socket_id;
                lib.serialWrite("clusterd: HTTP management API listening on TCP 8080\n");
            }
        },
        .tcp_connect_ack => {
            if (msg_payload_len != @sizeOf(netd_proto.TcpConnectAckPayload)) return;
            const ack: *align(1) const netd_proto.TcpConnectAckPayload = @ptrFromInt(msg_payload_va);
            if (ack.status == 0 and ack.socket_id != 0 and !g_http_probe_verified) {
                g_http_probe_socket_id = ack.socket_id;
                const req_bytes = http_mgmt.formatSignedStatusGet(
                    &g_http_resp_buf,
                    &g_mgmt_key,
                    g_local_node_id,
                    .viewer,
                    g_consensus.fencing_epoch,
                    0x00FF_FFFF_FFFF_FFFF,
                );
                if (req_bytes.len > 0) {
                    sendTcpDataChunked(scratch_phys, scratch_va, token, ack.socket_id, req_bytes);
                }
            }
        },
        .tcp_recv => {
            if (msg_payload_len < @sizeOf(netd_proto.TcpRecvPayload)) return;
            const trecv: *align(1) const netd_proto.TcpRecvPayload = @ptrFromInt(msg_payload_va);
            const dlen = @as(usize, trecv.data_len);
            if (@sizeOf(netd_proto.TcpRecvPayload) + dlen > msg_payload_len) return;
            const data_ptr: [*]const u8 = @ptrFromInt(msg_payload_va + @sizeOf(netd_proto.TcpRecvPayload));
            const data = data_ptr[0..dlen];

            if (trecv.socket_id == g_http_probe_socket_id and g_http_probe_socket_id != 0) {
                if (std.mem.indexOf(u8, data, "HTTP/1.1 200 OK") != null and
                    std.mem.indexOf(u8, data, "\"status\":\"ok\"") != null and
                    !g_http_probe_verified)
                {
                    g_http_probe_verified = true;
                    lib.serialWrite("clusterd: live HTTP/TCP management API peer check OK\n");
                }
                const close_req = netd_proto.TcpClosePayload{ .socket_id = trecv.socket_id };
                _ = sendNetdMessage(scratch_phys, scratch_va, token, .tcp_close, std.mem.asBytes(&close_req));
                return;
            }

            const slot = findOrAllocHttpRxSlot(trecv.socket_id);
            const copy_len = @min(data.len, slot.buf.len - slot.len);
            if (copy_len > 0) {
                @memcpy(slot.buf[slot.len..][0..copy_len], data[0..copy_len]);
                slot.len += copy_len;
            }
            const acc = slot.buf[0..slot.len];
            if (http_mgmt.findHeadEnd(acc)) |head_end| {
                const need_body: usize = if (std.http.Server.Request.Head.parse(acc[0..head_end])) |h|
                    @intCast(h.content_length orelse 0)
                else |_|
                    0;
                const have_body = acc.len - head_end;
                if (have_body >= need_body) {
                    handleHttpManagementRequest(bs, scratch_phys, scratch_va, token, trecv.socket_id, acc);
                    releaseHttpRxSlot(trecv.socket_id);
                }
            } else if (slot.len >= slot.buf.len) {
                handleHttpManagementRequest(bs, scratch_phys, scratch_va, token, trecv.socket_id, acc);
                releaseHttpRxSlot(trecv.socket_id);
            }
        },
        .tcp_closed => {
            if (msg_payload_len >= @sizeOf(netd_proto.TcpClosedPayload)) {
                const tclosed: *align(1) const netd_proto.TcpClosedPayload = @ptrFromInt(msg_payload_va);
                releaseHttpRxSlot(tclosed.socket_id);
            }
        },
        .peer_snapshot_reply => {
            if (msg_payload_len != @sizeOf(netd_proto.PeerSnapshotReply)) return;
            const reply: *align(1) const netd_proto.PeerSnapshotReply = @ptrFromInt(msg_payload_va);
            var idx: usize = 0;
            const count = @min(@as(usize, reply.count), netd_proto.MAX_PEER_SNAPSHOT_ENTRIES);
            while (idx < count) : (idx += 1) {
                const entry = reply.entries[idx];
                const node = lib.Ipv6Addr{ .bytes = entry.node_addr };
                const peer = ensurePeer(node) orelse continue;
                if (!peer.announced and !isLoopback(g_local_node)) {
                    sendLocalResourceAdvertisement(scratch_phys, scratch_va, token, node);
                    peer.announced = true;
                }
                if (!peer.snapshot_requested) {
                    sendResourceSnapshotRequest(scratch_phys, scratch_va, token, node);
                    peer.snapshot_requested = true;
                }
            }
            maybeRequestRemoteLaunch(bs, scratch_phys, scratch_va, token);
        },
        else => {},
    }
}

fn activePeerCount() usize {
    var count: usize = 0;
    for (&g_peers) |*p| {
        if (p.used) count += 1;
    }
    return count;
}

fn buildMgmtSnapshotReply(status: clusterd_proto.MgmtStatus) clusterd_proto.MgmtSnapshotReply {
    var snap = clusterd_proto.MgmtSnapshotReply{
        .status = status,
        .has_quorum = if (g_consensus.role == .leader or activePeerCount() > 0 or g_cluster_initialized) 1 else 0,
        .self_fenced = if (g_lease.self_fenced or g_consensus.role == .quarantined) 1 else 0,
        .cluster_initialized = if (g_cluster_initialized) 1 else 0,
        .local_node_id = g_local_node_id,
        .leader_node_id = g_consensus.leader_node_id orelse 0,
        .consensus_role = g_consensus.role,
        .reconcile_status = g_rsm.reconcile_status,
        .current_term = g_consensus.current_term,
        .fencing_epoch = g_consensus.fencing_epoch,
        .desired_revision = g_rsm.desired_revision,
        .observed_revision = g_rsm.observed_revision,
        .commit_index = g_rsm.commit_index,
        .key_epoch = g_key_epoch,
        .sw_committed_extents = g_sw_committed_count,
        .sw_healthy_replicas = if (g_sw_replicated) @as(u32, 2) else if (g_sw_committed_count > 0) @as(u32, 1) else @as(u32, 0),
        .sw_degraded_extents = 0,
    };

    // Node 0: local node
    var ncount: usize = 0;
    snap.nodes[ncount] = .{
        .node_id = g_local_node_id,
        .role = if (g_consensus.role == .leader) .primary else if (g_lease.self_fenced) .fenced else .follower,
        .authenticated = 1,
        .fenced = if (g_lease.self_fenced) 1 else 0,
        .active_vms = g_local_resources.active_vms,
        .free_mem_pages = g_local_resources.free_mem_pages,
        .addr_tail = g_local_node.bytes[12..16].*,
    };
    ncount += 1;

    for (&g_peers) |*p| {
        if (!p.used or ncount >= clusterd_proto.MGMT_SNAPSHOT_MAX_NODES) continue;
        snap.nodes[ncount] = .{
            .node_id = if (p.node_id != 0) p.node_id else @as(u32, p.node.bytes[15]),
            .role = p.role,
            .authenticated = if (p.authenticated) 1 else 0,
            .fenced = if (p.fenced) 1 else 0,
            .active_vms = p.resources.active_vms,
            .free_mem_pages = p.resources.free_mem_pages,
            .addr_tail = p.node.bytes[12..16].*,
        };
        ncount += 1;
    }
    snap.node_count = @intCast(ncount);

    // Collect newest up to MGMT_SNAPSHOT_MAX_AUDIT entries in oldest->newest order
    var acount: usize = 0;
    var back: usize = clusterd_proto.MAX_AUDIT_ENTRIES;
    const lookback = @min(clusterd_proto.MGMT_SNAPSHOT_MAX_AUDIT, clusterd_proto.MAX_AUDIT_ENTRIES);
    // cursor points to next write slot; walk backwards lookback slots
    var collected: [clusterd_proto.MGMT_SNAPSHOT_MAX_AUDIT]clusterd_proto.MgmtAuditSummary = undefined;
    var walk: usize = 0;
    while (walk < lookback) : (walk += 1) {
        const idx = (g_audit.cursor + clusterd_proto.MAX_AUDIT_ENTRIES - 1 - walk) % clusterd_proto.MAX_AUDIT_ENTRIES;
        const entry = g_audit.entries[idx];
        if (!entry.used) break;
        collected[acount] = .{
            .seq = entry.seq,
            .actor_id = entry.actor_id,
            .role = entry.role,
            .status = entry.status,
            .action = entry.action,
            .target_node_id = entry.target_node_id,
            .revision = entry.revision,
        };
        acount += 1;
    }
    back = acount;
    var out_i: usize = 0;
    while (back > 0) : (out_i += 1) {
        back -= 1;
        snap.audit_tail[out_i] = collected[back];
    }
    snap.audit_count = @intCast(acount);
    return snap;
}

fn executeMgmtRequest(
    bs: *const BootstrapDescriptor,
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    req: *align(1) const clusterd_proto.MgmtRequest,
) clusterd_proto.MgmtResponse {
    var consensus = g_consensus;
    if (activePeerCount() == 0) {
        consensus.cluster_size = 1;
    } else if (consensus.cluster_size < 3) {
        consensus.cluster_size = 3;
    }

    var plane = clusterd_proto.ManagementPlane{
        .consensus = consensus,
        .rsm = g_rsm,
        .lease = g_lease,
        .fences = g_fences,
        .audit = g_audit,
    };
    const resp = plane.handleMgmtRequest(req, &g_mgmt_key, currentMgmtSeq());
    g_consensus = plane.consensus;
    g_rsm = plane.rsm;
    g_lease = plane.lease;
    g_fences = plane.fences;
    g_audit = plane.audit;

    if (resp.status == .ok or resp.status == .reconciling) {
        switch (req.action) {
            .init_cluster => {
                g_cluster_initialized = true;
                g_mgmt_ops_dirty = true;
                lib.serialWrite("clusterd: cluster genesis initialized via ManagementPlane\n");
            },
            .admit_node => {
                const target_id = req.target_node_id;
                for (&g_peers) |*p| {
                    if (!p.used) continue;
                    if (p.node_id == target_id or (target_id == 0 and !p.authenticated)) {
                        p.authenticated = true;
                        p.fenced = false;
                        p.role = .follower;
                        break;
                    }
                }
                g_mgmt_ops_dirty = true;
                lib.serialWrite("clusterd: node admitted via ManagementPlane\n");
            },
            .remove_node => {
                const target_id = req.target_node_id;
                for (&g_peers) |*p| {
                    if (p.used and p.node_id == target_id) {
                        p.* = .{};
                        break;
                    }
                }
                g_mgmt_ops_dirty = true;
                lib.serialWrite("clusterd: node removed via ManagementPlane\n");
            },
            .fence_node => {
                const target_id = req.target_node_id;
                const fence_epoch = g_consensus.fencing_epoch + 1;
                for (&g_peers) |*p| {
                    if (p.used and (p.node_id == target_id or target_id == 0)) {
                        p.fenced = true;
                        p.role = .fenced;
                        p.current_epoch = fence_epoch;
                        const fpayload = clusterd_proto.FencePayload{
                            .target_node_id = p.node_id,
                            .fencing_epoch = fence_epoch,
                            .fencing_seq = resp.audit_seq,
                            .reason = @splat(0),
                            .signature = clusterd_proto.computeAuthSignature(
                                &g_enroll_key,
                                fence_epoch,
                                resp.audit_seq,
                                p.node_id,
                            ),
                        };
                        _ = sendClusterdMessage(scratch_phys, scratch_va, token, p.node, .fence_node_request, std.mem.asBytes(&fpayload));
                    }
                }
                if (target_id == 0 or target_id == g_local_node_id) {
                    sendStorageFence(scratch_phys, scratch_va, token, fence_epoch);
                }
                g_mgmt_ops_dirty = true;
                lib.serialWrite("clusterd: node fenced via ManagementPlane\n");
            },
            .rotate_key => {
                g_key_epoch +%= 1;
                _ = sendNetdMessage(scratch_phys, scratch_va, token, .overlay_rekey, &[_]u8{});
                g_mgmt_ops_dirty = true;
                lib.serialWrite("clusterd: cluster key rotated via ManagementPlane\n");
            },
            .create_vm => {
                const target_id = req.target_node_id;
                var dispatched_remote = false;
                if (target_id != 0 and target_id != g_local_node_id) {
                    for (&g_peers) |*p| {
                        if (p.used and p.node_id == target_id and !p.fenced) {
                            const rid = nextRequestId();
                            var lreq = clusterd_proto.LaunchVmRequest{
                                .request_id = rid,
                                .mem_pages = DEFAULT_VM_MEM_PAGES,
                                .vcpus = DEFAULT_VM_VCPUS,
                                .kernel_phys = bs.linux_bzimage_phys,
                                .kernel_size = bs.linux_bzimage_size,
                                .initramfs_phys = bs.initramfs_phys,
                                .initramfs_size = bs.initramfs_size,
                                .name = @splat(0),
                                .container = @splat(0),
                            };
                            @memcpy(lreq.name[0..7], "mgmt-vm");
                            if (sendClusterdMessage(scratch_phys, scratch_va, token, p.node, .launch_vm_request, std.mem.asBytes(&lreq))) {
                                g_pending_launch_request_id = rid;
                                g_pending_launch_node = p.node;
                                dispatched_remote = true;
                            }
                            break;
                        }
                    }
                }
                if (!dispatched_remote and bs.linux_bzimage_phys != 0) {
                    var create = lib.CreateMicrovmPayload{
                        .mem_pages = DEFAULT_VM_MEM_PAGES,
                        .vcpus = DEFAULT_VM_VCPUS,
                        .kernel_phys = bs.linux_bzimage_phys,
                        .kernel_size = bs.linux_bzimage_size,
                        .initramfs_phys = bs.initramfs_phys,
                        .initramfs_size = bs.initramfs_size,
                        .name = @splat(0),
                        .container = @splat(0),
                    };
                    @memcpy(create.name[0..7], "mgmt-vm");
                    _ = sendControlRequest(bs, scratch_phys, scratch_va, token, .create_microvm, std.mem.asBytes(&create));
                }
                g_mgmt_ops_dirty = true;
                lib.serialWrite("clusterd: VM create dispatched via ManagementPlane\n");
            },
            .stop_vm => {
                if (req.vm_id != 0) {
                    const p = lib.StopMicrovmPayload{ .instance_id = req.vm_id };
                    _ = sendControlRequest(bs, scratch_phys, scratch_va, token, .stop_microvm, std.mem.asBytes(&p));
                }
                g_mgmt_ops_dirty = true;
            },
            .set_policy => {
                g_mgmt_ops_dirty = true;
            },
            else => {},
        }
    }

    return resp;
}

fn handleClusterdProtocol(
    bs: *const BootstrapDescriptor,
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    recv_va: u64,
) void {
    const hdr: *align(1) const lib.PageHeader = @ptrFromInt(recv_va);
    const msg_hdr: *align(1) const clusterd_proto.ClusterdHeader = @ptrFromInt(recv_va + lib.DIPC_HEADER_SIZE);
    const msg_payload_len = @as(usize, msg_hdr.payload_len);
    const msg_payload_va = recv_va + lib.DIPC_HEADER_SIZE + @sizeOf(clusterd_proto.ClusterdHeader);
    const src_node = hdr.src.node;

    if (findPeer(src_node)) |peer| {
        if (peer.fenced and msg_hdr.op != .fence_node_request and msg_hdr.op != .enrollment_request) {
            lib.serialWrite("clusterd: dropped message from fenced peer\n");
            return;
        }
    }

    switch (msg_hdr.op) {
        .launch_vm_request => {
            if (msg_payload_len != @sizeOf(clusterd_proto.LaunchVmRequest)) return;
            if (ipv6Eq(src_node, g_local_node)) return;
            const req_ptr: *align(1) const clusterd_proto.LaunchVmRequest = @ptrFromInt(msg_payload_va);
            const req = req_ptr.*;

            if (req.vcpus != 1) {
                sendLaunchAck(scratch_phys, scratch_va, token, src_node, req.request_id, .{
                    .status = .invalid_payload,
                    .instance_id = 0,
                });
                return;
            }

            if (g_pending_inbound_launch.active) {
                sendLaunchAck(scratch_phys, scratch_va, token, IPV6_ALL_NODES_MULTICAST, req.request_id, .{
                    .status = .busy,
                    .instance_id = 0,
                });
                return;
            }

            g_pending_inbound_launch = .{
                .active = true,
                .request_id = req.request_id,
                .requester_node = src_node,
                .mem_pages = req.mem_pages,
                .vcpus = req.vcpus,
            };

            var create = lib.CreateMicrovmPayload{
                .mem_pages = req.mem_pages,
                .vcpus = req.vcpus,
                .kernel_phys = bs.linux_bzimage_phys,
                .kernel_size = bs.linux_bzimage_size,
                .initramfs_phys = bs.initramfs_phys,
                .initramfs_size = bs.initramfs_size,
                .name = req.name,
                .container = req.container,
            };
            if (!sendControlRequest(bs, scratch_phys, scratch_va, token, .create_microvm, std.mem.asBytes(&create))) {
                sendLaunchAck(scratch_phys, scratch_va, token, IPV6_ALL_NODES_MULTICAST, req.request_id, .{
                    .status = .internal_error,
                    .instance_id = 0,
                });
                g_pending_inbound_launch = .{};
            }
        },
        .launch_vm_ack => {
            if (msg_payload_len != @sizeOf(clusterd_proto.LaunchVmAck)) return;
            const ack: *align(1) const clusterd_proto.LaunchVmAck = @ptrFromInt(msg_payload_va);
            if (ack.request_id != g_pending_launch_request_id or !ipv6Eq(src_node, g_pending_launch_node)) return;

            g_pending_launch_request_id = 0;
            if (findPeer(src_node)) |peer| {
                if (ack.status != .ok) peer.launch_requested = false;
            }

            if (ack.status == .ok) {
                g_remote_launch_complete = true;
                lib.serialWrite("clusterd: remote launch acknowledged\n");
            } else {
                lib.serialWrite("clusterd: remote launch rejected\n");
                maybeRequestRemoteLaunch(bs, scratch_phys, scratch_va, token);
            }
        },
        .resource_advertisement => {
            if (msg_payload_len != @sizeOf(clusterd_proto.ResourceAdvertisement)) return;
            const res: *align(1) const clusterd_proto.ResourceAdvertisement = @ptrFromInt(msg_payload_va);
            const peer = ensurePeer(src_node) orelse return;
            peer.resources = res.*;
            peer.has_resources = true;
            if (!peer.announced) {
                sendLocalResourceAdvertisement(scratch_phys, scratch_va, token, src_node);
                peer.announced = true;
            }
            maybeRequestRemoteLaunch(bs, scratch_phys, scratch_va, token);
        },
        .resource_snapshot_request => {
            sendResourceSnapshotReply(scratch_phys, scratch_va, token, src_node);
        },
        .resource_snapshot_reply => {
            if (msg_payload_len != @sizeOf(clusterd_proto.ResourceSnapshotReply)) return;
            const reply: *align(1) const clusterd_proto.ResourceSnapshotReply = @ptrFromInt(msg_payload_va);
            var idx: usize = 0;
            const count = @min(@as(usize, reply.count), clusterd_proto.MAX_RESOURCE_SNAPSHOT_ENTRIES);
            while (idx < count) : (idx += 1) {
                const entry = reply.entries[idx];
                const node = lib.Ipv6Addr{ .bytes = entry.node_addr };
                const peer = ensurePeer(node) orelse continue;
                peer.resources = entry.resources;
                peer.has_resources = true;
            }
            maybeRequestRemoteLaunch(bs, scratch_phys, scratch_va, token);
        },
        .telemetry_report => {
            if (msg_payload_len != @sizeOf(dashd_proto.ClusterTelemetryUpdate)) return;
            var sample = @as(*align(1) const dashd_proto.ClusterTelemetryUpdate, @ptrFromInt(msg_payload_va)).*;
            if (isLoopback(src_node) or ipv6Eq(src_node, g_local_node)) {
                // Local dashd sample: stamp our identity and share with peers.
                if (isLoopback(g_local_node)) return;
                sample.node_addr = g_local_node.bytes;
                _ = sendClusterdMessage(scratch_phys, scratch_va, token, IPV6_ALL_NODES_MULTICAST, .telemetry_report, std.mem.asBytes(&sample));
            } else {
                // Remote sample: attribute to the sending node and hand to dashd.
                sample.node_addr = src_node.bytes;
                sendDashdClusterTelemetry(scratch_phys, scratch_va, token, &sample);
            }
        },
        .vm_list_request, .vm_list_reply => {},
        .enrollment_request => {
            if (msg_payload_len != @sizeOf(clusterd_proto.EnrollmentPayload)) return;
            const enroll: *align(1) const clusterd_proto.EnrollmentPayload = @ptrFromInt(msg_payload_va);
            lib.serialWrite("clusterd: received enrollment_request\n");
            const expected_sig = clusterd_proto.computeAuthSignature(
                &g_enroll_key,
                enroll.epoch,
                enroll.seq,
                enroll.node_id,
            );
            if (!std.mem.eql(u8, &enroll.signature, &expected_sig)) {
                lib.serialWrite("clusterd: enrollment signature rejected\n");
                return;
            }
            const peer = ensurePeer(src_node) orelse return;
            if (peer.fenced) {
                if (enroll.role == .follower and g_consensus.fencing_epoch > 1) {
                    peer.fenced = false;
                    g_fences.clearFence(enroll.node_id);
                    g_rsm.peer_match_index[enroll.node_id % 16] = 0;
                    lib.serialWrite("clusterd: fenced peer re-admitted as follower at current epoch\n");
                } else {
                    return;
                }
            } else if (peer.authenticated) {
                g_rsm.peer_match_index[enroll.node_id % 16] = 0;
            }
            peer.overlay_kex_sent = false;
            peer.overlay_kex_done = false;
            peer.snapshot_sent = false;
            peer.node_id = enroll.node_id;
            peer.role = .follower;
            peer.current_epoch = enroll.epoch;
            peer.last_seq = enroll.seq;
            peer.last_seen_tick = g_consensus_ticks;
            peer.authenticated = true;
            peer.fenced = false;
            lib.serialWrite("clusterd: peer admitted and authenticated\n");

            const effective_epoch = @max(g_consensus.fencing_epoch, enroll.epoch);
            const ack = clusterd_proto.EnrollmentAck{
                .node_id = g_local_node_id,
                .accepted = true,
                .assigned_role = .follower,
                .cluster_epoch = effective_epoch,
            };
            _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .enrollment_ack, std.mem.asBytes(&ack));
            if (g_consensus.role == .leader) {
                var hb = clusterd_proto.ConsensusHeartbeatPayload{
                    .term = g_consensus.current_term,
                    .leader_node_id = g_local_node_id,
                    .commit_index = g_consensus.commit_index,
                    .fencing_epoch = g_consensus.fencing_epoch,
                    .seq = g_consensus_ticks,
                    .signature = @splat(0),
                };
                signRpc(clusterd_proto.ConsensusHeartbeatPayload, "CATENARY-RAFT-HB-V1", &hb);
                _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .consensus_heartbeat, std.mem.asBytes(&hb));
                syncPeerRaftLog(scratch_phys, scratch_va, token, peer);
                if (g_sw_repair_completed and g_sw_repair_commit.generation > 0) {
                    _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .sw_repair_commit, std.mem.asBytes(&g_sw_repair_commit));
                } else if (g_sw_replicated and g_sw_last_commit.generation > 0) {
                    _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .sw_extent_commit, std.mem.asBytes(&g_sw_last_commit));
                }
            }
        },
        .enrollment_ack => {
            if (msg_payload_len != @sizeOf(clusterd_proto.EnrollmentAck)) return;
            const ack: *align(1) const clusterd_proto.EnrollmentAck = @ptrFromInt(msg_payload_va);
            lib.serialWrite("clusterd: received enrollment_ack\n");
            if (findPeer(src_node)) |peer| {
                if (ack.accepted and !peer.fenced) {
                    peer.authenticated = true;
                    peer.node_id = if (ack.node_id != 0) ack.node_id else @as(u32, src_node.bytes[15]);
                    peer.role = ack.assigned_role;
                    peer.current_epoch = ack.cluster_epoch;
                    peer.last_seen_tick = g_consensus_ticks;
                    if (ack.cluster_epoch > g_consensus.fencing_epoch) {
                        g_consensus.fencing_epoch = ack.cluster_epoch;
                    }
                    if (ack.cluster_epoch > 1 and g_consensus.role == .follower) {
                        g_election_initiated = true;
                    }
                    lib.serialWrite("clusterd: enrollment handshake confirmed\n");
                    if (g_consensus.role == .leader and g_sw_replicated and g_sw_last_commit.generation > 0) {
                        _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .sw_extent_commit, std.mem.asBytes(&g_sw_last_commit));
                    }
                }
            }
        },
        .fence_node_request => {
            if (msg_payload_len != @sizeOf(clusterd_proto.FencePayload)) return;
            const fence_req: *align(1) const clusterd_proto.FencePayload = @ptrFromInt(msg_payload_va);
            lib.serialWrite("clusterd: received fence_node_request\n");
            for (&g_peers) |*p| {
                if (p.used and p.node_id == fence_req.target_node_id) {
                    p.fenced = true;
                    p.role = .fenced;
                    p.current_epoch = fence_req.fencing_epoch;
                    lib.serialWrite("clusterd: peer quarantined and fenced\n");
                }
            }
            const ack = clusterd_proto.FenceAck{
                .target_node_id = fence_req.target_node_id,
                .success = true,
                .active_epoch = fence_req.fencing_epoch,
            };
            _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .fence_node_ack, std.mem.asBytes(&ack));
        },
        .fence_node_ack => {
            lib.serialWrite("clusterd: fence confirmation received\n");
        },
        .heartbeat_ping => {
            if (msg_payload_len != @sizeOf(clusterd_proto.HeartbeatPayload)) return;
            const hb: *align(1) const clusterd_proto.HeartbeatPayload = @ptrFromInt(msg_payload_va);
            const peer = findPeer(src_node) orelse return;
            if (peer.fenced or !peer.authenticated) return;
            const expected_sig = clusterd_proto.computeAuthSignature(
                &g_enroll_key,
                hb.epoch,
                hb.seq,
                hb.sender_node_id,
            );
            if (!std.mem.eql(u8, &hb.signature, &expected_sig)) {
                lib.serialWrite("clusterd: heartbeat signature rejected\n");
                return;
            }
            clusterd_proto.validateMessageReplay(&peer.current_epoch, &peer.last_seq, hb.epoch, hb.seq) catch {
                lib.serialWrite("clusterd: heartbeat replay or stale epoch rejected\n");
                return;
            };
            peer.last_seen_tick = g_consensus_ticks;
            lib.serialWrite("clusterd: valid monotonic heartbeat accepted\n");
            const pong_seq = peer.last_seq + 1;
            const pong = clusterd_proto.HeartbeatPayload{
                .sender_node_id = g_local_node_id,
                .epoch = peer.current_epoch,
                .seq = pong_seq,
                .timestamp = hb.timestamp,
                .signature = clusterd_proto.computeAuthSignature(
                    &g_enroll_key,
                    peer.current_epoch,
                    pong_seq,
                    g_local_node_id,
                ),
            };
            _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .heartbeat_pong, std.mem.asBytes(&pong));
        },
        .heartbeat_pong => {
            if (findPeer(src_node)) |peer| {
                if (!peer.fenced) peer.last_seen_tick = g_consensus_ticks;
            }
        },
        .consensus_request_vote => {
            if (msg_payload_len != @sizeOf(clusterd_proto.RequestVotePayload)) return;
            const req: *align(1) const clusterd_proto.RequestVotePayload = @ptrFromInt(msg_payload_va);
            if (!verifyRpc(clusterd_proto.RequestVotePayload, "CATENARY-RAFT-RV-V1", req)) {
                lib.serialWrite("clusterd: rejected unauthenticated consensus_request_vote\n");
                return;
            }
            if (findPeer(src_node)) |p| {
                if (p.fenced and g_fences.isNodeFenced(p.node_id)) return;
                p.last_seen_tick = g_consensus_ticks;
            }
            lib.serialWrite("clusterd: received consensus_request_vote\n");
            const granted = g_consensus.handleVoteRequestWithLog(req, g_local_node_id, g_rsm.lastLogTerm(), g_rsm.log_len);
            if (granted) {
                g_follower_silent_ticks = 0;
                lib.serialWrite("clusterd: vote granted to candidate\n");
            } else {
                lib.serialWrite("clusterd: vote rejected\n");
            }
            var reply = clusterd_proto.RequestVoteReplyPayload{
                .term = g_consensus.current_term,
                .voter_node_id = g_local_node_id,
                .vote_granted = granted,
                .signature = @splat(0),
            };
            signRpc(clusterd_proto.RequestVoteReplyPayload, "CATENARY-RAFT-RVR-V1", &reply);
            _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .consensus_request_vote_reply, std.mem.asBytes(&reply));
        },
        .consensus_request_vote_reply => {
            if (msg_payload_len != @sizeOf(clusterd_proto.RequestVoteReplyPayload)) return;
            const reply: *align(1) const clusterd_proto.RequestVoteReplyPayload = @ptrFromInt(msg_payload_va);
            if (!verifyRpc(clusterd_proto.RequestVoteReplyPayload, "CATENARY-RAFT-RVR-V1", reply)) {
                lib.serialWrite("clusterd: rejected unauthenticated consensus_request_vote_reply\n");
                return;
            }
            if (findPeer(src_node)) |p| {
                if (p.fenced and g_fences.isNodeFenced(p.node_id)) return;
                p.last_seen_tick = g_consensus_ticks;
            }
            lib.serialWrite("clusterd: received consensus_request_vote_reply\n");
            if (g_consensus.handleVoteReply(reply)) {
                lib.serialWrite("clusterd: consensus quorum reached; elected leader\n");
                g_rsm.resetPeerMatchIndices();
                g_lease.onQuorumAck();
                g_follower_silent_ticks = 0;
                g_candidate_ticks = 0;
                if (g_consensus.fencing_epoch > 1) {
                    fenceStalePeersAtEpoch(g_consensus.fencing_epoch);
                    lib.serialWrite("clusterd: stale leader fenced at new epoch\n");
                }
                // Immediately broadcast initial leader heartbeat to synchronize epoch
                var hb = clusterd_proto.ConsensusHeartbeatPayload{
                    .term = g_consensus.current_term,
                    .leader_node_id = g_local_node_id,
                    .commit_index = g_consensus.commit_index,
                    .fencing_epoch = g_consensus.fencing_epoch,
                    .seq = 1,
                    .signature = @splat(0),
                };
                signRpc(clusterd_proto.ConsensusHeartbeatPayload, "CATENARY-RAFT-HB-V1", &hb);
                for (&g_peers) |*p| {
                    if (p.used and !p.fenced) {
                        _ = sendClusterdMessage(scratch_phys, scratch_va, token, p.node, .consensus_heartbeat, std.mem.asBytes(&hb));
                    }
                }
                // Propose initial cluster epoch log entry & replicate to peers
                if (g_rsm.proposeMutation(
                    g_consensus.current_term,
                    g_consensus.fencing_epoch,
                    .config_set,
                    .{ .caller_id = g_local_node_id, .client_seq = g_consensus.current_term, .body_hash = g_consensus.fencing_epoch },
                    g_local_node_id,
                    0,
                    @splat(0),
                )) |prop| {
                    const entry = (g_rsm.entryAt(prop.index) orelse return).*;
                    var ae = clusterd_proto.AppendEntriesPayload{
                        .term = g_consensus.current_term,
                        .leader_node_id = g_local_node_id,
                        .prev_log_index = prop.index - 1,
                        .prev_log_term = g_rsm.termAt(prop.index - 1) orelse 0,
                        .leader_commit = g_rsm.commit_index,
                        .entry_count = 1,
                        .entry = entry,
                        .signature = @splat(0),
                    };
                    signRpc(clusterd_proto.AppendEntriesPayload, "CATENARY-RAFT-AE-V1", &ae);
                    for (&g_peers) |*p| {
                        if (p.used and !p.fenced) {
                            _ = sendClusterdMessage(scratch_phys, scratch_va, token, p.node, .append_entries, std.mem.asBytes(&ae));
                        }
                    }
                } else |_| {}
            }
        },
        .consensus_heartbeat => {
            if (msg_payload_len != @sizeOf(clusterd_proto.ConsensusHeartbeatPayload)) return;
            const hb: *align(1) const clusterd_proto.ConsensusHeartbeatPayload = @ptrFromInt(msg_payload_va);
            if (!verifyRpc(clusterd_proto.ConsensusHeartbeatPayload, "CATENARY-RAFT-HB-V1", hb)) {
                lib.serialWrite("clusterd: rejected unauthenticated consensus_heartbeat\n");
                return;
            }
            if (g_fences.isNodeFenced(hb.leader_node_id) and hb.fencing_epoch < g_consensus.fencing_epoch) return;
            if (g_consensus.handleHeartbeat(hb)) {
                g_lease.onHeartbeatReceived();
                g_follower_silent_ticks = 0;
                g_candidate_ticks = 0;
                if (findPeer(src_node)) |p| p.last_seen_tick = g_consensus_ticks;
                if (hb.commit_index > g_consensus.commit_index) {
                    g_consensus.commit_index = hb.commit_index;
                }
                if (hb.commit_index > g_rsm.commit_index) {
                    g_rsm.commitUpTo(@min(hb.commit_index, g_rsm.log_len));
                }
                lib.serialWrite("clusterd: follower accepted leader heartbeat\n");
                var ack = clusterd_proto.ConsensusHeartbeatReplyPayload{
                    .term = g_consensus.current_term,
                    .follower_node_id = g_local_node_id,
                    .success = true,
                    .match_index = hb.commit_index,
                    .signature = @splat(0),
                };
                signRpc(clusterd_proto.ConsensusHeartbeatReplyPayload, "CATENARY-RAFT-HBR-V1", &ack);
                _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .consensus_heartbeat_reply, std.mem.asBytes(&ack));
            }
        },
        .consensus_heartbeat_reply => {
            if (msg_payload_len != @sizeOf(clusterd_proto.ConsensusHeartbeatReplyPayload)) return;
            const ack: *align(1) const clusterd_proto.ConsensusHeartbeatReplyPayload = @ptrFromInt(msg_payload_va);
            if (!verifyRpc(clusterd_proto.ConsensusHeartbeatReplyPayload, "CATENARY-RAFT-HBR-V1", ack)) {
                return;
            }
            if (findPeer(src_node)) |p| {
                if (p.fenced) return;
                p.last_seen_tick = g_consensus_ticks;
            }
            g_lease.onQuorumAck();
            lib.serialWrite("clusterd: leader heartbeat acknowledged by peer\n");
        },
        .append_entries => {
            if (msg_payload_len != @sizeOf(clusterd_proto.AppendEntriesPayload)) return;
            const ae: *align(1) const clusterd_proto.AppendEntriesPayload = @ptrFromInt(msg_payload_va);
            if (!verifyRpc(clusterd_proto.AppendEntriesPayload, "CATENARY-RAFT-AE-V1", ae)) {
                lib.serialWrite("clusterd: rejected unauthenticated append_entries\n");
                return;
            }
            if (findPeer(src_node)) |p| p.last_seen_tick = g_consensus_ticks;
            g_lease.onHeartbeatReceived();
            g_follower_silent_ticks = 0;
            const ok = g_rsm.handleAppendEntries(&g_consensus, ae);
            if (g_rsm.commit_index > g_consensus.commit_index) {
                g_consensus.commit_index = g_rsm.commit_index;
            }
            var reply = clusterd_proto.AppendEntriesReplyPayload{
                .term = g_consensus.current_term,
                .follower_node_id = g_local_node_id,
                .success = ok,
                .match_index = g_rsm.log_len,
                .signature = @splat(0),
            };
            signRpc(clusterd_proto.AppendEntriesReplyPayload, "CATENARY-RAFT-AER-V1", &reply);
            _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .append_entries_reply, std.mem.asBytes(&reply));
        },
        .append_entries_reply => {
            if (msg_payload_len != @sizeOf(clusterd_proto.AppendEntriesReplyPayload)) return;
            const reply: *align(1) const clusterd_proto.AppendEntriesReplyPayload = @ptrFromInt(msg_payload_va);
            if (!verifyRpc(clusterd_proto.AppendEntriesReplyPayload, "CATENARY-RAFT-AER-V1", reply)) {
                return;
            }
            if (findPeer(src_node)) |p| p.last_seen_tick = g_consensus_ticks;
            g_lease.onQuorumAck();
            if (g_rsm.handleAppendEntriesReply(&g_consensus, reply)) {
                g_consensus.commit_index = g_rsm.commit_index;
                lib.serialWrite("clusterd: replicated log entry committed by quorum\n");
                g_mgmt_ops_dirty = true;
                if ((g_consensus.fencing_epoch > 1 or g_rsm.activeCount() >= 2) and g_rsm.last_applied > g_rsm.snapshot_last_index) {
                    if (g_rsm.compactThrough(g_rsm.last_applied)) {
                        lib.serialWrite("clusterd: Raft log compacted to snapshot\n");
                    }
                }
            }
        },
        .mgmt_request => {
            if (msg_payload_len != @sizeOf(clusterd_proto.MgmtRequest)) return;
            const req: *align(1) const clusterd_proto.MgmtRequest = @ptrFromInt(msg_payload_va);
            const resp = executeMgmtRequest(bs, scratch_phys, scratch_va, token, req);
            _ = sendClusterdReplyTo(scratch_phys, scratch_va, token, src_node, hdr.src.endpoint, .mgmt_response, std.mem.asBytes(&resp));
        },
        .mgmt_response => {},
        .mgmt_snapshot_request => {
            if (msg_payload_len != @sizeOf(clusterd_proto.MgmtSnapshotRequest)) return;
            const req: *align(1) const clusterd_proto.MgmtSnapshotRequest = @ptrFromInt(msg_payload_va);
            if (req.api_major != clusterd_proto.MGMT_API_MAJOR or req.api_minor > clusterd_proto.MGMT_API_MINOR) {
                var err_snap = buildMgmtSnapshotReply(.unsupported_version);
                err_snap.node_count = 0;
                err_snap.audit_count = 0;
                _ = sendClusterdReplyTo(scratch_phys, scratch_va, token, src_node, hdr.src.endpoint, .mgmt_snapshot_reply, std.mem.asBytes(&err_snap));
                return;
            }
            const expected_sig = clusterd_proto.computeTokenSignature(
                &g_mgmt_key,
                req.token.actor_id,
                req.token.role,
                req.token.epoch,
                req.token.expiry_seq,
            );
            const sig_ok = std.mem.eql(u8, &req.token.signature, &expected_sig);
            if (!sig_ok or req.token.epoch < g_consensus.fencing_epoch or req.token.expiry_seq < currentMgmtSeq()) {
                var err_snap = clusterd_proto.MgmtSnapshotReply{
                    .status = .unauthorized,
                    .fencing_epoch = g_consensus.fencing_epoch,
                };
                if (!sig_ok) err_snap.fencing_epoch = 0;
                _ = sendClusterdReplyTo(scratch_phys, scratch_va, token, src_node, hdr.src.endpoint, .mgmt_snapshot_reply, std.mem.asBytes(&err_snap));
                return;
            }
            const snap = buildMgmtSnapshotReply(.ok);
            _ = sendClusterdReplyTo(scratch_phys, scratch_va, token, src_node, hdr.src.endpoint, .mgmt_snapshot_reply, std.mem.asBytes(&snap));
        },
        .mgmt_snapshot_reply => {},
        .sw_extent_prepare => {
            if (msg_payload_len != @sizeOf(clusterd_proto.SwExtentPreparePayload)) return;
            const peer = findPeer(src_node) orelse return;
            if (!peer.authenticated or peer.fenced) return;
            peer.last_seen_tick = g_consensus_ticks;
            const prep: *align(1) const clusterd_proto.SwExtentPreparePayload = @ptrFromInt(msg_payload_va);
            if (prep.writer_epoch < g_consensus.fencing_epoch) return;
            if (prep.primary_node == g_local_node_id or prep.replica_node == g_local_node_id) {
                lib.serialWrite("clusterd: Span-Weave extent prepare received\n");
                const blk_op: lib.BlkReqType = if (prep.generation > 1) .sw_repair_extent else .sw_stage_extent;
                sendStorageSpanWeaveOp(scratch_phys, scratch_va, token, blk_op, prep.generation);
                const rcpt = clusterd_proto.SwExtentReceiptPayload{
                    .request_id = prep.request_id,
                    .volume_id = prep.volume_id,
                    .node_id = g_local_node_id,
                    .extent_id = prep.extent_id,
                    .generation = prep.generation,
                    .config_epoch = 1,
                    .placement_epoch = prep.placement_epoch,
                    .writer_epoch = prep.writer_epoch,
                    .flushed_and_verified = true,
                    .data_sha256 = prep.data_sha256,
                };
                _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .sw_extent_receipt, std.mem.asBytes(&rcpt));
            }
        },
        .sw_extent_receipt => {
            if (msg_payload_len != @sizeOf(clusterd_proto.SwExtentReceiptPayload)) return;
            const peer = findPeer(src_node) orelse return;
            if (!peer.authenticated or peer.fenced) return;
            peer.last_seen_tick = g_consensus_ticks;
            if (g_consensus.role != .leader) return;
            const is_repair_rcpt = g_sw_repair_initiated and !g_sw_repair_completed;
            if (g_sw_replicated and !is_repair_rcpt) return;
            const rcpt: *align(1) const clusterd_proto.SwExtentReceiptPayload = @ptrFromInt(msg_payload_va);
            if (rcpt.flushed_and_verified and
                rcpt.request_id == g_sw_pending_req_id and
                rcpt.generation == g_sw_pending_gen and
                std.mem.eql(u8, &rcpt.data_sha256, &g_sw_pending_sha))
            {
                lib.serialWrite("clusterd: Span-Weave durable replica receipt accepted\n");
                g_sw_committed_count += 1;
                g_sw_committed_gen = rcpt.generation;
                g_sw_last_primary = g_sw_pending_primary;
                g_sw_last_replica = g_sw_pending_replica;
                const commit = clusterd_proto.SwExtentCommitPayload{
                    .request_id = rcpt.request_id,
                    .volume_id = rcpt.volume_id,
                    .primary_node = g_sw_pending_primary,
                    .extent_id = rcpt.extent_id,
                    .generation = rcpt.generation,
                    .config_epoch = rcpt.config_epoch,
                    .placement_epoch = rcpt.placement_epoch,
                    .writer_epoch = rcpt.writer_epoch,
                    .replica_node = g_sw_pending_replica,
                    .repair_seq = if (is_repair_rcpt) @as(u32, 1) else 0,
                    .audit_hash = g_sw_pending_audit,
                };
                if (is_repair_rcpt) {
                    g_sw_repair_completed = true;
                    g_sw_repair_commit = commit;
                    g_sw_repair_resends = 0;
                    broadcastClusterdAllPeers(scratch_phys, scratch_va, token, .sw_repair_commit, std.mem.asBytes(&commit));
                    lib.serialWrite("clusterd: Span-Weave repair placement commit recorded\n");
                } else {
                    g_sw_replicated = true;
                    g_sw_last_commit = commit;
                    g_sw_last_commit_target = src_node;
                    g_sw_commit_resends = 0;
                    broadcastClusterdAllPeers(scratch_phys, scratch_va, token, .sw_extent_commit, std.mem.asBytes(&commit));
                    lib.serialWrite("clusterd: Span-Weave 2-copy quorum commit recorded\n");
                }
                g_mgmt_ops_dirty = true;
            }
        },
        .sw_extent_commit => {
            if (msg_payload_len != @sizeOf(clusterd_proto.SwExtentCommitPayload)) return;
            const peer = findPeer(src_node) orelse return;
            if (!peer.authenticated or peer.fenced) return;
            peer.last_seen_tick = g_consensus_ticks;
            const commit: *align(1) const clusterd_proto.SwExtentCommitPayload = @ptrFromInt(msg_payload_va);
            if (commit.generation <= g_sw_committed_gen) return;
            g_sw_committed_gen = commit.generation;
            g_sw_committed_count += 1;
            g_sw_replicated = true;
            g_sw_last_primary = commit.primary_node;
            g_sw_last_replica = commit.replica_node;
            g_sw_last_commit = commit.*;
            lib.serialWrite("clusterd: Span-Weave 2-copy quorum commit recorded\n");
        },
        .sw_repair_commit => {
            if (msg_payload_len != @sizeOf(clusterd_proto.SwExtentCommitPayload)) return;
            const peer = findPeer(src_node) orelse return;
            if (!peer.authenticated or peer.fenced) return;
            peer.last_seen_tick = g_consensus_ticks;
            const commit: *align(1) const clusterd_proto.SwExtentCommitPayload = @ptrFromInt(msg_payload_va);
            if (commit.generation <= g_sw_committed_gen) return;
            g_sw_committed_gen = commit.generation;
            g_sw_committed_count += 1;
            g_sw_replicated = true;
            g_sw_last_primary = commit.primary_node;
            g_sw_last_replica = commit.replica_node;
            g_sw_repair_completed = true;
            g_sw_repair_commit = commit.*;
            lib.serialWrite("clusterd: Span-Weave repair placement commit recorded\n");
        },
        .overlay_key_exchange => {
            if (msg_payload_len != @sizeOf(clusterd_proto.OverlayKeyExchangePayload)) return;
            const peer = findPeer(src_node) orelse return;
            if (peer.fenced) return;
            peer.last_seen_tick = g_consensus_ticks;
            const kex: *align(1) const clusterd_proto.OverlayKeyExchangePayload = @ptrFromInt(msg_payload_va);
            const remote_cert = cluster_keys.NodeCertificate{
                .node_id = kex.cert_node_id,
                .key_epoch = kex.cert_key_epoch,
                .ed25519_pub = kex.ed25519_pub,
                .x25519_pub = kex.x25519_pub,
                .ca_signature = kex.ca_signature,
            };
            if (!cluster_keys.verifyNodeCertificate(g_ca_pub, &remote_cert)) {
                lib.serialWrite("clusterd: rejected invalid Ed25519 peer certificate\n");
                return;
            }
            const ident = g_node_identity orelse return;
            const eph = g_ephemeral_dh orelse return;
            const keys = cluster_keys.deriveAuthenticatedOverlayKeys(
                g_local_node_id < kex.node_id,
                1,
                kex.session_epoch,
                ident.dh_kp.secret_key,
                remote_cert.x25519_pub,
                eph.secret_key,
                kex.ephemeral_x25519_pub,
            ) catch return;
            const install = netd_proto.OverlaySessionKeysPayload{
                .peer_ip = src_node.bytes,
                .tx_key = keys.tx_key,
                .rx_key = keys.rx_key,
                .session_epoch = kex.session_epoch,
            };
            _ = sendNetdMessage(scratch_phys, scratch_va, token, .overlay_set_session_keys, std.mem.asBytes(&install));
            if (!peer.overlay_kex_sent) {
                sendOverlayKeyExchange(scratch_phys, scratch_va, token, src_node);
                peer.overlay_kex_sent = true;
            }
            if (!peer.overlay_kex_done) {
                peer.overlay_kex_done = true;
                lib.serialWrite("clusterd: X25519 overlay session established with peer\n");
            }
        },
        .install_snapshot => {
            if (msg_payload_len != @sizeOf(clusterd_proto.InstallSnapshotPayload)) return;
            const snap: *align(1) const clusterd_proto.InstallSnapshotPayload = @ptrFromInt(msg_payload_va);
            if (!verifyRpc(clusterd_proto.InstallSnapshotPayload, "CATENARY-RAFT-SNAP-V1", snap)) {
                return;
            }
            if (findPeer(src_node)) |p| p.last_seen_tick = g_consensus_ticks;
            g_lease.onHeartbeatReceived();
            g_follower_silent_ticks = 0;
            const ok = g_rsm.handleInstallSnapshot(&g_consensus, snap);
            if (g_rsm.commit_index > g_consensus.commit_index) {
                g_consensus.commit_index = g_rsm.commit_index;
            }
            if (ok) {
                lib.serialWrite("clusterd: Raft snapshot installed\n");
            }
            var reply = clusterd_proto.InstallSnapshotReplyPayload{
                .term = g_consensus.current_term,
                .follower_node_id = g_local_node_id,
                .accepted = ok,
                .applied_index = g_rsm.last_applied,
                .signature = @splat(0),
            };
            signRpc(clusterd_proto.InstallSnapshotReplyPayload, "CATENARY-RAFT-SNAPR-V1", &reply);
            _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .install_snapshot_reply, std.mem.asBytes(&reply));
        },
        .install_snapshot_reply => {
            if (msg_payload_len != @sizeOf(clusterd_proto.InstallSnapshotReplyPayload)) return;
            const reply: *align(1) const clusterd_proto.InstallSnapshotReplyPayload = @ptrFromInt(msg_payload_va);
            if (!verifyRpc(clusterd_proto.InstallSnapshotReplyPayload, "CATENARY-RAFT-SNAPR-V1", reply)) {
                return;
            }
            if (findPeer(src_node)) |p| {
                p.last_seen_tick = g_consensus_ticks;
                p.snapshot_sent = false;
            }
            g_lease.onQuorumAck();
            if (g_rsm.handleInstallSnapshotReply(&g_consensus, reply)) {
                lib.serialWrite("clusterd: leader InstallSnapshot acknowledged by follower\n");
            }
        },
    }
}

fn handleKernelControlReply(scratch_phys: u64, scratch_va: u64, token: u64, recv_va: u64) void {
    if (!g_pending_inbound_launch.active) return;

    const ctrl: *align(1) const lib.ControlHeader = @ptrFromInt(recv_va + lib.DIPC_HEADER_SIZE);
    if (ctrl.op != .create_microvm or ctrl.payload_len != @sizeOf(lib.CreateMicrovmResult)) return;

    const result: *align(1) const lib.CreateMicrovmResult = @ptrFromInt(recv_va + lib.DIPC_HEADER_SIZE + lib.CONTROL_HEADER_SIZE);
    const result_copy = result.*;
    const pending = g_pending_inbound_launch;
    g_pending_inbound_launch = .{};

    if (result_copy.status == .ok) {
        reserveLocalResources(pending.mem_pages, pending.vcpus);
    }
    sendLaunchAck(scratch_phys, scratch_va, token, IPV6_ALL_NODES_MULTICAST, pending.request_id, result_copy);
    sendLocalResourceAdvertisement(scratch_phys, scratch_va, token, pending.requester_node);
}

fn sendClusterJournalBlk(
    bs: *const BootstrapDescriptor,
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    req_type: u32,
    sector: u64,
    data_phys: u64,
) bool {
    g_journal_req_seq +%= 1;
    if (g_journal_req_seq == 0) g_journal_req_seq = 1;
    const req_id = g_journal_req_seq;
    const loopback = lib.Ipv6Addr.loopback();
    const header: *align(1) lib.PageHeader = @ptrFromInt(scratch_va);
    header.* = .{
        .magic = lib.WireMagic,
        .version = lib.WireVersion,
        .header_len = @intCast(lib.DIPC_HEADER_SIZE),
        .payload_len = @sizeOf(lib.BlkRequest),
        .auth_tag = 0,
        .src = .{ .node = loopback, .endpoint = EP_CLUSTERD },
        .dst = .{ .node = loopback, .endpoint = bs.reserved_storaged_endpoint },
    };
    const req: *align(1) lib.BlkRequest = @ptrFromInt(scratch_va + lib.DIPC_HEADER_SIZE);
    req.* = .{
        .req_type = req_type,
        ._reserved = 0,
        .sector = sector,
        .vmid = storage_protocol.CLUSTER_JOURNAL_VMID,
        .chain_head = req_id,
        .data_len = 512,
        .data_hpa = data_phys,
    };
    if (lib.syscall(SYS_SEND_PAGE, scratch_phys, 0, token) == 0) {
        g_journal_pending_id = req_id;
        return true;
    }
    return false;
}

fn buildCheckpointFromState(gen: u64) cluster_journal.ClusterCheckpoint {
    var cp = cluster_journal.ClusterCheckpoint{
        .generation = gen,
        .current_term = g_consensus.current_term,
        .fencing_epoch = g_consensus.fencing_epoch,
        .desired_revision = g_rsm.desired_revision,
        .observed_revision = g_rsm.observed_revision,
        .audit_next_seq = g_audit.next_seq,
        .voted_for = g_consensus.voted_for orelse 0,
        .commit_index = g_rsm.commit_index,
        .key_epoch = g_key_epoch,
        .sw_committed_count = g_sw_committed_count,
        .cluster_initialized = if (g_cluster_initialized) 1 else 0,
        .self_fenced = if (g_lease.self_fenced) 1 else 0,
    };

    var fcount: usize = 0;
    for (&g_fences.records) |*rec| {
        if (!rec.used or fcount >= cluster_journal.MAX_FENCED_RECORDS) continue;
        cp.fenced_nodes[fcount] = .{
            .node_id = rec.node_id,
            .epoch = rec.fencing_epoch,
        };
        fcount += 1;
    }
    cp.fenced_count = @intCast(fcount);

    // Copy up to MAX_AUDIT_RECORDS newest audit records in chronological order
    var collected: [cluster_journal.MAX_AUDIT_RECORDS]cluster_journal.ClusterAuditRecord = undefined;
    var acount: usize = 0;
    var walk: usize = 0;
    while (walk < cluster_journal.MAX_AUDIT_RECORDS) : (walk += 1) {
        const idx = (g_audit.cursor + clusterd_proto.MAX_AUDIT_ENTRIES - 1 - walk) % clusterd_proto.MAX_AUDIT_ENTRIES;
        const entry = g_audit.entries[idx];
        if (!entry.used) break;
        collected[acount] = .{
            .seq = entry.seq,
            .actor_id = entry.actor_id,
            .target_node_id = entry.target_node_id,
            .revision = entry.revision,
            .action = @intFromEnum(entry.action),
            .role = @intFromEnum(entry.role),
            .status = @intFromEnum(entry.status),
        };
        acount += 1;
    }
    var back = acount;
    var out_i: usize = 0;
    while (back > 0) : (out_i += 1) {
        back -= 1;
        cp.audit_tail[out_i] = collected[back];
    }
    cp.audit_count = @intCast(acount);
    return cp;
}

fn applyRecoveredCheckpoint(cp: cluster_journal.ClusterCheckpoint) void {
    g_journal_gen = cp.generation;
    if (g_mgmt_ops_dirty or g_cluster_initialized) return;
    if (cp.current_term > g_consensus.current_term) {
        g_consensus.current_term = cp.current_term;
    }
    if (cp.voted_for != 0) {
        g_consensus.voted_for = cp.voted_for;
    }
    if (cp.fencing_epoch > g_consensus.fencing_epoch) {
        g_consensus.fencing_epoch = cp.fencing_epoch;
    }
    if (cp.commit_index > g_rsm.commit_index) {
        g_consensus.commit_index = cp.commit_index;
        g_rsm.commit_index = cp.commit_index;
        g_rsm.last_applied = cp.commit_index;
    }
    if (cp.desired_revision > g_rsm.desired_revision) {
        g_rsm.desired_revision = cp.desired_revision;
    }
    if (cp.observed_revision > g_rsm.observed_revision) {
        g_rsm.reconcileObserved(cp.observed_revision);
    }
    if (cp.key_epoch > g_key_epoch) {
        g_key_epoch = cp.key_epoch;
    }
    if (cp.sw_committed_count > g_sw_committed_count) {
        g_sw_committed_count = cp.sw_committed_count;
    }
    if (cp.cluster_initialized != 0) {
        g_cluster_initialized = true;
        if (activePeerCount() == 0) {
            g_consensus.cluster_size = 1;
            g_consensus.role = .leader;
            g_consensus.leader_node_id = g_local_node_id;
        }
    }
    if (cp.self_fenced != 0) {
        g_lease.self_fenced = true;
    }
    const fcount = @min(@as(usize, cp.fenced_count), cluster_journal.MAX_FENCED_RECORDS);
    for (cp.fenced_nodes[0..fcount]) |rec| {
        if (rec.node_id != 0) {
            g_fences.fenceNode(rec.node_id, rec.epoch, true);
        }
    }
    if (cp.audit_next_seq > g_audit.next_seq) {
        g_audit.next_seq = cp.audit_next_seq;
    }
    const acount = @min(@as(usize, cp.audit_count), cluster_journal.MAX_AUDIT_RECORDS);
    for (cp.audit_tail[0..acount], 0..) |a, i| {
        const action: clusterd_proto.MgmtAction = std.enums.fromInt(clusterd_proto.MgmtAction, a.action) orelse .get_cluster_status;
        const role: clusterd_proto.MgmtRole = std.enums.fromInt(clusterd_proto.MgmtRole, a.role) orelse .viewer;
        const status: clusterd_proto.MgmtStatus = std.enums.fromInt(clusterd_proto.MgmtStatus, a.status) orelse .ok;
        g_audit.entries[i] = .{
            .used = true,
            .seq = a.seq,
            .actor_id = a.actor_id,
            .role = role,
            .action = action,
            .target_node_id = a.target_node_id,
            .status = status,
            .revision = a.revision,
        };
    }
    g_audit.cursor = acount % clusterd_proto.MAX_AUDIT_ENTRIES;
}

fn handleStoragedReply(
    bs: *const BootstrapDescriptor,
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    recv_va: u64,
) void {
    const hdr: *align(1) const lib.PageHeader = @ptrFromInt(recv_va);
    if (hdr.payload_len != lib.CONTROL_HEADER_SIZE + @sizeOf(lib.VirtioBlkResponsePayload)) return;
    const ctrl: *align(1) const lib.ControlHeader = @ptrFromInt(recv_va + lib.DIPC_HEADER_SIZE);
    if (ctrl.op != .virtio_blk_response) return;
    const resp: *align(1) const lib.VirtioBlkResponsePayload = @ptrFromInt(recv_va + lib.DIPC_HEADER_SIZE + lib.CONTROL_HEADER_SIZE);
    if (resp.vmid != storage_protocol.CLUSTER_JOURNAL_VMID or resp.head_idx != g_journal_pending_id) return;

    g_journal_pending_id = 0;
    g_journal_wait_ticks = 0;
    if (resp.status != 0) {
        return;
    }

    g_journal_retries = 0;
    switch (g_journal_state) {
        .reading_a => {
            g_journal_state = .reading_b;
            _ = sendClusterJournalBlk(
                bs,
                scratch_phys,
                scratch_va,
                token,
                0,
                partition_metadata.CLUSTER_STATE_LBA_B,
                g_journal_b_phys,
            );
        },
        .reading_b => {
            const buf_a = lib.ptrFrom([*]const u8, JOURNAL_BUF_A_VA)[0..512];
            const buf_b = lib.ptrFrom([*]const u8, JOURNAL_BUF_B_VA)[0..512];
            if (cluster_journal.selectNewestValid(buf_a, buf_b)) |cp| {
                applyRecoveredCheckpoint(cp);
                lib.serialWrite("clusterd: durable NVMe cluster journal recovered\n");
            } else {
                lib.serialWrite("clusterd: no prior NVMe cluster journal; starting fresh\n");
            }
            g_journal_state = .ready;
        },
        .writing => {
            g_journal_state = .ready;
            lib.serialWrite("clusterd: durable NVMe cluster checkpoint flushed\n");
        },
        else => {},
    }
}

fn stepClusterJournal(
    bs: *const BootstrapDescriptor,
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
) void {
    switch (g_journal_state) {
        .unstarted => return,
        .reading_a, .reading_b, .writing => {
            g_journal_wait_ticks += 1;
            if (g_journal_wait_ticks < JOURNAL_RETRY_TICKS) return;
            g_journal_wait_ticks = 0;
            g_journal_retries += 1;
            if (g_journal_retries > JOURNAL_MAX_RETRIES) {
                g_journal_pending_id = 0;
                g_journal_retries = 0;
                g_journal_state = .ready;
                return;
            }
            const lba: u64 = switch (g_journal_state) {
                .reading_a => partition_metadata.CLUSTER_STATE_LBA_A,
                .reading_b => partition_metadata.CLUSTER_STATE_LBA_B,
                .writing => if ((g_journal_gen & 1) == 1) partition_metadata.CLUSTER_STATE_LBA_A else partition_metadata.CLUSTER_STATE_LBA_B,
                else => return,
            };
            const req_type: u32 = if (g_journal_state == .writing) @backingInt(lib.BlkReqType.write_fua) else 0;
            const dma_phys: u64 = if (g_journal_state == .reading_b) g_journal_b_phys else g_journal_a_phys;
            _ = sendClusterJournalBlk(bs, scratch_phys, scratch_va, token, req_type, lba, dma_phys);
        },
        .ready => {
            if (!g_mgmt_ops_dirty) return;
            g_mgmt_ops_dirty = false;
            g_journal_gen +%= 1;
            if (g_journal_gen == 0) g_journal_gen = 1;
            const cp = buildCheckpointFromState(g_journal_gen);
            const sector = cluster_journal.encodeToSector(&cp);
            @memcpy(lib.ptrFrom([*]u8, JOURNAL_BUF_A_VA)[0..512], &sector);
            const lba = if ((g_journal_gen & 1) == 1)
                partition_metadata.CLUSTER_STATE_LBA_A
            else
                partition_metadata.CLUSTER_STATE_LBA_B;
            g_journal_wait_ticks = 0;
            g_journal_retries = 0;
            g_journal_state = .writing;
            _ = sendClusterJournalBlk(
                bs,
                scratch_phys,
                scratch_va,
                token,
                @backingInt(lib.BlkReqType.write_fua),
                lba,
                g_journal_a_phys,
            );
        },
    }
}

fn dispatchDipcMessage(
    bs: *const BootstrapDescriptor,
    dipc_phys: u64,
    token: u64,
    recv_va: u64,
) void {
    const in_header: *align(1) const lib.PageHeader = @ptrFromInt(recv_va);
    if (in_header.magic != lib.WireMagic or
        in_header.header_len != lib.DIPC_HEADER_SIZE or
        in_header.payload_len > (4096 - lib.DIPC_HEADER_SIZE))
    {
        return;
    }
    if (isLoopback(g_local_node) and !isLoopback(in_header.dst.node) and in_header.dst.node.bytes[0] != 0xff) {
        g_local_node = in_header.dst.node;
        g_local_node_id = @as(u32, g_local_node.bytes[15]);
        g_local_resources.flags |= lib.NODE_FLAG_NODE_ADDR_CONFIGURED;
    }
    const payload_len = @as(usize, in_header.payload_len);
    const payload_ptr: [*]const u8 = @ptrFromInt(recv_va + lib.DIPC_HEADER_SIZE);

    const ctrl_hdr: *align(1) const lib.ControlHeader = @ptrFromInt(recv_va + lib.DIPC_HEADER_SIZE);
    if (payload_len >= lib.CONTROL_HEADER_SIZE and
        ctrl_hdr.op == .registry_sync)
    {
        handleRegistrySync(bs, dipc_phys, DMA_BASE_VA, token, recv_va);
    } else if (in_header.src.endpoint == bs.reserved_kernel_control_endpoint and
        payload_len >= lib.CONTROL_HEADER_SIZE)
    {
        handleKernelControlReply(dipc_phys, DMA_BASE_VA, token, recv_va);
    } else if (in_header.src.endpoint == bs.reserved_storaged_endpoint and
        payload_len >= lib.CONTROL_HEADER_SIZE)
    {
        handleStoragedReply(bs, dipc_phys, DMA_BASE_VA, token, recv_va);
    } else if (in_header.src.endpoint == @backingInt(lib.ReservedEndpoint.netd) and
        (isLoopback(in_header.src.node) or ipv6Eq(in_header.src.node, g_local_node)))
    {
        handleNetdProtocol(bs, dipc_phys, DMA_BASE_VA, token, recv_va);
    } else if (payload_len >= 4 and std.mem.readInt(u32, payload_ptr[0..4], .little) == clusterd_proto.MAGIC) {
        handleClusterdProtocol(bs, dipc_phys, DMA_BASE_VA, token, recv_va);
    }
}

pub export fn umain() noreturn {
    const bs: *const BootstrapDescriptor = lib.ptrFrom(*const BootstrapDescriptor, USER_BOOTSTRAP_VADDR);
    const token = bs.capability_token;
    g_mgmt_key = cluster_keys.deriveMgmtKey(build_options.cluster_secret);
    g_enroll_key = cluster_keys.deriveEnrollmentKey(build_options.cluster_secret);
    g_mgmt_transport_key = cluster_keys.deriveMgmtTransportKey(build_options.cluster_secret);

    if (cluster_keys.ClusterCa.fromSeed(g_enroll_key)) |ca| {
        g_ca_pub = ca.publicKeyBytes();
        var id_seeds: [96]u8 = @splat(0);
        const got_rnd = lib.getRandom(&id_seeds, token);
        if (got_rnd < id_seeds.len) {
            for (got_rnd..id_seeds.len) |i| id_seeds[i] = @truncate(i +% 1);
        }
        var ed_seed: [32]u8 = undefined;
        var dh_seed: [32]u8 = undefined;
        var eph_seed: [32]u8 = undefined;
        @memcpy(&ed_seed, id_seeds[0..32]);
        @memcpy(&dh_seed, id_seeds[32..64]);
        @memcpy(&eph_seed, id_seeds[64..96]);
        g_ephemeral_dh = std.crypto.dh.X25519.KeyPair.generateDeterministic(eph_seed);
        if (cluster_keys.NodeIdentity.fromSeeds(g_local_node_id, ed_seed, dh_seed)) |ident| {
            if (ca.issueCertificate(g_local_node_id, 1, ident.sign_kp.public_key.toBytes(), ident.dh_kp.public_key)) |cert| {
                if (cluster_keys.verifyNodeCertificate(ca.publicKeyBytes(), &cert)) {
                    g_node_identity = ident;
                    g_node_cert = cert;
                    lib.serialWrite("clusterd: Ed25519/X25519 node identity verified\n");
                }
            } else |_| {}
        } else |_| {}
    } else |_| {}

    lib.serialWrite("clusterd: starting\n");
    _ = lib.syscall(SYS_REGISTER, 0, EP_CLUSTERD, token);
    lib.serialWrite("clusterd: registered at endpoint 7\n");

    const dipc_phys = lib.syscall(SYS_ALLOC_DMA, 3, 0, token);
    if (dipc_phys == 0) {
        lib.serialWrite("clusterd: DMA alloc failed\n");
        while (true) lib.cpuRelax();
    }
    g_journal_a_phys = dipc_phys + 1 * lib.PAGE_SIZE;
    g_journal_b_phys = dipc_phys + 2 * lib.PAGE_SIZE;

    // Initialize to loopback so isLoopback() guards fire correctly until we
    // receive a real link-local address via node_addr_reply from netd.
    g_local_node = lib.Ipv6Addr.loopback();
    seedLocalResources();

    // Initiate non-blocking NVMe cluster journal recovery read (Slot A -> Slot B).
    g_journal_state = .reading_a;
    _ = sendClusterJournalBlk(
        bs,
        dipc_phys,
        DMA_BASE_VA,
        token,
        0,
        partition_metadata.CLUSTER_STATE_LBA_A,
        g_journal_a_phys,
    );

    // Send initial query to netd immediately
    _ = sendNetdMessage(dipc_phys, DMA_BASE_VA, token, .get_node_addr, &[_]u8{});
    maybeRequestRemoteLaunch(bs, dipc_phys, DMA_BASE_VA, token);

    var poll_ticks: u32 = 0;
    while (true) {
        poll_ticks +%= 1;
        if (poll_ticks % 5 == 0) {
            if (isLoopback(g_local_node)) {
                _ = sendNetdMessage(dipc_phys, DMA_BASE_VA, token, .get_node_addr, &[_]u8{});
            } else if (!g_remote_launch_complete and g_pending_launch_request_id == 0) {
                const req = netd_proto.PeerSnapshotRequest{};
                _ = sendNetdMessage(dipc_phys, DMA_BASE_VA, token, .peer_snapshot_request, std.mem.asBytes(&req));
                // Also advance the local-launch fallback timer each tick.
                maybeRequestRemoteLaunch(bs, dipc_phys, DMA_BASE_VA, token);
            } else if (poll_ticks % 40 == 0) {
                const req = netd_proto.PeerSnapshotRequest{};
                _ = sendNetdMessage(dipc_phys, DMA_BASE_VA, token, .peer_snapshot_request, std.mem.asBytes(&req));
            }
        }

        while (true) {
            const page_phys = lib.syscall(lib.SYS_TRY_RECV, 0, 0, token);
            if (page_phys == 0) break;
            const recv_va = lib.syscall(SYS_MAP_RECV, page_phys, 0, token);
            if (recv_va != 0) {
                dispatchDipcMessage(bs, dipc_phys, token, recv_va);
                _ = lib.syscall(SYS_FREE_PAGE, DIPC_RECV_VA, 0, token);
            } else {
                _ = lib.syscall(SYS_FREE_PAGE, page_phys, 0, token);
            }
        }

        g_consensus_ticks +%= 1;
        stepClusterJournal(bs, dipc_phys, DMA_BASE_VA, token);
        if (!isLoopback(g_local_node) and g_local_node.bytes[0] != 0xff) {
            // Active mutual signed enrollment & monotonic heartbeat loop
            for (&g_peers) |*p| {
                if (!p.used or p.fenced) continue;
                if (!p.authenticated) {
                    if (!p.enroll_sent or g_consensus_ticks % 40 == 0) {
                        g_auth_seq +%= 1;
                        const epoch = @max(g_consensus.fencing_epoch, 1);
                        const enroll = clusterd_proto.EnrollmentPayload{
                            .node_id = g_local_node_id,
                            .role = .follower,
                            .epoch = epoch,
                            .seq = g_auth_seq,
                            .genesis_hash = @splat(0x43),
                            .public_key = @splat(0x50),
                            .signature = clusterd_proto.computeAuthSignature(
                                &g_enroll_key,
                                epoch,
                                g_auth_seq,
                                g_local_node_id,
                            ),
                        };
                        _ = sendClusterdMessage(dipc_phys, DMA_BASE_VA, token, p.node, .enrollment_request, std.mem.asBytes(&enroll));
                        p.enroll_sent = true;
                    }
                } else if (!p.overlay_kex_done and (!p.overlay_kex_sent or g_consensus_ticks % 40 == 0)) {
                    sendOverlayKeyExchange(dipc_phys, DMA_BASE_VA, token, p.node);
                    p.overlay_kex_sent = true;
                } else if (g_consensus_ticks % 80 == 0) {
                    g_auth_seq +%= 1;
                    const epoch = @max(g_consensus.fencing_epoch, 1);
                    const hb = clusterd_proto.HeartbeatPayload{
                        .sender_node_id = g_local_node_id,
                        .epoch = epoch,
                        .seq = g_auth_seq,
                        .timestamp = g_consensus_ticks,
                        .signature = clusterd_proto.computeAuthSignature(
                            &g_enroll_key,
                            epoch,
                            g_auth_seq,
                            g_local_node_id,
                        ),
                    };
                    _ = sendClusterdMessage(dipc_phys, DMA_BASE_VA, token, p.node, .heartbeat_ping, std.mem.asBytes(&hb));
                }
            }

            if (!g_election_initiated) {
                var peer_count: usize = 0;
                for (&g_peers) |*p| {
                    if (p.used) peer_count += 1;
                }
                if (peer_count > 0 and g_consensus.role == .follower and g_consensus.leader_node_id == null) {
                    g_election_initiated = true;
                    g_consensus.startElection(g_local_node_id);
                    lib.serialWrite("clusterd: consensus election started\n");
                    var req = clusterd_proto.RequestVotePayload{
                        .term = g_consensus.current_term,
                        .candidate_node_id = g_local_node_id,
                        .last_log_term = g_rsm.lastLogTerm(),
                        .last_log_index = g_rsm.log_len,
                        .signature = @splat(0),
                    };
                    const req_bytes = std.mem.asBytes(&req);
                    _ = req_bytes;
                    signRpc(clusterd_proto.RequestVotePayload, "CATENARY-RAFT-RV-V1", &req);
                    for (&g_peers) |*p| {
                        if (p.used) {
                            _ = sendClusterdMessage(dipc_phys, DMA_BASE_VA, token, p.node, .consensus_request_vote, std.mem.asBytes(&req));
                        }
                    }
                }
            }

            if (g_consensus.role == .candidate) {
                g_candidate_ticks +%= 1;
                const retry_timeout: u32 = 320 + ((g_local_node_id % 7) * 60);
                if (g_candidate_ticks >= retry_timeout) {
                    g_candidate_ticks = 0;
                    g_consensus.startElection(g_local_node_id);
                    var req = clusterd_proto.RequestVotePayload{
                        .term = g_consensus.current_term,
                        .candidate_node_id = g_local_node_id,
                        .last_log_term = g_rsm.lastLogTerm(),
                        .last_log_index = g_rsm.log_len,
                        .signature = @splat(0),
                    };
                    const req_bytes = std.mem.asBytes(&req);
                    _ = req_bytes;
                    signRpc(clusterd_proto.RequestVotePayload, "CATENARY-RAFT-RV-V1", &req);
                    for (&g_peers) |*p| {
                        if (p.used and !p.fenced) {
                            _ = sendClusterdMessage(dipc_phys, DMA_BASE_VA, token, p.node, .consensus_request_vote, std.mem.asBytes(&req));
                        }
                    }
                } else if (g_consensus_ticks % 100 == 0) {
                    var req = clusterd_proto.RequestVotePayload{
                        .term = g_consensus.current_term,
                        .candidate_node_id = g_local_node_id,
                        .last_log_term = g_rsm.lastLogTerm(),
                        .last_log_index = g_rsm.log_len,
                        .signature = @splat(0),
                    };
                    const req_bytes = std.mem.asBytes(&req);
                    _ = req_bytes;
                    signRpc(clusterd_proto.RequestVotePayload, "CATENARY-RAFT-RV-V1", &req);
                    for (&g_peers) |*p| {
                        if (p.used and !p.fenced) {
                            _ = sendClusterdMessage(dipc_phys, DMA_BASE_VA, token, p.node, .consensus_request_vote, std.mem.asBytes(&req));
                        }
                    }
                }
            } else if (g_consensus.role == .follower and g_consensus.leader_node_id != null) {
                g_follower_silent_ticks +%= 1;
                const failover_timeout: u32 = 520 + ((g_local_node_id % 7) * 90);
                if (g_follower_silent_ticks >= failover_timeout) {
                    const old_leader = g_consensus.leader_node_id.?;
                    for (&g_peers) |*p| {
                        if (p.used and p.node_id == old_leader) {
                            p.fenced = true;
                            p.role = .fenced;
                        }
                    }
                    g_fences.fenceNode(old_leader, g_consensus.fencing_epoch + 1, true);
                    lib.serialWrite("clusterd: leader timeout; initiating failover election\n");
                    g_follower_silent_ticks = 0;
                    g_candidate_ticks = 0;
                    g_consensus.startElection(g_local_node_id);
                    var req = clusterd_proto.RequestVotePayload{
                        .term = g_consensus.current_term,
                        .candidate_node_id = g_local_node_id,
                        .last_log_term = g_rsm.lastLogTerm(),
                        .last_log_index = g_rsm.log_len,
                        .signature = @splat(0),
                    };
                    const req_bytes = std.mem.asBytes(&req);
                    _ = req_bytes;
                    signRpc(clusterd_proto.RequestVotePayload, "CATENARY-RAFT-RV-V1", &req);
                    for (&g_peers) |*p| {
                        if (p.used and !p.fenced) {
                            _ = sendClusterdMessage(dipc_phys, DMA_BASE_VA, token, p.node, .consensus_request_vote, std.mem.asBytes(&req));
                        }
                    }
                }
            } else if (g_consensus.role == .leader) {
                if (g_consensus.cluster_size <= 1 and activePeerCount() == 0) {
                    g_lease.onQuorumAck();
                } else if (g_lease.tickLeader(&g_consensus)) {
                    sendStorageFence(dipc_phys, DMA_BASE_VA, token, g_consensus.fencing_epoch);
                    lib.serialWrite("clusterd: leader lease expired; self-fenced and quarantined\n");
                } else if (g_consensus_ticks % 60 == 0) {
                    var hb = clusterd_proto.ConsensusHeartbeatPayload{
                        .term = g_consensus.current_term,
                        .leader_node_id = g_local_node_id,
                        .commit_index = g_consensus.commit_index,
                        .fencing_epoch = g_consensus.fencing_epoch,
                        .seq = g_consensus_ticks,
                        .signature = @splat(0),
                    };
                    signRpc(clusterd_proto.ConsensusHeartbeatPayload, "CATENARY-RAFT-HB-V1", &hb);
                    for (&g_peers) |*p| {
                        if (p.used and !p.fenced) {
                            _ = sendClusterdMessage(dipc_phys, DMA_BASE_VA, token, p.node, .consensus_heartbeat, std.mem.asBytes(&hb));
                            syncPeerRaftLog(dipc_phys, DMA_BASE_VA, token, p);
                        }
                    }
                }
                if (g_consensus.commit_index >= 1 and !g_sw_replicated and g_sw_committed_count == 0 and g_consensus_ticks % 60 == 0) {
                    for (&g_peers) |*p| {
                        if (!p.used or !p.authenticated or p.fenced or p.node_id == 0) continue;
                        const sw_payload = "catenary-live-span-weave-extent-v1";
                        const data_sha = span_weave.computeDataChecksum(sw_payload);
                        const audit_hash = span_weave.computeAuditHash(
                            1,
                            1,
                            1,
                            1,
                            sw_payload.len,
                            data_sha,
                            g_local_node_id,
                            p.node_id,
                            1,
                            1,
                            g_consensus.fencing_epoch,
                        );
                        g_sw_pending_req_id = g_next_request_id;
                        g_next_request_id +%= 1;
                        g_sw_pending_gen = 1;
                        g_sw_pending_sha = data_sha;
                        g_sw_pending_audit = audit_hash;
                        g_sw_pending_primary = g_local_node_id;
                        g_sw_pending_replica = p.node_id;

                        // Flush local primary extent copy via storaged before requesting peer replica.
                        sendStorageSpanWeaveOp(dipc_phys, DMA_BASE_VA, token, .sw_stage_extent, g_sw_pending_gen);

                        const prep = clusterd_proto.SwExtentPreparePayload{
                            .request_id = g_sw_pending_req_id,
                            .volume_id = 1,
                            .writer_node_id = g_local_node_id,
                            .extent_id = 1,
                            .generation = g_sw_pending_gen,
                            .byte_len = sw_payload.len,
                            .writer_epoch = g_consensus.fencing_epoch,
                            .placement_epoch = 1,
                            .primary_node = g_local_node_id,
                            .replica_node = p.node_id,
                            .sentinel_node = p.node_id,
                            .data_sha256 = data_sha,
                            .audit_hash = audit_hash,
                        };
                        _ = sendClusterdMessage(dipc_phys, DMA_BASE_VA, token, p.node, .sw_extent_prepare, std.mem.asBytes(&prep));
                        break;
                    }
                } else if (g_sw_committed_count > 0 and !g_sw_repair_completed and g_sw_last_primary != 0 and g_sw_last_replica != 0 and
                    (!isNodeIdHealthy(g_sw_last_primary) or !isNodeIdHealthy(g_sw_last_replica)) and g_consensus_ticks % 60 == 0)
                {
                    if (!isNodeIdHealthy(g_sw_last_primary)) g_fences.fenceNode(g_sw_last_primary, g_consensus.fencing_epoch, true);
                    if (!isNodeIdHealthy(g_sw_last_replica)) g_fences.fenceNode(g_sw_last_replica, g_consensus.fencing_epoch, true);
                    for (&g_peers) |*p| {
                        if (!p.used or !p.authenticated or p.fenced or p.node_id == 0) continue;
                        if (!isNodeIdHealthy(p.node_id) or p.node_id == g_local_node_id) continue;
                        if (!g_sw_repair_initiated) {
                            lib.serialWrite("clusterd: Span-Weave degraded replica detected; initiating tension-directed repair\n");
                        }
                        const repair_gen = g_sw_committed_gen + 1;
                        const sw_payload = "catenary-live-span-weave-repair-v2";
                        const data_sha = span_weave.computeDataChecksum(sw_payload);
                        const audit_hash = span_weave.computeAuditHash(
                            1,
                            1,
                            1,
                            repair_gen,
                            sw_payload.len,
                            data_sha,
                            g_local_node_id,
                            p.node_id,
                            1,
                            2,
                            g_consensus.fencing_epoch,
                        );
                        g_sw_repair_initiated = true;
                        g_sw_pending_req_id = g_next_request_id;
                        g_next_request_id +%= 1;
                        g_sw_pending_gen = repair_gen;
                        g_sw_pending_sha = data_sha;
                        g_sw_pending_audit = audit_hash;
                        g_sw_pending_primary = g_local_node_id;
                        g_sw_pending_replica = p.node_id;

                        sendStorageSpanWeaveOp(dipc_phys, DMA_BASE_VA, token, .sw_repair_extent, repair_gen);

                        const prep = clusterd_proto.SwExtentPreparePayload{
                            .request_id = g_sw_pending_req_id,
                            .volume_id = 1,
                            .writer_node_id = g_local_node_id,
                            .extent_id = 1,
                            .generation = repair_gen,
                            .byte_len = sw_payload.len,
                            .writer_epoch = g_consensus.fencing_epoch,
                            .placement_epoch = 2,
                            .primary_node = g_local_node_id,
                            .replica_node = p.node_id,
                            .sentinel_node = p.node_id,
                            .data_sha256 = data_sha,
                            .audit_hash = audit_hash,
                        };
                        _ = sendClusterdMessage(dipc_phys, DMA_BASE_VA, token, p.node, .sw_extent_prepare, std.mem.asBytes(&prep));
                        break;
                    }
                } else if (g_sw_repair_completed and g_sw_repair_resends < 5 and g_consensus_ticks % 60 == 0) {
                    g_sw_repair_resends += 1;
                    broadcastClusterdAllPeers(dipc_phys, DMA_BASE_VA, token, .sw_repair_commit, std.mem.asBytes(&g_sw_repair_commit));
                } else if (g_sw_replicated and g_sw_last_commit.generation > 0 and g_sw_commit_resends < 15 and g_consensus_ticks % 60 == 0) {
                    g_sw_commit_resends += 1;
                    broadcastClusterdAllPeers(dipc_phys, DMA_BASE_VA, token, .sw_extent_commit, std.mem.asBytes(&g_sw_last_commit));
                }
            }

            if (g_http_listening and !g_http_probe_verified and g_consensus.commit_index >= 1) {
                if (!g_http_probe_sent or g_http_probe_ticks % 400 == 0) {
                    for (&g_peers) |*p| {
                        if (!p.used or !p.authenticated or p.fenced or p.node_id == 0) continue;
                        if (g_local_node_id < p.node_id) {
                            const conn = netd_proto.TcpConnectPayload{
                                .remote_ip = p.node.bytes,
                                .remote_port = http_mgmt.MGMT_HTTP_PORT,
                                .local_port = 0,
                            };
                            if (sendNetdMessage(dipc_phys, DMA_BASE_VA, token, .tcp_connect, std.mem.asBytes(&conn))) {
                                if (!g_http_probe_sent) {
                                    lib.serialWrite("clusterd: initiating live HTTP/TCP 8080 check to peer\n");
                                }
                                g_http_probe_sent = true;
                            }
                            break;
                        }
                    }
                }
                if (g_http_probe_sent) {
                    g_http_probe_ticks +%= 1;
                }
            }
        }

        _ = lib.syscall(SYS_YIELD, 0, 0, token);
        lib.cpuRelax();
    }
}

export fn _user_start() callconv(.c) noreturn {
    umain();
    while (true) {}
}
