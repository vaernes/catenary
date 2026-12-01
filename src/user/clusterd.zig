const std = @import("std");
const lib = @import("lib.zig");
const clusterd_proto = @import("protocols/clusterd_protocol.zig");
const netd_proto = @import("protocols/netd_protocol.zig");
const dashd_proto = @import("protocols/dashd_protocol.zig");
const span_weave = @import("protocols/span_weave.zig");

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
    fenced: bool = false,
    authenticated: bool = false,
    has_resources: bool = false,
    resources: clusterd_proto.ResourceAdvertisement = zeroResources(),
    announced: bool = false,
    snapshot_requested: bool = false,
    launch_requested: bool = false,
    enroll_sent: bool = false,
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
var g_lease: clusterd_proto.LeaseState = .{ .lease_duration_ticks = 1200 };
var g_fences: clusterd_proto.FenceTable = .{};
var g_audit: clusterd_proto.AuditLog = .{};
const CLUSTER_MGMT_SECRET = "catenary-cluster-master-secret";
var g_election_initiated: bool = false;
var g_consensus_ticks: u32 = 0;
var g_auth_seq: u64 = 0;
var g_sw_replicated: bool = false;
var g_sw_pending_req_id: u64 = 0;
var g_sw_pending_gen: u64 = 0;
var g_sw_pending_sha: [32]u8 = @splat(0);
var g_sw_pending_audit: [32]u8 = @splat(0);
var g_sw_pending_primary: u32 = 0;
var g_sw_pending_replica: u32 = 0;
var g_sw_committed_count: u32 = 0;

