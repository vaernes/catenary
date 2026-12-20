const std = @import("std");
const build_options = @import("build_options");
const dipc = @import("../ipc/dipc.zig");
const endpoint_table = @import("../ipc/endpoint_table.zig");
const identity = @import("../ipc/identity.zig");
const node_config = @import("../ipc/node_config.zig");
const control_protocol = @import("control_protocol.zig");
const pmm = @import("../kernel/pmm.zig");
const router = @import("../ipc/router.zig");
const arch_cpu = @import("../arch.zig").cpu;
const trust = @import("../kernel/trust.zig");
const service_bootstrap = @import("../services/service_bootstrap.zig");

const KERNEL_MANIFEST_MAGIC: u64 = 0x4341544D414E4946;

pub const HandleError = (error{
    BadHeader,
    BadPayload,
    NotForKernel,
    Unauthorized,
    Busy,
    NodeLocked,
} || dipc.AllocError || router.RouteError);

fn serialWrite(s: []const u8) void {
    if (@import("builtin").is_test) return;
    const arch_layer = @import("../arch.zig");
    arch_layer.smp.serialAcquire();
    defer arch_layer.smp.serialRelease();
    for (s) |c| {
        arch_layer.cpu.outb(0x3F8, c);
    }
}

// ---------------------------------------------------------------------------
// Multi-VM SMP Affinity State
// ---------------------------------------------------------------------------
var next_core_affinity: u8 = 0;

fn payloadBase(hhdm_offset: u64, page_phys: u64) [*]const u8 {
    return @ptrFromInt(page_phys + hhdm_offset + dipc.HEADER_SIZE);
}

fn sendControlReply(
    comptime T: type,
    hhdm_offset: u64,
    table: *const endpoint_table.EndpointTable,
    request_hdr: *const dipc.PageHeader,
    op: control_protocol.ControlOp,
    result: T,
) HandleError!void {
    var payload: [@sizeOf(control_protocol.ControlHeader) + @sizeOf(T)]u8 = undefined;
    const reply_hdr: *align(1) control_protocol.ControlHeader = @ptrCast(&payload);
    reply_hdr.* = .{
        .op = op,
        .payload_len = @as(u32, @intCast(@sizeOf(T))),
    };

    var result_copy = result;
    std.mem.copyForwards(
        u8,
        payload[@sizeOf(control_protocol.ControlHeader)..],
        std.mem.asBytes(&result_copy),
    );

    const msg_page = try dipc.allocPageMessage(hhdm_offset, request_hdr.dst, request_hdr.src, payload[0..]);
    errdefer dipc.freePageMessage(msg_page);
    _ = try router.routePageWithLocalNode(hhdm_offset, table, msg_page);
}

fn countManifestServiceHashes(manifest: *const trust.KernelManifest) u16 {
    var count: u16 = 0;
    for (manifest.service_hashes) |entry| {
        if (entry.is_valid) count += 1;
    }
    return count;
}

fn computeNodeIdentityTrustTag(manifest: *const trust.KernelManifest, addr: dipc.Ipv6Addr) u64 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("Catenary-Node-Identity-V1");
    hasher.update(std.mem.asBytes(&addr));
    hasher.update(&manifest.kernel_hash);
    hasher.update(std.mem.asBytes(&manifest.capability_seed));

    var digest: [32]u8 = undefined;
    hasher.final(&digest);

    const a = std.mem.readInt(u64, digest[0..8], .little);
    const b = std.mem.readInt(u64, digest[24..32], .little);
    return a ^ b;
}

fn serviceMaskFor(table: *const endpoint_table.EndpointTable) u32 {
    var mask: u32 = 0;

    if (table.lookup(@backingInt(identity.ReservedEndpoint.netd)) != null) {
        mask |= @as(u32, 1) << @as(u5, @intCast(@backingInt(service_bootstrap.ServiceKind.netd)));
    }
    if (table.lookup(@backingInt(identity.ReservedEndpoint.storaged)) != null) {
        mask |= @as(u32, 1) << @as(u5, @intCast(@backingInt(service_bootstrap.ServiceKind.storaged)));
    }
    if (table.lookup(@backingInt(identity.ReservedEndpoint.dashd)) != null) {
        mask |= @as(u32, 1) << @as(u5, @intCast(@backingInt(service_bootstrap.ServiceKind.dashd)));
    }
    if (table.lookup(@backingInt(identity.ReservedEndpoint.containerd)) != null) {
        mask |= @as(u32, 1) << @as(u5, @intCast(@backingInt(service_bootstrap.ServiceKind.containerd)));
    }
    if (table.lookup(@backingInt(identity.ReservedEndpoint.clusterd)) != null) {
        mask |= @as(u32, 1) << @as(u5, @intCast(@backingInt(service_bootstrap.ServiceKind.clusterd)));
    }
    if (table.lookup(@backingInt(identity.ReservedEndpoint.inputd)) != null) {
        mask |= @as(u32, 1) << @as(u5, @intCast(@backingInt(service_bootstrap.ServiceKind.inputd)));
    }
    if (table.lookup(@backingInt(identity.ReservedEndpoint.windowd)) != null) {
        mask |= @as(u32, 1) << @as(u5, @intCast(@backingInt(service_bootstrap.ServiceKind.windowd)));
    }
    if (table.lookup(@backingInt(identity.ReservedEndpoint.configd)) != null) {
        mask |= @as(u32, 1) << @as(u5, @intCast(@backingInt(service_bootstrap.ServiceKind.configd)));
    }

    return mask;
}

