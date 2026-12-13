const std = @import("std");
const dipc = @import("../ipc/dipc.zig");
const identity = @import("../ipc/identity.zig");
const abi = @import("syscall_abi");

pub const DescriptorMagic: u32 = 0x53565442; // 'SVTB'
pub const DescriptorVersion: u16 = 1;

pub const ServiceKind = enum(u16) {
    netd = 1,
    vmm = 2,
    storaged = 3,
    dashd = 4,
    containerd = 5,
    clusterd = 6,
    inputd = 7,
    windowd = 8,
    configd = 9,
};

pub fn reservedEndpointFor(kind: ServiceKind) ?identity.EndpointId {
    return switch (kind) {
        .netd => @backingInt(identity.ReservedEndpoint.netd),
        .storaged => @backingInt(identity.ReservedEndpoint.storaged),
        .dashd => @backingInt(identity.ReservedEndpoint.dashd),
        .containerd => @backingInt(identity.ReservedEndpoint.containerd),
        .clusterd => @backingInt(identity.ReservedEndpoint.clusterd),
        .inputd => @backingInt(identity.ReservedEndpoint.inputd),
        .windowd => @backingInt(identity.ReservedEndpoint.windowd),
        .configd => @backingInt(identity.ReservedEndpoint.configd),
        .vmm => null,
    };
}

pub fn isAuthorizedSourceEndpoint(kind: ServiceKind, endpoint: identity.EndpointId) bool {
    const expected = reservedEndpointFor(kind) orelse return false;
    return endpoint == expected;
}

pub fn isAuthorizedSourceClaim(kind: ServiceKind, endpoint: identity.EndpointId, remote: bool, cluster_tag_valid: bool) bool {
    if (!remote) return isAuthorizedSourceEndpoint(kind, endpoint);
    return kind == .netd and cluster_tag_valid;
}

test "reserved endpoint identity is bound to the service kind" {
    try std.testing.expectEqual(
        @as(?identity.EndpointId, @backingInt(identity.ReservedEndpoint.netd)),
        reservedEndpointFor(.netd),
    );
    try std.testing.expectEqual(
        @as(?identity.EndpointId, @backingInt(identity.ReservedEndpoint.configd)),
        reservedEndpointFor(.configd),
    );
    try std.testing.expectEqual(@as(?identity.EndpointId, null), reservedEndpointFor(.vmm));
    try std.testing.expect(isAuthorizedSourceEndpoint(
        .configd,
        @backingInt(identity.ReservedEndpoint.configd),
    ));
    try std.testing.expect(!isAuthorizedSourceEndpoint(
        .configd,
        @backingInt(identity.ReservedEndpoint.clusterd),
    ));
}

test "remote source claims require authenticated netd forwarding" {
    const remote_endpoint = @backingInt(identity.ReservedEndpoint.clusterd);
    try std.testing.expect(isAuthorizedSourceClaim(.netd, remote_endpoint, true, true));
    try std.testing.expect(!isAuthorizedSourceClaim(.netd, remote_endpoint, true, false));
    try std.testing.expect(!isAuthorizedSourceClaim(.clusterd, remote_endpoint, true, true));
    try std.testing.expect(!isAuthorizedSourceClaim(.netd, remote_endpoint, false, true));
    try std.testing.expect(isAuthorizedSourceClaim(.netd, @backingInt(identity.ReservedEndpoint.netd), false, false));
}

pub const UserId = enum(u32) {
    core = 0,
    vm_deployer = 100,
    guest_user = 1000,
};

pub const ProcessClass = enum(u16) {
    kernel = 0,
    user_service = 1,
    user_app = 2,
};

pub const DescriptorError = error{
    BadMagic,
    BadVersion,
    BadLength,
    Unauthorized,
};

pub const RuntimeMode = enum(u16) {
    oneshot = 1,
    persistent = 2,
};

pub const PersistentTrapVector: u8 = 0x80;
pub const PersistentHeartbeatOp: u16 = 1;
pub const PersistentStopOp: u16 = 2;

