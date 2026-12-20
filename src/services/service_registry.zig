const std = @import("std");
const dipc = @import("../ipc/dipc.zig");
const service_bootstrap = @import("service_bootstrap.zig");
const trust = @import("../kernel/trust.zig");

pub const MAX_SERVICES: usize = 32;

pub const ServiceState = enum(u8) {
    empty = 0,
    reserved = 1,
    launched = 2,
    registered = 3,
    active = 4,
    exited = 5,
    faulted = 6,
};

pub const Slot = struct {
    in_use: bool = false,
    service_id: u32 = 0,
    class: service_bootstrap.ProcessClass = .user_service,
    kind: service_bootstrap.ServiceKind = .netd,
    user_id: service_bootstrap.UserId = .core,
    is_remote: bool = false,
    remote_node: dipc.Ipv6Addr = dipc.Ipv6Addr{ .bytes = @splat(0) },
    runtime_mode: service_bootstrap.RuntimeMode = .oneshot,
    state: ServiceState = .empty,
    entry_rip: u64 = 0,
    stack_top: u64 = 0,
    bootstrap_page_phys: u64 = 0,
    capability_token: u64 = 0,
    capability_revoked: bool = false,
    generation: u32 = 1,
    fault_count: u32 = 0,
    last_exit_code: u64 = 0,
    last_fault_code: u64 = 0,
    last_fault_addr: u64 = 0,
    heartbeat_count: u64 = 0,
    pml4_phys: u64 = 0,
    /// Physical address of the DIPC page currently mapped at the service's
    /// receive window VA (0x7F00_0000_0000). Cleared when the page is freed.
    receive_page_phys: u64 = 0,
    /// Physical pages delivered to this service via SYS_RECV/SYS_TRY_RECV
    /// awaiting SYS_MAP_RECV or SYS_FREE_PAGE.
    pending_recv_pages: [16]u64 = @splat(0),
    /// Physical pages owned by this service in its 16-slot DMA window.
    dma_pages: [16]u64 = @splat(0),
    /// Next anonymous heap virtual address for SYS_MMAP (16 MiB cap per service).
    heap_next_va: u64 = 0x0000_6000_0000_0000,
    /// Number of DIPC pages currently in-flight from this service.
    /// Used for rate limiting to prevent resource exhaustion.
    inflight_dipc_pages: u32 = 0,
};

var slots: [MAX_SERVICES]Slot = undefined;
var next_service_id: u32 = 1;
var initialized: bool = false;
var capability_secret: u64 = 0;
var capability_nonce: u64 = 1;

const MANIFEST_MAGIC: u64 = 0x4341544D414E4946;

fn serialWrite(s: []const u8) void {
    const cpu = @import("../arch.zig").cpu;
    for (s) |c| {
        cpu.outb(0x3F8, c);
    }
}

fn printHex(n: u64) void {
    const hex = "0123456789ABCDEF";
    var shift: u6 = 60;
    while (true) {
        const nibble: usize = @intCast((n >> shift) & 0xF);
        serialWrite(hex[nibble..][0..1]);
        if (shift == 0) break;
        shift -= 4;
    }
}

fn refreshCapabilitySecret() void {
    if (trust.global_manifest_ptr.magic == MANIFEST_MAGIC) {
        const manifest = trust.global_manifest_ptr.*;
        capability_secret = manifest.capability_seed ^ 0xA53C_9E17_DF42_B68D;
        return;
    }

    if (capability_secret == 0) {
        capability_secret = 0x93A6_1CF2_B47D_E905;
    }
}

fn mix64(x0: u64) u64 {
    var x = x0;
    x ^= x >> 30;
    x *%= 0xBF58_476D_1CE4_E5B9;
    x ^= x >> 27;
    x *%= 0x94D0_49BB_1331_11EB;
    x ^= x >> 31;
    return x;
}

