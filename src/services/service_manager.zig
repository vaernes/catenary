const std = @import("std");
const build_options = @import("build_options");
const limine = @import("../kernel/limine.zig");
const pmm = @import("../kernel/pmm.zig");
const scheduler = @import("../kernel/scheduler.zig");
const dipc = @import("../ipc/dipc.zig");
const service_registry = @import("service_registry.zig");
const service_launch = @import("service_launch.zig");
const service_bootstrap = @import("service_bootstrap.zig");
const task_loader = @import("task_loader.zig");
const trust = @import("../kernel/trust.zig");
const buffer_grant = @import("../vmm/buffer_grant.zig");
const microvm_bridge = @import("../vmm/microvm_bridge.zig");
const arch = @import("../arch.zig");
const smp = arch.smp;

const main = @import("../main.zig");
const kernel = @import("../main.zig");

const fb = @import("../kernel/fb.zig");

pub const MAX_MANAGED_SERVICES: usize = 16;
pub const MAX_RESTARTS_PER_SERVICE: u32 = 3;

const ManagedService = struct {
    in_use: bool = false,
    sid: u32 = 0,
    kind: service_bootstrap.ServiceKind = .netd,
    user_id: service_bootstrap.UserId = .core,
    mode: service_bootstrap.RuntimeMode = .oneshot,
    elf_ptr: ?[*]const u8 = null,
    elf_len: usize = 0,
    restart_count: u32 = 0,
};

var managed_services: [MAX_MANAGED_SERVICES]ManagedService = @splat(.{});

fn recordManagedService(
    sid: u32,
    kind: service_bootstrap.ServiceKind,
    user_id: service_bootstrap.UserId,
    mode: service_bootstrap.RuntimeMode,
    elf_bytes: []const u8,
) void {
    for (&managed_services) |*entry| {
        if (entry.in_use and entry.sid == sid) {
            entry.* = .{
                .in_use = true,
                .sid = sid,
                .kind = kind,
                .user_id = user_id,
                .mode = mode,
                .elf_ptr = elf_bytes.ptr,
                .elf_len = elf_bytes.len,
                .restart_count = entry.restart_count,
            };
            return;
        }
    }
    for (&managed_services) |*entry| {
        if (!entry.in_use) {
            entry.* = .{
                .in_use = true,
                .sid = sid,
                .kind = kind,
                .user_id = user_id,
                .mode = mode,
                .elf_ptr = elf_bytes.ptr,
                .elf_len = elf_bytes.len,
                .restart_count = 0,
            };
            return;
        }
    }
}

pub const ManagerError = error{
    ModuleNotFound,
    LoadFailed,
    LaunchFailed,
};

fn bootLog(s: []const u8) void {
    main.serialWrite(s);
    fb.printString(s);
}

fn serviceName(kind: service_bootstrap.ServiceKind) []const u8 {
    return switch (kind) {
        .netd => "netd",
        .storaged => "storaged",
        .dashd => "dashd",
        .containerd => "containerd",
        .clusterd => "clusterd",
        .inputd => "inputd",
        .windowd => "windowd",
        .configd => "configd",
        else => "service",
    };
}

/// Scans Limine modules and boots all recognized services.
pub fn bootAll(hhdm_offset: u64, local_node: dipc.Ipv6Addr) ManagerError!void {
    const response = main.limine_module_request.response orelse {
        return error.ModuleNotFound;
    };
    var launched_kinds: [10]bool = @splat(false);

    for (0..response.module_count) |i| {
        const module_ptr = response.modules.?[i] orelse continue;
        const module: *limine.File = @ptrCast(module_ptr);
        const name = std.mem.span(module.path);

        const kind: ?service_bootstrap.ServiceKind = if (std.mem.endsWith(u8, name, "netd.elf"))
            .netd
        else if (std.mem.endsWith(u8, name, "storaged.elf"))
            .storaged
        else if (std.mem.endsWith(u8, name, "dashd.elf"))
            .dashd
        else if (std.mem.endsWith(u8, name, "containerd.elf"))
            .containerd
        else if (std.mem.endsWith(u8, name, "clusterd.elf"))
            .clusterd
        else if (std.mem.endsWith(u8, name, "inputd.elf"))
            .inputd
        else if (std.mem.endsWith(u8, name, "windowd.elf"))
            .windowd
        else if (std.mem.endsWith(u8, name, "configd.elf"))
            .configd
        else
            null;

        const service_kind = kind orelse continue;
        const kind_index: usize = @backingInt(service_kind);
        if (launched_kinds[kind_index]) continue;

        try launchService(hhdm_offset, local_node, service_kind, module.address[0..module.size]);
        launched_kinds[kind_index] = true;
    }
}

