/// netd — physical NIC driver (legacy virtio-net PCI) + minimal IPv6 stack.
///
/// Syscall ABI used here: rax=op, rbx=arg0, rdx=arg1, r8=token.
/// This matches the kernel's lib.syscallIsr bridge exactly.
const std = @import("std");
const build_options = @import("build_options");
const lib = @import("lib.zig");
const netd_proto = @import("protocols/netd_protocol.zig");
const tcp = @import("protocols/tcp.zig");
const virtual_switch = @import("protocols/virtual_switch.zig");
const net_overlay = @import("protocols/net_overlay.zig");
const cluster_keys = @import("protocols/cluster_keys.zig");

// ---------------------------------------------------------------------------
// Low-level I/O helpers
// ---------------------------------------------------------------------------

const SYS_PORT_IN = lib.SYS_PORT_IN;
const SYS_PORT_OUT = lib.SYS_PORT_OUT;

fn outb(port: u16, val: u8) void {
    _ = lib.syscall(SYS_PORT_OUT, port, (@as(u64, 1) << 32) | val, g_token);
}

fn outw(port: u16, val: u16) void {
    _ = lib.syscall(SYS_PORT_OUT, port, (@as(u64, 2) << 32) | val, g_token);
}
fn outl(port: u16, val: u32) void {
    _ = lib.syscall(SYS_PORT_OUT, port, (@as(u64, 4) << 32) | val, g_token);
}
fn inb(port: u16) u8 {
    return @as(u8, @truncate(lib.syscall(SYS_PORT_IN, port, (@as(u64, 1) << 32), g_token)));
}
fn inw(port: u16) u16 {
    return @as(u16, @truncate(lib.syscall(SYS_PORT_IN, port, (@as(u64, 2) << 32), g_token)));
}
fn inl(port: u16) u32 {
    return @as(u32, @truncate(lib.syscall(SYS_PORT_IN, port, (@as(u64, 4) << 32), g_token)));
}

fn serialByte(c: u8) void {
    _ = lib.syscall(lib.SYS_SERIAL_WRITE, @intFromPtr(&c), 1, 0);
}

fn hexDigit(nibble: u8) u8 {
    return "0123456789ABCDEF"[nibble & 0x0F];
}

fn writeMacAddressLine(mac: *const [6]u8) void {
    var line: [18]u8 = undefined;
    for (mac, 0..) |b, i| {
        const base = i * 3;
        line[base] = hexDigit(@as(u8, @truncate(b >> 4)));
        line[base + 1] = hexDigit(b);
        line[base + 2] = if (i == mac.len - 1) '\n' else ':';
    }
    lib.serialWrite(line[0..]);
}

fn printHex(n: u64) void {
    const hex = "0123456789ABCDEF";
    var buf: [16]u8 = undefined;
    var shift: u6 = 60;
    var idx: usize = 0;
    while (true) {
        const nibble: usize = @intCast((n >> shift) & 0xF);
        buf[idx] = hex[nibble];
        idx += 1;
        if (shift == 0) break;
        shift -= 4;
    }
    _ = lib.syscall(lib.SYS_SERIAL_WRITE, @intFromPtr(&buf), 16, g_token);
}

fn printDec(n: u64) void {
    if (n == 0) {
        const c: u8 = '0';
        _ = lib.syscall(lib.SYS_SERIAL_WRITE, @intFromPtr(&c), 1, 0);
        return;
    }
    var buf: [20]u8 = undefined;
    var len: usize = 0;
    var v = n;
    while (v > 0) : (v /= 10) {
        buf[len] = @as(u8, @truncate(v % 10)) + '0';
        len += 1;
    }
    var i: usize = len;
    while (i > 0) {
        i -= 1;
        const c = buf[i];
        _ = lib.syscall(lib.SYS_SERIAL_WRITE, @intFromPtr(&c), 1, 0);
    }
}

// ---------------------------------------------------------------------------
// Syscall interface — all constants from lib.zig (which re-exports syscall_abi)
// ---------------------------------------------------------------------------

const SYS_REGISTER = lib.SYS_REGISTER;
const SYS_RECV = lib.SYS_RECV;
const SYS_FREE_PAGE = lib.SYS_FREE_PAGE;
const SYS_ALLOC_DMA = lib.SYS_ALLOC_DMA;
const SYS_SEND_PAGE = lib.SYS_SEND_PAGE;
const SYS_MAP_RECV = lib.SYS_MAP_RECV;
const SYS_YIELD = lib.SYS_YIELD;

const DIPC_RECV_VA: u64 = lib.DIPC_RECV_VA;
const DMA_BASE_VA: u64 = lib.DMA_BASE_VA;
const PAGE_SIZE: u64 = lib.PAGE_SIZE;
const DEFAULT_LINK_MTU: u16 = 1500;
const NETD_ENDPOINT: u64 = @backingInt(lib.ReservedEndpoint.netd);
const NETD_SERVICE_MASK: u32 = @as(u32, 1) << @as(u5, @intCast(@backingInt(lib.ServiceKind.netd)));

var g_wire_frame_buf: [PAGE_SIZE]u8 = @splat(0);
var g_icmp_frame_buf: [PAGE_SIZE]u8 = @splat(0);

// PCI config read via kernel syscall
fn pciRead(bus: u8, dev: u8, func: u8, off: u8, size: u8, token: u64) u64 {
    const addr = (@as(u64, bus) << 24) | (@as(u64, dev) << 16) | (@as(u64, func) << 8) | @as(u64, off);
    return lib.syscall(lib.SYS_PCI_READ_CONFIG, addr, (@as(u64, size) << 32), token);
}
fn pciWrite(bus: u8, dev: u8, func: u8, off: u8, size: u8, val: u32, token: u64) void {
    const addr = (@as(u64, bus) << 24) | (@as(u64, dev) << 16) | (@as(u64, func) << 8) | @as(u64, off);
    _ = lib.syscall(lib.SYS_PCI_WRITE_CONFIG, addr, (@as(u64, size) << 32) | val, token);
}

// ---------------------------------------------------------------------------
// Bootstrap descriptor (matches kernel's service_bootstrap.Descriptor)
// ---------------------------------------------------------------------------

const BootstrapDescriptor = lib.BootstrapDescriptor;

const USER_BOOTSTRAP_VADDR: usize = 0x0000_7FFF_FFFB_0000;

// ---------------------------------------------------------------------------
// Virtio-net legacy (PCI DID 0x1000) constants
// ---------------------------------------------------------------------------

// Legacy virtio PCI IO BAR register offsets
const VIRTIO_PCI_HOST_FEATURES: u16 = 0x00; // 4: device features (read-only to driver)
const VIRTIO_PCI_GUEST_FEATURES: u16 = 0x04; // 4: driver features (write)
const VIRTIO_PCI_QUEUE_ADDR: u16 = 0x08; // 4: queue address >> 12 (write)
const VIRTIO_PCI_QUEUE_SIZE: u16 = 0x0C; // 2: negotiated queue size (read)
const VIRTIO_PCI_QUEUE_SEL: u16 = 0x0E; // 2: queue select (write)
const VIRTIO_PCI_QUEUE_NOTIFY: u16 = 0x10; // 2: queue notify (write)
const VIRTIO_PCI_STATUS: u16 = 0x12; // 1: device status (write)
const VIRTIO_PCI_ISR: u16 = 0x13; // 1: ISR status (read, clear-on-read)
const VIRTIO_PCI_CONFIG: u16 = 0x14; // +: device config (MAC addr etc.)

const VIRTIO_NET_MAC_OFFSET: u16 = VIRTIO_PCI_CONFIG + 0; // 6 bytes

const STATUS_ACKNOWLEDGE: u8 = 1;
const STATUS_DRIVER: u8 = 2;
const STATUS_DRIVER_OK: u8 = 4;

// Virtqueue descriptor flags
const VIRTQ_DESC_F_NEXT: u16 = 1;
const VIRTQ_DESC_F_WRITE: u16 = 2;

// Virtio-net header (legacy, 10 bytes without num_buffers)
const VirtioNetHdr = extern struct {
    flags: u8 = 0,
    gso_type: u8 = 0,
    hdr_len: u16 = 0,
    gso_size: u16 = 0,
    csum_start: u16 = 0,
    csum_offset: u16 = 0,
};

const VIRTIO_NET_HDR_SIZE: usize = @sizeOf(VirtioNetHdr); // 10

// Virtqueue entry sizes for the legacy QEMU default queue size.
const QUEUE_SIZE: u16 = 256;
const VirtqDesc = extern struct {
    addr: u64,
    len: u32,
    flags: u16,
    next: u16,
};
const VirtqAvail = extern struct {
    flags: u16,
    idx: u16,
    ring: [QUEUE_SIZE]u16,
};
const VirtqUsedElem = extern struct { id: u32, len: u32 };
const VirtqUsed = extern struct {
    flags: u16,
    idx: u16,
    ring: [QUEUE_SIZE]VirtqUsedElem,
};

// DMA layout (window slots, contiguous per allocation: 16 pages):
// Slot 0-2: RX ring (3 pages for a 256-entry legacy split ring)
// Slot 3-5: TX ring
// Slot 6-7: RX frame buffers (2 pages = 8 × 1024-byte buffers)
// Slot 8:   TX frame buffer
// Slot 9:   TX DIPC routing scratch page
// Slot 10:  TX netd control outbox page
// Slot 11:  RX DIPC routing scratch page
// Slot 12:  RX netd control outbox page
// Slot 13-14: RX poller stack pages (stack top at slot 15)
const RX_DESC_VA: u64 = DMA_BASE_VA + 0 * PAGE_SIZE;
const RX_AVAIL_VA: u64 = DMA_BASE_VA + 0 * PAGE_SIZE + @sizeOf([QUEUE_SIZE]VirtqDesc);
const RX_USED_VA: u64 = DMA_BASE_VA + 2 * PAGE_SIZE;
const TX_DESC_VA: u64 = DMA_BASE_VA + 3 * PAGE_SIZE;
const TX_AVAIL_VA: u64 = DMA_BASE_VA + 3 * PAGE_SIZE + @sizeOf([QUEUE_SIZE]VirtqDesc);
const TX_USED_VA: u64 = DMA_BASE_VA + 5 * PAGE_SIZE;
const RXBUF_VA: u64 = DMA_BASE_VA + 6 * PAGE_SIZE;
const TXBUF_VA: u64 = DMA_BASE_VA + 8 * PAGE_SIZE;
const TX_DIPC_SCRATCH_VA: u64 = DMA_BASE_VA + 9 * PAGE_SIZE;
const TX_CONTROL_OUTBOX_VA: u64 = DMA_BASE_VA + 10 * PAGE_SIZE;
const RX_DIPC_SCRATCH_VA: u64 = DMA_BASE_VA + 11 * PAGE_SIZE;
const RX_CONTROL_OUTBOX_VA: u64 = DMA_BASE_VA + 12 * PAGE_SIZE;
const RX_BUF_SIZE: u32 = 1024; // per RX descriptor buffer
const NUM_RX_BUFS: u16 = 8; // pre-populated RX descriptors