fn deriveCapabilityToken(service_id: u32) u64 {
    const base = capability_secret ^ (@as(u64, service_id) << 32) ^ capability_nonce;
    var token = mix64(base);
    if (token == 0) token = 1;
    return token;
}

pub fn init() void {
    refreshCapabilitySecret();
    for (0..MAX_SERVICES) |i| slots[i] = Slot{};
    next_service_id = 1;
    capability_nonce = 1;
    initialized = true;
}

fn ensureInit() void {
    if (!initialized) init();
}

pub fn registerRemoteService(service_id: u32, kind_val: u16, state: u8, remote_node: dipc.Ipv6Addr) bool {
    ensureInit();
    const parsed_state = std.enums.fromInt(ServiceState, state) orelse return false;
    const parsed_kind = std.enums.fromInt(service_bootstrap.ServiceKind, kind_val) orelse return false;
    // Try to find if we already track this remote service
    for (0..MAX_SERVICES) |i| {
        if (slots[i].in_use and slots[i].service_id == service_id and slots[i].is_remote) {
            slots[i].state = parsed_state;
            slots[i].remote_node = remote_node;
            return true;
        }
    }
    // Find an empty slot
    for (0..MAX_SERVICES) |i| {
        if (!slots[i].in_use) {
            slots[i] = Slot{
                .in_use = true,
                .is_remote = true,
                .service_id = service_id,
                .kind = parsed_kind,
                .remote_node = remote_node,
                .state = parsed_state,
            };
            return true;
        }
    }
    return false;
}

pub fn reserve(kind: service_bootstrap.ServiceKind, user_id: service_bootstrap.UserId) ?u32 {
    const allocation = reserveWithToken(kind, user_id) orelse return null;
    return allocation.service_id;
}

pub fn reserveWithToken(
    kind: service_bootstrap.ServiceKind,
    user_id: service_bootstrap.UserId,
) ?struct { service_id: u32, capability_token: u64 } {
    ensureInit();
    refreshCapabilitySecret();
    for (0..MAX_SERVICES) |i| {
        if (!slots[i].in_use) {
            const service_id = next_service_id;
            const token = deriveCapabilityToken(service_id);
            next_service_id += 1;
            capability_nonce += 1;
            slots[i] = Slot{
                .in_use = true,
                .service_id = service_id,
                .kind = kind,
                .user_id = user_id,
                .state = .reserved,
                .capability_token = token,
                .capability_revoked = false,
            };
            return .{ .service_id = service_id, .capability_token = token };
        }
    }
    return null;
}

pub fn getCapabilityToken(service_id: u32) u64 {
    ensureInit();
    for (0..MAX_SERVICES) |i| {
        const slot = slots[i];
        if (slot.in_use and slot.service_id == service_id) return slot.capability_token;
    }
    return 0;
}

pub fn verifyCapability(service_id: u32, token: u64) bool {
    if (token == 0) return false;
    ensureInit();
    for (0..MAX_SERVICES) |i| {
        const slot = slots[i];
        if (slot.in_use and slot.service_id == service_id) {
            return (!slot.capability_revoked and slot.capability_token == token);
        }
    }
    return false;
}

pub fn serviceIdForCapability(token: u64) ?u32 {
    if (token == 0) return null;
    ensureInit();
    for (0..MAX_SERVICES) |i| {
        const slot = slots[i];
        if (slot.in_use and !slot.capability_revoked and slot.capability_token == token) return slot.service_id;
    }
    return null;
}

pub fn revokeCapability(service_id: u32) bool {
    ensureInit();
    const slot = findMutable(service_id) orelse return false;
    slot.capability_revoked = true;
    return true;
}

pub fn rotateCapability(service_id: u32) ?u64 {
    ensureInit();
    refreshCapabilitySecret();
    const slot = findMutable(service_id) orelse return null;
    capability_nonce += 1;
    slot.capability_token = deriveCapabilityToken(service_id);
    slot.capability_revoked = false;
    return slot.capability_token;
}