fn nodeFlagsFor(table: *const endpoint_table.EndpointTable) u32 {
    var flags: u32 = 0;

    if (node_config.isNodeAddrConfigured(node_config.getLocalNode())) {
        flags |= control_protocol.NODE_FLAG_NODE_ADDR_CONFIGURED;
    }
    flags |= control_protocol.NODE_FLAG_CLUSTER_CAPABLE;
    if (build_options.vmm_active) flags |= control_protocol.NODE_FLAG_VMM_ACTIVE;

    if (table.lookup(@backingInt(identity.ReservedEndpoint.netd)) != null) {
        flags |= control_protocol.NODE_FLAG_NETD_REGISTERED;
    }
    if (table.lookup(@backingInt(identity.ReservedEndpoint.storaged)) != null) {
        flags |= control_protocol.NODE_FLAG_STORAGE_REGISTERED;
    }
    if (table.lookup(@backingInt(identity.ReservedEndpoint.dashd)) != null) {
        flags |= control_protocol.NODE_FLAG_DASHD_REGISTERED;
        flags |= control_protocol.NODE_FLAG_TELEMETRY_AVAILABLE;
    }
    if (table.lookup(@backingInt(identity.ReservedEndpoint.clusterd)) != null) {
        flags |= control_protocol.NODE_FLAG_CLUSTERD_REGISTERED;
    }
    if (table.lookup(@backingInt(identity.ReservedEndpoint.configd)) != null) {
        flags |= control_protocol.NODE_FLAG_CONFIGD_REGISTERED;
    }

    return flags;
}

fn isAuthorizedControlSource(hdr: *const dipc.PageHeader, op: control_protocol.ControlOp) bool {
    if (op != .set_node_addr and !node_config.isLocalAddress(hdr.src.node)) {
        serialWrite("Control: reject: src_node mismatch\n");
        return false;
    }
    if (hdr.src.endpoint != @backingInt(identity.ReservedEndpoint.netd)) {
        serialWrite("Control: reject: src_endpoint mismatch\n");
        return false;
    }
    return true;
}

fn isAuthorizedMicrovmSource(hdr: *const dipc.PageHeader) bool {
    if (!node_config.isLocalAddress(hdr.src.node)) return false;
    const ep = hdr.src.endpoint;
    return ep == @backingInt(identity.ReservedEndpoint.clusterd) or
        ep == @backingInt(identity.ReservedEndpoint.windowd) or
        ep == @backingInt(identity.ReservedEndpoint.configd);
}

pub const MAX_APPROVED_GUEST_IMAGES: usize = 8;

const ApprovedGuestImage = struct {
    in_use: bool = false,
    phys: u64 = 0,
    size: u64 = 0,
};

var approved_guest_images: [MAX_APPROVED_GUEST_IMAGES]ApprovedGuestImage = @splat(.{});

/// Register a kernel-trusted physical extent (e.g. a verified Limine boot module)
/// that may be referenced by `create_microvm`.
pub fn registerApprovedGuestImage(phys: u64, size: u64) bool {
    if (phys == 0 or size == 0) return false;
    _ = std.math.add(u64, phys, size) catch return false;
    for (&approved_guest_images) |*e| {
        if (e.in_use and e.phys == phys and e.size == size) return true;
    }
    for (&approved_guest_images) |*e| {
        if (!e.in_use) {
            e.* = .{ .in_use = true, .phys = phys, .size = size };
            return true;
        }
    }
    return false;
}

/// Returns true iff `(phys, size)` is either `(0, 0)` (use embedded kernel blob)
/// or lies strictly within a kernel-approved boot-image extent.
pub fn isApprovedGuestImageSpan(phys: u64, size: u64) bool {
    if (phys == 0 and size == 0) return true;
    if (phys == 0 or size == 0) return false;
    const end = std.math.add(u64, phys, size) catch return false;
    for (approved_guest_images) |e| {
        if (!e.in_use) continue;
        const e_end = std.math.add(u64, e.phys, e.size) catch continue;
        if (phys >= e.phys and end <= e_end) return true;
    }
    return false;
}