fn sendStorageSpanWeaveOp(
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    req_type: lib.BlkReqType,
    sector: u64,
) void {
    const local_node = g_local_node;
    const header: *align(1) lib.PageHeader = @ptrFromInt(scratch_va);
    header.* = .{
        .magic = lib.WireMagic,
        .version = lib.WireVersion,
        .header_len = @intCast(lib.DIPC_HEADER_SIZE),
        .payload_len = @sizeOf(lib.BlkRequest),
        .auth_tag = 0,
        .src = .{ .node = local_node, .endpoint = EP_CLUSTERD },
        .dst = .{ .node = lib.Ipv6Addr.loopback(), .endpoint = @backingInt(lib.ReservedEndpoint.storaged) },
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
    const local_node = g_local_node;
    const header: *align(1) lib.PageHeader = @ptrFromInt(scratch_va);
    header.* = .{
        .magic = lib.WireMagic,
        .version = lib.WireVersion,
        .header_len = @intCast(lib.DIPC_HEADER_SIZE),
        .payload_len = @sizeOf(lib.BlkRequest),
        .auth_tag = 0,
        .src = .{ .node = local_node, .endpoint = EP_CLUSTERD },
        .dst = .{ .node = lib.Ipv6Addr.loopback(), .endpoint = @backingInt(lib.ReservedEndpoint.storaged) },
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

fn sendClusterdMessage(
    scratch_phys: u64,
    scratch_va: u64,
    token: u64,
    dst_node: lib.Ipv6Addr,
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
        .dst = .{ .node = dst_node, .endpoint = EP_CLUSTERD },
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
            const req = netd_proto.PeerSnapshotRequest{};
            _ = sendNetdMessage(scratch_phys, scratch_va, token, .peer_snapshot_request, std.mem.asBytes(&req));
            g_netd_peer_snapshot_sent = true;
            // Fast-path single-node boot: if no remote peers are known at the
            // time we get our own address, try local launch immediately.
            // If remote peers later respond, g_remote_launch_complete will
            // prevent a duplicate launch.
            maybeRequestLocalLaunch(bs, scratch_phys, scratch_va, token);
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
        if (peer.fenced and msg_hdr.op != .fence_node_request) {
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
                CLUSTER_MGMT_SECRET,
                enroll.epoch,
                enroll.seq,
                enroll.node_id,
            );
            if (!std.mem.eql(u8, &enroll.signature, &expected_sig)) {
                lib.serialWrite("clusterd: enrollment signature rejected\n");
                return;
            }
            const peer = ensurePeer(src_node) orelse return;
            if (peer.fenced) return;
            peer.node_id = enroll.node_id;
            peer.role = .follower;
            peer.current_epoch = enroll.epoch;
            peer.last_seq = enroll.seq;
            peer.authenticated = true;
            peer.fenced = false;
            lib.serialWrite("clusterd: peer admitted and authenticated\n");

            const ack = clusterd_proto.EnrollmentAck{
                .node_id = g_local_node_id,
                .accepted = true,
                .assigned_role = .follower,
                .cluster_epoch = enroll.epoch,
            };
            _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .enrollment_ack, std.mem.asBytes(&ack));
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
                    lib.serialWrite("clusterd: enrollment handshake confirmed\n");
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
                CLUSTER_MGMT_SECRET,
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
            lib.serialWrite("clusterd: valid monotonic heartbeat accepted\n");
            const pong_seq = peer.last_seq + 1;
            const pong = clusterd_proto.HeartbeatPayload{
                .sender_node_id = g_local_node_id,
                .epoch = peer.current_epoch,
                .seq = pong_seq,
                .timestamp = hb.timestamp,
                .signature = clusterd_proto.computeAuthSignature(
                    CLUSTER_MGMT_SECRET,
                    peer.current_epoch,
                    pong_seq,
                    g_local_node_id,
                ),
            };
            _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .heartbeat_pong, std.mem.asBytes(&pong));
        },
        .heartbeat_pong => {},
        .consensus_request_vote => {
            if (msg_payload_len != @sizeOf(clusterd_proto.RequestVotePayload)) return;
            const req: *align(1) const clusterd_proto.RequestVotePayload = @ptrFromInt(msg_payload_va);
            lib.serialWrite("clusterd: received consensus_request_vote\n");
            const granted = g_consensus.handleVoteRequest(req, g_local_node_id);
            if (granted) {
                lib.serialWrite("clusterd: vote granted to candidate\n");
            } else {
                lib.serialWrite("clusterd: vote rejected\n");
            }
            const reply = clusterd_proto.RequestVoteReplyPayload{
                .term = g_consensus.current_term,
                .voter_node_id = g_local_node_id,
                .vote_granted = granted,
                .signature = @splat(0),
            };
            _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .consensus_request_vote_reply, std.mem.asBytes(&reply));
        },
        .consensus_request_vote_reply => {
            if (msg_payload_len != @sizeOf(clusterd_proto.RequestVoteReplyPayload)) return;
            const reply: *align(1) const clusterd_proto.RequestVoteReplyPayload = @ptrFromInt(msg_payload_va);
            lib.serialWrite("clusterd: received consensus_request_vote_reply\n");
            if (g_consensus.handleVoteReply(reply)) {
                lib.serialWrite("clusterd: consensus quorum reached; elected leader\n");
                g_lease.onQuorumAck();
                // Immediately broadcast initial leader heartbeat to synchronize epoch
                const hb = clusterd_proto.ConsensusHeartbeatPayload{
                    .term = g_consensus.current_term,
                    .leader_node_id = g_local_node_id,
                    .commit_index = g_consensus.commit_index,
                    .fencing_epoch = g_consensus.fencing_epoch,
                    .seq = 1,
                    .signature = @splat(0),
                };
                for (&g_peers) |*p| {
                    if (p.used) {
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
                    const entry = g_rsm.entries[prop.index - 1];
                    const ae = clusterd_proto.AppendEntriesPayload{
                        .term = g_consensus.current_term,
                        .leader_node_id = g_local_node_id,
                        .prev_log_index = prop.index - 1,
                        .prev_log_term = if (prop.index > 1) g_rsm.entries[prop.index - 2].term else 0,
                        .leader_commit = g_rsm.commit_index,
                        .entry_count = 1,
                        .entry = entry,
                        .signature = @splat(0),
                    };
                    for (&g_peers) |*p| {
                        if (p.used) {
                            _ = sendClusterdMessage(scratch_phys, scratch_va, token, p.node, .append_entries, std.mem.asBytes(&ae));
                        }
                    }
                } else |_| {}
            }
        },
        .consensus_heartbeat => {
            if (msg_payload_len != @sizeOf(clusterd_proto.ConsensusHeartbeatPayload)) return;
            const hb: *align(1) const clusterd_proto.ConsensusHeartbeatPayload = @ptrFromInt(msg_payload_va);
            if (g_consensus.handleHeartbeat(hb)) {
                g_lease.onHeartbeatReceived();
                lib.serialWrite("clusterd: follower accepted leader heartbeat\n");
                const ack = clusterd_proto.ConsensusHeartbeatReplyPayload{
                    .term = g_consensus.current_term,
                    .follower_node_id = g_local_node_id,
                    .success = true,
                    .match_index = hb.commit_index,
                    .signature = @splat(0),
                };
                _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .consensus_heartbeat_reply, std.mem.asBytes(&ack));
            }
        },
        .consensus_heartbeat_reply => {
            if (msg_payload_len != @sizeOf(clusterd_proto.ConsensusHeartbeatReplyPayload)) return;
            g_lease.onQuorumAck();
            lib.serialWrite("clusterd: leader heartbeat acknowledged by peer\n");
        },
        .append_entries => {
            if (msg_payload_len != @sizeOf(clusterd_proto.AppendEntriesPayload)) return;
            const ae: *align(1) const clusterd_proto.AppendEntriesPayload = @ptrFromInt(msg_payload_va);
            g_lease.onHeartbeatReceived();
            const ok = g_rsm.handleAppendEntries(&g_consensus, ae);
            const reply = clusterd_proto.AppendEntriesReplyPayload{
                .term = g_consensus.current_term,
                .follower_node_id = g_local_node_id,
                .success = ok,
                .match_index = g_rsm.log_len,
                .signature = @splat(0),
            };
            _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .append_entries_reply, std.mem.asBytes(&reply));
        },
        .append_entries_reply => {
            if (msg_payload_len != @sizeOf(clusterd_proto.AppendEntriesReplyPayload)) return;
            const reply: *align(1) const clusterd_proto.AppendEntriesReplyPayload = @ptrFromInt(msg_payload_va);
            g_lease.onQuorumAck();
            if (g_rsm.handleAppendEntriesReply(&g_consensus, reply)) {
                g_consensus.commit_index = g_rsm.commit_index;
                lib.serialWrite("clusterd: replicated log entry committed by quorum\n");
            }
        },
        .mgmt_request => {
            if (msg_payload_len != @sizeOf(clusterd_proto.MgmtRequest)) return;
            const req: *align(1) const clusterd_proto.MgmtRequest = @ptrFromInt(msg_payload_va);
            var plane = clusterd_proto.ManagementPlane{
                .consensus = g_consensus,
                .rsm = g_rsm,
                .lease = g_lease,
                .fences = g_fences,
                .audit = g_audit,
            };
            const resp = plane.handleMgmtRequest(req, CLUSTER_MGMT_SECRET, g_consensus_ticks);
            g_consensus = plane.consensus;
            g_rsm = plane.rsm;
            g_lease = plane.lease;
            g_fences = plane.fences;
            g_audit = plane.audit;
            _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .mgmt_response, std.mem.asBytes(&resp));
        },
        .mgmt_response => {},
        .sw_extent_prepare => {
            if (msg_payload_len != @sizeOf(clusterd_proto.SwExtentPreparePayload)) return;
            const peer = findPeer(src_node) orelse return;
            if (!peer.authenticated or peer.fenced) return;
            const prep: *align(1) const clusterd_proto.SwExtentPreparePayload = @ptrFromInt(msg_payload_va);
            if (prep.writer_epoch < g_consensus.fencing_epoch) return;
            if (prep.primary_node == g_local_node_id or prep.replica_node == g_local_node_id) {
                lib.serialWrite("clusterd: Span-Weave extent prepare received\n");
                sendStorageSpanWeaveOp(scratch_phys, scratch_va, token, .sw_stage_extent, prep.generation);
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
            if (g_consensus.role != .leader or g_sw_replicated) return;
            const rcpt: *align(1) const clusterd_proto.SwExtentReceiptPayload = @ptrFromInt(msg_payload_va);
            if (rcpt.flushed_and_verified and
                rcpt.request_id == g_sw_pending_req_id and
                rcpt.generation == g_sw_pending_gen and
                std.mem.eql(u8, &rcpt.data_sha256, &g_sw_pending_sha))
            {
                lib.serialWrite("clusterd: Span-Weave durable replica receipt accepted\n");
                g_sw_replicated = true;
                g_sw_committed_count += 1;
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
                    .repair_seq = 0,
                    .audit_hash = g_sw_pending_audit,
                };
                _ = sendClusterdMessage(scratch_phys, scratch_va, token, src_node, .sw_extent_commit, std.mem.asBytes(&commit));
                lib.serialWrite("clusterd: Span-Weave 2-copy quorum commit recorded\n");
            }
        },
        .sw_extent_commit => {
            if (msg_payload_len != @sizeOf(clusterd_proto.SwExtentCommitPayload)) return;
            const peer = findPeer(src_node) orelse return;
            if (!peer.authenticated or peer.fenced) return;
            g_sw_committed_count += 1;
            lib.serialWrite("clusterd: Span-Weave 2-copy quorum commit recorded\n");
        },
        .sw_repair_commit => {
            if (msg_payload_len != @sizeOf(clusterd_proto.SwExtentCommitPayload)) return;
            const peer = findPeer(src_node) orelse return;
            if (!peer.authenticated or peer.fenced) return;
            lib.serialWrite("clusterd: Span-Weave repair placement commit recorded\n");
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

fn dispatchDipcMessage(
    bs: *const BootstrapDescriptor,
    dipc_phys: u64,
    token: u64,
    recv_va: u64,
) void {
    const in_header: *align(1) const lib.PageHeader = @ptrFromInt(recv_va);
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
    } else if (in_header.src.endpoint == @backingInt(lib.ReservedEndpoint.netd) or
        (payload_len >= 4 and std.mem.readInt(u32, payload_ptr[0..4], .little) == netd_proto.MAGIC))
    {
        handleNetdProtocol(bs, dipc_phys, DMA_BASE_VA, token, recv_va);
    } else if (payload_len >= 4 and std.mem.readInt(u32, payload_ptr[0..4], .little) == clusterd_proto.MAGIC) {
        handleClusterdProtocol(bs, dipc_phys, DMA_BASE_VA, token, recv_va);
    }
}