fn launchService(
    hhdm_offset: u64,
    local_node: dipc.Ipv6Addr,
    kind: service_bootstrap.ServiceKind,
    elf_bytes: []const u8,
) ManagerError!void {
    // Service Integrity Verification (Secure Boot Stage 3)
    var measurement: [32]u8 = undefined;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(elf_bytes);
    hash.final(&measurement);

    main.serialWrite("Service measurement (");
    main.serialWrite(serviceName(kind));
    main.serialWrite("): ");
    for (measurement) |b| {
        const hex = "0123456789ABCDEF";
        main.outb(0x3F8, hex[b >> 4]);
        main.outb(0x3F8, hex[b & 0xF]);
    }
    main.serialWrite("\n");

    if (trust.global_manifest_ptr.magic == 0x4341544D414E4946) {
        var found_match = false;
        var has_manifest_entry = false;
        for (trust.global_manifest_ptr.service_hashes) |sh| {
            if (sh.is_valid and sh.kind == kind) {
                has_manifest_entry = true;
                if (std.mem.eql(u8, &measurement, &sh.hash)) {
                    found_match = true;
                }
                break;
            }
        }

        if (has_manifest_entry and !found_match) {
            main.serialWrite("SECURE BOOT FATAL: Service integrity check FAILED for ");
            main.serialWrite(serviceName(kind));
            main.serialWrite("\n");
            return error.LaunchFailed;
        } else if (!has_manifest_entry) {
            if (build_options.strict_secure_boot) {
                main.serialWrite("SECURE BOOT FATAL: Missing manifest entry for ");
                main.serialWrite(serviceName(kind));
                main.serialWrite("\n");
                return error.LaunchFailed;
            }
            main.serialWrite("SECURE BOOT WARNING: No manifest entry for ");
            main.serialWrite(serviceName(kind));
            main.serialWrite(". Permissive mode active.\n");
        } else {
            main.serialWrite("SECURE BOOT: Service verified (");
            main.serialWrite(serviceName(kind));
            main.serialWrite(")\n");
        }
    } else if (build_options.strict_secure_boot) {
        main.serialWrite("SECURE BOOT FATAL: Missing or invalid kernel manifest!\n");
        return error.LaunchFailed;
    }

    const task = task_loader.loadElfIntoNewSpace(elf_bytes, hhdm_offset) catch {
        main.serialWrite("service_manager: loadElfIntoNewSpace failed\n");
        return error.LoadFailed;
    };

    const user_id: service_bootstrap.UserId = if (kind == .vmm or kind == .clusterd) .vm_deployer else .core;
    const sid = service_registry.reserve(kind, user_id) orelse {
        main.serialWrite("service_manager: service_registry.reserve failed\n");
        return error.LaunchFailed;
    };

    // Create launch descriptor and bootstrap page.
    // For now we use oneshot or persistent based on kind.
    const mode: service_bootstrap.RuntimeMode = if (kind == .netd) .persistent else .oneshot;

    const descriptor = service_launch.allocLaunch(
        hhdm_offset,
        local_node,
        sid,
        kind,
        user_id,
        mode,
        task.entry,
        task.stack_top,
    ) catch {
        main.serialWrite("service_manager: service_launch.allocLaunch failed\n");
        return error.LaunchFailed;
    };

    if (!service_registry.bindLaunch(
        sid,
        mode,
        descriptor.entry_rip,
        descriptor.stack_top,
        task.cr3,
        descriptor.bootstrap_page_phys,
    )) {
        main.serialWrite("service_manager: service_registry.bindLaunch failed\n");
        return error.LaunchFailed;
    }

    // Map bootstrap page into user space address space (non-executable)
    task_loader.mapPageInAddressSpace(task.cr3, hhdm_offset, task_loader.USER_BOOTSTRAP_VADDR, descriptor.bootstrap_page_phys, task_loader.USER_DATA_PAGE_FLAGS) catch {
        main.serialWrite("service_manager: task_loader.mapPageInAddressSpace failed\n");
        return error.LaunchFailed;
    };

    // Spawn thread
    const tid = scheduler.spawnThreadForService(sid, kind) catch {
        main.serialWrite("service_manager: scheduler.spawnThreadForService failed\n");
        return error.LaunchFailed;
    };

    // Register initial thread in endpoint table
    const table = @import("../ipc/manager.zig").endpointTable();
    switch (kind) {
        .netd => table.registerReservedNetdThread(tid),
        .storaged => table.registerReservedStoragedThread(tid),
        .dashd => table.registerReservedDashdThread(tid),
        .containerd => table.registerReservedContainerdThread(tid),
        .clusterd => table.registerReservedClusterdThread(tid),
        .inputd => table.registerReservedInputdThread(tid),
        .windowd => table.registerReservedWindowdThread(tid),
        .configd => table.registerReservedConfigdThread(tid),
        else => {},
    }

    bootLog("service_manager: launched ");
    bootLog(serviceName(kind));
    bootLog("\n");
    recordManagedService(sid, kind, user_id, mode, elf_bytes);
}