pub fn handleKernelControlPage(
    hhdm_offset: u64,
    table: *endpoint_table.EndpointTable,
    page_phys: u64,
) HandleError!void {
    const hdr = dipc.headerFromPage(hhdm_offset, page_phys);
    if (hdr.magic != dipc.WireMagic or hdr.version != dipc.WireVersion) return error.BadHeader;
    if (!dipc.verifyPageAuth(hhdm_offset, page_phys)) return error.BadHeader;
    if (hdr.dst.endpoint != @backingInt(identity.ReservedEndpoint.kernel_control)) return error.NotForKernel;

    const payload_len = @as(usize, hdr.payload_len);
    if (payload_len < @sizeOf(control_protocol.ControlHeader)) return error.BadPayload;
    if (payload_len > dipc.MAX_PAYLOAD) return error.BadPayload;

    const base = payloadBase(hhdm_offset, page_phys);
    const ch: *const control_protocol.ControlHeader = @ptrCast(@alignCast(base));

    const remaining = payload_len - @sizeOf(control_protocol.ControlHeader);
    const payload_ptr: [*]const u8 = base + @sizeOf(control_protocol.ControlHeader);

    if (@as(usize, ch.payload_len) != remaining) return error.BadPayload;

    switch (ch.op) {
        .register_netd => {
            if (!isAuthorizedControlSource(hdr, ch.op)) return error.Unauthorized;
            if (remaining != @sizeOf(control_protocol.RegisterNetdPayload)) return error.BadPayload;
            const p: *const control_protocol.RegisterNetdPayload = @ptrCast(@alignCast(payload_ptr));
            table.registerReservedNetdThread(p.thread_id);
        },
        .register_netd_service => {
            if (!isAuthorizedControlSource(hdr, ch.op)) return error.Unauthorized;
            if (remaining != @sizeOf(control_protocol.RegisterNetdServicePayload)) return error.BadPayload;
            const p: *const control_protocol.RegisterNetdServicePayload = @ptrCast(@alignCast(payload_ptr));
            const sr = @import("../services/service_registry.zig");
            const sid = sr.serviceIdForCapability(p.capability_token) orelse return error.Unauthorized;
            table.registerReservedNetdService(sid);
        },
        .register_storaged_service => {
            if (!isAuthorizedControlSource(hdr, ch.op)) return error.Unauthorized;
            if (remaining != @sizeOf(control_protocol.RegisterStoragedServicePayload)) return error.BadPayload;
            const p: *const control_protocol.RegisterStoragedServicePayload = @ptrCast(@alignCast(payload_ptr));
            const sr = @import("../services/service_registry.zig");
            const sid = sr.serviceIdForCapability(p.capability_token) orelse return error.Unauthorized;
            table.registerReservedStoragedService(sid);
        },
        .register_telemetry => {
            if (!isAuthorizedControlSource(hdr, ch.op)) return error.Unauthorized;
            if (remaining != @sizeOf(control_protocol.RegisterTelemetryPayload)) return error.BadPayload;
            const p: *const control_protocol.RegisterTelemetryPayload = @ptrCast(@alignCast(payload_ptr));
            const sr = @import("../services/service_registry.zig");
            const sid = sr.serviceIdForCapability(p.capability_token) orelse return error.Unauthorized;
            table.registerReservedDashdService(sid);
        },
        .set_node_addr => {
            if (!isAuthorizedControlSource(hdr, ch.op)) {
                serialWrite("Control: set_node_addr auth failed\n");
                return error.Unauthorized;
            }
            if (remaining != @sizeOf(control_protocol.SetNodeAddrPayload)) {
                serialWrite("Control: set_node_addr length failed\n");
                return error.BadPayload;
            }
            const p: *const control_protocol.SetNodeAddrPayload = @ptrCast(@alignCast(payload_ptr));
            if (!node_config.assignLocalNode(p.addr)) {
                serialWrite("Control: set_node_addr lock failed\n");
                return error.NodeLocked;
            }
            serialWrite("Control: set_node_addr success\n");
        },
        .revoke_node_addr => {
            if (!isAuthorizedControlSource(hdr, ch.op)) return error.Unauthorized;
            if (remaining != 0) return error.BadPayload;
            node_config.revokeLocalNode();
        },
        .pci_read_config => {
            const sr = @import("../services/service_registry.zig");
            const sid = sr.serviceIdForCapability(hdr.auth_tag) orelse return error.Unauthorized;
            if (sid != table.reserved_storaged_service) return error.Unauthorized;

            if (remaining != @sizeOf(control_protocol.PciReadConfigPayload)) return error.BadPayload;
            const p: *const control_protocol.PciReadConfigPayload = @ptrCast(@alignCast(payload_ptr));

            const addr = 0x80000000 | (@as(u32, p.bus) << 16) | (@as(u32, p.device) << 11) | (@as(u32, p.function) << 8) | (p.offset & 0xfc);
            arch_cpu.outl(0xcf8, addr);

            var value: u32 = 0;
            switch (p.size) {
                1 => value = @as(u32, arch_cpu.inb(@as(u16, 0x0cfc) + @as(u16, p.offset & 3))),
                2 => value = @as(u32, arch_cpu.inw(@as(u16, 0x0cfc) + @as(u16, p.offset & 2))),
                4 => value = arch_cpu.inl(0xcfc),
                else => return error.BadPayload,
            }

            // Create response DIPC page
            const table_const: *const endpoint_table.EndpointTable = table;
            const msg_page = try dipc.allocPageMessage(hhdm_offset, hdr.dst, hdr.src, std.mem.asBytes(&value));
            _ = try router.routePageWithLocalNode(hhdm_offset, table_const, msg_page);
        },
        .pci_write_config => {
            const sr = @import("../services/service_registry.zig");
            const sid = sr.serviceIdForCapability(hdr.auth_tag) orelse return error.Unauthorized;
            if (sid != table.reserved_storaged_service) return error.Unauthorized;

            if (remaining != @sizeOf(control_protocol.PciWriteConfigPayload)) return error.BadPayload;
            const p: *const control_protocol.PciWriteConfigPayload = @ptrCast(@alignCast(payload_ptr));

            const addr = 0x80000000 | (@as(u32, p.bus) << 16) | (@as(u32, p.device) << 11) | (@as(u32, p.function) << 8) | (p.offset & 0xfc);
            arch_cpu.outl(0xcf8, addr);

            switch (p.size) {
                1 => arch_cpu.outb(@as(u16, 0x0cfc) + @as(u16, p.offset & 3), @as(u8, @truncate(p.value))),
                2 => arch_cpu.outw(@as(u16, 0x0cfc) + @as(u16, p.offset & 2), @as(u16, @truncate(p.value))),
                4 => arch_cpu.outl(0xcfc, p.value),
                else => return error.BadPayload,
            }
        },
        .phys_alloc => {
            const sr = @import("../services/service_registry.zig");
            const sid = sr.serviceIdForCapability(hdr.auth_tag) orelse return error.Unauthorized;
            // Only storaged (DMA) and netd (buffer pools) should use this.
            if (sid != table.reserved_storaged_service and sid != table.reserved_netd_service) return error.Unauthorized;

            if (remaining != @sizeOf(control_protocol.PhysAllocPayload)) return error.BadPayload;
            const p: *const control_protocol.PhysAllocPayload = @ptrCast(@alignCast(payload_ptr));
            if (p.alignment_order >= 64) return error.BadPayload;

            const alignment_pages = @as(u64, 1) << @as(u6, @intCast(p.alignment_order));
            const phys = pmm.allocContiguousAligned(p.num_pages, alignment_pages) orelse 0;

            const res = control_protocol.PhysAllocResult{
                .phys_addr = phys,
                .num_pages = p.num_pages,
            };

            const msg_page = try dipc.allocPageMessage(hhdm_offset, hdr.dst, hdr.src, std.mem.asBytes(&res));
            const table_const: *const endpoint_table.EndpointTable = table;
            _ = try router.routePageWithLocalNode(hhdm_offset, table_const, msg_page);
        },
        .phys_free => {
            const sr = @import("../services/service_registry.zig");
            const sid = sr.serviceIdForCapability(hdr.auth_tag) orelse return error.Unauthorized;
            if (sid != table.reserved_storaged_service and sid != table.reserved_netd_service) return error.Unauthorized;

            if (remaining != @sizeOf(control_protocol.PhysFreePayload)) return error.BadPayload;
            const p: *const control_protocol.PhysFreePayload = @ptrCast(@alignCast(payload_ptr));

            var i: u32 = 0;
            while (i < p.num_pages) : (i += 1) {
                pmm.freePage(p.phys_addr + (@as(u64, i) * pmm.PAGE_SIZE));
            }
        },
        .virtio_blk_response => {
            if (!node_config.isLocalAddress(hdr.src.node) or
                hdr.src.endpoint != @backingInt(identity.ReservedEndpoint.storaged))
            {
                return error.Unauthorized;
            }

            if (remaining != @sizeOf(control_protocol.VirtioBlkResponsePayload)) return error.BadPayload;
            const p: *const control_protocol.VirtioBlkResponsePayload = @ptrCast(@alignCast(payload_ptr));
            const microvm_bridge = @import("../vmm/microvm_bridge.zig");
            microvm_bridge.handleVirtioBlkResponse(p.vmid, p.head_idx, p.status);
        },
        .virtio_net_ingress => {
            if (!isAuthorizedControlSource(hdr, ch.op)) return error.Unauthorized;
            if (remaining < @sizeOf(control_protocol.VirtioNetIngressPayload)) return error.BadPayload;
            const p: *const control_protocol.VirtioNetIngressPayload = @ptrCast(@alignCast(payload_ptr));
            const frame_len = @as(usize, p.frame_len);
            if (frame_len < 14 or frame_len > control_protocol.MAX_VIRTIO_NET_FRAME_SIZE or
                remaining != @sizeOf(control_protocol.VirtioNetIngressPayload) + frame_len)
            {
                return error.BadPayload;
            }

            const microvm_registry = @import("../vmm/microvm_registry.zig");
            const inst = microvm_registry.findMutable(p.vmid) orelse return error.BadPayload;
            if (inst.state != .running) return error.BadPayload;

            const frame: [*]const u8 = payload_ptr + @sizeOf(control_protocol.VirtioNetIngressPayload);
            const destination = dipc.Address{
                .node = node_config.getLocalNode(),
                .endpoint = identity.MICROVM_GUEST_TX_ENDPOINT_BASE + @as(u64, p.vmid),
            };
            const page = try dipc.allocPageMessage(hhdm_offset, hdr.src, destination, frame[0..frame_len]);
            const microvm_bridge = @import("../vmm/microvm_bridge.zig");
            microvm_bridge.enqueue(p.vmid, page) catch {
                dipc.freePageMessage(page);
                return error.Busy;
            };
        },
        .registry_sync => {
            if (hdr.src.endpoint != @backingInt(identity.ReservedEndpoint.kernel_control)) {
                serialWrite("Control: reject: registry_sync src_endpoint mismatch\n");
                return error.Unauthorized;
            }
            if (remaining != @sizeOf(control_protocol.RegistrySyncPayload)) return error.BadPayload;
            const p: *const control_protocol.RegistrySyncPayload = @ptrCast(@alignCast(payload_ptr));
            const sr = @import("../services/service_registry.zig");
            _ = std.enums.fromInt(service_bootstrap.ServiceKind, p.service_kind) orelse return error.BadPayload;
            _ = std.enums.fromInt(sr.ServiceState, p.state) orelse return error.BadPayload;
            if (!sr.registerRemoteService(p.service_id, p.service_kind, p.state, hdr.src.node)) {
                serialWrite("kernel_control: registry sync failed to register remote service\n");
            } else {
                serialWrite("kernel_control: remote service registered from sync\n");
            }
            // Forward to local clusterd and configd so they can react to remote node registrations.
            // Preserve hdr.src so the receiving daemon can identify which remote node sent it.
            const fwd_payload_len = @sizeOf(control_protocol.ControlHeader) + @sizeOf(control_protocol.RegistrySyncPayload);
            const fwd_payload: []const u8 = base[0..fwd_payload_len];
            const table_const: *const endpoint_table.EndpointTable = table;
            const clusterd_dst = dipc.Address{
                .node = node_config.getLocalNode(),
                .endpoint = @backingInt(identity.ReservedEndpoint.clusterd),
            };
            const configd_dst = dipc.Address{
                .node = node_config.getLocalNode(),
                .endpoint = @backingInt(identity.ReservedEndpoint.configd),
            };
            if (dipc.allocPageMessage(hhdm_offset, hdr.src, clusterd_dst, fwd_payload)) |fwd_page| {
                _ = router.routePageWithLocalNode(hhdm_offset, table_const, fwd_page) catch {
                    dipc.freePageMessage(fwd_page);
                };
            } else |_| {}
            if (dipc.allocPageMessage(hhdm_offset, hdr.src, configd_dst, fwd_payload)) |fwd_page| {
                _ = router.routePageWithLocalNode(hhdm_offset, table_const, fwd_page) catch {
                    dipc.freePageMessage(fwd_page);
                };
            } else |_| {}
        },
        // poll_netd_inbox and assign_node_addr are handled directly in the trap bridge
        // (user_mode.zig) and do not go through the DIPC page path, so the kernel
        // control handler treats them as unrecognised and returns an error to the caller.
        .poll_netd_inbox, .assign_node_addr => return error.BadPayload,
        .get_node_addr => {
            const res = control_protocol.NodeAddrResult{
                .addr = node_config.getLocalNode(),
            };
            const msg_page = try dipc.allocPageMessage(hhdm_offset, hdr.dst, hdr.src, std.mem.asBytes(&res));
            errdefer dipc.freePageMessage(msg_page);
            const table_const: *const endpoint_table.EndpointTable = table;
            _ = try router.routePageWithLocalNode(hhdm_offset, table_const, msg_page);
        },
        .get_node_identity => {
            const manifest = trust.global_manifest_ptr;
            const manifest_valid = manifest.magic == KERNEL_MANIFEST_MAGIC;
            const addr = node_config.getLocalNode();

            const res = control_protocol.NodeIdentityResult{
                .addr = addr,
                .manifest_version = if (manifest_valid) manifest.version else 0,
                .service_hash_count = if (manifest_valid) countManifestServiceHashes(manifest) else 0,
                .flags = nodeFlagsFor(table),
                .kernel_hash = if (manifest_valid) manifest.kernel_hash else @splat(0),
                .trust_tag = if (manifest_valid) computeNodeIdentityTrustTag(manifest, addr) else 0,
            };

            const msg_page = try dipc.allocPageMessage(hhdm_offset, hdr.dst, hdr.src, std.mem.asBytes(&res));
            errdefer dipc.freePageMessage(msg_page);
            const table_const: *const endpoint_table.EndpointTable = table;
            _ = try router.routePageWithLocalNode(hhdm_offset, table_const, msg_page);
        },
        .create_microvm => {
            if (!isAuthorizedMicrovmSource(hdr)) return error.Unauthorized;
            if (remaining != @sizeOf(control_protocol.CreateMicrovmPayload)) return error.BadPayload;
            const p: *const control_protocol.CreateMicrovmPayload = @ptrCast(@alignCast(payload_ptr));
            var reply = control_protocol.CreateMicrovmResult{
                .status = .internal_error,
                .instance_id = 0,
            };
            const table_const: *const endpoint_table.EndpointTable = table;
            const microvm_registry = @import("../vmm/microvm_registry.zig");
            if (p.vcpus == 0 or p.vcpus > microvm_registry.MAX_VCPUS) {
                reply.status = .invalid_payload;
                try sendControlReply(control_protocol.CreateMicrovmResult, hhdm_offset, table_const, hdr, .create_microvm, reply);
                return;
            }
            if (!isApprovedGuestImageSpan(p.kernel_phys, p.kernel_size) or
                !isApprovedGuestImageSpan(p.initramfs_phys, p.initramfs_size))
            {
                serialWrite("Control: reject: create_microvm unapproved guest image physical span\n");
                reply.status = .invalid_payload;
                try sendControlReply(control_protocol.CreateMicrovmResult, hhdm_offset, table_const, hdr, .create_microvm, reply);
                return;
            }
            const smp = @import("../arch.zig").smp;
            const online_cpus = smp.getCpuCount();

            // 1. If boot-staged instance 1 is ready, launch it on Core 0
            if (comptime @import("builtin").cpu.arch == .x86_64 and build_options.vmm_active and build_options.services_active) {
                const vmx = @import("../arch/x86_64/vmx.zig");
                if (vmx.launchStagedInstance()) |id| {
                    if (microvm_registry.findMutable(id)) |inst| {
                        if (p.name[0] != 0) inst.name = p.name;
                        if (p.container[0] != 0) inst.container = p.container;
                        if (inst.pinned_cpu == null) inst.pinned_cpu = 0;
                    }
                    next_core_affinity = if (online_cpus > 1) 1 else 0;
                    serialWrite("kernel_control: staged MicroVM launched via DIPC\n");
                    reply.status = .ok;
                    reply.instance_id = id;
                    try sendControlReply(control_protocol.CreateMicrovmResult, hhdm_offset, table_const, hdr, .create_microvm, reply);
                    return;
                } else |_| {}
            }

            // 2. Assign round-robin core affinity across online SMP cores
            const target_core: u8 = if (online_cpus > 1)
                @intCast(next_core_affinity % online_cpus)
            else
                0;
            next_core_affinity = if (online_cpus > 1)
                @intCast((target_core + 1) % online_cpus)
            else
                0;

            // 3. Allocate slot in microvm_registry with core affinity
            if (microvm_registry.createWithAffinity(p.name, p.container, p.mem_pages, p.vcpus, p.kernel_phys, p.kernel_size, p.initramfs_phys, p.initramfs_size, target_core)) |id| {
                if (microvm_registry.findMutable(id)) |inst| {
                    if (comptime @import("builtin").cpu.arch == .x86_64 and build_options.vmm_active) {
                        const vmx = @import("../arch/x86_64/vmx.zig");
                        vmx.stageGuestForInstance(inst) catch {
                            serialWrite("kernel_control: dynamic staging failed for VM\n");
                            reply.status = .internal_error;
                            try sendControlReply(control_protocol.CreateMicrovmResult, hhdm_offset, table_const, hdr, .create_microvm, reply);
                            return;
                        };

                        // If created by windowd, start immediately and spawn pinned thread
                        if (hdr.src.endpoint == @backingInt(identity.ReservedEndpoint.windowd)) {
                            if (microvm_registry.start(id)) {
                                const scheduler = @import("../kernel/scheduler.zig");
                                _ = scheduler.spawnWithVmx(null, true, inst.instance_id, 0, target_core) catch {
                                    _ = microvm_registry.fail(id);
                                };
                            }
                        }
                    } else {
                        if (hdr.src.endpoint == @backingInt(identity.ReservedEndpoint.windowd)) {
                            _ = microvm_registry.start(id);
                        }
                    }
                }
                serialWrite("configd: MicroVM created via DIPC\n");
                reply.status = .ok;
                reply.instance_id = id;
            } else {
                reply.status = .no_capacity;
            }

            try sendControlReply(control_protocol.CreateMicrovmResult, hhdm_offset, table_const, hdr, .create_microvm, reply);
        },
        .start_microvm => {
            if (!isAuthorizedMicrovmSource(hdr)) return error.Unauthorized;
            if (remaining != @sizeOf(control_protocol.StartMicrovmPayload)) return error.BadPayload;
            const p: *const control_protocol.StartMicrovmPayload = @ptrCast(@alignCast(payload_ptr));
            const microvm_registry = @import("../vmm/microvm_registry.zig");
            const inst = microvm_registry.findMutable(p.instance_id) orelse return error.BadPayload;

            // Idempotent: ignore if already running
            if (inst.state == .running) return;

            // Resolve target core affinity
            const smp = @import("../arch.zig").smp;
            const online_cpus = smp.getCpuCount();
            const target_core: u8 = if (inst.pinned_cpu) |pin|
                pin
            else blk: {
                const core: u8 = if (online_cpus > 1) @intCast(next_core_affinity % online_cpus) else 0;
                next_core_affinity = if (online_cpus > 1) @intCast((core + 1) % online_cpus) else 0;
                inst.pinned_cpu = core;
                break :blk core;
            };

            if (!microvm_registry.start(p.instance_id)) return error.BadPayload;

            if (comptime @import("builtin").cpu.arch == .x86_64 and build_options.vmm_active) {
                const vmx = @import("../arch/x86_64/vmx.zig");
                if (inst.ept_pml4_phys == null) {
                    vmx.stageGuestForInstance(inst) catch {
                        _ = microvm_registry.fail(p.instance_id);
                        return error.BadPayload;
                    };
                }
                const scheduler = @import("../kernel/scheduler.zig");
                _ = scheduler.spawnWithVmx(null, true, inst.instance_id, 0, target_core) catch {
                    _ = microvm_registry.fail(p.instance_id);
                    return error.BadPayload;
                };
            }
        },
        .stop_microvm => {
            if (!isAuthorizedMicrovmSource(hdr)) return error.Unauthorized;
            if (remaining != @sizeOf(control_protocol.StopMicrovmPayload)) return error.BadPayload;
            const p: *const control_protocol.StopMicrovmPayload = @ptrCast(@alignCast(payload_ptr));
            const microvm_registry = @import("../vmm/microvm_registry.zig");
            if (!microvm_registry.stop(p.instance_id)) return error.BadPayload;
        },
        .delete_microvm => {
            if (!isAuthorizedMicrovmSource(hdr)) return error.Unauthorized;
            if (remaining != @sizeOf(control_protocol.DeleteMicrovmPayload)) return error.BadPayload;
            const p: *const control_protocol.DeleteMicrovmPayload = @ptrCast(@alignCast(payload_ptr));
            const microvm_registry = @import("../vmm/microvm_registry.zig");
            if (comptime @import("builtin").cpu.arch == .x86_64 and build_options.vmm_active) {
                const vmx = @import("../arch/x86_64/vmx.zig");
                if (!vmx.reclaimInstanceById(p.instance_id)) return error.BadPayload;
            }
            if (!microvm_registry.delete(p.instance_id)) return error.BadPayload;
        },
        .list_microvms => {
            const microvm_registry = @import("../vmm/microvm_registry.zig");
            const instances = microvm_registry.getInstances();

            var res = control_protocol.VmSnapshotListPayload{
                .count = 0,
            };

            for (instances) |*inst| {
                if (inst.in_use) {
                    if (res.count < control_protocol.MAX_VM_SNAPSHOT_ENTRIES) {
                        res.entries[res.count] = .{
                            .instance_id = inst.instance_id,
                            .state = @backingInt(inst.state),
                            .mem_pages = inst.mem_pages,
                            .vcpus = inst.vcpus,
                            .cpu_cycles = inst.cpu_cycles,
                            .exit_count = inst.exit_count,
                            .name = inst.name,
                            .container = inst.container,
                        };
                        res.count += 1;
                    }
                }
            }

            const msg_page = try dipc.allocPageMessage(hhdm_offset, hdr.dst, hdr.src, std.mem.asBytes(&res));
            errdefer dipc.freePageMessage(msg_page);
            const table_const: *const endpoint_table.EndpointTable = table;
            _ = try router.routePageWithLocalNode(hhdm_offset, table_const, msg_page);
        },
        .get_node_status => {
            const logical_cpu_total: u32 = @intCast(@import("../arch.zig").smp.getCpuCount());
            var res = control_protocol.NodeStatusResult{
                .total_mem_pages = @intCast(pmm.getTotalPages()),
                .free_mem_pages = @intCast(pmm.getFreePages()),
                .active_vms = 0,
                .logical_cpu_total = logical_cpu_total,
                .logical_cpu_available = logical_cpu_total,
                .service_mask = serviceMaskFor(table),
                .flags = nodeFlagsFor(table),
            };

            const microvm_registry = @import("../vmm/microvm_registry.zig");
            const instances = microvm_registry.getInstances();
            for (instances) |*inst| {
                if (inst.in_use) res.active_vms += 1;
            }
            if (res.active_vms >= logical_cpu_total) {
                res.logical_cpu_available = 0;
            } else {
                res.logical_cpu_available = logical_cpu_total - res.active_vms;
            }

            const msg_page = try dipc.allocPageMessage(hhdm_offset, hdr.dst, hdr.src, std.mem.asBytes(&res));
            errdefer dipc.freePageMessage(msg_page);
            const table_const: *const endpoint_table.EndpointTable = table;
            _ = try router.routePageWithLocalNode(hhdm_offset, table_const, msg_page);
        },
    }
}