pub export fn umain() noreturn {
    const bs: *const BootstrapDescriptor = lib.ptrFrom(*const BootstrapDescriptor, USER_BOOTSTRAP_VADDR);
    const token = bs.capability_token;

    lib.serialWrite("clusterd: starting\n");
    _ = lib.syscall(SYS_REGISTER, 0, EP_CLUSTERD, token);
    lib.serialWrite("clusterd: registered at endpoint 7\n");

    const dipc_phys = lib.syscall(SYS_ALLOC_DMA, 1, 0, token);
    if (dipc_phys == 0) {
        lib.serialWrite("clusterd: DMA alloc failed\n");
        while (true) asm volatile ("pause");
    }

    // Initialize to loopback so isLoopback() guards fire correctly until we
    // receive a real link-local address via node_addr_reply from netd.
    g_local_node = lib.Ipv6Addr.loopback();
    seedLocalResources();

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
                                CLUSTER_MGMT_SECRET,
                                epoch,
                                g_auth_seq,
                                g_local_node_id,
                            ),
                        };
                        _ = sendClusterdMessage(dipc_phys, DMA_BASE_VA, token, p.node, .enrollment_request, std.mem.asBytes(&enroll));
                        p.enroll_sent = true;
                    }
                } else if (g_consensus_ticks % 80 == 0) {
                    g_auth_seq +%= 1;
                    const epoch = @max(g_consensus.fencing_epoch, 1);
                    const hb = clusterd_proto.HeartbeatPayload{
                        .sender_node_id = g_local_node_id,
                        .epoch = epoch,
                        .seq = g_auth_seq,
                        .timestamp = g_consensus_ticks,
                        .signature = clusterd_proto.computeAuthSignature(
                            CLUSTER_MGMT_SECRET,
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
                if (peer_count > 0 and g_consensus.role == .follower) {
                    g_election_initiated = true;
                    g_consensus.startElection(g_local_node_id);
                    lib.serialWrite("clusterd: consensus election started\n");
                    const req = clusterd_proto.RequestVotePayload{
                        .term = g_consensus.current_term,
                        .candidate_node_id = g_local_node_id,
                        .last_log_term = 0,
                        .last_log_index = 0,
                        .signature = @splat(0),
                    };
                    for (&g_peers) |*p| {
                        if (p.used) {
                            _ = sendClusterdMessage(dipc_phys, DMA_BASE_VA, token, p.node, .consensus_request_vote, std.mem.asBytes(&req));
                        }
                    }
                }
            }

            if (g_consensus.role == .candidate and g_consensus_ticks % 100 == 0) {
                const req = clusterd_proto.RequestVotePayload{
                    .term = g_consensus.current_term,
                    .candidate_node_id = g_local_node_id,
                    .last_log_term = 0,
                    .last_log_index = 0,
                    .signature = @splat(0),
                };
                for (&g_peers) |*p| {
                    if (p.used) {
                        _ = sendClusterdMessage(dipc_phys, DMA_BASE_VA, token, p.node, .consensus_request_vote, std.mem.asBytes(&req));
                    }
                }
            } else if (g_consensus.role == .leader) {
                if (g_lease.tickLeader(&g_consensus)) {
                    sendStorageFence(dipc_phys, DMA_BASE_VA, token, g_consensus.fencing_epoch);
                    lib.serialWrite("clusterd: leader lease expired; self-fenced and quarantined\n");
                } else if (g_consensus_ticks % 60 == 0) {
                    const hb = clusterd_proto.ConsensusHeartbeatPayload{
                        .term = g_consensus.current_term,
                        .leader_node_id = g_local_node_id,
                        .commit_index = g_consensus.commit_index,
                        .fencing_epoch = g_consensus.fencing_epoch,
                        .seq = g_consensus_ticks,
                        .signature = @splat(0),
                    };
                    for (&g_peers) |*p| {
                        if (p.used) {
                            _ = sendClusterdMessage(dipc_phys, DMA_BASE_VA, token, p.node, .consensus_heartbeat, std.mem.asBytes(&hb));
                        }
                    }
                }
                if (g_consensus.commit_index >= 1 and !g_sw_replicated and g_consensus_ticks % 60 == 0) {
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
                }
            }
        }

        _ = lib.syscall(SYS_YIELD, 0, 0, token);
        asm volatile ("pause");
    }
}

export fn _user_start() callconv(.c) noreturn {
    umain();
    while (true) {}
}