/// Supervise faulted Ring-3 services: prepare generation/token rotation via
/// `service_registry.prepareRestart`, reload the verified ELF in a fresh address
/// space, and spawn a replacement thread up to `MAX_RESTARTS_PER_SERVICE`.
pub fn superviseFaultedServices(hhdm_offset: u64, local_node: dipc.Ipv6Addr) usize {
    var restarted: usize = 0;
    const table = @import("../ipc/manager.zig").endpointTable();

    for (&managed_services) |*entry| {
        if (!entry.in_use or entry.restart_count >= MAX_RESTARTS_PER_SERVICE) continue;
        const slot = service_registry.lookup(entry.sid) orelse continue;
        if (slot.state != .faulted) continue;
        const ptr = entry.elf_ptr orelse continue;
        const elf_bytes = ptr[0..entry.elf_len];

        // Wait until every sibling thread of the faulted service is parked and inactive
        // before freeing DMA buffers, destroying its PML4, or spawning a replacement.
        if (!scheduler.reapTerminatedServiceThreads(entry.sid)) continue;
        smp.broadcastTlbShootdown(0);

        if (entry.kind == .storaged) {
            _ = microvm_bridge.cancelInflightBlkForService(entry.sid);
        } else {
            _ = buffer_grant.revokeAllForService(entry.sid);
        }

        var dma_pages: [16]u64 = @splat(0);
        const dma_count = service_registry.drainDmaPages(entry.sid, &dma_pages);
        for (dma_pages[0..dma_count]) |p| {
            pmm.freePage(p);
        }
        const old_pml4 = service_registry.clearBoundAddressSpace(entry.sid);
        if (old_pml4 != 0) {
            task_loader.destroyUserAddressSpace(old_pml4, hhdm_offset);
        }

        _ = service_registry.prepareRestart(entry.sid) orelse continue;
        const task = task_loader.loadElfIntoNewSpace(elf_bytes, hhdm_offset) catch continue;
        const descriptor = service_launch.allocLaunch(
            hhdm_offset,
            local_node,
            entry.sid,
            entry.kind,
            entry.user_id,
            entry.mode,
            task.entry,
            task.stack_top,
        ) catch continue;

        if (!service_registry.bindLaunch(
            entry.sid,
            entry.mode,
            descriptor.entry_rip,
            descriptor.stack_top,
            task.cr3,
            descriptor.bootstrap_page_phys,
        )) continue;

        task_loader.mapPageInAddressSpace(task.cr3, hhdm_offset, task_loader.USER_BOOTSTRAP_VADDR, descriptor.bootstrap_page_phys, task_loader.USER_DATA_PAGE_FLAGS) catch continue;
        const tid = scheduler.spawnThreadForService(entry.sid, entry.kind) catch continue;

        switch (entry.kind) {
            .netd => table.registerReservedNetdThread(tid),
            .storaged => table.registerReservedStoragedThread(tid),
            .dashd => table.registerReservedDashdThread(tid),
            .containerd => table.registerReservedContainerdThread(tid),
            .clusterd => table.registerReservedClusterdThread(tid),
            .inputd => table.registerReservedInputdThread(tid),
            .windowd => table.registerReservedWindowdThread(tid),
            .configd => table.registerReservedConfigdThread(tid),
            else => {},
        }

        entry.restart_count += 1;
        restarted += 1;
        bootLog("service_manager: restarted ");
        bootLog(serviceName(entry.kind));
        bootLog("\n");
    }

    return restarted;
}