pub fn ensureService(kind: service_bootstrap.ServiceKind, user_id: service_bootstrap.UserId) ?u32 {
    ensureInit();
    for (0..MAX_SERVICES) |i| {
        const slot = slots[i];
        if (slot.in_use and slot.kind == kind) return slot.service_id;
    }
    return reserve(kind, user_id);
}

pub fn bindLaunch(
    service_id: u32,
    runtime_mode: service_bootstrap.RuntimeMode,
    entry_rip: u64,
    stack_top: u64,
    pml4_phys: u64,
    bootstrap_page_phys: u64,
) bool {
    ensureInit();
    const slot = findMutable(service_id) orelse return false;
    slot.runtime_mode = runtime_mode;
    slot.entry_rip = entry_rip;
    slot.stack_top = stack_top;
    slot.pml4_phys = pml4_phys;
    slot.bootstrap_page_phys = bootstrap_page_phys;
    slot.last_exit_code = 0;
    slot.last_fault_code = 0;
    slot.last_fault_addr = 0;
    slot.state = .launched;
    return true;
}

pub fn getTaskBoundAddressSpace(service_id: u32) ?u64 {
    ensureInit();
    for (0..MAX_SERVICES) |i| {
        const slot = slots[i];
        if (slot.in_use and slot.service_id == service_id) return slot.pml4_phys;
    }
    return null;
}

pub fn markRegistered(service_id: u32) bool {
    ensureInit();
    const slot = findMutable(service_id) orelse return false;
    slot.state = .registered;
    return true;
}

pub fn markHeartbeat(service_id: u32) bool {
    ensureInit();
    const slot = findMutable(service_id) orelse return false;
    slot.heartbeat_count += 1;
    return true;
}

pub fn markExited(service_id: u32, exit_code: u64) bool {
    ensureInit();
    const slot = findMutable(service_id) orelse return false;
    slot.last_exit_code = exit_code;
    slot.state = .exited;
    return true;
}

pub fn markFaulted(service_id: u32, fault_code: u64, fault_addr: u64) bool {
    ensureInit();
    const slot = findMutable(service_id) orelse return false;
    slot.last_fault_code = fault_code;
    slot.last_fault_addr = fault_addr;
    slot.fault_count +|= 1;
    slot.capability_revoked = true;
    slot.state = .faulted;
    return true;
}

/// Prepare a `.faulted` or `.exited` service slot for supervisor restart:
/// increments its generation, clears stale IPC accounting, rotates to a fresh
/// capability token, and resets state to `.reserved`.
pub fn prepareRestart(service_id: u32) ?u64 {
    ensureInit();
    const slot = findMutable(service_id) orelse return null;
    if (slot.state != .faulted and slot.state != .exited) return null;
    slot.generation +|= 1;
    slot.inflight_dipc_pages = 0;
    slot.receive_page_phys = 0;
    slot.pending_recv_pages = @splat(0);
    slot.dma_pages = @splat(0);
    slot.pml4_phys = 0;
    slot.bootstrap_page_phys = 0;
    slot.heap_next_va = 0x0000_6000_0000_0000;
    slot.state = .reserved;
    return rotateCapability(service_id);
}

pub const LocalServiceBinding = struct {
    service_id: u32,
    generation: u32,
};

pub fn findLocalByKind(kind: service_bootstrap.ServiceKind) ?LocalServiceBinding {
    ensureInit();
    for (0..MAX_SERVICES) |i| {
        const slot = slots[i];
        if (slot.in_use and !slot.is_remote and slot.kind == kind) {
            return .{
                .service_id = slot.service_id,
                .generation = slot.generation,
            };
        }
    }
    return null;
}

pub fn lookup(service_id: u32) ?Slot {
    ensureInit();
    for (0..MAX_SERVICES) |i| {
        const slot = slots[i];
        if (slot.in_use and slot.service_id == service_id) return slot;
    }
    return null;
}