pub const Descriptor = extern struct {
    magic: u32,
    version: u16,
    descriptor_len: u16,
    class: u16,
    service_kind: u16,
    runtime_mode: u16,
    _reserved0: u16 = 0,
    service_id: u32,
    user_id: u32,
    flags: u32 = 0,
    persistent_trap_vector: u8,
    _reserved1: u8 = 0,
    persistent_heartbeat_op: u16,
    persistent_stop_op: u16,
    _reserved2: u16 = 0,
    local_node: dipc.Ipv6Addr,
    dipc_wire_magic: u32,
    dipc_wire_version: u16,
    dipc_header_len: u16,
    dipc_max_payload: u32,
    reserved_netd_endpoint: u64,
    reserved_kernel_control_endpoint: u64,
    reserved_router_endpoint: u64,
    reserved_storaged_endpoint: u64,
    reserved_dashd_endpoint: u64,
    reserved_containerd_endpoint: u64,
    reserved_clusterd_endpoint: u64,
    reserved_inputd_endpoint: u64,
    reserved_windowd_endpoint: u64,
    reserved_configd_endpoint: u64,
    microvm_ingress_magic: u32,
    microvm_ingress_version: u16,
    microvm_ingress_len: u16,
    capability_token: u64,
    config_size: u64 = 0,
    linux_bzimage_phys: u64 = 0,
    linux_bzimage_size: u64 = 0,
    initramfs_phys: u64 = 0,
    initramfs_size: u64 = 0,
};

pub fn validate(desc: Descriptor) DescriptorError!void {
    if (desc.magic != DescriptorMagic) return error.BadMagic;
    if (desc.version != DescriptorVersion) return error.BadVersion;
    if (desc.descriptor_len != @sizeOf(Descriptor)) return error.BadLength;
}

/// Check whether a given syscall op is allowed for the specified service kind.
pub fn isSyscallAllowed(kind: ServiceKind, op: u64) bool {
    if (op > 63) return false;
    const mask = allowedSyscallMask(kind);
    return (mask & (@as(u64, 1) << @as(u6, @intCast(op)))) != 0;
}

fn allowedSyscallMask(kind: ServiceKind) u64 {
    // Helper: turn an op constant into the corresponding bit position (0..63).
    const bit = struct {
        fn of(op: u64) u64 {
            return @as(u64, 1) << @as(u6, @intCast(op));
        }
    }.of;

    // Shared IPC, memory, time, and diagnostics ops available to all user services.
    const base_mask: u64 =
        bit(abi.SYS_REGISTER) |
        bit(abi.SYS_RECV) |
        bit(abi.SYS_TRY_RECV) |
        bit(abi.SYS_FREE_PAGE) |
        bit(abi.SYS_ALLOC_DMA) |
        bit(abi.SYS_SEND_PAGE) |
        bit(abi.SYS_SERIAL_WRITE) |
        bit(abi.SYS_MAP_RECV) |
        bit(abi.SYS_YIELD) |
        bit(abi.SYS_SPAWN_THREAD) |
        bit(abi.SYS_CLOCK_NS) |
        bit(abi.SYS_MMAP) |
        bit(abi.SYS_SLEEP_NS) |
        bit(abi.SYS_GETRANDOM);

    return switch (kind) {
        .netd => base_mask |
            bit(abi.SYS_MAP_MMIO) |
            bit(abi.SYS_PCI_READ_CONFIG) |
            bit(abi.SYS_PCI_WRITE_CONFIG) |
            bit(abi.SYS_PORT_IN) |
            bit(abi.SYS_PORT_OUT) |
            bit(abi.SYS_IRQ_BIND) |
            bit(abi.SYS_IRQ_WAIT),
        .storaged => base_mask |
            bit(abi.SYS_MAP_MMIO) |
            bit(abi.SYS_PCI_READ_CONFIG) |
            bit(abi.SYS_PCI_WRITE_CONFIG) |
            bit(abi.SYS_PORT_IN) |
            bit(abi.SYS_PORT_OUT) |
            bit(abi.SYS_IRQ_BIND) |
            bit(abi.SYS_IRQ_WAIT),
        .dashd => base_mask |
            bit(abi.SYS_FB_DRAW) |
            bit(abi.SYS_FB_DRAW_COLORED) |
            bit(abi.SYS_TRY_RECV),
        .inputd => base_mask |
            bit(abi.SYS_GET_KEY),
        .windowd => base_mask |
            bit(abi.SYS_FB_DRAW) |
            bit(abi.SYS_FB_DRAW_COLORED) |
            bit(abi.SYS_FB_FILL_RECT) |
            bit(abi.SYS_TRY_RECV) |
            bit(abi.SYS_GET_VARDE_LOG) |
            bit(abi.SYS_VARDE_INJECT) |
            bit(abi.SYS_FB_GET_INFO) |
            bit(abi.SYS_GET_VM_CONSOLE_LOG) |
            bit(abi.SYS_VM_CONSOLE_INJECT),
        .containerd => base_mask |
            bit(abi.SYS_TRY_RECV),
        else => base_mask,
    };
}