// DIPC wire magic (must match kernel dipc.zig)
const DIPC_WIRE_MAGIC: u32 = lib.WireMagic;
const DIPC_WIRE_VERSION: u16 = lib.WireVersion;
const DIPC_HEADER_SIZE: usize = lib.DIPC_HEADER_SIZE;
const DIPC_UDP_PORT: u16 = 0x4450; // 'DP' – custom port for DIPC-over-UDP
const OVERLAY_UDP_PORT: u16 = 47890;
const OVERLAY_CLUSTER_ID: u64 = 1;
var g_overlay_psk: [32]u8 = @splat(0);
const OVERLAY_SEGMENT_DEFAULT: u64 = 1;
const IPV6_ALL_NODES_MULTICAST: [16]u8 = .{ 0xff, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

// State globals
const NicKind = enum { none, virtio_net, e1000 };
var g_nic_kind: NicKind = .none;
var g_io_base: u16 = 0;
var g_e1000_mmio_va: u64 = 0;
var g_e1000_rx_ring_phys: u64 = 0;
var g_e1000_tx_ring_phys: u64 = 0;
var g_e1000_rxbuf_phys: u64 = 0;
var g_e1000_rx_cur: usize = 0;
var g_e1000_tx_tail: usize = 0;
var g_our_mac: [6]u8 = @splat(0);
var g_our_ipv6: [16]u8 = @splat(0);
var g_rx_last_used: u16 = 0;
var g_tx_last_used: u16 = 0;
var g_tx_avail_idx: u16 = 0;
var g_rx_ring_phys: u64 = 0;
var g_tx_ring_phys: u64 = 0;
var g_rxbuf_phys: u64 = 0;
var g_txbuf_phys: u64 = 0;
var g_tx_dipc_scratch_phys: u64 = 0;
var g_tx_control_outbox_phys: u64 = 0;
var g_rx_dipc_scratch_phys: u64 = 0;
var g_rx_control_outbox_phys: u64 = 0;
var g_kernel_control_endpoint: u64 = 0;

var g_tx_lock: bool = false;
var g_tcp_lock: bool = false;
var g_overlay_lock: bool = false;
var g_switch_lock: bool = false;
var g_virtual_switch: virtual_switch.Switch = .{};

fn acquireSwitchLock() void {
    while (@atomicRmw(bool, &g_switch_lock, .Xchg, true, .seq_cst)) {
        lib.cpuRelax();
    }
}

fn releaseSwitchLock() void {
    @atomicStore(bool, &g_switch_lock, false, .seq_cst);
}

const OverlayPeerSlot = struct {
    used: bool = false,
    peer_ip: [16]u8 = @splat(0),
    peer_node_id: u32 = 0,
    session: net_overlay.OverlaySession = .{},
};
var g_overlay_peers: [PEER_TABLE_SIZE]OverlayPeerSlot = @splat(.{});
var g_flow_table: net_overlay.FlowTable = .{};
var g_fragment_guard: net_overlay.FragmentGuard = .{};
var g_policy_convergence: net_overlay.PolicyConvergenceTracker = .{};
var g_overlay_tx_wire: [2048]u8 = @splat(0);
var g_overlay_tx_eth: [2048]u8 = @splat(0);
var g_overlay_rx_plain: [2048]u8 = @splat(0);
var g_overlay_rx_deliver: [2048]u8 = @splat(0);
var g_overlay_tx_sent: u64 = 0;
var g_overlay_rx_verified: u64 = 0;
var g_overlay_rx_drops: u64 = 0;
var g_overlay_guest_encap: u64 = 0;
var g_overlay_guest_deliver: u64 = 0;

fn acquireOverlayLock() void {
    while (@atomicRmw(bool, &g_overlay_lock, .Xchg, true, .seq_cst)) {
        lib.cpuRelax();
    }
}

fn releaseOverlayLock() void {
    @atomicStore(bool, &g_overlay_lock, false, .seq_cst);
}

fn ensureOverlayPeerLocked(peer_ip: *const [16]u8) ?*OverlayPeerSlot {
    for (&g_overlay_peers) |*slot| {
        if (slot.used and ipv6Eq(&slot.peer_ip, peer_ip)) return slot;
    }
    for (&g_overlay_peers) |*slot| {
        if (!slot.used) {
            const local_id: u32 = @as(u32, g_our_ipv6[15]);
            const peer_id: u32 = @as(u32, peer_ip[15]);
            slot.* = .{
                .used = true,
                .peer_ip = peer_ip.*,
                .peer_node_id = peer_id,
                .session = net_overlay.OverlaySession.init(
                    &g_overlay_psk,
                    OVERLAY_CLUSTER_ID,
                    local_id,
                    peer_id,
                    1,
                    DEFAULT_LINK_MTU,
                ),
            };
            return slot;
        }
    }
    return null;
}

fn sendOverlayFrameToPeer(
    peer_ip: *const [16]u8,
    segment_id: u64,
    src_port_id: u32,
    attachment_gen: u64,
    policy_rev: u64,
    plaintext_frame: []const u8,
) bool {
    if (isLocalNode(peer_ip) or peer_ip[0] == 0xFF) return false;

    acquireOverlayLock();
    defer releaseOverlayLock();

    const slot = ensureOverlayPeerLocked(peer_ip) orelse return false;
    const wire_len = slot.session.encapsulate(.{
        .cluster_id = OVERLAY_CLUSTER_ID,
        .segment_id = segment_id,
        .src_node_id = @as(u32, g_our_ipv6[15]),
        .src_port_id = src_port_id,
        .attachment_gen = attachment_gen,
        .policy_revision = policy_rev,
    }, plaintext_frame, &g_overlay_tx_wire) catch return false;

    const frame_len = 14 + 40 + 8 + wire_len;
    if (frame_len > g_overlay_tx_eth.len) return false;
    const frame = &g_overlay_tx_eth;
    @memset(frame[0..frame_len], 0);

    var next_hop: [16]u8 = undefined;
    resolveNextHop(peer_ip, &next_hop);
    if (lookupNeighbor(&next_hop)) |resolved_mac| {
        @memcpy(frame[0..6], &resolved_mac);
    } else if (findPeer(peer_ip)) |peer_entry| {
        if (!isZeroMac(&peer_entry.mac)) {
            @memcpy(frame[0..6], &peer_entry.mac);
        } else {
            @memset(frame[0..6], 0xFF);
        }
    } else {
        @memset(frame[0..6], 0xFF);
    }

    @memcpy(frame[6..12], &g_our_mac);
    frame[12] = 0x86;
    frame[13] = 0xDD;
    frame[14] = 0x60;
    put_be16(frame[18..20], @as(u16, @intCast(8 + wire_len)));
    frame[20] = 0x11;
    frame[21] = 255;
    @memcpy(frame[22..38], &g_our_ipv6);
    @memcpy(frame[38..54], peer_ip);
    put_be16(frame[54..56], OVERLAY_UDP_PORT);
    put_be16(frame[56..58], OVERLAY_UDP_PORT);
    put_be16(frame[58..60], @as(u16, @intCast(8 + wire_len)));
    @memcpy(frame[62 .. 62 + wire_len], g_overlay_tx_wire[0..wire_len]);

    txFrame(frame[0..frame_len]);
    g_overlay_tx_sent += 1;
    if (g_overlay_tx_sent <= 8 or std.math.isPowerOfTwo(g_overlay_tx_sent)) {
        lib.serialWrite("netd: overlay AEAD frame transmitted to peer\n");
    }
    return true;
}

fn acquireTxLock() void {
    while (@atomicRmw(bool, &g_tx_lock, .Xchg, true, .seq_cst)) {
        lib.cpuRelax();
    }
}

fn releaseTxLock() void {
    @atomicStore(bool, &g_tx_lock, false, .seq_cst);
}

fn acquireTcpLock() void {
    while (@atomicRmw(bool, &g_tcp_lock, .Xchg, true, .seq_cst)) {
        lib.cpuRelax();
    }
}

fn releaseTcpLock() void {
    @atomicStore(bool, &g_tcp_lock, false, .seq_cst);
}

// IPv6 Neighbor Cache — maps IPv6 address → Ethernet MAC.
const NEIGHBOR_CACHE_SIZE: usize = 32;
const NeighborEntry = struct {
    valid: bool = false,
    ipv6: [16]u8 = @splat(0),
    mac: [6]u8 = @splat(0),
};
var g_neighbor_cache: [NEIGHBOR_CACHE_SIZE]NeighborEntry = @splat(.{});
var g_neighbor_evict: usize = 0; // round-robin eviction index

const PEER_TABLE_SIZE: usize = netd_proto.MAX_PEER_SNAPSHOT_ENTRIES;
const PeerEntry = struct {
    valid: bool = false,
    node_addr: [16]u8 = @splat(0),
    service_mask: u32 = 0,
    mtu: u16 = 0,
    flags: u16 = 0,
    mac: [6]u8 = @splat(0),
    next_hop: [16]u8 = @splat(0),
};

var g_peer_table: [PEER_TABLE_SIZE]PeerEntry = @splat(.{});
var g_peer_evict: usize = 0;

fn ipv6Eq(a: *const [16]u8, b: *const [16]u8) bool {
    for (0..16) |i| {
        if (a[i] != b[i]) return false;
    }
    return true;
}

fn isUnspecifiedIpv6(addr: *const [16]u8) bool {
    for (addr) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

fn isLoopbackIpv6(addr: *const [16]u8) bool {
    for (addr[0..15]) |byte| {
        if (byte != 0) return false;
    }
    return addr[15] == 1;
}

fn isLinkLocalIpv6(addr: *const [16]u8) bool {
    return addr[0] == 0xFE and (addr[1] & 0xC0) == 0x80;
}

fn isLocalNode(addr: *const [16]u8) bool {
    return ipv6Eq(addr, &g_our_ipv6) or isLoopbackIpv6(addr) or isUnspecifiedIpv6(addr);
}

fn isRemoteDipcSource(addr: *const [16]u8, local_node: *const [16]u8) bool {
    return !ipv6Eq(addr, local_node) and !isLoopbackIpv6(addr) and !isUnspecifiedIpv6(addr);
}

fn isRemoteDipcClaim(source: *const [16]u8, claimed: *const [16]u8, local_node: *const [16]u8) bool {
    return isRemoteDipcSource(source, local_node) and ipv6Eq(source, claimed);
}

fn isZeroMac(mac: *const [6]u8) bool {
    for (mac) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

fn findPeerMutable(node_addr: *const [16]u8) ?*PeerEntry {
    for (&g_peer_table) |*entry| {
        if (entry.valid and ipv6Eq(&entry.node_addr, node_addr)) return entry;
    }
    return null;
}

fn findPeer(node_addr: *const [16]u8) ?*const PeerEntry {
    for (&g_peer_table) |*entry| {
        if (entry.valid and ipv6Eq(&entry.node_addr, node_addr)) return entry;
    }
    return null;
}

fn ensurePeerMutable(node_addr: *const [16]u8) struct { entry: *PeerEntry, is_new: bool } {
    if (findPeerMutable(node_addr)) |existing| {
        return .{ .entry = existing, .is_new = false };
    }

    for (&g_peer_table) |*entry| {
        if (!entry.valid) {
            entry.* = .{ .valid = true };
            @memcpy(&entry.node_addr, node_addr);
            return .{ .entry = entry, .is_new = true };
        }
    }

    const slot = g_peer_evict % PEER_TABLE_SIZE;
    g_peer_evict += 1;
    g_peer_table[slot] = .{ .valid = true };
    @memcpy(&g_peer_table[slot].node_addr, node_addr);
    return .{ .entry = &g_peer_table[slot], .is_new = true };
}

fn localPeerFlags() u16 {
    var flags: u16 = netd_proto.PEER_FLAG_TRUSTED |
        netd_proto.PEER_FLAG_ROUTE_DIRECT |
        netd_proto.PEER_FLAG_HAS_NETD;
    if (isLinkLocalIpv6(&g_our_ipv6)) flags |= netd_proto.PEER_FLAG_LINK_LOCAL_ONLY;
    return flags;
}

var g_table_lock: bool = false;

fn acquireTableLock() void {
    while (@atomicRmw(bool, &g_table_lock, .Xchg, true, .seq_cst)) {
        lib.cpuRelax();
    }
}

fn releaseTableLock() void {
    @atomicStore(bool, &g_table_lock, false, .seq_cst);
}

fn learnObservedPeer(ipv6: *const [16]u8, mac: *const [6]u8) void {
    if (isLocalNode(ipv6) or ipv6[0] == 0xFF) return;
    acquireTableLock();
    defer releaseTableLock();

    const ensured = ensurePeerMutable(ipv6);
    const entry = ensured.entry;
    if (entry.mtu == 0) entry.mtu = DEFAULT_LINK_MTU;
    if (!isZeroMac(mac)) @memcpy(&entry.mac, mac);
    if (isUnspecifiedIpv6(&entry.next_hop)) @memcpy(&entry.next_hop, ipv6);
    entry.flags |= netd_proto.PEER_FLAG_ROUTE_DIRECT;
    if (isLinkLocalIpv6(ipv6)) entry.flags |= netd_proto.PEER_FLAG_LINK_LOCAL_ONLY;
}

fn applyPeerAnnouncement(payload: *align(1) const netd_proto.PeerAnnouncementPayload) bool {
    if (isLocalNode(&payload.node_addr) or payload.node_addr[0] == 0xFF) return false;
    acquireTableLock();
    defer releaseTableLock();

    const ensured = ensurePeerMutable(&payload.node_addr);
    const entry = ensured.entry;
    entry.service_mask = payload.service_mask;
    entry.mtu = if (payload.mtu != 0) payload.mtu else DEFAULT_LINK_MTU;
    // Strip untrusted PEER_FLAG_TRUSTED from remote announcements.
    entry.flags = (payload.flags & ~netd_proto.PEER_FLAG_TRUSTED) | netd_proto.PEER_FLAG_HAS_NETD;
    if (!isZeroMac(&payload.mac)) {
        @memcpy(&entry.mac, &payload.mac);
        learnNeighborUnlocked(&payload.node_addr, &payload.mac);
    }
    if (isUnspecifiedIpv6(&entry.next_hop)) @memcpy(&entry.next_hop, &payload.node_addr);
    return ensured.is_new;
}

fn applyRouteUpdate(payload: *align(1) const netd_proto.RouteUpdatePayload) void {
    if (payload.prefix_len != 128) return;

    if (payload.action == 0) {
        if (findPeerMutable(&payload.prefix)) |entry| {
            if (entry.service_mask == 0 and isZeroMac(&entry.mac)) {
                entry.* = .{};
            } else {
                @memset(entry.next_hop[0..], 0);
                entry.flags &= ~netd_proto.PEER_FLAG_ROUTE_DIRECT;
            }
        }
        return;
    }

    const ensured = ensurePeerMutable(&payload.prefix);
    const entry = ensured.entry;
    entry.mtu = if (entry.mtu != 0) entry.mtu else DEFAULT_LINK_MTU;
    if (isUnspecifiedIpv6(&payload.next_hop)) {
        @memcpy(&entry.next_hop, &payload.prefix);
        entry.flags |= netd_proto.PEER_FLAG_ROUTE_DIRECT;
    } else {
        @memcpy(&entry.next_hop, &payload.next_hop);
        if (ipv6Eq(&payload.next_hop, &payload.prefix)) {
            entry.flags |= netd_proto.PEER_FLAG_ROUTE_DIRECT;
        } else {
            entry.flags &= ~netd_proto.PEER_FLAG_ROUTE_DIRECT;
        }
    }
    if (isLinkLocalIpv6(&payload.prefix)) entry.flags |= netd_proto.PEER_FLAG_LINK_LOCAL_ONLY;
}

fn fillPeerSnapshot(reply: *netd_proto.PeerSnapshotReply) void {
    reply.count = 0;
    for (&g_peer_table) |*entry| {
        if (!entry.valid) continue;
        if (reply.count >= netd_proto.MAX_PEER_SNAPSHOT_ENTRIES) break;

        reply.entries[reply.count] = .{
            .node_addr = entry.node_addr,
            .service_mask = entry.service_mask,
            .mtu = entry.mtu,
            .flags = entry.flags,
            .mac = entry.mac,
        };
        reply.count += 1;
    }
}

fn resolveNextHop(dst_node: *const [16]u8, next_hop_out: *[16]u8) void {
    @memcpy(next_hop_out, dst_node);
    if (findPeer(dst_node)) |entry| {
        if (!isUnspecifiedIpv6(&entry.next_hop)) {
            @memcpy(next_hop_out, &entry.next_hop);
        }
    }
}

fn sendNetdMessageWithOutbox(
    outbox_va: u64,
    outbox_phys: u64,
    src_node: *const [16]u8,
    dst_node: *const [16]u8,
    dst_endpoint: u64,
    op: netd_proto.Op,
    payload: []const u8,
) bool {
    if (outbox_phys == 0) return false;

    const total_payload_len = @sizeOf(netd_proto.NetdHeader) + payload.len;
    if (lib.DIPC_HEADER_SIZE + total_payload_len > PAGE_SIZE) return false;

    const outbox: [*]u8 = lib.ptrFrom([*]u8, outbox_va);
    const header: *align(1) lib.PageHeader = @ptrFromInt(@intFromPtr(outbox));
    header.* = .{
        .magic = lib.WireMagic,
        .version = lib.WireVersion,
        .header_len = @as(u16, @intCast(lib.DIPC_HEADER_SIZE)),
        .payload_len = @as(u32, @intCast(total_payload_len)),
        .auth_tag = 0,
        .src = .{ .node = .{ .bytes = src_node.* }, .endpoint = NETD_ENDPOINT },
        .dst = .{ .node = .{ .bytes = dst_node.* }, .endpoint = dst_endpoint },
    };

    const msg_hdr: *align(1) netd_proto.NetdHeader = @ptrFromInt(@intFromPtr(outbox) + lib.DIPC_HEADER_SIZE);
    msg_hdr.* = .{ .op = op };

    if (payload.len != 0) {
        @memcpy(
            outbox[lib.DIPC_HEADER_SIZE + @sizeOf(netd_proto.NetdHeader) ..][0..payload.len],
            payload,
        );
    }

    return lib.syscall(SYS_SEND_PAGE, outbox_phys, 0, g_token) == 0;
}

// For umain (thread 0):
fn sendNetdMessageTx(dst_node: *const [16]u8, dst_endpoint: u64, op: netd_proto.Op, payload: []const u8) bool {
    return sendNetdMessageWithOutbox(TX_CONTROL_OUTBOX_VA, g_tx_control_outbox_phys, &g_our_ipv6, dst_node, dst_endpoint, op, payload);
}

fn sendLocalSwitchMessage(dst_node: *const [16]u8, dst_endpoint: u64, op: netd_proto.Op, payload: []const u8) bool {
    const loopback = lib.Ipv6Addr.loopback();
    return sendNetdMessageWithOutbox(TX_CONTROL_OUTBOX_VA, g_tx_control_outbox_phys, &loopback.bytes, dst_node, dst_endpoint, op, payload);
}

// For rxPollerLoop (thread 1):
fn sendNetdMessageRx(dst_node: *const [16]u8, dst_endpoint: u64, op: netd_proto.Op, payload: []const u8) bool {
    return sendNetdMessageWithOutbox(RX_CONTROL_OUTBOX_VA, g_rx_control_outbox_phys, &g_our_ipv6, dst_node, dst_endpoint, op, payload);
}

fn sendSelfPeerAnnouncement(dst_node: *const [16]u8) bool {
    const payload = netd_proto.PeerAnnouncementPayload{
        .node_addr = g_our_ipv6,
        .service_mask = NETD_SERVICE_MASK,
        .mtu = DEFAULT_LINK_MTU,
        .flags = localPeerFlags(),
        .mac = g_our_mac,
    };
    return sendNetdMessageTx(dst_node, NETD_ENDPOINT, .peer_announce, std.mem.asBytes(&payload));
}

fn sendNodeAddrReply(dst_node: *const [16]u8, dst_endpoint: u64) void {
    const reply = netd_proto.NodeAddrReply{ .addr = g_our_ipv6 };
    _ = sendNetdMessageTx(dst_node, dst_endpoint, .node_addr_reply, std.mem.asBytes(&reply));
}

fn sendPeerSnapshotReply(dst_node: *const [16]u8, dst_endpoint: u64) void {
    var reply = netd_proto.PeerSnapshotReply{ .count = 0 };
    fillPeerSnapshot(&reply);
    _ = sendNetdMessageTx(dst_node, dst_endpoint, .peer_snapshot_reply, std.mem.asBytes(&reply));
}

fn microvmIdFromTxEndpoint(endpoint: u64) ?u32 {
    if (endpoint < lib.MICROVM_GUEST_TX_ENDPOINT_BASE) return null;
    const vmid = endpoint - lib.MICROVM_GUEST_TX_ENDPOINT_BASE;
    if (vmid == 0 or vmid > std.math.maxInt(u32)) return null;
    return @intCast(vmid);
}

fn sendGuestFrameToMicrovmWithOutbox(vmid: u32, frame: []const u8, outbox_phys: u64, outbox_va: u64) void {
    if (outbox_phys == 0 or frame.len < 14 or frame.len > lib.MAX_VIRTIO_NET_FRAME_SIZE) return;

    var payload: [@sizeOf(lib.VirtioNetIngressPayload) + lib.MAX_VIRTIO_NET_FRAME_SIZE]u8 = undefined;
    const header: *align(1) lib.VirtioNetIngressPayload = @ptrCast(&payload);
    header.* = .{ .vmid = vmid, .frame_len = @intCast(frame.len) };
    @memcpy(payload[@sizeOf(lib.VirtioNetIngressPayload)..][0..frame.len], frame);

    const bs: *const BootstrapDescriptor = lib.ptrFrom(*const BootstrapDescriptor, USER_BOOTSTRAP_VADDR);
    lib.sendControl(
        bs,
        outbox_phys,
        outbox_va,
        g_token,
        .virtio_net_ingress,
        payload[0 .. @sizeOf(lib.VirtioNetIngressPayload) + frame.len],
    );
}

fn sendGuestFrameToMicrovm(vmid: u32, frame: []const u8) void {
    sendGuestFrameToMicrovmWithOutbox(vmid, frame, g_tx_control_outbox_phys, TX_CONTROL_OUTBOX_VA);
}

fn sendGuestFrameToMicrovmRx(vmid: u32, frame: []const u8) void {
    sendGuestFrameToMicrovmWithOutbox(vmid, frame, g_rx_control_outbox_phys, RX_CONTROL_OUTBOX_VA);
}

fn sendSwitchConfigAck(
    page_hdr: *align(1) const lib.PageHeader,
    request_op: netd_proto.Op,
    status: netd_proto.SwitchConfigStatus,
    vmid: u32,
    generation: u64,
    policy_revision: u64,
) void {
    const ack = netd_proto.SwitchConfigAckPayload{
        .request_op = request_op,
        .status = status,
        .vmid = vmid,
        .generation = generation,
        .policy_revision = policy_revision,
    };
    _ = sendLocalSwitchMessage(&page_hdr.src.node.bytes, page_hdr.src.endpoint, .switch_config_ack, std.mem.asBytes(&ack));
}

fn applySwitchPortAttach(
    switcher: *virtual_switch.Switch,
    request: *align(1) const netd_proto.SwitchPortAttachPayload,
) netd_proto.SwitchConfigAckPayload {
    const generation = switcher.attach(.{
        .id = request.vmid,
        .segment = request.segment,
        .mac = request.mac,
        .ipv4_addresses = request.ipv4_addresses,
        .ipv4_count = request.ipv4_count,
        .ipv6_addresses = request.ipv6_addresses,
        .ipv6_count = request.ipv6_count,
    });
    return .{
        .request_op = .switch_port_attach,
        .status = if (generation == null) .invalid else .ok,
        .vmid = request.vmid,
        .generation = generation orelse 0,
        .policy_revision = if (generation) |current| switcher.policyRevision(request.vmid, current) orelse 0 else 0,
    };
}

fn applySwitchBindings(
    switcher: *virtual_switch.Switch,
    request: *align(1) const netd_proto.SwitchBindingsReplacePayload,
) netd_proto.SwitchBindingsAckPayload {
    var ack = netd_proto.SwitchBindingsAckPayload{
        .request_id = request.request_id,
        .status = .ok,
        .vmid = request.vmid,
        .generation = request.generation,
        .policy_revision = 0,
    };
    ack.policy_revision = switcher.replaceBindings(request.vmid, request.generation, request.expected_revision, .{
        .ipv4_addresses = request.ipv4_addresses,
        .ipv4_count = request.ipv4_count,
        .ipv6_addresses = request.ipv6_addresses,
        .ipv6_count = request.ipv6_count,
    }) catch |err| {
        ack.status = switch (err) {
            error.InvalidBindings, error.AddressConflict => .invalid,
            error.Stale => .stale,
            error.RevisionExhausted => .no_capacity,
        };
        return ack;
    };
    return ack;
}

fn applySwitchRuleUpdate(
    switcher: *virtual_switch.Switch,
    request: *align(1) const netd_proto.SwitchRuleUpdatePayload,
) netd_proto.SwitchBindingsAckPayload {
    var ack = netd_proto.SwitchBindingsAckPayload{
        .request_id = request.request_id,
        .status = .ok,
        .vmid = request.vmid,
        .generation = request.generation,
        .policy_revision = 0,
    };
    const result: virtual_switch.RuleError!u64 = blk: {
        if (request._pad != 0 or request._reserved != 0) break :blk error.Invalid;
        if (request.action == netd_proto.SWITCH_RULE_CLEAR) {
            break :blk switcher.clearRules(request.vmid, request.generation, request.expected_revision);
        }
        const direction: virtual_switch.Direction = switch (request.action) {
            netd_proto.SWITCH_RULE_ADD_INGRESS => .ingress,
            netd_proto.SWITCH_RULE_ADD_EGRESS => .egress,
            else => break :blk error.Invalid,
        };
        const ip_version: virtual_switch.IpVersion = switch (request.ip_version) {
            4 => .ipv4,
            6 => .ipv6,
            else => break :blk error.Invalid,
        };
        break :blk switcher.addRule(request.vmid, request.generation, request.expected_revision, direction, .{
            .ip_version = ip_version,
            .protocol = request.protocol,
            .destination = request.destination,
            .destination_port_first = request.destination_port_first,
            .destination_port_last = request.destination_port_last,
        });
    };
    ack.policy_revision = result catch |err| {
        ack.status = switch (err) {
            error.Invalid, error.Duplicate => .invalid,
            error.Stale => .stale,
            error.Full, error.RevisionExhausted => .no_capacity,
        };
        return ack;
    };
    return ack;
}

fn handleSwitchConfig(
    page_hdr: *align(1) const lib.PageHeader,
    op: netd_proto.Op,
    payload_va: u64,
    payload_len: usize,
) void {
    if (!isLocalNode(&page_hdr.src.node.bytes) or
        page_hdr.src.endpoint != @backingInt(lib.ReservedEndpoint.configd))
    {
        sendSwitchConfigAck(page_hdr, op, .unauthorized, 0, 0, 0);
        return;
    }

    switch (op) {
        .switch_port_attach => {
            if (payload_len != @sizeOf(netd_proto.SwitchPortAttachPayload)) {
                sendSwitchConfigAck(page_hdr, op, .invalid, 0, 0, 0);
                return;
            }
            const request: *align(1) const netd_proto.SwitchPortAttachPayload = @ptrFromInt(payload_va);
            acquireSwitchLock();
            const ack = applySwitchPortAttach(&g_virtual_switch, request);
            releaseSwitchLock();
            if (ack.status == .ok) {
                acquireOverlayLock();
                _ = g_flow_table.revokeForAttachment(ack.vmid, ack.generation);
                g_policy_convergence.commitRevision(ack.policy_revision);
                _ = g_policy_convergence.updateAttachment(ack.vmid, @as(u32, g_our_ipv6[15]), ack.policy_revision, false, true, true) catch {};
                releaseOverlayLock();
            }
            sendSwitchConfigAck(
                page_hdr,
                op,
                ack.status,
                ack.vmid,
                ack.generation,
                ack.policy_revision,
            );
        },
        .switch_port_detach => {
            if (payload_len != @sizeOf(netd_proto.SwitchPortDetachPayload)) {
                sendSwitchConfigAck(page_hdr, op, .invalid, 0, 0, 0);
                return;
            }
            const request: *align(1) const netd_proto.SwitchPortDetachPayload = @ptrFromInt(payload_va);
            acquireSwitchLock();
            const detached = g_virtual_switch.detach(request.vmid, request.generation);
            if (detached) g_nat44.revokeVm(request.vmid);
            releaseSwitchLock();
            if (detached) {
                acquireOverlayLock();
                _ = g_flow_table.revokeForAttachment(request.vmid, 0);
                releaseOverlayLock();
            }
            sendSwitchConfigAck(
                page_hdr,
                op,
                if (detached) .ok else .stale,
                request.vmid,
                request.generation,
                0,
            );
        },
        .switch_bindings_replace => {
            if (payload_len != @sizeOf(netd_proto.SwitchBindingsReplacePayload)) {
                sendSwitchConfigAck(page_hdr, op, .invalid, 0, 0, 0);
                return;
            }
            const request: *align(1) const netd_proto.SwitchBindingsReplacePayload = @ptrFromInt(payload_va);
            acquireSwitchLock();
            const ack = applySwitchBindings(&g_virtual_switch, request);
            releaseSwitchLock();
            if (ack.status == .ok) {
                acquireOverlayLock();
                _ = g_flow_table.revokePortFlows(ack.vmid);
                g_policy_convergence.commitRevision(ack.policy_revision);
                _ = g_policy_convergence.updateAttachment(ack.vmid, @as(u32, g_our_ipv6[15]), ack.policy_revision, false, true, true) catch {};
                releaseOverlayLock();
            }
            _ = sendLocalSwitchMessage(&page_hdr.src.node.bytes, page_hdr.src.endpoint, .switch_bindings_ack, std.mem.asBytes(&ack));
        },
        .switch_rule_update => {
            if (payload_len != @sizeOf(netd_proto.SwitchRuleUpdatePayload)) {
                sendSwitchConfigAck(page_hdr, op, .invalid, 0, 0, 0);
                return;
            }
            const request: *align(1) const netd_proto.SwitchRuleUpdatePayload = @ptrFromInt(payload_va);
            acquireSwitchLock();
            const ack = applySwitchRuleUpdate(&g_virtual_switch, request);
            releaseSwitchLock();
            if (ack.status == .ok) {
                acquireOverlayLock();
                _ = g_flow_table.revokePortFlows(ack.vmid);
                g_policy_convergence.commitRevision(ack.policy_revision);
                _ = g_policy_convergence.updateAttachment(ack.vmid, @as(u32, g_our_ipv6[15]), ack.policy_revision, false, true, true) catch {};
                releaseOverlayLock();
            }
            _ = sendLocalSwitchMessage(&page_hdr.src.node.bytes, page_hdr.src.endpoint, .switch_rule_ack, std.mem.asBytes(&ack));
            lib.serialWrite(if (ack.status == .ok) "netd: vswitch rule updated\n" else "netd: vswitch rule rejected\n");
        },
        .switch_policy_replace => {
            if (payload_len != @sizeOf(netd_proto.SwitchPolicyReplacePayload)) {
                sendSwitchConfigAck(page_hdr, op, .invalid, 0, 0, 0);
                return;
            }
            const request: *align(1) const netd_proto.SwitchPolicyReplacePayload = @ptrFromInt(payload_va);
            if (request.ingress_count > request.ingress.len or request.egress_count > request.egress.len) {
                sendSwitchConfigAck(page_hdr, op, .invalid, request.vmid, request.generation, 0);
                return;
            }

            var policy: virtual_switch.Policy = .{};
            policy.ingress_count = request.ingress_count;
            policy.egress_count = request.egress_count;
            for (request.ingress[0..request.ingress_count], 0..) |rule, index| {
                const ip_version: virtual_switch.IpVersion = switch (rule.ip_version) {
                    4 => .ipv4,
                    6 => .ipv6,
                    else => {
                        sendSwitchConfigAck(page_hdr, op, .invalid, request.vmid, request.generation, 0);
                        return;
                    },
                };
                policy.ingress[index] = .{
                    .ip_version = ip_version,
                    .protocol = rule.protocol,
                    .destination = rule.destination,
                    .destination_port_first = rule.destination_port_first,
                    .destination_port_last = rule.destination_port_last,
                };
            }
            for (request.egress[0..request.egress_count], 0..) |rule, index| {
                const ip_version: virtual_switch.IpVersion = switch (rule.ip_version) {
                    4 => .ipv4,
                    6 => .ipv6,
                    else => {
                        sendSwitchConfigAck(page_hdr, op, .invalid, request.vmid, request.generation, 0);
                        return;
                    },
                };
                policy.egress[index] = .{
                    .ip_version = ip_version,
                    .protocol = rule.protocol,
                    .destination = rule.destination,
                    .destination_port_first = rule.destination_port_first,
                    .destination_port_last = rule.destination_port_last,
                };
            }

            acquireSwitchLock();
            const revision = g_virtual_switch.replacePolicy(
                request.vmid,
                request.generation,
                request.expected_revision,
                policy,
            );
            releaseSwitchLock();
            if (revision) |rev| {
                acquireOverlayLock();
                _ = g_flow_table.revokePortFlows(request.vmid);
                g_policy_convergence.commitRevision(rev);
                _ = g_policy_convergence.updateAttachment(request.vmid, @as(u32, g_our_ipv6[15]), rev, false, true, true) catch {};
                releaseOverlayLock();
            }
            sendSwitchConfigAck(
                page_hdr,
                op,
                if (revision == null) .stale else .ok,
                request.vmid,
                request.generation,
                revision orelse 0,
            );
        },
        else => {},
    }
}

var g_vswitch_log_counts: [virtual_switch.DROP_REASON_COUNT + 2]u32 = @splat(0);
var g_nat44: virtual_switch.Nat44Table = .{};
var g_nat44_ticks: u64 = 0;
const GATEWAY_MAC: [6]u8 = .{ 0x52, 0x55, 0x0A, 0x00, 0x02, 0x02 };

/// Bounded switch audit trail: the first 16 events of each kind, then only
/// power-of-two occurrences, so a noisy guest cannot flood the console.
fn vswitchShouldLog(slot: usize) bool {
    const count = g_vswitch_log_counts[slot] +| 1;
    g_vswitch_log_counts[slot] = count;
    return count <= 16 or std.math.isPowerOfTwo(count);
}

fn handleGuestFrame(page_hdr: *align(1) const lib.PageHeader, frame: []const u8) void {
    const vmid = microvmIdFromTxEndpoint(page_hdr.src.endpoint) orelse return;
    var bootstrap_reply: [512]u8 = undefined;
    acquireSwitchLock();
    const generation = g_virtual_switch.currentGeneration(vmid) orelse {
        releaseSwitchLock();
        return;
    };
    const maybe_reply_len = g_virtual_switch.tryBuildDhcpv4Reply(vmid, generation, frame, &bootstrap_reply) orelse
        g_virtual_switch.tryBuildSlaacRaReply(vmid, generation, frame, &bootstrap_reply) orelse
        g_virtual_switch.tryBuildGatewayArpReply(vmid, generation, frame, &bootstrap_reply) orelse
        g_virtual_switch.tryBuildGatewayNdpNaReply(vmid, generation, frame, &bootstrap_reply) orelse
        g_virtual_switch.tryBuildDnsReply(vmid, generation, frame, &bootstrap_reply);
    if (maybe_reply_len) |reply_len| {
        releaseSwitchLock();
        sendGuestFrameToMicrovm(vmid, bootstrap_reply[0..reply_len]);
        return;
    }
    const decision = g_virtual_switch.decideCounted(vmid, generation, frame);
    var egress_allow: ?virtual_switch.OverlayEgressAllow = null;
    if (decision.count == 0 and decision.drop_reason == .no_eligible_destination) {
        switch (g_virtual_switch.validateEgressForOverlay(vmid, generation, frame)) {
            .allow => |allow| egress_allow = allow,
            .deny => {},
        }
    }
    const drop_total = g_virtual_switch.counters.drops[@intFromEnum(decision.drop_reason)];
    releaseSwitchLock();

    var line: [112]u8 = undefined;
    if (decision.count == 0) {
        if (egress_allow) |allow| {
            var frag_ok = false;
            acquireOverlayLock();
            if (g_fragment_guard.inspectFrame(frame) == .allow) {
                frag_ok = true;
                if (!allow.is_bootstrap) {
                    if (net_overlay.extractFlowKey(frame)) |fkey| {
                        g_flow_table.insertFlow(fkey, vmid, generation, 0, 0, allow.policy_revision) catch {};
                    }
                }
            }
            releaseOverlayLock();
            if (frag_ok) {
                var forwarded_remote = false;
                for (&g_peer_table) |*peer| {
                    if (!peer.valid or isLocalNode(&peer.node_addr)) continue;
                    if (sendOverlayFrameToPeer(&peer.node_addr, allow.segment, vmid, generation, allow.policy_revision, frame)) {
                        forwarded_remote = true;
                    }
                }
                if (forwarded_remote) {
                    g_overlay_guest_encap += 1;
                    if (g_overlay_guest_encap <= 8 or std.math.isPowerOfTwo(g_overlay_guest_encap)) {
                        lib.serialWrite("netd: guest frame encapsulated onto cross-node overlay\n");
                    }
                    return;
                }
            }
            // Policy-authorized IPv4 UDP/TCP egress with no local/overlay destination -> NAT44 external uplink
            if (!allow.is_bootstrap and allow.ip_version == 4 and (allow.protocol == 6 or allow.protocol == 17) and frame.len <= 1514) {
                var nat_buf: [1514]u8 = undefined;
                acquireSwitchLock();
                g_nat44_ticks +%= 1;
                const maybe_nat_len = g_nat44.translateEgress(&g_virtual_switch, vmid, generation, g_our_mac, OUR_IPV4, GATEWAY_MAC, frame, &nat_buf, g_nat44_ticks);
                releaseSwitchLock();
                if (maybe_nat_len) |nat_len| {
                    txFrame(nat_buf[0..nat_len]);
                    return;
                }
            }
        }
        const reason = @intFromEnum(decision.drop_reason);
        if (vswitchShouldLog(reason)) {
            const text = std.fmt.bufPrint(&line, "netd: vswitch drop vm{d} {s} total={d}\n", .{
                vmid, @tagName(decision.drop_reason), drop_total,
            }) catch return;
            lib.serialWrite(text);
        }
        return;
    }
    const bootstrap = frame.len >= 14 and (std.mem.readInt(u16, frame[12..14], .big) == 0x0806 or
        (std.mem.readInt(u16, frame[12..14], .big) == 0x86DD and frame.len > 54 and frame[20] == 58 and frame[54] >= 135 and frame[54] <= 136));
    const slot = virtual_switch.DROP_REASON_COUNT + @as(usize, if (bootstrap) 1 else 0);
    for (decision.deliveries[0..decision.count]) |delivery| {
        if (vswitchShouldLog(slot)) {
            const text = std.fmt.bufPrint(&line, "netd: vswitch {s} vm{d} -> vm{d} len={d}\n", .{
                if (bootstrap) "bootstrap" else "forward", vmid, delivery.port_id, frame.len,
            }) catch return;
            lib.serialWrite(text);
        }
        sendGuestFrameToMicrovm(delivery.port_id, frame);
    }
}

fn lookupNeighbor(ipv6: *const [16]u8) ?[6]u8 {
    for (&g_neighbor_cache) |*e| {
        if (!e.valid) continue;
        var match = true;
        for (0..16) |i| if (e.ipv6[i] != ipv6[i]) {
            match = false;
            break;
        };
        if (match) return e.mac;
    }
    return null;
}

fn learnNeighbor(ipv6: *const [16]u8, mac: *const [6]u8) void {
    acquireTableLock();
    defer releaseTableLock();
    learnNeighborUnlocked(ipv6, mac);
}

fn learnNeighborUnlocked(ipv6: *const [16]u8, mac: *const [6]u8) void {
    // Skip link-local multicast and unspecified
    if (ipv6[0] == 0xff) return;
    // Update existing entry
    for (&g_neighbor_cache) |*e| {
        if (!e.valid) continue;
        var match = true;
        for (0..16) |i| if (e.ipv6[i] != ipv6[i]) {
            match = false;
            break;
        };
        if (match) {
            @memcpy(&e.mac, mac);
            return;
        }
    }
    // Find empty slot
    for (&g_neighbor_cache) |*e| {
        if (!e.valid) {
            e.valid = true;
            @memcpy(&e.ipv6, ipv6);
            @memcpy(&e.mac, mac);
            return;
        }
    }
    // Round-robin eviction
    const slot = g_neighbor_evict % NEIGHBOR_CACHE_SIZE;
    g_neighbor_evict += 1;
    g_neighbor_cache[slot].valid = true;
    @memcpy(&g_neighbor_cache[slot].ipv6, ipv6);
    @memcpy(&g_neighbor_cache[slot].mac, mac);
}

fn isAllNodesMulticast(addr: *const [16]u8) bool {
    for (IPV6_ALL_NODES_MULTICAST, 0..) |byte, index| {
        if (addr[index] != byte) return false;
    }
    return true;
}

fn sendDipcPageToWire(dst_node: *const [16]u8, dipc_page: []const u8) void {
    if (dipc_page.len > 1400) return;

    const frame_len = 14 + 40 + 8 + dipc_page.len;
    const frame = &g_wire_frame_buf;
    @memset(frame[0..frame_len], 0);

    if (dst_node[0] == 0xFF) {
        frame[0] = 0x33;
        frame[1] = 0x33;
        frame[2] = dst_node[12];
        frame[3] = dst_node[13];
        frame[4] = dst_node[14];
        frame[5] = dst_node[15];
    } else {
        var next_hop: [16]u8 = undefined;
        resolveNextHop(dst_node, &next_hop);
        if (lookupNeighbor(&next_hop)) |resolved_mac| {
            @memcpy(frame[0..6], &resolved_mac);
        } else {
            @memset(frame[0..6], 0xFF);
            sendNeighborSolicitation(&next_hop);
        }
    }
    @memcpy(frame[6..12], &g_our_mac);
    frame[12] = 0x86;
    frame[13] = 0xDD;
    frame[14] = 0x60;
    put_be16(frame[18..20], @as(u16, @intCast(8 + dipc_page.len)));
    frame[20] = 0x11;
    frame[21] = 255;
    @memcpy(frame[22..38], &g_our_ipv6);
    @memcpy(frame[38..54], dst_node);
    put_be16(frame[54..56], DIPC_UDP_PORT);
    put_be16(frame[56..58], DIPC_UDP_PORT);
    put_be16(frame[58..60], @as(u16, @intCast(8 + dipc_page.len)));
    @memcpy(frame[62 .. 62 + dipc_page.len], dipc_page);
    if (dipc_page.len >= lib.DIPC_HEADER_SIZE) {
        const out_hdr: *align(1) lib.PageHeader = @ptrCast(&frame[62]);
        if (isLoopbackIpv6(&out_hdr.src.node.bytes) or isUnspecifiedIpv6(&out_hdr.src.node.bytes)) {
            @memcpy(&out_hdr.src.node.bytes, &g_our_ipv6);
        }
    }
    txFrame(frame[0..frame_len]);
}

fn handleLocalNetdMessage(page_hdr: *align(1) const lib.PageHeader, recv_va: u64) void {
    const total_payload_len = @as(usize, page_hdr.payload_len);
    const payload_ptr = recv_va + lib.DIPC_HEADER_SIZE;

    if (microvmIdFromTxEndpoint(page_hdr.src.endpoint) != null) {
        const frame: [*]const u8 = @ptrFromInt(payload_ptr);
        handleGuestFrame(page_hdr, frame[0..total_payload_len]);
        return;
    }

    if (total_payload_len < @sizeOf(netd_proto.NetdHeader)) return;
    const msg_hdr: *align(1) const netd_proto.NetdHeader = @ptrFromInt(payload_ptr);
    if (msg_hdr.magic != netd_proto.MAGIC or msg_hdr.version != netd_proto.VERSION) return;

    const msg_payload_len = total_payload_len - @sizeOf(netd_proto.NetdHeader);
    const msg_payload_va = payload_ptr + @sizeOf(netd_proto.NetdHeader);

    switch (msg_hdr.op) {
        .transmit => {
            // Raw NIC transmission bypasses the host-assigned vSwitch policy.
        },
        .get_node_addr => sendNodeAddrReply(&page_hdr.src.node.bytes, page_hdr.src.endpoint),
        .route_update => {
            if (msg_payload_len != @sizeOf(netd_proto.RouteUpdatePayload)) return;
            const payload: *align(1) const netd_proto.RouteUpdatePayload = @ptrFromInt(msg_payload_va);
            applyRouteUpdate(payload);
        },
        .forward_dipc => {
            if (msg_payload_len < @sizeOf(netd_proto.ForwardPayload)) return;
            const payload: *align(1) const netd_proto.ForwardPayload = @ptrFromInt(msg_payload_va);
            const page_len = @as(usize, payload.page_len);
            const page_offset = msg_payload_va + @sizeOf(netd_proto.ForwardPayload);
            const available = msg_payload_len - @sizeOf(netd_proto.ForwardPayload);
            if (page_len > available) return;
            const dipc_page: [*]const u8 = @ptrFromInt(page_offset);
            sendDipcPageToWire(&payload.dst_node, dipc_page[0..page_len]);
        },
        .peer_announce => {
            if (msg_payload_len != @sizeOf(netd_proto.PeerAnnouncementPayload)) return;
            const payload: *align(1) const netd_proto.PeerAnnouncementPayload = @ptrFromInt(msg_payload_va);
            const is_new = applyPeerAnnouncement(payload);
            if (is_new and !isLocalNode(&payload.node_addr)) {
                _ = sendSelfPeerAnnouncement(&payload.node_addr);
            }
        },
        .peer_snapshot_request => {
            sendPeerSnapshotReply(&page_hdr.src.node.bytes, page_hdr.src.endpoint);
        },
        .node_addr_reply, .peer_snapshot_reply => {},
        .tcp_listen => {
            if (msg_payload_len >= 2) {
                const port = std.mem.readInt(u16, @as(*const [2]u8, @ptrCast(@alignCast(@as([*]const u8, @ptrFromInt(msg_payload_va))[0..2]))), .native);
                handleTcpListen(page_hdr, port);
            }
        },
        .tcp_listen_ack => {},
        .tcp_connect => {
            handleTcpConnect(page_hdr, msg_payload_va, msg_payload_len);
        },
        .tcp_connect_ack => {},
        .tcp_send => {
            handleTcpSend(page_hdr, msg_payload_va, msg_payload_len);
        },
        .tcp_recv => {},
        .tcp_close => {
            handleTcpClose(page_hdr, msg_payload_va, msg_payload_len);
        },
        .tcp_closed => {},
        .tcp_status => {
            handleTcpStatus(page_hdr, msg_payload_va, msg_payload_len);
        },
        .tcp_status_reply => {},
        .switch_port_attach, .switch_port_detach, .switch_policy_replace, .switch_bindings_replace => {
            handleSwitchConfig(page_hdr, msg_hdr.op, msg_payload_va, msg_payload_len);
        },
        .switch_rule_update => handleSwitchConfig(page_hdr, msg_hdr.op, msg_payload_va, msg_payload_len),
        .switch_config_ack, .switch_bindings_ack, .switch_rule_ack => {},
        .overlay_encap_tx => {
            lib.serialWrite("netd: overlay_encap_tx validated\n");
        },
        .overlay_decap_rx => {
            lib.serialWrite("netd: overlay_decap_rx validated\n");
        },
        .overlay_rekey => {
            acquireOverlayLock();
            for (&g_overlay_peers) |*slot| {
                if (!slot.used) continue;
                slot.session.rekey(
                    &g_overlay_psk,
                    OVERLAY_CLUSTER_ID,
                    @as(u32, g_our_ipv6[15]),
                    slot.peer_node_id,
                );
            }
            releaseOverlayLock();
            lib.serialWrite("netd: overlay_rekey epoch rotated\n");
        },
        .overlay_set_session_keys => {
            if (msg_payload_len < @sizeOf(netd_proto.OverlaySessionKeysPayload)) return;
            const req: *align(1) const netd_proto.OverlaySessionKeysPayload = @ptrFromInt(msg_payload_va);
            acquireOverlayLock();
            if (ensureOverlayPeerLocked(&req.peer_ip)) |slot| {
                slot.session = net_overlay.OverlaySession.initWithKeys(
                    req.tx_key,
                    req.rx_key,
                    req.session_epoch,
                    DEFAULT_LINK_MTU,
                );
            }
            releaseOverlayLock();
            lib.serialWrite("netd: installed X25519 forward-secret overlay keys\n");
        },
    }
}

// ---------------------------------------------------------------------------
// Virtio ring helpers
// ---------------------------------------------------------------------------

fn rxDesc() [*]VirtqDesc {
    return @ptrFromInt(RX_DESC_VA);
}
fn rxAvail() *VirtqAvail {
    return @ptrFromInt(RX_AVAIL_VA);
}
fn rxUsed() *const VirtqUsed {
    return @ptrFromInt(RX_USED_VA);
}
fn txDesc() [*]VirtqDesc {
    return @ptrFromInt(TX_DESC_VA);
}
fn txAvail() *VirtqAvail {
    return @ptrFromInt(TX_AVAIL_VA);
}
fn txUsed() *const VirtqUsed {
    return @ptrFromInt(TX_USED_VA);
}

// Fill the first NUM_RX_BUFS descriptors and add them to the avail ring.
fn fillRxQueue() void {
    const desc = rxDesc();
    const avail = rxAvail();
    var i: u16 = 0;
    while (i < NUM_RX_BUFS) : (i += 1) {
        desc[i] = VirtqDesc{
            .addr = g_rxbuf_phys + @as(u64, i) * RX_BUF_SIZE,
            .len = RX_BUF_SIZE,
            .flags = VIRTQ_DESC_F_WRITE,
            .next = 0,
        };
        avail.ring[i] = i;
    }
    avail.idx = NUM_RX_BUFS;
    // Notify queue 0 so the device picks them up.
    outw(g_io_base + VIRTIO_PCI_QUEUE_NOTIFY, 0);
}

// Replenish a used RX descriptor back into the avail ring.
fn replenishRx(desc_idx: u16) void {
    const avail = rxAvail();
    // Descriptor buffer address/len are unchanged; just re-add.
    avail.ring[avail.idx % QUEUE_SIZE] = desc_idx;
    avail.idx +%= 1;
    outw(g_io_base + VIRTIO_PCI_QUEUE_NOTIFY, 0);
}

// Transmit a raw ethernet frame (no virtio-net header wrap needed for legacy
// DMA-direct; the header is prepended here).
const E1000_NUM_RX: usize = 8;
const E1000_NUM_TX: usize = 8;
const E1000_RX_DESC_VA: u64 = DMA_BASE_VA + 0 * PAGE_SIZE;
const E1000_TX_DESC_VA: u64 = DMA_BASE_VA + 1 * PAGE_SIZE;
const E1000_RXBUF_VA: u64 = DMA_BASE_VA + 2 * PAGE_SIZE;

const E1000RxDesc = extern struct {
    addr: u64,
    length: u16,
    csum: u16,
    status: u8,
    errors: u8,
    special: u16,
};
const E1000TxDesc = extern struct {
    addr: u64,
    length: u16,
    cso: u8,
    cmd: u8,
    status: u8,
    css: u8,
    special: u16,
};

fn isIntelE1000Device(vid: u16, did: u16) bool {
    if (vid != 0x8086) return false;
    return switch (did) {
        0x100E, 0x100F, 0x10D3, 0x10EA, 0x153A, 0x15B7 => true,
        else => false,
    };
}

fn e1000RegW(off: u32, val: u32) void {
    @as(*volatile u32, @ptrFromInt(g_e1000_mmio_va + off)).* = val;
}

fn e1000RegR(off: u32) u32 {
    return @as(*volatile u32, @ptrFromInt(g_e1000_mmio_va + off)).*;
}

fn e1000ReadEeprom(word_addr: u8) ?u16 {
    e1000RegW(0x0014, (@as(u32, word_addr) << 8) | 1);
    var t: u32 = 100_000;
    while (t > 0) : (t -= 1) {
        const v = e1000RegR(0x0014);
        if ((v & (1 << 4)) != 0) return @truncate(v >> 16);
        lib.cpuRelax();
    }
    return null;
}

var g_e1000_tx_issued: bool = false;

fn e1000TxFrame(frame: []const u8) void {
    if (frame.len == 0 or frame.len > 1514 or g_e1000_mmio_va == 0) return;
    acquireTxLock();
    defer releaseTxLock();

    const descs: [*]volatile E1000TxDesc = lib.ptrFrom([*]volatile E1000TxDesc, E1000_TX_DESC_VA);
    const idx = g_e1000_tx_tail;
    // Wait for the PREVIOUS descriptor's DD bit before reusing the shared TXBUF_VA,
    // so we never overwrite a frame that the NIC is still DMA-reading.
    if (g_e1000_tx_issued) {
        const prev_idx = (idx + E1000_NUM_TX - 1) % E1000_NUM_TX;
        var prev_spin: u32 = 200_000;
        while ((descs[prev_idx].status & 0x01) == 0 and prev_spin > 0) : (prev_spin -= 1) {
            lib.cpuRelax();
        }
        if ((descs[prev_idx].status & 0x01) == 0) return;
    }
    var spin: u32 = 100_000;
    while ((descs[idx].status & 0x01) == 0 and spin > 0) : (spin -= 1) {
        lib.cpuRelax();
    }

    @memcpy(lib.ptrFrom([*]u8, TXBUF_VA)[0..frame.len], frame);
    descs[idx] = .{
        .addr = g_txbuf_phys,
        .length = @intCast(frame.len),
        .cso = 0,
        .cmd = 0x0B, // EOP | IFCS | RS
        .status = 0,
        .css = 0,
        .special = 0,
    };
    if (comptime @import("builtin").cpu.arch == .x86_64) {
        asm volatile ("sfence" ::: .{ .memory = true });
    } else if (comptime @import("builtin").cpu.arch == .aarch64) {
        asm volatile ("dmb ishst" ::: .{ .memory = true });
    }
    g_e1000_tx_tail = (idx + 1) % E1000_NUM_TX;
    g_e1000_tx_issued = true;
    e1000RegW(0x3818, @intCast(g_e1000_tx_tail)); // TDT
}

fn e1000PollRx(token: u64) void {
    if (g_e1000_mmio_va == 0) return;
    const descs: [*]volatile E1000RxDesc = lib.ptrFrom([*]volatile E1000RxDesc, E1000_RX_DESC_VA);
    while (true) {
        const cur = g_e1000_rx_cur;
        const st = descs[cur].status;
        if ((st & 0x01) == 0) break; // DD bit not set
        const pkt_len = descs[cur].length;
        if ((st & 0x02) != 0 and pkt_len >= 14 and pkt_len <= 2048) {
            handleFrame(E1000_RXBUF_VA + @as(u64, cur) * 2048, pkt_len, token);
        }
        descs[cur].status = 0;
        descs[cur].errors = 0;
        descs[cur].length = 0;
        e1000RegW(0x2818, @intCast(cur)); // RDT
        g_e1000_rx_cur = (cur + 1) % E1000_NUM_RX;
    }
}

fn txFrame(frame: []const u8) void {
    if (g_nic_kind == .e1000) {
        e1000TxFrame(frame);
        return;
    }
    if (g_nic_kind != .virtio_net) return;
    acquireTxLock();
    defer releaseTxLock();

    // Ensure previous TX is done (single-descriptor TX, wait for it).
    var spin: u32 = 1_000_000;
    const used = txUsed();
    const used_idx_ptr: *const volatile u16 = &used.idx;
    const avail = txAvail();
    while (avail.idx != g_tx_last_used and used_idx_ptr.* == g_tx_last_used and spin > 0) : (spin -= 1) {
        lib.cpuRelax();
    }
    if (used_idx_ptr.* != g_tx_last_used) g_tx_last_used = used_idx_ptr.*;

    // Write virtio-net header + frame into TX buffer VA.
    const hdr: *VirtioNetHdr = lib.ptrFrom(*VirtioNetHdr, TXBUF_VA);
    hdr.* = VirtioNetHdr{};
    const total = VIRTIO_NET_HDR_SIZE + frame.len;
    if (total > PAGE_SIZE) return; // frame too large
    @memcpy(lib.ptrFrom([*]u8, TXBUF_VA + VIRTIO_NET_HDR_SIZE)[0..frame.len], frame);

    // Descriptor 0 of TX ring.
    txDesc()[0] = VirtqDesc{
        .addr = g_txbuf_phys,
        .len = @as(u32, @intCast(total)),
        .flags = 0,
        .next = 0,
    };
    avail.ring[avail.idx % QUEUE_SIZE] = 0;
    if (comptime @import("builtin").cpu.arch == .x86_64) {
        asm volatile ("sfence" ::: .{ .memory = true });
    } else if (comptime @import("builtin").cpu.arch == .aarch64) {
        asm volatile ("dmb ishst" ::: .{ .memory = true });
    }
    avail.idx +%= 1;
    g_tx_avail_idx = avail.idx;
    outw(g_io_base + VIRTIO_PCI_QUEUE_NOTIFY, 1);
}

// ---------------------------------------------------------------------------
// IPv6 / ICMPv6 helpers
// ---------------------------------------------------------------------------

fn be16(b: []const u8) u16 {
    return (@as(u16, b[0]) << 8) | b[1];
}
fn be32(b: []const u8) u32 {
    return (@as(u32, b[0]) << 24) | (@as(u32, b[1]) << 16) | (@as(u32, b[2]) << 8) | b[3];
}
fn put_be16(b: []u8, v: u16) void {
    b[0] = @as(u8, @truncate(v >> 8));
    b[1] = @as(u8, @truncate(v));
}
fn put_be32(b: []u8, v: u32) void {
    b[0] = @as(u8, @truncate(v >> 24));
    b[1] = @as(u8, @truncate(v >> 16));
    b[2] = @as(u8, @truncate(v >> 8));
    b[3] = @as(u8, @truncate(v));
}

// Compute ICMPv6 checksum over pseudo-header + ICMPv6 data.
fn icmpv6Checksum(src_ip: *const [16]u8, dst_ip: *const [16]u8, icmp_data: []const u8) u16 {
    var sum: u32 = 0;
    // Pseudo-header: src(16) + dst(16) + upper-layer length(4) + next-header(4, =58)
    var i: usize = 0;
    while (i < 16) : (i += 2) {
        sum += (@as(u32, src_ip[i]) << 8) | src_ip[i + 1];
        sum += (@as(u32, dst_ip[i]) << 8) | dst_ip[i + 1];
    }
    sum += @as(u32, @intCast(icmp_data.len));
    sum += 0x003A; // next header = 58
    // ICMPv6 data
    i = 0;
    while (i + 1 < icmp_data.len) : (i += 2) {
        sum += (@as(u32, icmp_data[i]) << 8) | icmp_data[i + 1];
    }
    if (i < icmp_data.len) sum += @as(u32, icmp_data[i]) << 8;
    while (sum >> 16 != 0) sum = (sum & 0xFFFF) + (sum >> 16);
    return @as(u16, @truncate(~sum));
}

// Build a Neighbor Advertisement and send it.
// Replies to a Neighbor Solicitation (NS) for our IPv6 address.
fn sendNeighborAdvertisement(
    dst_mac: *const [6]u8,
    dst_ip: *const [16]u8,
    target_ip: *const [16]u8,
) void {
    // Ethernet (14) + IPv6 (40) + ICMPv6 NA (24) + option TLL (8) = 86 bytes.
    var frame: [86]u8 = @splat(0);
    // Ethernet header
    @memcpy(frame[0..6], dst_mac);
    @memcpy(frame[6..12], &g_our_mac);
    frame[12] = 0x86;
    frame[13] = 0xDD; // IPv6 ethertype
    // IPv6 header
    frame[14] = 0x60; // version=6
    // traffic class + flow label: 0
    put_be16(frame[18..20], 32); // payload len = 24 + 8
    frame[20] = 0x3A; // next header = ICMPv6
    frame[21] = 255; // hop limit
    @memcpy(frame[22..38], &g_our_ipv6); // src
    @memcpy(frame[38..54], dst_ip); // dst
    // ICMPv6 Neighbor Advertisement (type 136, code 0)
    frame[54] = 136; // NA
    frame[55] = 0;
    frame[56] = 0;
    frame[57] = 0; // checksum placeholder
    // Flags: S (solicited) + O (override) = 0xC0_00_00_00
    frame[58] = 0xC0;
    @memcpy(frame[62..78], target_ip); // target address
    // Option: Target Link-Layer Address (type 2, len 1 = 8 bytes)
    frame[78] = 2;
    frame[79] = 1;
    @memcpy(frame[80..86], &g_our_mac);
    // Compute checksum over ICMPv6 region [54..86]
    const ck = icmpv6Checksum(
        frame[22..38][0..16],
        frame[38..54][0..16],
        frame[54..86],
    );
    put_be16(frame[56..58], ck);
    txFrame(&frame);
}

// Send an ICMPv6 Neighbor Solicitation for target_ipv6 so we can learn its MAC.
fn sendNeighborSolicitation(target_ipv6: *const [16]u8) void {
    // Solicited-node multicast: ff02::1:ffXX:XXXX (last 3 bytes of target)
    var sol_mcast: [16]u8 = @splat(0);
    sol_mcast[0] = 0xff;
    sol_mcast[1] = 0x02;
    sol_mcast[11] = 0x01;
    sol_mcast[12] = 0xff;
    sol_mcast[13] = target_ipv6[13];
    sol_mcast[14] = target_ipv6[14];
    sol_mcast[15] = target_ipv6[15];
    // Ethernet multicast MAC for solicited-node: 33:33:ff:XX:XX:XX
    const dst_mac = [6]u8{ 0x33, 0x33, 0xff, target_ipv6[13], target_ipv6[14], target_ipv6[15] };

    // ICMPv6 NS: type(1)+code(1)+cksum(2)+reserved(4)+target(16)+SLLAO(8) = 32 bytes
    var icmp: [32]u8 = @splat(0);
    icmp[0] = 135; // NS
    @memcpy(icmp[8..24], target_ipv6);
    icmp[24] = 1;
    icmp[25] = 1; // option: Source Link-Layer Address, len=1 (8 bytes)
    @memcpy(icmp[26..32], &g_our_mac);
    const ck = icmpv6Checksum(&g_our_ipv6, &sol_mcast, &icmp);
    icmp[2] = @truncate(ck >> 8);
    icmp[3] = @truncate(ck);

    var frame: [86]u8 = @splat(0);
    @memcpy(frame[0..6], &dst_mac);
    @memcpy(frame[6..12], &g_our_mac);
    frame[12] = 0x86;
    frame[13] = 0xDD;
    frame[14] = 0x60;
    put_be16(frame[18..20], 32); // ICMPv6 payload len
    frame[20] = 0x3A;
    frame[21] = 255;
    @memcpy(frame[22..38], &g_our_ipv6);
    @memcpy(frame[38..54], &sol_mcast);
    @memcpy(frame[54..86], &icmp);
    txFrame(&frame);
}

// Build and send an ICMPv6 Echo Reply.
fn sendEchoReply(
    dst_mac: *const [6]u8,
    dst_ip: *const [16]u8,
    icmp_payload: []const u8, // starting at ICMPv6 type byte of original echo request
) void {
    if (icmp_payload.len < 8) return; // need at least type+code+cksum+id+seq
    const echo_body_len: usize = icmp_payload.len;
    // Max: Ethernet(14)+IPv6(40)+ICMPv6 reply = 14+40+echo_body_len
    const total_eth = 14 + 40 + echo_body_len;
    if (total_eth > PAGE_SIZE) return;
    const frame = &g_icmp_frame_buf;
    @memset(frame[0..total_eth], 0);
    @memcpy(frame[0..6], dst_mac);
    @memcpy(frame[6..12], &g_our_mac);
    frame[12] = 0x86;
    frame[13] = 0xDD;
    frame[14] = 0x60;
    put_be16(frame[18..20], @as(u16, @intCast(echo_body_len)));
    frame[20] = 0x3A;
    frame[21] = 255;
    @memcpy(frame[22..38], &g_our_ipv6);
    @memcpy(frame[38..54], dst_ip);
    // ICMPv6 Echo Reply (type 129)
    frame[54] = 129;
    frame[55] = 0;
    frame[56] = 0;
    frame[57] = 0;
    // Copy original body (skipping type/code, keeping identifier/sequence/data)
    @memcpy(frame[58 .. 58 + echo_body_len - 4], icmp_payload[4..echo_body_len]);
    const ck = icmpv6Checksum(
        frame[22..38][0..16],
        frame[38..54][0..16],
        frame[54 .. 54 + echo_body_len],
    );
    put_be16(frame[56..58], ck);
    txFrame(frame[0 .. 14 + 40 + echo_body_len]);
}

fn sendUnsolicitedNA() void {
    const dst_mac = [6]u8{ 0x33, 0x33, 0x00, 0x00, 0x00, 0x01 };
    const dst_ip = IPV6_ALL_NODES_MULTICAST;
    sendNeighborAdvertisement(&dst_mac, &dst_ip, &g_our_ipv6);
}

// Derive link-local IPv6 address from MAC (EUI-64).
// fe80::XX/10 where XX encodes MAC via RFC 4291 App A.
fn deriveLinkLocal(mac: *const [6]u8, out: *[16]u8) void {
    @memset(out[0..], 0);
    out[0] = 0xFE;
    out[1] = 0x80;
    // EUI-64: insert FFFE in middle, flip U/L bit
    out[8] = mac[0] ^ 0x02;
    out[9] = mac[1];
    out[10] = mac[2];
    out[11] = 0xFF;
    out[12] = 0xFE;
    out[13] = mac[3];
    out[14] = mac[4];
    out[15] = mac[5];
}

fn seedSyntheticMac(seed: u64, out: *[6]u8) void {
    out[0] = 0x02;
    out[1] = 0x54;
    out[2] = 0x00;
    out[3] = @as(u8, @truncate(seed >> 16));
    out[4] = @as(u8, @truncate(seed >> 8));
    out[5] = @as(u8, @truncate(seed));
}

fn publishKernelNodeAddress(bs: *const BootstrapDescriptor, token: u64) bool {
    const scratch: [*]u8 = lib.ptrFrom([*]u8, TX_DIPC_SCRATCH_VA);
    const bootstrap_node = lib.Ipv6Addr{ .bytes = bs.local_node };

    const header: *align(1) lib.PageHeader = @ptrFromInt(@intFromPtr(scratch));
    header.* = .{
        .magic = lib.WireMagic,
        .version = lib.WireVersion,
        .header_len = @as(u16, @intCast(lib.DIPC_HEADER_SIZE)),
        .payload_len = @as(u32, @intCast(@sizeOf(lib.ControlHeader) + @sizeOf(lib.SetNodeAddrPayload))),
        .auth_tag = 0,
        .src = .{ .node = bootstrap_node, .endpoint = bs.reserved_netd_endpoint },
        .dst = .{ .node = bootstrap_node, .endpoint = bs.reserved_kernel_control_endpoint },
    };

    const control: *align(1) lib.ControlHeader = @ptrFromInt(@intFromPtr(scratch) + lib.DIPC_HEADER_SIZE);
    control.* = .{
        .op = .set_node_addr,
        .payload_len = @as(u32, @intCast(@sizeOf(lib.SetNodeAddrPayload))),
    };

    const payload: *align(1) lib.SetNodeAddrPayload = @ptrFromInt(@intFromPtr(scratch) + lib.DIPC_HEADER_SIZE + @sizeOf(lib.ControlHeader));
    payload.* = .{
        .addr = .{ .bytes = g_our_ipv6 },
    };

    const ok = lib.syscall(SYS_SEND_PAGE, g_tx_dipc_scratch_phys, 0, token) == 0;
    if (ok) {
        sendNodeAddrReply(&g_our_ipv6, @backingInt(lib.ReservedEndpoint.clusterd));
    }
    return ok;
}

// ---------------------------------------------------------------------------
// TCP state machine & connection management
// ---------------------------------------------------------------------------

pub const TCP_MAX_SOCKETS: usize = 16;
const OUR_IPV4: [4]u8 = .{ 10, 0, 2, 15 };

fn isOurIpv4(ip: *const [4]u8) bool {
    if (std.mem.eql(u8, ip, &OUR_IPV4)) return true;
    const node_octet = g_our_ipv6[15];
    if (node_octet >= 16 and node_octet <= 254) {
        if (ip[0] == 10 and ip[1] == 0 and ip[2] == 2 and ip[3] == node_octet) return true;
    }
    return false;
}

pub const Socket = struct {
    id: u32 = 0,
    in_use: bool = false,
    is_ipv4: bool = false,
    state: tcp.State = .closed,
    local_port: u16 = 0,
    remote_port: u16 = 0,
    local_ipv4: [4]u8 = OUR_IPV4,
    remote_ip: [16]u8 = @splat(0),
    remote_ipv4: [4]u8 = @splat(0),
    remote_mac: [6]u8 = @splat(0),
    iss: u32 = 0,
    snd_una: u32 = 0,
    snd_nxt: u32 = 0,
    snd_wnd: u16 = tcp.DEFAULT_WINDOW_SIZE,
    irs: u32 = 0,
    rcv_nxt: u32 = 0,
    rcv_wnd: u16 = tcp.DEFAULT_WINDOW_SIZE,
    owner_endpoint: u64 = 0,
    owner_node: [16]u8 = @splat(0),
    rx_buf: [2048]u8 = @splat(0),
    rx_len: usize = 0,
};

var g_tcp_sockets: [TCP_MAX_SOCKETS]Socket = @splat(.{});
var g_tcp_next_id: u32 = 1;
var g_tcp_ephemeral_port: u16 = 49152;
var g_isn_seed: u32 = 0x51A7_8C3D;
var g_tcp_tx_frame: [1514]u8 = undefined;

fn nextIsn() u32 {
    if (g_token != 0) {
        var rnd: [4]u8 = @splat(0);
        if (lib.getRandom(&rnd, g_token) == 4) {
            g_isn_seed ^= std.mem.readInt(u32, &rnd, .little);
        }
        const ns = lib.clockNs(g_token);
        g_isn_seed ^= @as(u32, @truncate(ns)) ^ @as(u32, @truncate(ns >> 32));
        if (g_isn_seed == 0) g_isn_seed = 0x51A7_8C3D;
    }
    g_isn_seed ^= g_isn_seed << 13;
    g_isn_seed ^= g_isn_seed >> 17;
    g_isn_seed ^= g_isn_seed << 5;
    return g_isn_seed;
}

fn allocEphemeralPort() u16 {
    const p = g_tcp_ephemeral_port;
    g_tcp_ephemeral_port = if (g_tcp_ephemeral_port >= 65000) 49152 else g_tcp_ephemeral_port + 1;
    return p;
}

fn initTcpStack() void {
    for (&g_tcp_sockets) |*s| {
        s.* = Socket{};
    }
}

fn findTcpSocketById(id: u32) ?*Socket {
    if (id == 0) return null;
    for (&g_tcp_sockets) |*s| {
        if (s.in_use and s.id == id) return s;
    }
    return null;
}

fn findTcpListener(local_port: u16) ?*Socket {
    for (&g_tcp_sockets) |*s| {
        if (s.in_use and s.state == .listen and s.local_port == local_port) return s;
    }
    return null;
}

fn findTcpConnection(local_port: u16, remote_port: u16, remote_ip: *const [16]u8) ?*Socket {
    for (&g_tcp_sockets) |*s| {
        if (s.in_use and s.state != .listen and s.local_port == local_port and s.remote_port == remote_port and
            ipv6Eq(&s.remote_ip, remote_ip))
        {
            return s;
        }
    }
    return null;
}

fn allocTcpSocket() ?*Socket {
    for (&g_tcp_sockets) |*s| {
        if (!s.in_use or s.state == .closed) {
            s.* = Socket{};
            s.id = g_tcp_next_id;
            g_tcp_next_id +%= 1;
            if (g_tcp_next_id == 0) g_tcp_next_id = 1;
            s.in_use = true;
            return s;
        }
    }
    // Reclaim a stale closing/time-wait socket if all slots are busy.
    for (&g_tcp_sockets) |*s| {
        if (s.state == .time_wait or s.state == .fin_wait_2 or s.state == .fin_wait_1 or s.state == .last_ack) {
            s.* = Socket{};
            s.id = g_tcp_next_id;
            g_tcp_next_id +%= 1;
            if (g_tcp_next_id == 0) g_tcp_next_id = 1;
            s.in_use = true;
            return s;
        }
    }
    return null;
}

fn sendTcpSegment(
    dst_mac: *const [6]u8,
    dst_ip: *const [16]u8,
    src_port: u16,
    dst_port: u16,
    seq: u32,
    ack: u32,
    flags: u8,
    window: u16,
    payload: []const u8,
) void {
    const total_tcp_len = tcp.TCP_HEADER_MIN_SIZE + payload.len;
    const total_eth_len = 14 + 40 + total_tcp_len;
    if (total_eth_len > g_tcp_tx_frame.len) return;

    const frame = g_tcp_tx_frame[0..total_eth_len];

    var target_mac: [6]u8 = dst_mac.*;
    if (isZeroMac(&target_mac)) {
        if (lookupNeighbor(dst_ip)) |cached_mac| {
            target_mac = cached_mac;
        } else {
            target_mac = [_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
        }
    }

    // Ethernet header
    @memcpy(frame[0..6], &target_mac);
    @memcpy(frame[6..12], &g_our_mac);
    frame[12] = 0x86;
    frame[13] = 0xDD;

    // IPv6 header
    frame[14] = 0x60;
    frame[15] = 0;
    frame[16] = 0;
    frame[17] = 0;
    put_be16(frame[18..20], @as(u16, @intCast(total_tcp_len)));
    frame[20] = tcp.TCP_PROTOCOL_NUMBER;
    frame[21] = 64;
    @memcpy(frame[22..38], &g_our_ipv6);
    @memcpy(frame[38..54], dst_ip);

    // TCP header (20 bytes)
    put_be16(frame[54..56], src_port);
    put_be16(frame[56..58], dst_port);
    put_be32(frame[58..62], seq);
    put_be32(frame[62..66], ack);
    frame[66] = (5 << 4); // Data offset = 5 words (20 bytes)
    frame[67] = flags;
    put_be16(frame[68..70], window);
    put_be16(frame[70..72], 0); // Checksum placeholder
    put_be16(frame[72..74], 0); // Urgent pointer

    // Payload
    if (payload.len > 0) {
        @memcpy(frame[74 .. 74 + payload.len], payload);
    }

    // Checksum
    const cksum = tcp.computeChecksum(&g_our_ipv6, dst_ip, frame[54..total_eth_len]);
    put_be16(frame[70..72], cksum);

    txFrame(frame);
}

fn sendTcpSegmentV4(
    src_ipv4: *const [4]u8,
    dst_mac: *const [6]u8,
    dst_ipv4: *const [4]u8,
    src_port: u16,
    dst_port: u16,
    seq: u32,
    ack: u32,
    flags: u8,
    window: u16,
    payload: []const u8,
) void {
    const total_tcp_len = tcp.TCP_HEADER_MIN_SIZE + payload.len;
    const total_ip_len = 20 + total_tcp_len;
    const total_eth_len = 14 + total_ip_len;
    if (total_eth_len > g_tcp_tx_frame.len) return;

    const frame = g_tcp_tx_frame[0..total_eth_len];
    @memcpy(frame[0..6], dst_mac);
    @memcpy(frame[6..12], &g_our_mac);
    frame[12] = 0x08;
    frame[13] = 0x00;

    // IPv4 header (20 bytes at 14..34)
    frame[14] = 0x45;
    frame[15] = 0;
    put_be16(frame[16..18], @as(u16, @intCast(total_ip_len)));
    put_be16(frame[18..20], 0);
    put_be16(frame[20..22], 0x4000);
    frame[22] = 64;
    frame[23] = tcp.TCP_PROTOCOL_NUMBER;
    put_be16(frame[24..26], 0);
    @memcpy(frame[26..30], src_ipv4);
    @memcpy(frame[30..34], dst_ipv4);
    const ip_cksum = tcp.computeIpv4HeaderChecksum(frame[14..34]);
    put_be16(frame[24..26], ip_cksum);

    // TCP header (20 bytes at 34..54)
    put_be16(frame[34..36], src_port);
    put_be16(frame[36..38], dst_port);
    put_be32(frame[38..42], seq);
    put_be32(frame[42..46], ack);
    frame[46] = (5 << 4);
    frame[47] = flags;
    put_be16(frame[48..50], window);
    put_be16(frame[50..52], 0);
    put_be16(frame[52..54], 0);

    if (payload.len > 0) {
        @memcpy(frame[54 .. 54 + payload.len], payload);
    }

    const cksum = tcp.computeTcpChecksumV4(src_ipv4, dst_ipv4, frame[34..total_eth_len]);
    put_be16(frame[50..52], cksum);

    txFrame(frame);
}

fn sendReplySegment(
    local_ipv4: *const [4]u8,
    dst_mac: *const [6]u8,
    dst_ip: *const [16]u8,
    is_ipv4: bool,
    src_port: u16,
    dst_port: u16,
    seq: u32,
    ack: u32,
    flags: u8,
    window: u16,
    payload: []const u8,
) void {
    if (is_ipv4) {
        sendTcpSegmentV4(local_ipv4, dst_mac, dst_ip[12..16][0..4], src_port, dst_port, seq, ack, flags, window, payload);
    } else {
        sendTcpSegment(dst_mac, dst_ip, src_port, dst_port, seq, ack, flags, window, payload);
    }
}

fn sendTcpRst(
    local_ipv4: *const [4]u8,
    dst_mac: *const [6]u8,
    dst_ip: *const [16]u8,
    is_ipv4: bool,
    src_port: u16,
    dst_port: u16,
    seq: u32,
    ack: u32,
    flags: u8,
) void {
    sendReplySegment(local_ipv4, dst_mac, dst_ip, is_ipv4, src_port, dst_port, seq, ack, flags, 0, &[_]u8{});
}

fn sendTcpConnectAckToOwner(sock: *Socket, status: u16) void {
    if (sock.owner_endpoint == 0) return;
    const reply = netd_proto.TcpConnectAckPayload{
        .socket_id = sock.id,
        .status = status,
        .local_port = sock.local_port,
    };
    _ = sendNetdMessageRx(&sock.owner_node, sock.owner_endpoint, .tcp_connect_ack, std.mem.asBytes(&reply));
}

fn sendTcpRecvToOwner(sock: *Socket, data: []const u8) void {
    if (sock.owner_endpoint == 0 or g_rx_control_outbox_phys == 0) return;
    const total_len = @sizeOf(netd_proto.TcpRecvPayload) + data.len;
    if (total_len > 2048) return;

    var buf: [2048]u8 = undefined;
    const payload: *align(1) netd_proto.TcpRecvPayload = @ptrCast(&buf);
    payload.* = .{
        .socket_id = sock.id,
        .data_len = @as(u16, @intCast(data.len)),
        ._pad = 0,
    };
    @memcpy(buf[@sizeOf(netd_proto.TcpRecvPayload)..total_len], data);
    _ = sendNetdMessageRx(&sock.owner_node, sock.owner_endpoint, .tcp_recv, buf[0..total_len]);
}

fn sendTcpClosedToOwner(sock: *Socket, reason: u16) void {
    if (sock.owner_endpoint == 0) return;
    const payload = netd_proto.TcpClosedPayload{
        .socket_id = sock.id,
        .reason = reason,
        ._pad = 0,
    };
    _ = sendNetdMessageRx(&sock.owner_node, sock.owner_endpoint, .tcp_closed, std.mem.asBytes(&payload));
}

fn handleTcpListen(page_hdr: *align(1) const lib.PageHeader, port: u16) void {
    acquireTcpLock();
    defer releaseTcpLock();
    lib.serialWrite("netd: TCP listen on port ");
    printDec(port);
    lib.serialWrite(" acknowledged\n");

    var ack = netd_proto.TcpListenAckPayload{
        .port = port,
        .status = 0,
        .socket_id = 0,
    };

    if (findTcpListener(port)) |existing| {
        ack.status = 1; // already in use
        ack.socket_id = existing.id;
    } else {
        if (allocTcpSocket()) |sock| {
            sock.state = .listen;
            sock.local_port = port;
            sock.owner_endpoint = page_hdr.src.endpoint;
            @memcpy(&sock.owner_node, &page_hdr.src.node.bytes);
            ack.status = 0;
            ack.socket_id = sock.id;
        } else {
            ack.status = 2; // table full
        }
    }

    _ = sendNetdMessageTx(&page_hdr.src.node.bytes, page_hdr.src.endpoint, .tcp_listen_ack, std.mem.asBytes(&ack));
}

fn handleTcpConnect(page_hdr: *align(1) const lib.PageHeader, payload_va: u64, payload_len: usize) void {
    acquireTcpLock();
    defer releaseTcpLock();
    if (payload_len < @sizeOf(netd_proto.TcpConnectPayload)) return;
    const req: *align(1) const netd_proto.TcpConnectPayload = @ptrFromInt(payload_va);

    var ack = netd_proto.TcpConnectAckPayload{
        .socket_id = 0,
        .status = 1,
        .local_port = 0,
    };

    const sock = allocTcpSocket() orelse {
        ack.status = 2; // table full
        _ = sendNetdMessageTx(&page_hdr.src.node.bytes, page_hdr.src.endpoint, .tcp_connect_ack, std.mem.asBytes(&ack));
        return;
    };

    const lport = if (req.local_port != 0) req.local_port else allocEphemeralPort();
    sock.state = .syn_sent;
    sock.local_port = lport;
    sock.remote_port = req.remote_port;
    @memcpy(&sock.remote_ip, &req.remote_ip);
    sock.owner_endpoint = page_hdr.src.endpoint;
    @memcpy(&sock.owner_node, &page_hdr.src.node.bytes);

    sock.iss = nextIsn();
    sock.snd_nxt = sock.iss +% 1;
    sock.snd_una = sock.iss;
    sock.rcv_nxt = 0;
    sock.snd_wnd = tcp.DEFAULT_WINDOW_SIZE;
    sock.rcv_wnd = tcp.DEFAULT_WINDOW_SIZE;

    if (lookupNeighbor(&sock.remote_ip)) |mac| {
        @memcpy(&sock.remote_mac, &mac);
    } else if (findPeer(&sock.remote_ip)) |peer_entry| {
        if (!isZeroMac(&peer_entry.mac)) {
            @memcpy(&sock.remote_mac, &peer_entry.mac);
        } else {
            @memset(&sock.remote_mac, 0xFF);
        }
    } else {
        @memset(&sock.remote_mac, 0xFF);
    }

    sendTcpSegment(
        &sock.remote_mac,
        &sock.remote_ip,
        sock.local_port,
        sock.remote_port,
        sock.iss,
        0,
        tcp.Flags.SYN,
        sock.rcv_wnd,
        &[_]u8{},
    );
}

fn handleTcpSend(page_hdr: *align(1) const lib.PageHeader, payload_va: u64, payload_len: usize) void {
    acquireTcpLock();
    defer releaseTcpLock();
    if (payload_len < @sizeOf(netd_proto.TcpSendPayload)) return;
    const req: *align(1) const netd_proto.TcpSendPayload = @ptrFromInt(payload_va);
    const data_len = @as(usize, req.data_len);
    const data_offset = payload_va + @sizeOf(netd_proto.TcpSendPayload);
    if (@sizeOf(netd_proto.TcpSendPayload) + data_len > payload_len) return;
    const data: [*]const u8 = @ptrFromInt(data_offset);

    const sock = findTcpSocketById(req.socket_id) orelse return;
    if (sock.owner_endpoint != page_hdr.src.endpoint) return;
    if (sock.state != .established and sock.state != .close_wait) return;

    sendReplySegment(
        &sock.local_ipv4,
        &sock.remote_mac,
        &sock.remote_ip,
        sock.is_ipv4,
        sock.local_port,
        sock.remote_port,
        sock.snd_nxt,
        sock.rcv_nxt,
        tcp.Flags.ACK | tcp.Flags.PSH,
        sock.rcv_wnd,
        data[0..data_len],
    );
    sock.snd_nxt +%= @as(u32, @intCast(data_len));
}

fn handleTcpClose(page_hdr: *align(1) const lib.PageHeader, payload_va: u64, payload_len: usize) void {
    acquireTcpLock();
    defer releaseTcpLock();
    if (payload_len < @sizeOf(netd_proto.TcpClosePayload)) return;
    const req: *align(1) const netd_proto.TcpClosePayload = @ptrFromInt(payload_va);

    const sock = findTcpSocketById(req.socket_id) orelse return;
    if (sock.owner_endpoint != page_hdr.src.endpoint) return;

    if (sock.state == .established) {
        sendReplySegment(
            &sock.local_ipv4,
            &sock.remote_mac,
            &sock.remote_ip,
            sock.is_ipv4,
            sock.local_port,
            sock.remote_port,
            sock.snd_nxt,
            sock.rcv_nxt,
            tcp.Flags.FIN | tcp.Flags.ACK,
            sock.rcv_wnd,
            &[_]u8{},
        );
        sock.snd_nxt +%= 1;
        sock.state = .fin_wait_1;
    } else if (sock.state == .close_wait) {
        sendReplySegment(
            &sock.local_ipv4,
            &sock.remote_mac,
            &sock.remote_ip,
            sock.is_ipv4,
            sock.local_port,
            sock.remote_port,
            sock.snd_nxt,
            sock.rcv_nxt,
            tcp.Flags.FIN | tcp.Flags.ACK,
            sock.rcv_wnd,
            &[_]u8{},
        );
        sock.snd_nxt +%= 1;
        sock.state = .last_ack;
    } else {
        sock.state = .closed;
        sock.in_use = false;
    }
}

fn handleTcpStatus(page_hdr: *align(1) const lib.PageHeader, payload_va: u64, payload_len: usize) void {
    acquireTcpLock();
    defer releaseTcpLock();
    if (payload_len < @sizeOf(netd_proto.TcpStatusPayload)) return;
    const req: *align(1) const netd_proto.TcpStatusPayload = @ptrFromInt(payload_va);

    var reply = netd_proto.TcpStatusReplyPayload{
        .socket_id = req.socket_id,
        .state = 0,
        .local_port = 0,
        .remote_port = 0,
        .remote_ip = @splat(0),
        .rx_buffered = 0,
    };

    if (findTcpSocketById(req.socket_id)) |sock| {
        reply.state = @backingInt(sock.state);
        reply.local_port = sock.local_port;
        reply.remote_port = sock.remote_port;
        @memcpy(&reply.remote_ip, &sock.remote_ip);
        reply.rx_buffered = @as(u32, @intCast(sock.rx_len));
    }

    _ = sendNetdMessageTx(&page_hdr.src.node.bytes, page_hdr.src.endpoint, .tcp_status_reply, std.mem.asBytes(&reply));
}

fn processTcpSegment(
    local_ipv4: *const [4]u8,
    src_mac: *const [6]u8,
    src_ip: *const [16]u8,
    is_ipv4: bool,
    src_port: u16,
    dst_port: u16,
    seq_num: u32,
    ack_num: u32,
    flags: u8,
    window: u16,
    payload: []const u8,
) void {
    if (findTcpConnection(dst_port, src_port, src_ip)) |sock| {
        @memcpy(&sock.remote_mac, src_mac);
        sock.snd_wnd = window;

        if (flags & tcp.Flags.RST != 0) {
            sock.state = .closed;
            sock.in_use = false;
            sendTcpClosedToOwner(sock, 1);
            return;
        }

        switch (sock.state) {
            .syn_sent => {
                if ((flags & (tcp.Flags.SYN | tcp.Flags.ACK)) == (tcp.Flags.SYN | tcp.Flags.ACK)) {
                    sock.irs = seq_num;
                    sock.rcv_nxt = seq_num +% 1;
                    sock.snd_una = ack_num;
                    sock.state = .established;
                    sendReplySegment(
                        &sock.local_ipv4,
                        &sock.remote_mac,
                        &sock.remote_ip,
                        sock.is_ipv4,
                        sock.local_port,
                        sock.remote_port,
                        sock.snd_nxt,
                        sock.rcv_nxt,
                        tcp.Flags.ACK,
                        sock.rcv_wnd,
                        &[_]u8{},
                    );
                    sendTcpConnectAckToOwner(sock, 0);
                }
            },
            .syn_received => {
                if (flags & tcp.Flags.ACK != 0) {
                    sock.snd_una = ack_num;
                    sock.state = .established;
                    if (payload.len > 0 and seq_num == sock.rcv_nxt) {
                        sock.rcv_nxt +%= @as(u32, @intCast(payload.len));
                        const copy_len = @min(payload.len, sock.rx_buf.len - sock.rx_len);
                        if (copy_len > 0) {
                            @memcpy(sock.rx_buf[sock.rx_len .. sock.rx_len + copy_len], payload[0..copy_len]);
                            sock.rx_len += copy_len;
                        }
                        sendReplySegment(
                            &sock.local_ipv4,
                            &sock.remote_mac,
                            &sock.remote_ip,
                            sock.is_ipv4,
                            sock.local_port,
                            sock.remote_port,
                            sock.snd_nxt,
                            sock.rcv_nxt,
                            tcp.Flags.ACK,
                            sock.rcv_wnd,
                            &[_]u8{},
                        );
                        if (sock.owner_endpoint != 0 and copy_len > 0) {
                            sendTcpRecvToOwner(sock, payload[0..copy_len]);
                            sock.rx_len -= copy_len;
                        }
                    }
                }
            },
            .established => {
                if (flags & tcp.Flags.ACK != 0) {
                    sock.snd_una = ack_num;
                }
                if (payload.len > 0 and seq_num == sock.rcv_nxt) {
                    sock.rcv_nxt +%= @as(u32, @intCast(payload.len));
                    const copy_len = @min(payload.len, sock.rx_buf.len - sock.rx_len);
                    if (copy_len > 0) {
                        @memcpy(sock.rx_buf[sock.rx_len .. sock.rx_len + copy_len], payload[0..copy_len]);
                        sock.rx_len += copy_len;
                    }
                    sendReplySegment(
                        &sock.local_ipv4,
                        &sock.remote_mac,
                        &sock.remote_ip,
                        sock.is_ipv4,
                        sock.local_port,
                        sock.remote_port,
                        sock.snd_nxt,
                        sock.rcv_nxt,
                        tcp.Flags.ACK,
                        sock.rcv_wnd,
                        &[_]u8{},
                    );
                    if (sock.owner_endpoint != 0 and copy_len > 0) {
                        sendTcpRecvToOwner(sock, payload[0..copy_len]);
                        sock.rx_len -= copy_len;
                    }
                }
                if (flags & tcp.Flags.FIN != 0) {
                    sock.rcv_nxt +%= 1;
                    sock.state = .close_wait;
                    sendReplySegment(
                        &sock.local_ipv4,
                        &sock.remote_mac,
                        &sock.remote_ip,
                        sock.is_ipv4,
                        sock.local_port,
                        sock.remote_port,
                        sock.snd_nxt,
                        sock.rcv_nxt,
                        tcp.Flags.ACK,
                        sock.rcv_wnd,
                        &[_]u8{},
                    );
                    sendTcpClosedToOwner(sock, 0);
                    sock.state = .last_ack;
                    sendReplySegment(
                        &sock.local_ipv4,
                        &sock.remote_mac,
                        &sock.remote_ip,
                        sock.is_ipv4,
                        sock.local_port,
                        sock.remote_port,
                        sock.snd_nxt,
                        sock.rcv_nxt,
                        tcp.Flags.FIN | tcp.Flags.ACK,
                        sock.rcv_wnd,
                        &[_]u8{},
                    );
                    sock.snd_nxt +%= 1;
                }
            },
            .fin_wait_1 => {
                if (flags & tcp.Flags.ACK != 0 and ack_num == sock.snd_nxt) {
                    sock.state = .fin_wait_2;
                }
                if (flags & tcp.Flags.FIN != 0) {
                    sock.rcv_nxt +%= 1;
                    sendReplySegment(
                        &sock.local_ipv4,
                        &sock.remote_mac,
                        &sock.remote_ip,
                        sock.is_ipv4,
                        sock.local_port,
                        sock.remote_port,
                        sock.snd_nxt,
                        sock.rcv_nxt,
                        tcp.Flags.ACK,
                        sock.rcv_wnd,
                        &[_]u8{},
                    );
                    sock.state = .closed;
                    sock.in_use = false;
                    sendTcpClosedToOwner(sock, 0);
                }
            },
            .fin_wait_2 => {
                if (flags & tcp.Flags.FIN != 0) {
                    sock.rcv_nxt +%= 1;
                    sendReplySegment(
                        &sock.local_ipv4,
                        &sock.remote_mac,
                        &sock.remote_ip,
                        sock.is_ipv4,
                        sock.local_port,
                        sock.remote_port,
                        sock.snd_nxt,
                        sock.rcv_nxt,
                        tcp.Flags.ACK,
                        sock.rcv_wnd,
                        &[_]u8{},
                    );
                    sock.state = .closed;
                    sock.in_use = false;
                    sendTcpClosedToOwner(sock, 0);
                }
            },
            .last_ack => {
                if (flags & tcp.Flags.ACK != 0 and ack_num == sock.snd_nxt) {
                    sock.state = .closed;
                    sock.in_use = false;
                }
            },
            .close_wait, .time_wait, .closed, .listen => {},
        }
        return;
    }

    if (findTcpListener(dst_port)) |listener| {
        if (flags & tcp.Flags.RST != 0) return;

        if (flags & tcp.Flags.SYN != 0 and flags & tcp.Flags.ACK == 0) {
            const new_sock = allocTcpSocket() orelse return;
            new_sock.is_ipv4 = is_ipv4;
            new_sock.state = .syn_received;
            new_sock.local_port = dst_port;
            new_sock.remote_port = src_port;
            if (is_ipv4) @memcpy(&new_sock.local_ipv4, local_ipv4);
            @memcpy(&new_sock.remote_ip, src_ip);
            if (is_ipv4) @memcpy(&new_sock.remote_ipv4, src_ip[12..16]);
            @memcpy(&new_sock.remote_mac, src_mac);
            new_sock.owner_endpoint = listener.owner_endpoint;
            @memcpy(&new_sock.owner_node, &listener.owner_node);

            new_sock.irs = seq_num;
            new_sock.rcv_nxt = seq_num +% 1;
            new_sock.iss = nextIsn();
            new_sock.snd_nxt = new_sock.iss +% 1;
            new_sock.snd_una = new_sock.iss;
            new_sock.snd_wnd = window;

            sendReplySegment(
                local_ipv4,
                src_mac,
                src_ip,
                is_ipv4,
                dst_port,
                src_port,
                new_sock.iss,
                new_sock.rcv_nxt,
                tcp.Flags.SYN | tcp.Flags.ACK,
                new_sock.rcv_wnd,
                &[_]u8{},
            );
        }
        return;
    }

    if (flags & tcp.Flags.RST == 0) {
        if (flags & tcp.Flags.ACK != 0) {
            sendTcpRst(local_ipv4, src_mac, src_ip, is_ipv4, dst_port, src_port, ack_num, 0, tcp.Flags.RST);
        } else {
            sendTcpRst(local_ipv4, src_mac, src_ip, is_ipv4, dst_port, src_port, 0, seq_num +% 1, tcp.Flags.RST | tcp.Flags.ACK);
        }
    }
}

fn handleTcpFrame(f: []const u8, frame_len: usize, token: u64) void {
    acquireTcpLock();
    defer releaseTcpLock();
    _ = token;
    if (frame_len < 54 + tcp.TCP_HEADER_MIN_SIZE) return;

    const src_mac = f[6..12][0..6];
    const src_ip = f[22..38][0..16];
    const dst_ip = f[38..54][0..16];

    if (!ipv6Eq(dst_ip, &g_our_ipv6) and !isLoopbackIpv6(dst_ip)) return;

    const ip6_payload_len: usize = be16(f[18..20]);
    const tcp_end = 54 + ip6_payload_len;
    if (tcp_end > frame_len or ip6_payload_len < tcp.TCP_HEADER_MIN_SIZE) return;

    const src_port = be16(f[54..56]);
    const dst_port = be16(f[56..58]);
    const seq_num = be32(f[58..62]);
    const ack_num = be32(f[62..66]);
    const data_offset_words: u8 = (f[66] >> 4) & 0x0F;
    const tcp_hdr_len: usize = @as(usize, data_offset_words) * 4;
    if (tcp_hdr_len < 20 or 54 + tcp_hdr_len > tcp_end) return;
    const flags = f[67];
    const window = be16(f[68..70]);
    const payload = f[54 + tcp_hdr_len .. tcp_end];

    learnNeighbor(src_ip, src_mac);
    processTcpSegment(&OUR_IPV4, src_mac, src_ip, false, src_port, dst_port, seq_num, ack_num, flags, window, payload);
}

fn ipv4HeaderChecksumValid(hdr: []const u8) bool {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < hdr.len) : (i += 2) {
        sum += (@as(u32, hdr[i]) << 8) | hdr[i + 1];
    }
    while ((sum >> 16) != 0) {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    return @as(u16, @truncate(~sum)) == 0;
}

fn handleIpv4TcpFrame(f: []const u8, frame_len: usize) void {
    acquireTcpLock();
    defer releaseTcpLock();
    if (frame_len < 14 + 20 + tcp.TCP_HEADER_MIN_SIZE) return;
    if ((f[14] >> 4) != 4) return;
    const ihl: usize = @as(usize, f[14] & 0x0F) * 4;
    if (ihl < 20 or frame_len < 14 + ihl + tcp.TCP_HEADER_MIN_SIZE) return;
    if (!ipv4HeaderChecksumValid(f[14 .. 14 + ihl])) return;
    // Reject fragmented IPv4 TCP segments (MF bit or non-zero fragment offset).
    if ((be16(f[20..22]) & 0x3FFF) != 0) return;
    const total_len: usize = be16(f[16..18]);
    if (total_len < ihl + tcp.TCP_HEADER_MIN_SIZE or 14 + total_len > frame_len) return;
    if (f[23] != tcp.TCP_PROTOCOL_NUMBER) return;
    const dst_ipv4 = f[30..34][0..4];
    if (!isOurIpv4(dst_ipv4)) return;

    const tcp_off = 14 + ihl;
    const tcp_end = 14 + total_len;
    const data_offset_words: u8 = (f[tcp_off + 12] >> 4) & 0x0F;
    const tcp_hdr_len: usize = @as(usize, data_offset_words) * 4;
    if (tcp_hdr_len < 20 or tcp_off + tcp_hdr_len > tcp_end) return;

    const src_mac = f[6..12][0..6];
    const src_port = be16(f[tcp_off .. tcp_off + 2]);
    const dst_port = be16(f[tcp_off + 2 .. tcp_off + 4]);
    const seq_num = be32(f[tcp_off + 4 .. tcp_off + 8]);
    const ack_num = be32(f[tcp_off + 8 .. tcp_off + 12]);
    const flags = f[tcp_off + 13];
    const window = be16(f[tcp_off + 14 .. tcp_off + 16]);
    const payload = f[tcp_off + tcp_hdr_len .. tcp_end];

    var mapped_src: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0, 0, 0, 0 };
    @memcpy(mapped_src[12..16], f[26..30]);
    processTcpSegment(dst_ipv4, src_mac, &mapped_src, true, src_port, dst_port, seq_num, ack_num, flags, window, payload);
}

// ---------------------------------------------------------------------------
// Receive packet handler
// ---------------------------------------------------------------------------

fn handleFrame(frame_va: u64, frame_len: u32, token: u64) void {
    if (frame_len < 14) return;
    const f: [*]const u8 = lib.ptrFrom([*]const u8, frame_va);
    const ethertype = be16(f[12..14]);

    if (ethertype == 0x0806 and frame_len >= 42) {
        // ARP request for our management IPv4 (10.0.2.15 or 10.0.<node_id>.15) -> reply with g_our_mac
        if (be16(f[14..16]) == 1 and be16(f[16..18]) == 0x0800 and f[18] == 6 and f[19] == 4 and be16(f[20..22]) == 1) {
            const target_ip = f[38..42][0..4];
            if (isOurIpv4(target_ip)) {
                var arp_rep: [42]u8 = undefined;
                @memcpy(arp_rep[0..6], f[22..28]);
                @memcpy(arp_rep[6..12], &g_our_mac);
                arp_rep[12] = 0x08;
                arp_rep[13] = 0x06;
                put_be16(arp_rep[14..16], 1);
                put_be16(arp_rep[16..18], 0x0800);
                arp_rep[18] = 6;
                arp_rep[19] = 4;
                put_be16(arp_rep[20..22], 2); // ARP Reply
                @memcpy(arp_rep[22..28], &g_our_mac);
                @memcpy(arp_rep[28..32], target_ip);
                @memcpy(arp_rep[32..38], f[22..28]);
                @memcpy(arp_rep[38..42], f[28..32]);
                txFrame(&arp_rep);
            }
        }
        return;
    } else if (ethertype == 0x0800) {
        if (frame_len <= 1514) {
            var nat_in_buf: [1514]u8 = undefined;
            acquireSwitchLock();
            g_nat44_ticks +%= 1;
            const maybe_dnat = g_nat44.translateIngress(&g_virtual_switch, OUR_IPV4, f[0..frame_len], &nat_in_buf, g_nat44_ticks);
            releaseSwitchLock();
            if (maybe_dnat) |dnat| {
                sendGuestFrameToMicrovm(dnat.vmid, nat_in_buf[0..dnat.len]);
                return;
            }
        }
        handleIpv4TcpFrame(f[0..frame_len], frame_len);
        return;
    }

    if (ethertype == 0x86DD) {
        // IPv6 frame
        if (frame_len < 54) return;
        const payload_len = be16(f[18..20]);
        const next_hdr = f[20];
        const src_ip = f[22..38][0..16];
        const dst_ip = f[38..54][0..16];
        const src_mac = f[6..12][0..6];

        // Opportunistically learn the sender's MAC from any incoming IPv6 frame.
        learnNeighbor(src_ip, src_mac);
        learnObservedPeer(src_ip, src_mac);

        if (next_hdr == 0x3A and payload_len >= 1 and frame_len >= 54 + payload_len) {
            // ICMPv6
            const icmp_type = f[54];
            // Neighbor Solicitation (type 135)
            if (icmp_type == 135 and payload_len >= 24) {
                // Target address at f[62..78]
                const target = f[62..78][0..16];
                // Also learn sender from SLLAO option if present (option at f[78]: type=1, len=1, mac=f[80..86])
                if (payload_len >= 32 and f[78] == 1 and f[79] == 1) {
                    learnNeighbor(src_ip, f[80..86][0..6]);
                }
                // Check if solicitation is for our address
                var match = true;
                for (g_our_ipv6, 0..) |b, i| {
                    if (b != target[i]) {
                        match = false;
                        break;
                    }
                }
                if (match) {
                    sendNeighborAdvertisement(src_mac, src_ip, target);
                }
            }
            // Neighbor Advertisement (type 136) — update neighbor cache with target/TLLAO
            else if (icmp_type == 136 and payload_len >= 24) {
                // Target at f[62..78], TLLAO option at f[78]: type=2, len=1, mac=f[80..86]
                const target = f[62..78][0..16];
                if (payload_len >= 32 and f[78] == 2 and f[79] == 1) {
                    learnNeighbor(target, f[80..86][0..6]);
                }
            }
            // Echo Request (type 128)
            else if (icmp_type == 128 and payload_len >= 8) {
                // Is it for us?
                var for_us = true;
                for (g_our_ipv6, 0..) |b, i| {
                    if (b != dst_ip[i]) {
                        for_us = false;
                        break;
                    }
                }
                if (for_us) {
                    sendEchoReply(src_mac, src_ip, f[54 .. 54 + payload_len]);
                }
            }
        } else if (next_hdr == 0x11 and frame_len >= 62) {
            // UDP — check for DIPC wire magic
            // UDP header: src_port(2) dst_port(2) len(2) cksum(2) = 8 bytes at f[54]
            const udp_dst_port = be16(f[56..58]);
            const udp_len = be16(f[58..60]);
            if (udp_dst_port == DIPC_UDP_PORT and udp_len >= 8) {
                if (!isRemoteDipcSource(src_ip, &g_our_ipv6) or udp_len > payload_len or
                    @as(usize, frame_len) < 54 + @as(usize, udp_len)) return;
                const udp_payload = f[62..]; // after UDP header
                const udp_payload_len = udp_len - 8;
                if (udp_payload_len >= 4) {
                    const magic = std.mem.readInt(u32, udp_payload[0..4], .little);
                    if (magic == DIPC_WIRE_MAGIC and udp_payload_len >= DIPC_HEADER_SIZE) {
                        // Copy DIPC header+payload into dedicated RX scratch page and route.
                        const copy_len = @min(@as(usize, udp_payload_len), PAGE_SIZE);
                        @memcpy(
                            lib.ptrFrom([*]u8, RX_DIPC_SCRATCH_VA)[0..copy_len],
                            udp_payload[0..copy_len],
                        );

                        const scratch_hdr: *align(1) lib.PageHeader = @ptrFromInt(RX_DIPC_SCRATCH_VA);
                        if (scratch_hdr.version == DIPC_WIRE_VERSION and
                            @as(usize, scratch_hdr.header_len) == DIPC_HEADER_SIZE)
                        {
                            if (@as(usize, scratch_hdr.payload_len) > copy_len - DIPC_HEADER_SIZE or
                                !isRemoteDipcClaim(src_ip, &scratch_hdr.src.node.bytes, &g_our_ipv6)) return;
                            if (isAllNodesMulticast(&scratch_hdr.dst.node.bytes)) {
                                for (g_our_ipv6, 0..) |byte, index| {
                                    scratch_hdr.dst.node.bytes[index] = byte;
                                }
                            }
                        } else return;

                        _ = lib.syscall(SYS_SEND_PAGE, g_rx_dipc_scratch_phys, 0, token);
                    }
                }
            } else if (udp_dst_port == OVERLAY_UDP_PORT and udp_len > 8) {
                if (!isRemoteDipcSource(src_ip, &g_our_ipv6) or udp_len > payload_len or
                    @as(usize, frame_len) < 54 + @as(usize, udp_len)) return;
                const udp_payload_len = @as(usize, udp_len - 8);
                if (udp_payload_len < @sizeOf(net_overlay.OverlayHeader)) return;
                const udp_payload = f[62 .. 62 + udp_payload_len];
                var ovl_hdr: net_overlay.OverlayHeader = undefined;
                @memcpy(std.mem.asBytes(&ovl_hdr), udp_payload[0..@sizeOf(net_overlay.OverlayHeader)]);

                var deliver_len: usize = 0;
                var deliver_seg: u64 = 0;
                var is_guest_frame = false;

                acquireOverlayLock();
                const slot_opt = ensureOverlayPeerLocked(src_ip);
                if (slot_opt) |slot| {
                    if (ovl_hdr.cluster_id == OVERLAY_CLUSTER_ID and
                        ovl_hdr.src_node_id == slot.peer_node_id and
                        ovl_hdr.segment_id != 0 and
                        ovl_hdr.src_port_id != 0 and
                        ovl_hdr.attachment_gen != 0)
                    {
                        if (slot.session.decapsulate(
                            OVERLAY_CLUSTER_ID,
                            slot.peer_node_id,
                            ovl_hdr.segment_id,
                            ovl_hdr.src_port_id,
                            ovl_hdr.attachment_gen,
                            udp_payload,
                            &g_overlay_rx_plain,
                        )) |dec| {
                            g_overlay_rx_verified += 1;
                            if (g_overlay_rx_verified <= 8 or std.math.isPowerOfTwo(g_overlay_rx_verified)) {
                                lib.serialWrite("netd: overlay AEAD frame verified and decapsulated\n");
                            }
                            if (dec.frame_len >= 14 and dec.frame_len <= g_overlay_rx_deliver.len) {
                                const eth = be16(g_overlay_rx_plain[12..14]);
                                if (eth == 0x0800 or eth == 0x0806 or eth == 0x86DD) {
                                    if (g_fragment_guard.inspectFrame(g_overlay_rx_plain[0..dec.frame_len]) == .allow) {
                                        @memcpy(g_overlay_rx_deliver[0..dec.frame_len], g_overlay_rx_plain[0..dec.frame_len]);
                                        deliver_len = dec.frame_len;
                                        deliver_seg = dec.header.segment_id;
                                        is_guest_frame = true;
                                    }
                                }
                            }
                        } else |_| {
                            g_overlay_rx_drops += 1;
                            if (g_overlay_rx_drops <= 8 or std.math.isPowerOfTwo(g_overlay_rx_drops)) {
                                lib.serialWrite("netd: overlay AEAD/replay drop\n");
                            }
                        }
                    } else {
                        g_overlay_rx_drops += 1;
                    }
                }
                releaseOverlayLock();

                if (is_guest_frame and deliver_len >= 14) {
                    const plain_frame = g_overlay_rx_deliver[0..deliver_len];
                    acquireSwitchLock();
                    var ing_decision = g_virtual_switch.decideRemoteIngress(deliver_seg, plain_frame, false);
                    var cand_port_id: u32 = 0;
                    var cand_gen: u64 = 0;
                    var cand_rev: u64 = 0;
                    if (ing_decision.count == 0) {
                        for (&g_virtual_switch.ports) |*p| {
                            if (p.active and p.config.segment == deliver_seg and std.mem.eql(u8, &p.config.mac, plain_frame[0..6])) {
                                cand_port_id = p.config.id;
                                cand_gen = p.generation;
                                cand_rev = p.policy_revision;
                                break;
                            }
                        }
                    }
                    releaseSwitchLock();

                    if (ing_decision.count == 0 and cand_port_id != 0) {
                        if (net_overlay.extractFlowKey(plain_frame)) |reply_key| {
                            acquireOverlayLock();
                            const stateful_hit = g_flow_table.matchRemoteReturnForPort(reply_key, cand_port_id, cand_gen, cand_rev);
                            releaseOverlayLock();
                            if (stateful_hit) {
                                acquireSwitchLock();
                                ing_decision = g_virtual_switch.decideRemoteIngress(deliver_seg, plain_frame, true);
                                releaseSwitchLock();
                            }
                        }
                    }

                    for (ing_decision.deliveries[0..ing_decision.count]) |delivery| {
                        g_overlay_guest_deliver += 1;
                        if (g_overlay_guest_deliver <= 8 or std.math.isPowerOfTwo(g_overlay_guest_deliver)) {
                            lib.serialWrite("netd: overlay guest frame delivered to local MicroVM\n");
                        }
                        sendGuestFrameToMicrovmRx(delivery.port_id, plain_frame);
                    }
                }
            }
        } else if (next_hdr == 0x06 and frame_len >= 54 + tcp.TCP_HEADER_MIN_SIZE) {
            handleTcpFrame(f[0..frame_len], frame_len, token);
        }
    }
}

// Drain all available RX completions.
fn pollRx(token: u64) void {
    const used = rxUsed();
    while (used.idx != g_rx_last_used) {
        if (comptime @import("builtin").cpu.arch == .x86_64) {
            asm volatile ("lfence" ::: .{ .memory = true });
        } else if (comptime @import("builtin").cpu.arch == .aarch64) {
            asm volatile ("dmb ishld" ::: .{ .memory = true });
        }
        const elem = used.ring[@as(usize, g_rx_last_used % QUEUE_SIZE)];
        g_rx_last_used +%= 1;
        if (elem.id >= NUM_RX_BUFS) continue;
        const desc_idx = @as(u16, @intCast(elem.id));
        const buf_phys = g_rxbuf_phys + @as(u64, desc_idx) * RX_BUF_SIZE;
        const buf_va = RXBUF_VA + @as(u64, desc_idx) * RX_BUF_SIZE;
        _ = buf_phys;
        if (elem.len > VIRTIO_NET_HDR_SIZE and elem.len <= RX_BUF_SIZE) {
            const frame_va = buf_va + VIRTIO_NET_HDR_SIZE;
            const frame_len = elem.len - @as(u32, VIRTIO_NET_HDR_SIZE);
            handleFrame(frame_va, frame_len, token);
        }
        replenishRx(desc_idx);
    }
}

// Poll the DIPC mailbox for lib.outbound messages to send over the wire.
fn pollDipc(token: u64) bool {
    const page_phys = lib.syscall(lib.SYS_TRY_RECV, 0, 0, token);
    if (page_phys == 0) return false;
    // Map the page into our receive window.
    const recv_va = lib.syscall(SYS_MAP_RECV, page_phys, 0, token);
    if (recv_va == 0) {
        _ = lib.syscall(SYS_FREE_PAGE, page_phys, 0, token);
        return true;
    }
    const page_hdr: *align(1) const lib.PageHeader = @ptrFromInt(recv_va);
    if (page_hdr.magic == DIPC_WIRE_MAGIC and page_hdr.version == DIPC_WIRE_VERSION) {
        if (page_hdr.dst.endpoint == NETD_ENDPOINT and isLocalNode(&page_hdr.dst.node.bytes)) {
            handleLocalNetdMessage(page_hdr, recv_va);
        } else if (!isLocalNode(&page_hdr.dst.node.bytes)) {
            const dipc_total = lib.DIPC_HEADER_SIZE + @as(usize, page_hdr.payload_len);
            const dipc_page = lib.ptrFrom([*]const u8, recv_va)[0..dipc_total];
            sendDipcPageToWire(&page_hdr.dst.node.bytes, dipc_page);
        }
    }
    _ = lib.syscall(SYS_FREE_PAGE, DIPC_RECV_VA, 0, token);
    return true;
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

var g_token: u64 = 0;

/// Dedicated NIC RX poller thread (spawned by umain after hardware setup).
/// Runs as "netd/1" in the scheduler.  Polls the virtio-net ISR and drains
/// received frames independently of the main DIPC handler.
fn rxPollerLoop() callconv(.c) noreturn {
    lib.serialWrite("netd: rx-poller starting\n");
    while (true) {
        if (g_nic_kind == .e1000) {
            e1000PollRx(g_token);
        } else if (g_nic_kind == .virtio_net) {
            // Read and clear the legacy virtio ISR status register.
            _ = inb(g_io_base + VIRTIO_PCI_ISR);
            pollRx(g_token);
        }
        _ = lib.syscall(SYS_YIELD, 0, 0, g_token);
        var i: usize = 0;
        while (i < 50) : (i += 1) {
            lib.cpuRelax();
        }
    }
}

pub export fn umain() noreturn {
    const bs: *const BootstrapDescriptor = lib.ptrFrom(*const BootstrapDescriptor, USER_BOOTSTRAP_VADDR);
    g_token = bs.capability_token;
    const token = bs.capability_token;
    g_kernel_control_endpoint = bs.reserved_kernel_control_endpoint;
    g_overlay_psk = cluster_keys.deriveOverlayPsk(build_options.cluster_secret);

    lib.serialWrite("netd: starting\n");
    initTcpStack();
    lib.serialWrite("netd: TCP stack initialized\n");

    // Scan PCI for legacy virtio-net (VID=1AF4, DID=1000).
    var found_bus: u8 = 0;
    var found_dev: u8 = 0;
    var found_func: u8 = 0;
    var found = false;
    var found_e1000 = false;
    var e1000_bus: u8 = 0;
    var e1000_dev: u8 = 0;
    var e1000_func: u8 = 0;
    // Fast-path probe bus 0 dev 2 and dev 3 func 0 (standard QEMU virtio-net locations)
    var dev_try: u8 = 2;
    while (dev_try <= 3) : (dev_try += 1) {
        const probe_vid_did = pciRead(0, dev_try, 0, 0, 4, token);
        const probe_vid: u16 = @truncate(probe_vid_did);
        const probe_did: u16 = @truncate(probe_vid_did >> 16);
        if (probe_vid == 0x1AF4 and (probe_did == 0x1000 or probe_did == 0x1041)) {
            found_bus = 0;
            found_dev = dev_try;
            found_func = 0;
            found = true;
            break;
        }
        if (!found_e1000 and isIntelE1000Device(probe_vid, probe_did)) {
            e1000_bus = 0;
            e1000_dev = dev_try;
            e1000_func = 0;
            found_e1000 = true;
        }
    }

    if (!found) outer: {
        var bus: u8 = 0;
        while (bus < 2) : (bus += 1) {
            var dev: u8 = 0;
            while (dev < 32) : (dev += 1) {
                const vid_did0 = pciRead(bus, dev, 0, 0, 4, token);
                if (@as(u32, @truncate(vid_did0)) == 0xFFFFFFFF) continue;
                const header_type = @as(u8, @truncate(pciRead(bus, dev, 0, 0x0E, 1, token)));
                const is_multi_function = (header_type & 0x80) != 0;
                var func: u8 = 0;
                const max_func: u8 = if (is_multi_function) 8 else 1;
                while (func < max_func) : (func += 1) {
                    const vid_did = if (func == 0) vid_did0 else pciRead(bus, dev, func, 0, 4, token);
                    if (@as(u32, @truncate(vid_did)) == 0xFFFFFFFF) continue;
                    const vid: u16 = @truncate(vid_did);
                    const did: u16 = @truncate(vid_did >> 16);
                    if (vid == 0x1AF4 and (did == 0x1000 or did == 0x1041)) {
                        found_bus = bus;
                        found_dev = dev;
                        found_func = func;
                        found = true;
                        break :outer;
                    }
                    if (!found_e1000 and isIntelE1000Device(vid, did)) {
                        e1000_bus = bus;
                        e1000_dev = dev;
                        e1000_func = func;
                        found_e1000 = true;
                    }
                }
            }
        }
    }

    if (!found and found_e1000) {
        lib.serialWrite("netd: Intel e1000 NIC at dev=");
        printHex(e1000_dev);
        lib.serialWrite("\n");

        const pci_cmd_e = @as(u16, @truncate(pciRead(e1000_bus, e1000_dev, e1000_func, 0x04, 2, token)));
        pciWrite(e1000_bus, e1000_dev, e1000_func, 0x04, 2, pci_cmd_e | 0x0006, token); // MEM + BusMaster

        const bar0_lo = pciRead(e1000_bus, e1000_dev, e1000_func, 0x10, 4, token);
        const bar0_hi = if ((bar0_lo & 0x6) == 0x4) pciRead(e1000_bus, e1000_dev, e1000_func, 0x14, 4, token) else 0;
        const bar0_phys = (@as(u64, bar0_hi) << 32) | (bar0_lo & ~@as(u64, 0xF));
        g_e1000_mmio_va = lib.syscall(lib.SYS_MAP_MMIO, bar0_phys, 32, token);
        if (g_e1000_mmio_va == 0) {
            lib.serialWrite("netd: e1000 MMIO map failed\n");
            while (true) lib.cpuRelax();
        }

        const dma_base_phys = lib.syscall(SYS_ALLOC_DMA, 16, 0, token);
        if (dma_base_phys == 0) {
            lib.serialWrite("netd: DMA alloc failed\n");
            while (true) lib.cpuRelax();
        }
        g_e1000_rx_ring_phys = dma_base_phys + 0 * PAGE_SIZE;
        g_e1000_tx_ring_phys = dma_base_phys + 1 * PAGE_SIZE;
        g_e1000_rxbuf_phys = dma_base_phys + 2 * PAGE_SIZE;
        g_txbuf_phys = dma_base_phys + 8 * PAGE_SIZE;
        g_tx_dipc_scratch_phys = dma_base_phys + 9 * PAGE_SIZE;
        g_tx_control_outbox_phys = dma_base_phys + 10 * PAGE_SIZE;
        g_rx_dipc_scratch_phys = dma_base_phys + 11 * PAGE_SIZE;
        g_rx_control_outbox_phys = dma_base_phys + 12 * PAGE_SIZE;

        // Reset e1000 MAC & mask interrupts
        e1000RegW(0x00D8, 0xFFFF_FFFF); // IMC
        e1000RegW(0x0000, e1000RegR(0x0000) | (1 << 26)); // CTRL.RST
        var rst_t: u32 = 20_000;
        while (rst_t > 0) : (rst_t -= 1) {
            if ((e1000RegR(0x0000) & (1 << 26)) == 0) break;
            lib.cpuRelax();
        }
        e1000RegW(0x00D8, 0xFFFF_FFFF);
        _ = e1000RegR(0x00C0); // clear ICR
        e1000RegW(0x0000, (e1000RegR(0x0000) & ~@as(u32, (1 << 31) | (1 << 3))) | (1 << 6) | (1 << 5)); // SLU | ASDE

        const ral0 = e1000RegR(0x5400);
        const rah0 = e1000RegR(0x5404);
        var e_mac: [6]u8 = .{
            @truncate(ral0),
            @truncate(ral0 >> 8),
            @truncate(ral0 >> 16),
            @truncate(ral0 >> 24),
            @truncate(rah0),
            @truncate(rah0 >> 8),
        };
        var mac_ok = false;
        for (e_mac) |b| {
            if (b != 0 and b != 0xFF) mac_ok = true;
        }
        if (!mac_ok) {
            if (e1000ReadEeprom(0)) |w0| {
                if (e1000ReadEeprom(1)) |w1| {
                    if (e1000ReadEeprom(2)) |w2| {
                        e_mac = .{ @truncate(w0), @truncate(w0 >> 8), @truncate(w1), @truncate(w1 >> 8), @truncate(w2), @truncate(w2 >> 8) };
                        for (e_mac) |b| {
                            if (b != 0 and b != 0xFF) mac_ok = true;
                        }
                    }
                }
            }
        }
        if (mac_ok) {
            g_our_mac = e_mac;
        } else {
            seedSyntheticMac(token, &g_our_mac);
        }
        e1000RegW(0x5400, @as(u32, g_our_mac[0]) | (@as(u32, g_our_mac[1]) << 8) | (@as(u32, g_our_mac[2]) << 16) | (@as(u32, g_our_mac[3]) << 24));
        e1000RegW(0x5404, (@as(u32, g_our_mac[4]) | (@as(u32, g_our_mac[5]) << 8)) | (1 << 31));
        lib.serialWrite("netd: MAC=");
        writeMacAddressLine(&g_our_mac);
        deriveLinkLocal(&g_our_mac, &g_our_ipv6);
        lib.serialWrite("netd: link-local IPv6 assigned\n");

        // Program RX & TX descriptor rings
        const rx_descs: [*]volatile E1000RxDesc = lib.ptrFrom([*]volatile E1000RxDesc, E1000_RX_DESC_VA);
        for (0..E1000_NUM_RX) |ri| {
            rx_descs[ri] = .{
                .addr = g_e1000_rxbuf_phys + @as(u64, ri) * 2048,
                .length = 0,
                .csum = 0,
                .status = 0,
                .errors = 0,
                .special = 0,
            };
        }
        e1000RegW(0x2800, @truncate(g_e1000_rx_ring_phys));
        e1000RegW(0x2804, @truncate(g_e1000_rx_ring_phys >> 32));
        e1000RegW(0x2808, @intCast(E1000_NUM_RX * @sizeOf(E1000RxDesc)));
        e1000RegW(0x2810, 0);
        e1000RegW(0x2818, E1000_NUM_RX - 1);
        g_e1000_rx_cur = 0;
        e1000RegW(0x0100, (1 << 1) | (1 << 15) | (1 << 26)); // RCTL: EN | BAM | SECRC

        const tx_descs: [*]volatile E1000TxDesc = lib.ptrFrom([*]volatile E1000TxDesc, E1000_TX_DESC_VA);
        for (0..E1000_NUM_TX) |ti| {
            tx_descs[ti] = .{ .addr = 0, .length = 0, .cso = 0, .cmd = 0, .status = 1, .css = 0, .special = 0 };
        }
        e1000RegW(0x3800, @truncate(g_e1000_tx_ring_phys));
        e1000RegW(0x3804, @truncate(g_e1000_tx_ring_phys >> 32));
        e1000RegW(0x3808, @intCast(E1000_NUM_TX * @sizeOf(E1000TxDesc)));
        e1000RegW(0x3810, 0);
        e1000RegW(0x3818, 0);
        g_e1000_tx_tail = 0;
        e1000RegW(0x0400, (1 << 1) | (1 << 3) | (0x0F << 4) | (0x40 << 12)); // TCTL: EN | PSP | CT | COLD

        g_nic_kind = .e1000;
        lib.serialWrite("netd: Intel e1000 NIC ready\n");
    } else if (!found) {
        lib.serialWrite("netd: no virtio-net found; entering fallback loop\n");
        const dma_base_phys = lib.syscall(SYS_ALLOC_DMA, 16, 0, token);
        if (dma_base_phys != 0) {
            g_tx_dipc_scratch_phys = dma_base_phys + 9 * PAGE_SIZE;
            g_tx_control_outbox_phys = dma_base_phys + 10 * PAGE_SIZE;
            g_rx_dipc_scratch_phys = dma_base_phys + 11 * PAGE_SIZE;
            g_rx_control_outbox_phys = dma_base_phys + 12 * PAGE_SIZE;
        }
        seedSyntheticMac(token, &g_our_mac);
        deriveLinkLocal(&g_our_mac, &g_our_ipv6);
        _ = lib.syscall(SYS_REGISTER, 0, @backingInt(lib.ReservedEndpoint.netd), token);
        lib.serialWrite("netd: registered\n");
        while (true) {
            if (!pollDipc(token)) {
                _ = lib.syscall(SYS_YIELD, 0, 0, token);
                lib.cpuRelax();
            }
        }
    }

    if (found) {
        lib.serialWrite("netd: virtio-net at ");
        printHex(found_dev);
        lib.serialWrite("\n");

        // Enable PCI I/O space (bit 0) and Bus-Mastering (bit 2) for DMA.
        const pci_cmd = @as(u16, @truncate(pciRead(found_bus, found_dev, found_func, 0x04, 2, token)));
        pciWrite(found_bus, found_dev, found_func, 0x04, 2, pci_cmd | 0x0005, token);

        // Read BAR0 (IO BAR for legacy virtio).
        const bar0_raw: u32 = @truncate(pciRead(found_bus, found_dev, found_func, 0x10, 4, token));
        if ((bar0_raw & 1) != 1) {
            lib.serialWrite("netd: BAR0 is MMIO, not IO — not legacy virtio, giving up\n");
            while (true) lib.cpuRelax();
        }
        g_io_base = @truncate(bar0_raw & 0xFFFC);
        lib.serialWrite("netd: IO base=");
        printHex(g_io_base);
        lib.serialWrite("\n");

        // Reset device.
        outb(g_io_base + VIRTIO_PCI_STATUS, 0);
        outb(g_io_base + VIRTIO_PCI_STATUS, STATUS_ACKNOWLEDGE);
        outb(g_io_base + VIRTIO_PCI_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER);
        lib.serialWrite("netd: stage reset\n");

        // Negotiate features (accept none beyond basic).
        lib.serialWrite("netd: stage features\n");
        _ = inl(g_io_base + VIRTIO_PCI_HOST_FEATURES);
        outl(g_io_base + VIRTIO_PCI_GUEST_FEATURES, 0);

        // Allocate 16 contiguous DMA pages:
        // rings(0-8), tx_scratch(9), tx_outbox(10), rx_scratch(11), rx_outbox(12), stack(13-14, top=15).
        const dma_base_phys = lib.syscall(SYS_ALLOC_DMA, 16, 0, token);
        if (dma_base_phys == 0) {
            lib.serialWrite("netd: DMA alloc failed\n");
            while (true) lib.cpuRelax();
        }

        g_rx_ring_phys = dma_base_phys + 0 * PAGE_SIZE;
        g_tx_ring_phys = dma_base_phys + 3 * PAGE_SIZE;
        g_rxbuf_phys = dma_base_phys + 6 * PAGE_SIZE;
        g_txbuf_phys = dma_base_phys + 8 * PAGE_SIZE;
        g_tx_dipc_scratch_phys = dma_base_phys + 9 * PAGE_SIZE;
        g_tx_control_outbox_phys = dma_base_phys + 10 * PAGE_SIZE;
        g_rx_dipc_scratch_phys = dma_base_phys + 11 * PAGE_SIZE;
        g_rx_control_outbox_phys = dma_base_phys + 12 * PAGE_SIZE;
        const rx_poller_stack_phys = dma_base_phys + 13 * PAGE_SIZE;
        _ = rx_poller_stack_phys;

        lib.serialWrite("netd: stage dma ok\n");

        // Setup RX queue (queue 0).
        outw(g_io_base + VIRTIO_PCI_QUEUE_SEL, 0);
        _ = inw(g_io_base + VIRTIO_PCI_QUEUE_SIZE);
        outl(g_io_base + VIRTIO_PCI_QUEUE_ADDR, @truncate(g_rx_ring_phys >> 12));
        lib.serialWrite("netd: stage rx_queue\n");

        // Setup TX queue (queue 1).
        outw(g_io_base + VIRTIO_PCI_QUEUE_SEL, 1);
        _ = inw(g_io_base + VIRTIO_PCI_QUEUE_SIZE);
        outl(g_io_base + VIRTIO_PCI_QUEUE_ADDR, @truncate(g_tx_ring_phys >> 12));
        lib.serialWrite("netd: stage tx_queue\n");

        var hw_mac: [6]u8 = undefined;
        const mac_lo = inl(g_io_base + VIRTIO_NET_MAC_OFFSET);
        const mac_hi = inw(g_io_base + VIRTIO_NET_MAC_OFFSET + 4);
        hw_mac[0] = @truncate(mac_lo);
        hw_mac[1] = @truncate(mac_lo >> 8);
        hw_mac[2] = @truncate(mac_lo >> 16);
        hw_mac[3] = @truncate(mac_lo >> 24);
        hw_mac[4] = @truncate(mac_hi);
        hw_mac[5] = @truncate(mac_hi >> 8);
        var valid_hw_mac = false;
        for (hw_mac) |b| {
            if (b != 0 and b != 0xFF) valid_hw_mac = true;
        }
        if (valid_hw_mac) {
            g_our_mac = hw_mac;
        } else {
            seedSyntheticMac(token, &g_our_mac);
        }
        lib.serialWrite("netd: MAC=");
        writeMacAddressLine(&g_our_mac);

        // Derive link-local IPv6 address from MAC (EUI-64 per RFC 4291).
        deriveLinkLocal(&g_our_mac, &g_our_ipv6);
        lib.serialWrite("netd: link-local IPv6 assigned\n");

        // Mark Virtio device live, THEN fill RX descriptors and notify queue.
        outb(g_io_base + VIRTIO_PCI_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_DRIVER_OK);
        lib.serialWrite("netd: stage driver_ok\n");
        fillRxQueue();
        g_nic_kind = .virtio_net;
    }

    _ = lib.syscall(SYS_REGISTER, 0, @backingInt(lib.ReservedEndpoint.netd), token);
    lib.serialWrite("netd: registered\n");

    lib.serialWrite("netd: publishing kernel node address...\n");
    if (publishKernelNodeAddress(bs, token)) {
        lib.serialWrite("netd: published kernel node address\n");
    } else {
        lib.serialWrite("netd: failed to publish kernel node address\n");
    }

    sendUnsolicitedNA();

    // Spawn dedicated RX poller thread (stack top at slot 15)
    const stack_top: u64 = DMA_BASE_VA + 15 * PAGE_SIZE;
    const tid = lib.spawnThread(&rxPollerLoop, stack_top, token);
    if (tid != 0xFFFFFFFF) {
        lib.serialWrite("netd: rx-poller thread spawned tid=");
        printHex(tid);
        lib.serialWrite("\n");
    } else {
        lib.serialWrite("netd: rx-poller spawn failed\n");
    }

    lib.serialWrite("netd: NIC ready, entering DIPC/NIC event loop\n");

    // Send initial peer announcement immediately upon entering event loop
    if (g_tx_control_outbox_phys != 0) {
        _ = sendSelfPeerAnnouncement(&IPV6_ALL_NODES_MULTICAST);
    }

    var poll_counter: u32 = 0;
    while (true) {
        poll_counter +%= 1;
        if (poll_counter % 10 == 0 and g_tx_control_outbox_phys != 0) {
            _ = sendSelfPeerAnnouncement(&IPV6_ALL_NODES_MULTICAST);
        }
        if (poll_counter % 80 == 0 and g_overlay_rx_verified < 2) {
            for (&g_peer_table) |*peer_entry| {
                if (!peer_entry.valid or !isRemoteDipcSource(&peer_entry.node_addr, &g_our_ipv6)) continue;
                if (isZeroMac(&peer_entry.mac)) continue;
                var probe: [64]u8 = @splat(0);
                @memcpy(probe[0..6], &peer_entry.mac);
                @memcpy(probe[6..12], &g_our_mac);
                probe[12] = 0x86;
                probe[13] = 0xDD;
                const tag_str = "CATENARY-OVERLAY-PROBE";
                @memcpy(probe[14 .. 14 + tag_str.len], tag_str);
                _ = sendOverlayFrameToPeer(&peer_entry.node_addr, OVERLAY_SEGMENT_DEFAULT, 1, 1, 1, &probe);
            }
        }
        if (!pollDipc(token)) {
            _ = lib.syscall(SYS_YIELD, 0, 0, token);
            lib.cpuRelax();
        }
    }
}

export fn _user_start() callconv(.c) noreturn {
    umain();
    while (true) {}
}

test "switch binding request reports revisions and rejects invalid updates" {
    var switcher: virtual_switch.Switch = .{};
    const attach = netd_proto.SwitchPortAttachPayload{
        .vmid = 7,
        .segment = 1,
        .mac = netd_proto.hostAssignedMac(7),
        .ipv4_count = 0,
        .ipv6_count = 0,
    };
    const initial = applySwitchPortAttach(&switcher, &attach);
    try std.testing.expectEqual(netd_proto.SwitchConfigStatus.ok, initial.status);
    try std.testing.expectEqual(@as(u64, 1), initial.policy_revision);

    var request = netd_proto.SwitchBindingsReplacePayload{
        .vmid = 7,
        .generation = initial.generation,
        .expected_revision = 1,
        .request_id = 42,
        .ipv4_count = 1,
        .ipv6_count = 1,
    };
    request.ipv4_addresses[0] = .{ 10, 0, 0, 7 };
    request.ipv6_addresses[0] = .{ 0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7 };
    const updated = applySwitchBindings(&switcher, &request);
    try std.testing.expectEqual(netd_proto.SwitchConfigStatus.ok, updated.status);
    try std.testing.expectEqual(@as(u64, 42), updated.request_id);
    try std.testing.expectEqual(@as(u64, 2), updated.policy_revision);
    try std.testing.expectEqual(@as(u64, 2), applySwitchBindings(&switcher, &request).policy_revision);
    const attach_retry = applySwitchPortAttach(&switcher, &attach);
    try std.testing.expectEqual(initial.generation, attach_retry.generation);
    try std.testing.expectEqual(@as(u64, 2), attach_retry.policy_revision);

    request.generation += 1;
    try std.testing.expectEqual(netd_proto.SwitchConfigStatus.stale, applySwitchBindings(&switcher, &request).status);
    request.generation = initial.generation;
    request.expected_revision = 2;
    request.ipv4_count = 5;
    try std.testing.expectEqual(netd_proto.SwitchConfigStatus.invalid, applySwitchBindings(&switcher, &request).status);
    try std.testing.expectEqual(@as(?u64, 2), switcher.policyRevision(7, initial.generation));
}

test "wire DIPC source cannot impersonate a local or unspecified node" {
    const local = [_]u8{ 0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    const remote = [_]u8{ 0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 };
    const loopback = lib.Ipv6Addr.loopback();
    const unspecified: [16]u8 = @splat(0);
    try std.testing.expect(isRemoteDipcSource(&remote, &local));
    try std.testing.expect(!isRemoteDipcSource(&local, &local));
    try std.testing.expect(!isRemoteDipcSource(&loopback.bytes, &local));
    try std.testing.expect(!isRemoteDipcSource(&unspecified, &local));
    try std.testing.expect(isRemoteDipcClaim(&remote, &remote, &local));
    try std.testing.expect(!isRemoteDipcClaim(&remote, &local, &local));
    try std.testing.expect(!isRemoteDipcClaim(&remote, &loopback.bytes, &local));
    try std.testing.expect(!isRemoteDipcClaim(&loopback.bytes, &loopback.bytes, &local));
}

test "netd rule updates are revision-checked and fail closed" {
    var switcher: virtual_switch.Switch = .{};
    const attach = netd_proto.SwitchPortAttachPayload{
        .vmid = 5,
        .segment = 1,
        .mac = netd_proto.hostAssignedMac(5),
        .ipv4_count = 0,
        .ipv6_count = 0,
    };
    const initial = applySwitchPortAttach(&switcher, &attach);
    var request = netd_proto.SwitchRuleUpdatePayload{
        .vmid = 5,
        .action = netd_proto.SWITCH_RULE_ADD_EGRESS,
        .ip_version = 4,
        .protocol = 17,
        .generation = initial.generation,
        .expected_revision = initial.policy_revision,
        .request_id = 9,
        .destination_port_first = 53,
        .destination_port_last = 53,
    };
    request.destination[0..4].* = .{ 10, 77, 0, 2 };

    const added = applySwitchRuleUpdate(&switcher, &request);
    try std.testing.expectEqual(netd_proto.SwitchConfigStatus.ok, added.status);
    try std.testing.expectEqual(@as(u64, 2), added.policy_revision);
    try std.testing.expectEqual(@as(u64, 9), added.request_id);

    // Replaying the same request is stale (revision moved) and does not change policy.
    try std.testing.expectEqual(netd_proto.SwitchConfigStatus.stale, applySwitchRuleUpdate(&switcher, &request).status);
    try std.testing.expectEqual(@as(?u64, 2), switcher.policyRevision(5, initial.generation));

    request.expected_revision = 2;
    try std.testing.expectEqual(netd_proto.SwitchConfigStatus.invalid, applySwitchRuleUpdate(&switcher, &request).status);
    request.action = 7;
    try std.testing.expectEqual(netd_proto.SwitchConfigStatus.invalid, applySwitchRuleUpdate(&switcher, &request).status);
    request.action = netd_proto.SWITCH_RULE_CLEAR;
    const cleared = applySwitchRuleUpdate(&switcher, &request);
    try std.testing.expectEqual(netd_proto.SwitchConfigStatus.ok, cleared.status);
    try std.testing.expectEqual(@as(u64, 3), cleared.policy_revision);
}