test "control_handler: rejects remote microvm ops, forged registry_sync, and unapproved guest phys spans" {
    const saved_approved = approved_guest_images;
    defer approved_guest_images = saved_approved;
    approved_guest_images = @splat(.{});

    var remote_node = dipc.Ipv6Addr{ .bytes = @splat(0) };
    remote_node.bytes[0] = 0xFD;
    remote_node.bytes[15] = 0x42;

    const remote_hdr = dipc.PageHeader{
        .magic = dipc.WireMagic,
        .version = dipc.WireVersion,
        .header_len = @intCast(dipc.HEADER_SIZE),
        .payload_len = 0,
        .auth_tag = 0,
        .src = .{ .node = remote_node, .endpoint = @backingInt(identity.ReservedEndpoint.clusterd) },
        .dst = .{ .node = node_config.getLocalNode(), .endpoint = @backingInt(identity.ReservedEndpoint.kernel_control) },
    };
    try std.testing.expect(!isAuthorizedMicrovmSource(&remote_hdr));

    const local_hdr = dipc.PageHeader{
        .magic = dipc.WireMagic,
        .version = dipc.WireVersion,
        .header_len = @intCast(dipc.HEADER_SIZE),
        .payload_len = 0,
        .auth_tag = 0,
        .src = .{ .node = node_config.getLocalNode(), .endpoint = @backingInt(identity.ReservedEndpoint.clusterd) },
        .dst = .{ .node = node_config.getLocalNode(), .endpoint = @backingInt(identity.ReservedEndpoint.kernel_control) },
    };
    try std.testing.expect(isAuthorizedMicrovmSource(&local_hdr));

    try std.testing.expect(isApprovedGuestImageSpan(0, 0));
    try std.testing.expect(!isApprovedGuestImageSpan(0x200000, 0x1000));
    try std.testing.expect(!isApprovedGuestImageSpan(0x200000, 0));
    try std.testing.expect(!isApprovedGuestImageSpan(0, 0x1000));
    try std.testing.expect(registerApprovedGuestImage(0x200000, 0x4000));
    try std.testing.expect(isApprovedGuestImageSpan(0x200000, 0x4000));
    try std.testing.expect(isApprovedGuestImageSpan(0x201000, 0x2000));
    try std.testing.expect(!isApprovedGuestImageSpan(0x200000, 0x5000));
    try std.testing.expect(!isApprovedGuestImageSpan(std.math.maxInt(u64) - 0x10, 0x100));

    // Verify forged registry_sync from non-kernel_control endpoint returns error.Unauthorized
    var page_buf: [pmm.PAGE_SIZE]u8 align(16) = @splat(0);
    const hdr: *dipc.PageHeader = @ptrCast(@alignCast(&page_buf));
    const ctrl_hdr: *align(1) control_protocol.ControlHeader = @ptrCast(page_buf[dipc.HEADER_SIZE..].ptr);
    const sync_p: *align(1) control_protocol.RegistrySyncPayload = @ptrCast(page_buf[dipc.HEADER_SIZE + @sizeOf(control_protocol.ControlHeader) ..].ptr);
    ctrl_hdr.* = .{
        .op = .registry_sync,
        .payload_len = @sizeOf(control_protocol.RegistrySyncPayload),
    };
    sync_p.* = .{
        .service_id = 5,
        .service_kind = @backingInt(service_bootstrap.ServiceKind.netd),
        .state = 3,
    };
    const plen = @sizeOf(control_protocol.ControlHeader) + @sizeOf(control_protocol.RegistrySyncPayload);
    hdr.* = .{
        .magic = dipc.WireMagic,
        .version = dipc.WireVersion,
        .header_len = @intCast(dipc.HEADER_SIZE),
        .payload_len = plen,
        .auth_tag = 0,
        .src = .{ .node = remote_node, .endpoint = @backingInt(identity.ReservedEndpoint.netd) },
        .dst = .{ .node = node_config.getLocalNode(), .endpoint = @backingInt(identity.ReservedEndpoint.kernel_control) },
    };
    hdr.auth_tag = dipc.computeAuthTag(hdr.src, hdr.dst, page_buf[dipc.HEADER_SIZE..][0..plen]);
    var tbl: endpoint_table.EndpointTable = undefined;
    tbl.init();
    try std.testing.expectError(error.Unauthorized, handleKernelControlPage(0, &tbl, @intFromPtr(&page_buf)));
}