fn findMutable(service_id: u32) ?*Slot {
    for (0..MAX_SERVICES) |i| {
        if (slots[i].in_use and slots[i].service_id == service_id) return &slots[i];
    }
    return null;
}
pub fn getServiceKind(service_id: u32) ?service_bootstrap.ServiceKind {
    ensureInit();
    for (0..MAX_SERVICES) |i| {
        const slot = slots[i];
        if (slot.in_use and slot.service_id == service_id) return slot.kind;
    }
    return null;
}

pub fn updateServiceState(service_id: u32, state: ServiceState) bool {
    ensureInit();
    const slot = findMutable(service_id) orelse return false;
    slot.state = state;
    return true;
}

pub fn getLaunchDescriptor(service_id: u32) ?struct {
    entry_rip: u64,
    stack_top: u64,
    bootstrap_page_phys: u64,
} {
    ensureInit();
    for (0..MAX_SERVICES) |i| {
        const slot = slots[i];
        if (slot.in_use and slot.service_id == service_id) {
            return .{
                .entry_rip = slot.entry_rip,
                .stack_top = slot.stack_top,
                .bootstrap_page_phys = slot.bootstrap_page_phys,
            };
        }
    }
    return null;
}
pub fn setRecvPage(service_id: u32, phys: u64) void {
    const slot = findMutable(service_id) orelse return;
    slot.receive_page_phys = phys;
}

/// Clears the stored recv page phys and returns the old value (0 if none).
pub fn clearRecvPage(service_id: u32) u64 {
    const slot = findMutable(service_id) orelse return 0;
    const old = slot.receive_page_phys;
    slot.receive_page_phys = 0;
    return old;
}

/// Record a physical page delivered to this service via SYS_RECV/SYS_TRY_RECV.
pub fn recordDeliveredRecvPage(service_id: u32, phys: u64) void {
    if (phys == 0) return;
    const slot = findMutable(service_id) orelse return;
    for (&slot.pending_recv_pages) |*p| {
        if (p.* == phys) return;
    }
    for (&slot.pending_recv_pages) |*p| {
        if (p.* == 0) {
            p.* = phys;
            return;
        }
    }
    slot.pending_recv_pages[0] = phys;
}

/// Consume a previously delivered receive page owned by this service.
pub fn consumeDeliveredRecvPage(service_id: u32, phys: u64) bool {
    if (phys == 0) return false;
    const slot = findMutable(service_id) orelse return false;
    for (&slot.pending_recv_pages) |*p| {
        if (p.* == phys) {
            p.* = 0;
            return true;
        }
    }
    return false;
}

/// Record a DMA physical page mapped into `slot_idx` (0..15) for this service.
/// Returns the page previously recorded in that slot (0 if none) so the caller
/// can return it to the PMM instead of leaking it.
pub fn recordDmaSlot(service_id: u32, slot_idx: u32, phys: u64) u64 {
    if (slot_idx >= 16) return 0;
    const slot = findMutable(service_id) orelse return 0;
    const old = slot.dma_pages[slot_idx];
    slot.dma_pages[slot_idx] = phys & ~@as(u64, 0xFFF);
    return old;
}

/// Returns true iff `phys_page` (page-aligned) is a DMA page owned by `service_id`.
pub fn ownsDmaPage(service_id: u32, phys_page: u64) bool {
    if (phys_page == 0) return false;
    const aligned = phys_page & ~@as(u64, 0xFFF);
    const slot = findMutable(service_id) orelse return false;
    for (slot.dma_pages) |p| {
        if (p != 0 and p == aligned) return true;
    }
    return false;
}