fn baseDescriptor(kind: ServiceKind, service_id: u32, user_id: UserId, mode: RuntimeMode, token: u64, local_node: dipc.Ipv6Addr) Descriptor {
    const microvm_transport = @import("../vmm/microvm_transport.zig");

    return .{
        .magic = DescriptorMagic,
        .version = DescriptorVersion,
        .descriptor_len = @as(u16, @intCast(@sizeOf(Descriptor))),
        .class = @backingInt(ProcessClass.user_service),
        .service_kind = @backingInt(kind),
        .runtime_mode = @backingInt(mode),
        .service_id = service_id,
        .user_id = @backingInt(user_id),
        .persistent_trap_vector = if (mode == .persistent) PersistentTrapVector else 0,
        .persistent_heartbeat_op = if (mode == .persistent) PersistentHeartbeatOp else 0,
        .persistent_stop_op = if (mode == .persistent) PersistentStopOp else 0,
        .local_node = local_node,
        .dipc_wire_magic = dipc.WireMagic,
        .dipc_wire_version = dipc.WireVersion,
        .dipc_header_len = @as(u16, @intCast(dipc.HEADER_SIZE)),
        .dipc_max_payload = @as(u32, @intCast(dipc.MAX_PAYLOAD)),
        .reserved_netd_endpoint = @backingInt(identity.ReservedEndpoint.netd),
        .reserved_kernel_control_endpoint = @backingInt(identity.ReservedEndpoint.kernel_control),
        .reserved_router_endpoint = @backingInt(identity.ReservedEndpoint.router),
        .reserved_storaged_endpoint = @backingInt(identity.ReservedEndpoint.storaged),
        .reserved_dashd_endpoint = @backingInt(identity.ReservedEndpoint.dashd),
        .reserved_containerd_endpoint = @backingInt(identity.ReservedEndpoint.containerd),
        .reserved_clusterd_endpoint = @backingInt(identity.ReservedEndpoint.clusterd),
        .reserved_inputd_endpoint = @backingInt(identity.ReservedEndpoint.inputd),
        .reserved_windowd_endpoint = @backingInt(identity.ReservedEndpoint.windowd),
        .reserved_configd_endpoint = @backingInt(identity.ReservedEndpoint.configd),
        .microvm_ingress_magic = microvm_transport.IngressDescriptorMagic,
        .microvm_ingress_version = microvm_transport.IngressDescriptorVersion,
        .microvm_ingress_len = @as(u16, @intCast(@sizeOf(microvm_transport.IngressDescriptor))),
        .capability_token = token,
    };
}

pub fn forNetd(local_node: dipc.Ipv6Addr, service_id: u32, user_id: UserId, mode: RuntimeMode, token: u64) Descriptor {
    return baseDescriptor(.netd, service_id, user_id, mode, token, local_node);
}

pub fn forVmm(local_node: dipc.Ipv6Addr, service_id: u32, user_id: UserId, token: u64) Descriptor {
    return baseDescriptor(.vmm, service_id, user_id, .oneshot, token, local_node);
}

pub fn forStoraged(local_node: dipc.Ipv6Addr, service_id: u32, user_id: UserId, token: u64) Descriptor {
    return baseDescriptor(.storaged, service_id, user_id, .oneshot, token, local_node);
}

pub fn forDashd(local_node: dipc.Ipv6Addr, service_id: u32, user_id: UserId, token: u64) Descriptor {
    return baseDescriptor(.dashd, service_id, user_id, .oneshot, token, local_node);
}

pub fn forContainerd(local_node: dipc.Ipv6Addr, service_id: u32, user_id: UserId, token: u64) Descriptor {
    return baseDescriptor(.containerd, service_id, user_id, .oneshot, token, local_node);
}

pub fn forClusterd(local_node: dipc.Ipv6Addr, service_id: u32, user_id: UserId, token: u64) Descriptor {
    return baseDescriptor(.clusterd, service_id, user_id, .oneshot, token, local_node);
}

pub fn forInputd(local_node: dipc.Ipv6Addr, service_id: u32, user_id: UserId, token: u64) Descriptor {
    return baseDescriptor(.inputd, service_id, user_id, .persistent, token, local_node);
}

pub fn forWindowd(local_node: dipc.Ipv6Addr, service_id: u32, user_id: UserId, token: u64) Descriptor {
    return baseDescriptor(.windowd, service_id, user_id, .persistent, token, local_node);
}

pub fn forConfigd(local_node: dipc.Ipv6Addr, service_id: u32, user_id: UserId, token: u64) Descriptor {
    return baseDescriptor(.configd, service_id, user_id, .persistent, token, local_node);
}