/// Reserve a contiguous virtual range in this service's anonymous heap arena (0x6000_0000_0000..+16MiB).
pub fn reserveHeapRange(service_id: u32, num_pages: u32) ?u64 {
    if (num_pages == 0 or num_pages > 64) return null;
    const HEAP_LIMIT: u64 = 0x0000_6000_0100_0000; // 16 MiB per service
    const slot = findMutable(service_id) orelse return null;
    const bytes = @as(u64, num_pages) * 4096;
    if (slot.heap_next_va > HEAP_LIMIT or bytes > HEAP_LIMIT - slot.heap_next_va) return null;
    const base = slot.heap_next_va;
    slot.heap_next_va += bytes;
    return base;
}

/// Copy all non-zero DMA physical pages owned by `service_id` without clearing them.
pub fn getDmaPages(service_id: u32, out: *[16]u64) usize {
    const slot = findMutable(service_id) orelse return 0;
    var count: usize = 0;
    for (slot.dma_pages) |p| {
        if (p != 0) {
            out[count] = p;
            count += 1;
        }
    }
    return count;
}

/// Drain and clear all DMA physical pages owned by `service_id` (used on fault teardown).
pub fn drainDmaPages(service_id: u32, out: *[16]u64) usize {
    const slot = findMutable(service_id) orelse return 0;
    var count: usize = 0;
    for (&slot.dma_pages) |*p| {
        if (p.* != 0) {
            out[count] = p.*;
            p.* = 0;
            count += 1;
        }
    }
    return count;
}

/// Clear and return the bound user PML4 physical address for `service_id`.
pub fn clearBoundAddressSpace(service_id: u32) u64 {
    const slot = findMutable(service_id) orelse return 0;
    const old = slot.pml4_phys;
    slot.pml4_phys = 0;
    return old;
}

/// Drain all pending delivered receive pages for `service_id` (used on fault/exit cleanup).
pub fn drainPendingRecvPages(service_id: u32, out: *[16]u64) usize {
    const slot = findMutable(service_id) orelse return 0;
    var count: usize = 0;
    for (&slot.pending_recv_pages) |*p| {
        if (p.* != 0) {
            out[count] = p.*;
            p.* = 0;
            count += 1;
        }
    }
    return count;
}

/// Return the slot at index `i` (0 … MAX_SERVICES-1) by value, or null if
/// the index is out of range. The shell and diagnostics code uses this to
/// iterate all slots without exposing the raw array.
pub fn getSlotByIndex(i: usize) ?Slot {
    if (i >= MAX_SERVICES) return null;
    return slots[i];
}

/// Maximum number of DIPC pages a single service may have in-flight
/// before new sends are rejected. Prevents a malicious service from
/// exhausting the PMM.
pub const MAX_INFLIGHT_DIPC_PAGES: u32 = 64;

/// Try to increment the in-flight page count for a service.
/// Returns false if the limit would be exceeded.
pub fn acquireDipcSlot(service_id: u32) bool {
    const slot = findMutable(service_id) orelse return false;
    if (slot.inflight_dipc_pages >= MAX_INFLIGHT_DIPC_PAGES) return false;
    slot.inflight_dipc_pages += 1;
    return true;
}

/// Decrement the in-flight page count when a page is freed or delivered.
pub fn releaseDipcSlot(service_id: u32) void {
    const slot = findMutable(service_id) orelse return;
    if (slot.inflight_dipc_pages > 0) slot.inflight_dipc_pages -= 1;
}

test "registerRemoteService stores remote node address" {
    init();

    var remote_node = dipc.Ipv6Addr{ .bytes = @splat(0) };
    remote_node.bytes[0] = 0x20;
    remote_node.bytes[1] = 0x01;
    remote_node.bytes[15] = 0x55;

    try std.testing.expect(registerRemoteService(77, @backingInt(service_bootstrap.ServiceKind.netd), @backingInt(ServiceState.active), remote_node));

    const slot = lookup(77) orelse return error.TestUnexpectedResult;
    try std.testing.expect(slot.is_remote);
    try std.testing.expect(dipc.Ipv6Addr.eql(slot.remote_node, remote_node));
}

test "DMA and delivered recv page ownership tracking rejects foreign physical pages" {
    init();
    const sid = reserve(.windowd, .core) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!ownsDmaPage(sid, 0x200000));
    _ = recordDmaSlot(sid, 0, 0x200000);
    try std.testing.expect(ownsDmaPage(sid, 0x200000));
    try std.testing.expect(!ownsDmaPage(sid, 0x201000));

    try std.testing.expect(!consumeDeliveredRecvPage(sid, 0x300000));
    recordDeliveredRecvPage(sid, 0x300000);
    try std.testing.expect(consumeDeliveredRecvPage(sid, 0x300000));
    try std.testing.expect(!consumeDeliveredRecvPage(sid, 0x300000));

    // Reject invalid remote enum values safely.
    const zero_node = dipc.Ipv6Addr{ .bytes = @splat(0) };
    try std.testing.expect(!registerRemoteService(99, 9999, 0, zero_node));
    try std.testing.expect(!registerRemoteService(99, @backingInt(service_bootstrap.ServiceKind.netd), 255, zero_node));

    // Verify per-service SYS_MMAP heap reservation bounds.
    const h0 = reserveHeapRange(sid, 4) orelse return error.TestUnexpectedResult;
    const h1 = reserveHeapRange(sid, 2) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(h0 + 4 * 4096, h1);
    try std.testing.expectEqual(@as(?u64, null), reserveHeapRange(sid, 0));
    try std.testing.expectEqual(@as(?u64, null), reserveHeapRange(sid, 65));
}

test "service fault revokes capability and prepareRestart bumps generation with fresh token" {
    init();
    const res = reserveWithToken(.netd, .core) orelse return error.TestUnexpectedResult;
    try std.testing.expect(markRegistered(res.service_id));
    try std.testing.expect(updateServiceState(res.service_id, .active));
    // Healthy active service cannot be restarted
    try std.testing.expectEqual(@as(?u64, null), prepareRestart(res.service_id));

    // Faulting revokes the capability token immediately and increments fault_count
    try std.testing.expect(markFaulted(res.service_id, 0x0E, 0xDEADBEEF));
    try std.testing.expect(!verifyCapability(res.service_id, res.capability_token));
    try std.testing.expectEqual(@as(?u32, null), serviceIdForCapability(res.capability_token));
    const faulted = lookup(res.service_id).?;
    try std.testing.expectEqual(ServiceState.faulted, faulted.state);
    try std.testing.expectEqual(@as(u32, 1), faulted.fault_count);
    try std.testing.expectEqual(@as(u32, 1), faulted.generation);

    // Supervisor restart rotates capability and increments generation
    const new_token = prepareRestart(res.service_id) orelse return error.TestUnexpectedResult;
    try std.testing.expect(new_token != res.capability_token);
    try std.testing.expect(!verifyCapability(res.service_id, res.capability_token));
    try std.testing.expect(verifyCapability(res.service_id, new_token));
    const restarted = lookup(res.service_id).?;
    try std.testing.expectEqual(ServiceState.reserved, restarted.state);
    try std.testing.expectEqual(@as(u32, 2), restarted.generation);

    // Multi-generation restart cycle increments fault_count and rotates tokens distinctly
    try std.testing.expect(updateServiceState(res.service_id, .active));
    try std.testing.expect(markFaulted(res.service_id, 0x0D, 0xCAFEBABE));
    const tok3 = prepareRestart(res.service_id) orelse return error.TestUnexpectedResult;
    try std.testing.expect(tok3 != new_token and tok3 != res.capability_token);
    const gen3 = lookup(res.service_id).?;
    try std.testing.expectEqual(@as(u32, 3), gen3.generation);
    try std.testing.expectEqual(@as(u32, 2), gen3.fault_count);
}
