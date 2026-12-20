const std = @import("std");
const build_options = @import("build_options");
const gdt = @import("gdt.zig");
const host_paging = @import("paging.zig");
const user_access = @import("user_access.zig");
const io_policy = @import("io_policy.zig");
const idt = @import("idt.zig");
const cpu = @import("cpu.zig");
const smp = @import("smp.zig");
const pmm = @import("../../kernel/pmm.zig");
const scheduler = @import("../../kernel/scheduler.zig");
const service_bootstrap = @import("../../services/service_bootstrap.zig");
const service_registry = @import("../../services/service_registry.zig");
const abi = @import("syscall_abi");

const endpoint_table = @import("../../ipc/endpoint_table.zig");
const task_loader = @import("../../services/task_loader.zig");
const dipc = @import("../../ipc/dipc.zig");
const router = @import("../../ipc/router.zig");
const microvm_registry = @import("../../vmm/microvm_registry.zig");

pub extern fn enterUserMode(entry_rip: u64, stack_top: u64, entry_arg0: u64, code_selector: u64, data_selector: u64) void;

pub export var user_mode_saved_kernel_rsp: u64 = 0;

pub export fn getKernelSavedRsp() u64 {
    return user_mode_saved_kernel_rsp;
}

pub export fn setKernelSavedRsp(rsp: u64) void {
    user_mode_saved_kernel_rsp = rsp;
}

pub const UserModeState = struct {
    demo_status: DemoStatus = .none,
    demo_error_code: u64 = 0,
    demo_fault_rip: u64 = 0,
    demo_cr2: u64 = 0,
    demo_syscall_status: u64 = 0,
};

pub var current_user_state: UserModeState = .{};

const DemoStatus = enum(u8) {
    none = 0,
    breakpoint = 1,
    general_protection = 2,
    page_fault = 3,
    syscall = 4,
};

var hhdm_offset: u64 = 0;
// No longer a single shared stack — each service thread gets its own
// kernel interrupt stack allocated in service_trampoline_bridge.

pub fn installHandlers(offset: u64) void {
    hhdm_offset = offset;
    idt.setGate(0x03, breakpointIsr, 0xEE);
    idt.setGate(0x0D, gpIsr, 0x8E);
    idt.setGate(0x0E, pfIsr, 0x8E);
    idt.setGate(0x80, syscallIsr, 0xEE);
    initFastSyscallForCpu(0);
}

const MSR_EFER: u32 = 0xC000_0080;
const MSR_STAR: u32 = 0xC000_0081;
const MSR_LSTAR: u32 = 0xC000_0082;
const MSR_FMASK: u32 = 0xC000_0084;
const MSR_KERNEL_GS_BASE: u32 = 0xC000_0102;

pub fn initFastSyscallForCpu(cpu_id: usize) void {
    const efer = cpu.rdmsr(MSR_EFER) | 1; // EFER.SCE = 1
    cpu.wrmsr(MSR_EFER, efer);
    // SYSCALL -> CS=0x08, SS=0x10; SYSRET64 -> SS=0x23, CS=0x2B
    const star: u64 = (@as(u64, 0x18) << 48) | (@as(u64, 0x08) << 32);
    cpu.wrmsr(MSR_STAR, star);
    cpu.wrmsr(MSR_LSTAR, @intFromPtr(&fastSyscallEntry));
    cpu.wrmsr(MSR_FMASK, 0x0000_0000_0000_0600); // Mask IF and DF on entry
    cpu.wrmsr(MSR_KERNEL_GS_BASE, gdt.syscallCpuDataAddr(cpu_id));
}

pub fn ensureKernelEntryStack() !void {
    // No-op: per-service stacks are now allocated inside service_trampoline_bridge.
}

pub fn service_trampoline_bridge() callconv(.c) void {
    scheduler.onThreadFirstDispatch();
    // This function is entered via `ret` from switchContext — SysV arg registers
    // (rdi/rsi/rdx) are NOT initialized here.  Look up entry/stack from the
    // service registry using the current thread's sid instead.
    const thread = scheduler.get_current_thread();
    const sid = thread.sid;
    const launch = service_registry.getLaunchDescriptor(sid) orelse {
        serialWrite("service_trampoline: missing launch descriptor sid=0x");
        printHex(sid);
        serialWrite("\n");
        while (true) {
            cpu.cli();
            cpu.hlt();
        }
    };

    // Set TSS.rsp0 to a fresh per-service kernel interrupt stack so that
    // Ring-3 timer/syscall traps for THIS service land on their own stack
    // rather than a shared one.  Also record both addresses in the Thread so
    // schedule() can restore them on every context switch.
    const region = pmm.allocGuardedRegion(16) orelse {
        serialWrite("service_trampoline: interrupt stack allocation failed sid=0x");
        printHex(sid);
        serialWrite("\n");
        while (true) {
            cpu.cli();
            cpu.hlt();
        }
    };
    host_paging.applyGuardPages(hhdm_offset, region);
    const stack_top_virt = region.data_phys + @as(u64, region.n_pages) * 4096 + hhdm_offset;

    if (service_registry.getTaskBoundAddressSpace(sid)) |pml4_phys| {
        thread.user_pml4 = pml4_phys;
        cpu.writeCr3(pml4_phys);
    }
    thread.kernel_int_stack_region = region;
    thread.kernel_int_stack_top = stack_top_virt;
    gdt.setKernelRsp0(stack_top_virt);

    enterUserMode(launch.entry_rip, launch.stack_top, launch.bootstrap_page_phys, 0x18, 0x20);
}

/// Trampoline for Ring-3 threads spawned via SYS_SPAWN_THREAD.
/// Called by switchContext on the first dispatch of an extra service thread.
/// Reads entry/stack from the current Thread struct (set by spawnUserThread)
/// and enters user mode at the service-supplied RIP.
pub fn service_extra_thread_trampoline() callconv(.c) void {
    scheduler.onThreadFirstDispatch();
    const thread = scheduler.get_current_thread();
    const sid = thread.sid;

    // Allocate a dedicated kernel interrupt stack for this thread so that
    // Ring-3 traps (syscalls, faults) land on a private stack, not a shared one.
    const region = pmm.allocGuardedRegion(16) orelse {
        serialWrite("extra_thread: kernel interrupt stack alloc failed sid=0x");
        printHex(sid);
        serialWrite("\n");
        while (true) {
            cpu.cli();
            cpu.hlt();
        }
    };
    host_paging.applyGuardPages(hhdm_offset, region);
    const stack_top_virt = region.data_phys + @as(u64, region.n_pages) * 4096 + hhdm_offset;

    if (service_registry.getTaskBoundAddressSpace(sid)) |pml4_phys| {
        thread.user_pml4 = pml4_phys;
        cpu.writeCr3(pml4_phys);
    }
    thread.kernel_int_stack_region = region;
    thread.kernel_int_stack_top = stack_top_virt;
    gdt.setKernelRsp0(stack_top_virt);

    // Enter user mode at the thread's own entry point + stack.
    // Pass 0 as arg0 (no bootstrap page for extra threads).
    enterUserMode(thread.user_entry, thread.user_stack_va, 0, 0x18, 0x20);
}

fn userSerialAcquire() void {
    smp.serialAcquire();
}

fn userSerialRelease() void {
    smp.serialRelease();
}

var pci_lock: bool = false;

fn pciAcquire() void {
    while (@atomicRmw(bool, &pci_lock, .Xchg, true, .seq_cst)) {
        asm volatile ("pause");
    }
}

fn pciRelease() void {
    @atomicStore(bool, &pci_lock, false, .seq_cst);
}

/// PCI devices a driver service has claimed (by enabling it); guarded by `pci_lock`.
var pci_claims: io_policy.ClaimTable = .{};

/// Read a config dword (off must be 4-aligned). Takes `pci_lock` itself for the CF8 path,
/// so callers must NOT hold it.
fn pciCfgRead32(bus: u8, dev: u8, func: u8, off: u8) u32 {
    const acpi_mod = @import("acpi.zig");
    if (acpi_mod.ecamPhysAddr(bus, dev, func, off & 0xFC)) |ecam_phys| {
        return @as(*volatile u32, @ptrFromInt(ecam_phys + hhdm_offset)).*;
    }
    pciAcquire();
    defer pciRelease();
    cpu.outl(0xcf8, 0x80000000 | (@as(u32, bus) << 16) | (@as(u32, dev) << 11) | (@as(u32, func) << 8) | (off & 0xfc));
    return cpu.inl(0xcfc);
}

fn pciCfgWrite32(bus: u8, dev: u8, func: u8, off: u8, val: u32) void {
    const acpi_mod = @import("acpi.zig");
    if (acpi_mod.ecamPhysAddr(bus, dev, func, off & 0xFC)) |ecam_phys| {
        @as(*volatile u32, @ptrFromInt(ecam_phys + hhdm_offset)).* = val;
        return;
    }
    pciAcquire();
    defer pciRelease();
    cpu.outl(0xcf8, 0x80000000 | (@as(u32, bus) << 16) | (@as(u32, dev) << 11) | (@as(u32, func) << 8) | (off & 0xfc));
    cpu.outl(0xcfc, val);
}

fn pciCfgWrite16(bus: u8, dev: u8, func: u8, off: u8, val: u16) void {
    const acpi_mod = @import("acpi.zig");
    if (acpi_mod.ecamPhysAddr(bus, dev, func, off & 0xFE)) |ecam_phys| {
        @as(*volatile u16, @ptrFromInt(ecam_phys + hhdm_offset)).* = val;
        return;
    }
    pciAcquire();
    defer pciRelease();
    cpu.outl(0xcf8, 0x80000000 | (@as(u32, bus) << 16) | (@as(u32, dev) << 11) | (@as(u32, func) << 8) | (off & 0xfc));
    cpu.outw(0xcfc + @as(u16, off & 2), val);
}

/// Probe the real base and size of all memory BARs on `(bus, dev, func)` with
/// I/O and memory decoding temporarily disabled.
fn probeDeviceMmioBars(bus: u8, dev: u8, func: u8) [io_policy.MAX_MMIO_BARS]io_policy.MmioBar {
    var bars: [io_policy.MAX_MMIO_BARS]io_policy.MmioBar = @splat(.{});
    const orig_cmd: u16 = @truncate(pciCfgRead32(bus, dev, func, 0x04));
    pciCfgWrite16(bus, dev, func, 0x04, orig_cmd & ~@as(u16, 0x0003));
    defer pciCfgWrite16(bus, dev, func, 0x04, orig_cmd);

    var idx: usize = 0;
    while (idx < io_policy.MAX_MMIO_BARS) {
        const off: u8 = @intCast(0x10 + idx * 4);
        const orig_lo = pciCfgRead32(bus, dev, func, off);
        if ((orig_lo & 1) != 0) {
            // I/O space BAR
            idx += 1;
            continue;
        }
        const bar_type = (orig_lo >> 1) & 0x3;
        const is_64 = (bar_type == 2) and (idx + 1 < io_policy.MAX_MMIO_BARS);
        const orig_hi: u32 = if (is_64) pciCfgRead32(bus, dev, func, off + 4) else 0;

        pciCfgWrite32(bus, dev, func, off, 0xFFFF_FFFF);
        const mask_lo = pciCfgRead32(bus, dev, func, off);
        const mask_hi: u32 = if (is_64) blk: {
            pciCfgWrite32(bus, dev, func, off + 4, 0xFFFF_FFFF);
            break :blk pciCfgRead32(bus, dev, func, off + 4);
        } else 0;

        pciCfgWrite32(bus, dev, func, off, orig_lo);
        if (is_64) {
            pciCfgWrite32(bus, dev, func, off + 4, orig_hi);
        }

        if (is_64) {
            const base = (@as(u64, orig_hi) << 32) | @as(u64, orig_lo & ~@as(u32, 0xF));
            const mask = (@as(u64, mask_hi) << 32) | @as(u64, mask_lo & ~@as(u32, 0xF));
            const size = if (mask == 0) 0 else (~mask) +% 1;
            if (base != 0 and size != 0 and size <= (1 << 36) and base <= std.math.maxInt(u64) - size) {
                bars[idx] = .{ .base = base, .size = size };
            }
            idx += 2;
        } else {
            const base: u64 = orig_lo & ~@as(u32, 0xF);
            const mask32: u32 = mask_lo & ~@as(u32, 0xF);
            const size: u64 = if (mask32 == 0) 0 else @as(u64, (~mask32) +% 1);
            if (base != 0 and size != 0 and base <= std.math.maxInt(u64) - size) {
                bars[idx] = .{ .base = base, .size = size };
            }
            idx += 1;
        }
    }
    return bars;
}

fn mmioRangeAllowedForService(sid: u32, phys: u64, len: u64) bool {
    pciAcquire();
    defer pciRelease();
    return pci_claims.mmioRangeAllowed(sid, phys, len);
}

pub fn releasePciClaimsForService(sid: u32) void {
    pciAcquire();
    pci_claims.releaseService(sid);
    pciRelease();
    @import("vtd.zig").detachService(sid);
}

fn serviceClass(kind: service_bootstrap.ServiceKind) ?u8 {
    return switch (kind) {
        .netd => io_policy.PCI_CLASS_NETWORK,
        .storaged => io_policy.PCI_CLASS_MASS_STORAGE,
        else => null,
    };
}

/// True iff `port`..`port+size` lies in an I/O BAR of a device claimed by `sid`.
fn portAllowedForService(sid: u32, port: u16, size: u8) bool {
    var i: usize = 0;
    while (i < io_policy.MAX_CLAIMS) : (i += 1) {
        pciAcquire();
        const e = pci_claims.entries[i];
        pciRelease();
        if (!e.used or e.sid != sid) continue;
        const bus: u8 = @truncate(e.bdf >> 8);
        const dev: u8 = @truncate((e.bdf >> 3) & 0x1F);
        const func: u8 = @truncate(e.bdf & 0x7);
        var bar_off: u8 = 0x10;
        while (bar_off <= 0x24) : (bar_off += 4) {
            if (io_policy.ioBarContains(pciCfgRead32(bus, dev, func, bar_off), port, size)) return true;
        }
    }
    return false;
}

fn outb(port: u16, val: u8) void {
    cpu.outb(port, val);
}

fn serialByte(c: u8) void {
    outb(0x3F8, c);
}

fn serialWrite(s: []const u8) void {
    userSerialAcquire();
    defer userSerialRelease();
    for (s) |c| outb(0x3F8, c);
}

fn printHexRaw(n: u64) void {
    const hex = "0123456789ABCDEF";
    var shift: u6 = 60;
    while (true) {
        const nibble: usize = @intCast((n >> shift) & 0xF);
        outb(0x3F8, hex[nibble]);
        if (shift == 0) break;
        shift -= 4;
    }
}

fn printHex(n: u64) void {
    userSerialAcquire();
    defer userSerialRelease();
    printHexRaw(n);
}

inline fn clearSmapAccessIfActive() void {
    if ((cpu.readCr4() & (1 << 21)) != 0) cpu.clac();
}

pub export fn userModeBreakpointBridge(status: u64, arg0: u64, rip: u64) void {
    _ = status;
    _ = arg0;
    serialWrite("\n[BP] rip=");
    printHex(rip);
    serialWrite("\n");
    current_user_state.demo_status = .breakpoint;
}

pub export fn userModeGpBridge(error_code: u64, rip: u64, cs: u64, flags: u64, rsp: u64, ss: u64) void {
    clearSmapAccessIfActive();
    const user_fault = (cs & 0x3) != 0;
    serialWrite("\n[GPF]");
    if (user_fault) {
        const t_gp_info = scheduler.get_current_thread();
        serialWrite(" [");
        serialWrite(t_gp_info.nameSlice());
        serialWrite("] sid=0x");
        printHex(t_gp_info.sid);
    }
    serialWrite(" err=0x");
    printHex(error_code);
    serialWrite(" rip=0x");
    printHex(rip);
    serialWrite(" cs=0x");
    printHex(cs);
    serialWrite(" ss=0x");
    printHex(ss);
    serialWrite(" flags=0x");
    printHex(flags);
    serialWrite(" rsp=0x");
    printHex(rsp);
    if (user_fault) {
        serialWrite(" cr3=0x");
        printHex(cpu.readCr3());
    }
    serialWrite("\n");

    if ((cs & 0x3) == 0) {
        serialWrite("FATAL: kernel general protection fault\n");
        while (true) {
            cpu.cli();
            cpu.hlt();
        }
    }

    current_user_state.demo_status = .general_protection;
    current_user_state.demo_error_code = error_code;
    current_user_state.demo_fault_rip = rip;

    // Ring-3 fault: record fault state, reclaim owned DIPC/IRQ resources, and park thread.
    const t_gp = scheduler.get_current_thread();
    reclaimFaultedServiceResources(t_gp.sid, error_code, rip);
    t_gp.state = .Waiting;
    scheduler.schedule();
}

pub export fn userModeBadSysretBridge(bad_rip: u64) callconv(.c) noreturn {
    clearSmapAccessIfActive();
    serialWrite("\n[SECURITY] non-canonical or kernel sysret RIP=0x");
    printHex(bad_rip);
    serialWrite("\n");
    const t = scheduler.get_current_thread();
    reclaimFaultedServiceResources(t.sid, 0x0D, bad_rip);
    t.terminated = true;
    t.state = .Waiting;
    while (true) {
        scheduler.schedule();
        cpu.pause();
    }
}

fn reclaimFaultedServiceResources(sid: u32, fault_code: u64, fault_addr: u64) void {
    if (sid == 0) return;
    _ = service_registry.markFaulted(sid, fault_code, fault_addr);
    scheduler.terminateServiceThreads(sid, scheduler.get_current_thread().id);
    @import("irq_broker.zig").releaseAllForService(sid);
    releasePciClaimsForService(sid);
    const recv_phys = service_registry.clearRecvPage(sid);
    if (recv_phys != 0) {
        pmm.freePage(recv_phys);
        service_registry.releaseDipcSlot(sid);
    }
    smp.broadcastTlbShootdown(0x0000_7F00_0000_0000);
    var pending: [16]u64 = @splat(0);
    const count = service_registry.drainPendingRecvPages(sid, &pending);
    for (pending[0..count]) |p| {
        pmm.freePage(p);
        service_registry.releaseDipcSlot(sid);
    }
}

pub export fn userModePfBridge(error_code: u64, cr2: u64, rip: u64, cs: u64) void {
    clearSmapAccessIfActive();
    current_user_state.demo_status = .page_fault;
    current_user_state.demo_error_code = error_code;
    current_user_state.demo_cr2 = cr2;
    current_user_state.demo_fault_rip = rip;
    const user_fault = (cs & 0x3) != 0;
    serialWrite("\n[PF]");
    if (user_fault) {
        const t_pf_info = scheduler.get_current_thread();
        serialWrite(" [");
        serialWrite(t_pf_info.nameSlice());
        serialWrite("] sid=0x");
        printHex(t_pf_info.sid);
    }
    serialWrite(" addr=0x");
    printHex(cr2);
    serialWrite(" err=0x");
    printHex(error_code);
    serialWrite(" rip=0x");
    printHex(rip);
    serialWrite(" cs=0x");
    printHex(cs);
    serialWrite("\n");

    // If Ring-3 fault, record fault state, reclaim owned resources, and park thread.
    if (user_fault) {
        const t_pf = scheduler.get_current_thread();
        reclaimFaultedServiceResources(t_pf.sid, error_code, cr2);
        t_pf.state = .Waiting;
        scheduler.schedule();
    } else {
        serialWrite("FATAL: kernel page fault\n");
        while (true) {
            cpu.cli();
            cpu.hlt();
        }
    }
}

/// Undo a partially completed SYS_MMAP: unmap and free the first `count` pages.
fn rollbackMmap(pml4: u64, base_va: u64, count: u32) void {
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const va = base_va + @as(u64, i) * pmm.PAGE_SIZE;
        const phys = host_paging.translateInAddressSpace(hhdm_offset, pml4, va) orelse continue;
        host_paging.unmapUserPage(hhdm_offset, pml4, va) catch {};
        smp.broadcastTlbShootdown(va);
        pmm.freePage(phys & ~@as(u64, 0xFFF));
    }
}

pub fn accessOk(ptr: u64, size: u64) bool {
    const limit: u64 = 0x0000_8000_0000_0000;
    if (ptr >= limit) return false;
    const end = ptr +% size;
    if (end < ptr or end > limit) return false;
    return true;
}

pub export fn userModeSyscallBridge(op: u64, arg0: u64, arg1: u64, rip: u64, token: u64) u64 {
    _ = rip;
    // Emit one byte per syscall to keep the QEMU serial-file backend
    // flushing.  Without continuous UART activity the `-serial file:`
    // backend may buffer indefinitely and services 03-08 appear silent.
    if (build_options.serial_syscall_keepalive) {
        serialByte('.');
    }

    // --- Syscall allow-list & thread-bound identity enforcement ---
    // Skip legacy nop ops (0x1000..0x1004) since they are harmless.
    const caller_thread_sid = scheduler.get_current_thread().sid;
    if (op < 0x1000 or op > 0x1004) {
        if (op == abi.SYS_SERIAL_WRITE) {
            // SYS_SERIAL_WRITE may be called with token=0 from lib.serialWrite;
            // authenticate against the kernel-owned thread sid.
            if (caller_thread_sid != 0) {
                const kind = service_registry.getServiceKind(caller_thread_sid) orelse return 0xFFFFFFFF;
                if (!service_bootstrap.isSyscallAllowed(kind, op)) return 0xFFFFFFFF;
            }
        } else {
            const sid = service_registry.serviceIdForCapability(token) orelse {
                serialWrite("[SECURITY] syscall denied: invalid capability token\n");
                return 0xFFFFFFFF;
            };
            if (caller_thread_sid != 0 and sid != caller_thread_sid) {
                serialWrite("[SECURITY] syscall denied: capability token does not match calling service\n");
                return 0xFFFFFFFF;
            }
            const kind = service_registry.getServiceKind(sid) orelse return 0xFFFFFFFF;
            if (!service_bootstrap.isSyscallAllowed(kind, op)) {
                serialWrite("[SECURITY] syscall op=0x");
                printHex(op);
                serialWrite(" denied for service kind=0x");
                printHex(@backingInt(kind));
                serialWrite("\n");
                return 0xFFFFFFFF;
            }
        }
    }

    switch (op) {
        0x1000...0x1004 => {
            return 0;
        },
        abi.SYS_ACTIVATE => {
            const sid = service_registry.serviceIdForCapability(token) orelse return 0xFFFFFFFF;
            _ = service_registry.updateServiceState(sid, .active);
            return 0;
        },
        abi.SYS_REGISTER => {
            const sid = service_registry.serviceIdForCapability(token) orelse return 0xFFFFFFFF;
            const kind = service_registry.getServiceKind(sid) orelse return 0xFFFFFFFF;
            const table = @import("../../ipc/manager.zig").endpointTable();
            const identity = @import("../../ipc/identity.zig");
            switch (kind) {
                .netd => {
                    table.registerReservedNetdService(sid);
                },
                .storaged => table.registerReservedStoragedService(sid),
                .dashd => table.registerReservedDashdService(sid),
                .containerd => table.registerReservedContainerdService(sid),
                .clusterd => table.registerReservedClusterdService(sid),
                .inputd => table.registerReservedInputdService(sid),
                .windowd => table.registerReservedWindowdService(sid),
                .configd => table.registerReservedConfigdService(sid),
                else => return 0xFFFFFFFF,
            }
            _ = service_registry.updateServiceState(sid, .registered);

            // Broadcast registry state
            const hhdm_offset_local = hhdm_offset;

            const node_config = @import("../../ipc/node_config.zig");
            const control_protocol = @import("../../control/control_protocol.zig");

            const dst_node = dipc.Ipv6Addr{ .bytes = [_]u8{ 0xff, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 } };
            const dst_addr = dipc.Address{
                .node = dst_node,
                .endpoint = @backingInt(identity.ReservedEndpoint.kernel_control),
            };
            const src_addr = dipc.Address{
                .node = node_config.getLocalNode(),
                .endpoint = @backingInt(identity.ReservedEndpoint.kernel_control),
            };

            var payload = control_protocol.ControlHeader{
                .op = .registry_sync,
                .payload_len = @sizeOf(control_protocol.RegistrySyncPayload),
            };
            var sync_payload = control_protocol.RegistrySyncPayload{
                .service_id = sid,
                .service_kind = @backingInt(kind),
                .state = @backingInt(@import("../../services/service_registry.zig").ServiceState.registered),
            };

            var combined_payload: [16]u8 = undefined;
            @memcpy(combined_payload[0..8], std.mem.asBytes(&payload)[0..8]);
            @memcpy(combined_payload[8..16], std.mem.asBytes(&sync_payload)[0..8]);

            const msg_page = dipc.allocPageMessage(hhdm_offset_local, src_addr, dst_addr, &combined_payload) catch 0;
            if (msg_page != 0) {
                _ = router.routePageWithLocalNode(hhdm_offset_local, table, msg_page) catch {};
            }

            const configd_addr = dipc.Address{
                .node = node_config.getLocalNode(),
                .endpoint = @backingInt(identity.ReservedEndpoint.configd),
            };
            const configd_page = dipc.allocPageMessage(hhdm_offset_local, src_addr, configd_addr, &combined_payload) catch 0;
            if (configd_page != 0) {
                _ = router.routePageWithLocalNode(hhdm_offset_local, table, configd_page) catch {};
            }

            const clusterd_addr = dipc.Address{
                .node = node_config.getLocalNode(),
                .endpoint = @backingInt(identity.ReservedEndpoint.clusterd),
            };
            const clusterd_page = dipc.allocPageMessage(hhdm_offset_local, src_addr, clusterd_addr, &combined_payload) catch 0;
            if (clusterd_page != 0) {
                _ = router.routePageWithLocalNode(hhdm_offset_local, table, clusterd_page) catch {};
            }

            return 0;
        },
        abi.SYS_RECV => {
            const sid3 = service_registry.serviceIdForCapability(token) orelse return 0;
            const msg = scheduler.receiveOrPark();
            if (msg) |m| {
                service_registry.recordDeliveredRecvPage(sid3, m);
                return m;
            }
            return 0;
        },
        abi.SYS_FREE_PAGE => {
            // op=4: free page. If arg0 == DIPC_RECV_VA, unmap the receive window
            // and free the underlying physical page stored in service state.
            const RECV_VA: u64 = 0x0000_7F00_0000_0000;
            const sid4 = service_registry.serviceIdForCapability(token) orelse return 0;
            if (arg0 == RECV_VA) {
                const recv_phys = service_registry.clearRecvPage(sid4);
                if (recv_phys != 0) {
                    const pml4_4 = service_registry.getTaskBoundAddressSpace(sid4) orelse {
                        pmm.freePage(recv_phys);
                        service_registry.releaseDipcSlot(sid4);
                        return 0;
                    };
                    const old_cr3_4 = cpu.readCr3();
                    cpu.writeCr3(pml4_4);
                    host_paging.unmap(hhdm_offset, RECV_VA) catch {};
                    cpu.writeCr3(old_cr3_4);
                    smp.broadcastTlbShootdown(RECV_VA);
                    pmm.freePage(recv_phys);
                    service_registry.releaseDipcSlot(sid4);
                }
            } else if (service_registry.consumeDeliveredRecvPage(sid4, arg0)) {
                pmm.freePage(arg0);
                service_registry.releaseDipcSlot(sid4);
            } else {
                serialWrite("[SECURITY] SYS_FREE_PAGE denied: page not owned by caller\n");
            }
            return 0;
        },
        // op=5: allocate DMA pages (contiguous), map into service DMA window.
        // arg0 = num_pages, arg1 = window_slot_start (0..15).
        // Returns physical base address of the allocation, or 0 on failure.
        abi.SYS_ALLOC_DMA => {
            const sid5 = service_registry.serviceIdForCapability(token) orelse {
                serialWrite("dma_alloc: invalid capability token\n");
                return 0;
            };
            const pml4_5 = service_registry.getTaskBoundAddressSpace(sid5) orelse {
                serialWrite("dma_alloc: service has no address space\n");
                return 0;
            };
            const num5 = @as(u32, @truncate(arg0));
            const slot5 = @as(u32, @truncate(arg1));
            if (num5 == 0 or num5 > 16 or slot5 >= 16 or num5 > 16 - slot5) {
                serialWrite("dma_alloc: invalid page count or DMA window slot\n");
                return 0;
            }
            const phys5 = pmm.allocContiguousAligned(num5, 1) orelse {
                serialWrite("dma_alloc: contiguous physical allocation failed\n");
                return 0;
            };
            const dma_bytes: [*]u8 = @ptrFromInt(phys5 + hhdm_offset);
            const dma_len = @as(usize, num5) * pmm.PAGE_SIZE;
            @memset(dma_bytes[0..dma_len], 0);

            // Frames displaced from re-used slots are returned to the PMM after the
            // TLB shootdown below, so repeated allocation cannot exhaust RAM:
            // a service never owns more than 16 DMA pages at once.
            var displaced: [16]u64 = @splat(0);
            var displaced_va: [16]u64 = @splat(0);
            var n_displaced: usize = 0;
            var idx5: u32 = 0;
            const vtd_mod = @import("vtd.zig");
            while (idx5 < num5) : (idx5 += 1) {
                const dma_va: u64 = 0x0000_7D00_0000_0000 + (@as(u64, slot5 + idx5)) * pmm.PAGE_SIZE;
                host_paging.unmapUserPage(hhdm_offset, pml4_5, dma_va) catch {};
                const dma_flags: u64 = task_loader.USER_DATA_PAGE_FLAGS | (1 << 3) | (1 << 4);
                const page_phys = phys5 + @as(u64, idx5) * pmm.PAGE_SIZE;
                if (!vtd_mod.mapServiceDmaPage(sid5, page_phys, true)) {
                    serialWrite("dma_alloc: VT-d DMA map failed\n");
                    var rest: u32 = idx5;
                    while (rest < num5) : (rest += 1) pmm.freePage(phys5 + @as(u64, rest) * pmm.PAGE_SIZE);
                    break;
                }
                task_loader.mapPageInAddressSpace(pml4_5, hhdm_offset, dma_va, page_phys, dma_flags) catch {
                    vtd_mod.unmapServiceDmaPage(sid5, page_phys);
                    serialWrite("dma_alloc: failed to map DMA window\n");
                    // Frames not yet handed to the service go straight back.
                    var rest: u32 = idx5;
                    while (rest < num5) : (rest += 1) pmm.freePage(phys5 + @as(u64, rest) * pmm.PAGE_SIZE);
                    break;
                };
                const old5 = service_registry.recordDmaSlot(sid5, slot5 + idx5, page_phys);
                if (old5 != 0 and old5 != page_phys) {
                    displaced[n_displaced] = old5;
                    displaced_va[n_displaced] = dma_va;
                    n_displaced += 1;
                }
            }
            const mapped_all = idx5 == num5;
            cpu.writeCr3(pml4_5);
            for (displaced_va[0..n_displaced]) |va| smp.broadcastTlbShootdown(va);
            for (displaced[0..n_displaced]) |old| {
                vtd_mod.unmapServiceDmaPage(sid5, old);
                pmm.freePage(old);
            }
            if (!mapped_all) return 0;
            {
                userSerialAcquire();
                defer userSerialRelease();
                for ("dma_alloc ok: sid=") |c| outb(0x3F8, c);
                printHexRaw(sid5);
                for (" slot=") |c| outb(0x3F8, c);
                printHexRaw(slot5);
                for (" phys=") |c| outb(0x3F8, c);
                printHexRaw(phys5);
                outb(0x3F8, '\n');
            }
            return phys5;
        },
        // op=6: send a DIPC page. arg0 = phys base of a DMA page holding a DIPC message.
        // Kernel copies it to a fresh PMM page, re-signs with kernel auth key, and routes.
        // Returns 0 on success, 1 on failure.
        abi.SYS_SEND_PAGE => {
            const sid6 = service_registry.serviceIdForCapability(token) orelse {
                serialWrite("[SEND_PAGE] Invalid capability token\n");
                return 1;
            };
            // Rate-limit: reject if this service already has too many pages in-flight.
            if (!service_registry.acquireDipcSlot(sid6)) {
                serialWrite("[SECURITY] DIPC rate limit exceeded for service\n");
                return 1;
            }
            defer service_registry.releaseDipcSlot(sid6);
            const src_phys = arg0;
            if (src_phys == 0 or (src_phys & 0xFFF) != 0 or !service_registry.ownsDmaPage(sid6, src_phys)) {
                serialWrite("[SEND_PAGE] Bad or unowned physical address\n");
                return 1;
            }
            const src_hdr: *const dipc.PageHeader = @ptrFromInt(src_phys + hhdm_offset);
            if (src_hdr.magic != dipc.WireMagic) {
                serialWrite("[SEND_PAGE] Bad magic\n");
                return 1;
            }
            const sender_kind = service_registry.getServiceKind(sid6) orelse {
                serialWrite("[SEND_PAGE] Service identity unavailable\n");
                return 1;
            };
            const payload_len6 = @as(usize, src_hdr.payload_len);
            if (payload_len6 > dipc.MAX_PAYLOAD) {
                serialWrite("[SEND_PAGE] Payload too large\n");
                return 1;
            }
            // Allocate a fresh kernel-owned page for routing.
            const dst_phys = pmm.allocPage() orelse {
                serialWrite("[SEND_PAGE] OOM\n");
                return 1;
            };
            const dst_virt = dst_phys + hhdm_offset;
            // Copy header + payload.
            const src_bytes: [*]const u8 = @ptrFromInt(src_phys + hhdm_offset);
            const dst_bytes: [*]u8 = @ptrFromInt(dst_virt);
            @memcpy(dst_bytes[0 .. dipc.HEADER_SIZE + payload_len6], src_bytes[0 .. dipc.HEADER_SIZE + payload_len6]);
            {
                const claimed: *const dipc.PageHeader = @ptrFromInt(dst_virt);
                if (claimed.magic != dipc.WireMagic or claimed.version != dipc.WireVersion or
                    claimed.header_len != dipc.HEADER_SIZE or claimed.payload_len != payload_len6)
                {
                    serialWrite("[SECURITY] DIPC dropped: invalid copied header\n");
                    pmm.freePage(dst_phys);
                    return 1;
                }
                const node_cfg = @import("../../ipc/node_config.zig");
                const src_node = claimed.src.node;
                const src_zero = std.mem.allEqual(u8, &src_node.bytes, 0);
                const remote = !src_zero and !node_cfg.isLocalAddress(src_node);
                const cluster_tag_valid = if (remote and sender_kind == .netd)
                    dipc.verifyClusterTag(hhdm_offset, dst_phys)
                else
                    false;
                if (!service_bootstrap.isAuthorizedSourceClaim(sender_kind, claimed.src.endpoint, remote, cluster_tag_valid)) {
                    serialWrite("[SECURITY] DIPC dropped: unauthorized source claim\n");
                    pmm.freePage(dst_phys);
                    return 1;
                }
            }
            // Re-sign with kernel auth key.
            const dst_hdr: *dipc.PageHeader = @ptrFromInt(dst_virt);
            const payload6: [*]const u8 = @ptrFromInt(dst_virt + dipc.HEADER_SIZE);
            dst_hdr.auth_tag = dipc.computeAuthTag(dst_hdr.src, dst_hdr.dst, payload6[0..payload_len6]);
            const table6 = @import("../../ipc/manager.zig").endpointTable();

            const identity = @import("../../ipc/identity.zig");
            const node_config = @import("../../ipc/node_config.zig");
            _ = node_config; // temporarily unused

            const is_kernel_control = dst_hdr.dst.endpoint == @backingInt(identity.ReservedEndpoint.kernel_control);

            if (is_kernel_control) {
                const control_handler = @import("../../control/control_handler.zig");
                control_handler.handleKernelControlPage(hhdm_offset, table6, dst_phys) catch |err| {
                    if (err == error.Unauthorized) {
                        serialWrite("[SEND_PAGE] handleKernelControlPage Unauthorized\n");
                    } else if (err == error.BadHeader) {
                        serialWrite("[SEND_PAGE] handleKernelControlPage BadHeader\n");
                    } else if (err == error.BadPayload) {
                        serialWrite("[SEND_PAGE] handleKernelControlPage BadPayload\n");
                    } else {
                        serialWrite("[SEND_PAGE] handleKernelControlPage (other error)\n");
                    }
                    pmm.freePage(dst_phys);
                    return 1;
                };
                pmm.freePage(dst_phys);
                return 0;
            }

            var retries: usize = 0;
            while (retries < 5) : (retries += 1) {
                if (router.routePageWithLocalNode(hhdm_offset, table6, dst_phys)) |_| {
                    return 0;
                } else |err| {
                    if (err == error.Busy) {
                        scheduler.schedule();
                        continue;
                    }
                    serialWrite("[SEND_PAGE] routePageWithLocalNode failed\n");
                    pmm.freePage(dst_phys);
                    return 1;
                }
            }
            serialWrite("[SEND_PAGE] routePageWithLocalNode busy timeout\n");
            pmm.freePage(dst_phys);
            return 1;
        },
        // op=7: map a physical MMIO range into service IO window (0x7E00_0000_0000).
        // arg0 = phys_base (page-aligned), arg1 = num_pages.
        // Returns IO_WINDOW_VA on success, 0 on failure.
        abi.SYS_MAP_MMIO => {
            const sid7 = service_registry.serviceIdForCapability(token) orelse return 0;
            const pml4_7 = service_registry.getTaskBoundAddressSpace(sid7) orelse return 0;
            const phys7 = arg0 & ~@as(u64, 0xFFF);
            const num7 = @as(u32, @truncate(arg1));
            if (num7 == 0 or num7 > 256) return 0;
            const total_bytes = @as(u64, num7) * pmm.PAGE_SIZE;
            if (phys7 < 0x10_0000 or phys7 > std.math.maxInt(u64) - total_bytes) return 0;
            // Reject any mapping that overlaps host RAM or host-reserved MMIO (LAPIC, IOAPIC,
            // HPET, VT-d DRHDs, MCFG ECAM), or lies outside a PCI BAR claimed by this service.
            if (pmm.rangeOverlapsHostRam(phys7, total_bytes)) {
                serialWrite("[SECURITY] SYS_MAP_MMIO denied: target overlaps host RAM\n");
                return 0;
            }
            if (io_policy.isHostReservedMmio(phys7, total_bytes, @import("acpi.zig").getTopology())) {
                serialWrite("[SECURITY] SYS_MAP_MMIO denied: target overlaps host-reserved MMIO\n");
                return 0;
            }
            if (!mmioRangeAllowedForService(sid7, phys7, total_bytes)) {
                serialWrite("[SECURITY] SYS_MAP_MMIO denied: target outside claimed device BARs\n");
                return 0;
            }
            const IO_VA: u64 = 0x0000_7E00_0000_0000;
            // PWT|PCD bits for uncached MMIO access (bits 3 and 4 of PTE flags), non-executable.
            const io_flags: u64 = task_loader.USER_DATA_PAGE_FLAGS | (1 << 3) | (1 << 4);
            var idx7: u32 = 0;
            while (idx7 < num7) : (idx7 += 1) {
                const io_va = IO_VA + @as(u64, idx7) * pmm.PAGE_SIZE;
                host_paging.unmapUserPage(hhdm_offset, pml4_7, io_va) catch {};
                task_loader.mapPageInAddressSpace(
                    pml4_7,
                    hhdm_offset,
                    io_va,
                    phys7 + @as(u64, idx7) * pmm.PAGE_SIZE,
                    io_flags,
                ) catch return 0;
            }
            cpu.writeCr3(pml4_7);
            if (num7 <= 16) {
                var s7: u32 = 0;
                while (s7 < num7) : (s7 += 1) {
                    smp.broadcastTlbShootdown(IO_VA + @as(u64, s7) * pmm.PAGE_SIZE);
                }
            } else {
                smp.broadcastTlbShootdown(0);
            }
            return IO_VA;
        },
        // op=21: read varde shell history into a caller-supplied DMA page.
        // arg0 = phys address of destination page.
        // Returns number of bytes copied (clamped to page size).
        // Restricted to windowd.
        abi.SYS_GET_VARDE_LOG => {
            const sid = service_registry.serviceIdForCapability(token) orelse return 0;
            const kind = service_registry.getServiceKind(sid) orelse return 0;
            if (kind != .windowd) return 0;
            const vsh = @import("../../kernel/varde_shell.zig");
            const page = arg0;
            if (page == 0 or (page & 0xFFF) != 0 or !service_registry.ownsDmaPage(sid, page)) return 0;
            const len = @min(vsh.history_pos, 4095);
            const dest: [*]u8 = @ptrFromInt(page + hhdm_offset);
            @memcpy(dest[0..len], vsh.history_buf[0..len]);
            dest[len] = 0;
            return len;
        },
        abi.SYS_FB_DRAW => {
            const sid = service_registry.serviceIdForCapability(token) orelse return 0;
            const kind = service_registry.getServiceKind(sid) orelse return 0;
            // Only windowd and dashd (for legacy fallback) can draw
            if (kind != .windowd and kind != .dashd) return 0;
            const page16 = arg0;
            if (page16 == 0 or (page16 & 0xFFF) > (4096 - 256) or !service_registry.ownsDmaPage(sid, page16)) return 0;
            const row16 = @as(u32, @truncate(arg1 >> 32));
            const col16 = @as(u32, @truncate(arg1 & 0xFFFF_FFFF));
            const text: [*]const u8 = @ptrFromInt(page16 + hhdm_offset);
            const fb = @import("../../kernel/fb.zig");
            var ci: u32 = 0;
            while (ci < 256) : (ci += 1) {
                const c = text[ci];
                if (c == 0) break;
                // 64-bit math: user-controlled row/col must not wrap u32 into the visible area.
                const px = (@as(u64, col16) + ci) * fb.CharWidth;
                const py = @as(u64, row16) * fb.CharHeight;
                if (px > 0xFFFF_FFFF or py > 0xFFFF_FFFF) break;
                fb.drawChar(@intCast(px), @intCast(py), c, fb.ColorGoldenYellow, fb.ColorSeaGray);
            }
            return 0;
        },
        // op=17: map a received DIPC page (phys address from op=3) into the service's
        // receive window at VA 0x7F00_0000_0000 and return that VA.
        // arg0 = page_phys.  Returns DIPC_RECV_VA or 0 on failure.
        abi.SYS_MAP_RECV => {
            const RECV_VA: u64 = 0x0000_7F00_0000_0000;
            const page17 = arg0;
            const sid17 = service_registry.serviceIdForCapability(token) orelse return 0;
            const pml4_17 = service_registry.getTaskBoundAddressSpace(sid17) orelse return 0;
            if (page17 == 0 or (page17 & 0xFFF) != 0) return 0;
            if (!service_registry.consumeDeliveredRecvPage(sid17, page17)) {
                serialWrite("[SECURITY] SYS_MAP_RECV denied: page not delivered to caller\n");
                return 0;
            }
            host_paging.unmapUserPage(hhdm_offset, pml4_17, RECV_VA) catch {};
            task_loader.mapPageInAddressSpace(pml4_17, hhdm_offset, RECV_VA, page17, task_loader.USER_DATA_PAGE_FLAGS) catch {
                serialWrite("[SYS_MAP_RECV] mapPageInAddressSpace failed\n");
                return 0;
            };
            service_registry.setRecvPage(sid17, page17);
            cpu.writeCr3(pml4_17);
            smp.broadcastTlbShootdown(RECV_VA);
            return RECV_VA;
        },
        // op=18: SYS_FB_DRAW_COLORED — draw text at (col, row) with explicit fg/bg colors.
        // arg0 = phys DMA page holding null-terminated text (up to 256 chars).
        // arg1[63:32] = (row<<16)|col packed as u32, arg1[31:0] = fg color (0x00RRGGBB).
        // bg color is always ColorSeaGray. Restricted to windowd/dashd.
        abi.SYS_FB_DRAW_COLORED => {
            const sid18 = service_registry.serviceIdForCapability(token) orelse return 0;
            const kind18 = service_registry.getServiceKind(sid18) orelse return 0;
            if (kind18 != .windowd and kind18 != .dashd) return 0;
            // arg0[39:0] = DMA page phys; arg0[63:40] = optional 0xRRGGBB background
            // (0 selects the default Sea Gray background).
            const page18 = arg0 & 0xFF_FFFF_FFFF;
            const bg18_req = @as(u32, @truncate(arg0 >> 40));
            const bg18 = if (bg18_req == 0) @import("../../kernel/fb.zig").ColorSeaGray else bg18_req;
            if (page18 == 0 or (page18 & 0xFFF) > (4096 - 256) or !service_registry.ownsDmaPage(sid18, page18)) return 0;
            // arg1 high 32 bits: (row16 << 16) | col16
            const packed18 = @as(u32, @truncate(arg1 >> 32));
            const row18 = @as(u32, packed18 >> 16);
            const col18 = @as(u32, packed18 & 0xFFFF);
            const fg18 = @as(u32, @truncate(arg1 & 0xFFFF_FFFF));
            const text18: [*]const u8 = @ptrFromInt(page18 + hhdm_offset);
            const fb18 = @import("../../kernel/fb.zig");
            var ci18: u32 = 0;
            while (ci18 < 256) : (ci18 += 1) {
                const c18 = text18[ci18];
                if (c18 == 0) break;
                const px18 = (@as(u64, col18) + ci18) * fb18.CharWidth;
                const py18 = @as(u64, row18) * fb18.CharHeight;
                fb18.drawChar(@intCast(@min(px18, 0xFFFF_FFFF)), @intCast(@min(py18, 0xFFFF_FFFF)), c18, fg18, bg18);
            }
            return 0;
        },
        // op=19: SYS_FB_FILL_RECT — fill a rectangle with a solid color.
        // arg0 = (x << 48) | (y << 32) | (w << 16) | h  — all 16-bit fields.
        // arg1 = color (0x00RRGGBB).
        // Restricted to windowd.
        abi.SYS_FB_FILL_RECT => {
            const sid19 = service_registry.serviceIdForCapability(token) orelse return 0;
            const kind19 = service_registry.getServiceKind(sid19) orelse return 0;
            if (kind19 != .windowd) return 0;
            const x19 = @as(u32, @truncate(arg0 >> 48));
            const y19 = @as(u32, @truncate((arg0 >> 32) & 0xFFFF));
            const w19 = @as(u32, @truncate((arg0 >> 16) & 0xFFFF));
            const h19 = @as(u32, @truncate(arg0 & 0xFFFF));
            const color19 = @as(u32, @truncate(arg1));
            const fb19 = @import("../../kernel/fb.zig");
            fb19.drawRect(x19, y19, w19, h19, color19);
            return 0;
        },
        // op=20: SYS_TRY_RECV — non-blocking receive.
        // Returns physical page address of the next queued DIPC message, or 0 if none.
        // Unlike SYS_RECV, does NOT park the calling thread.
        abi.SYS_TRY_RECV => {
            const sid20 = service_registry.serviceIdForCapability(token) orelse return 0;
            if (scheduler.receive()) |m| {
                service_registry.recordDeliveredRecvPage(sid20, m);
                return m;
            }
            return 0;
        },
        abi.SYS_PCI_READ_CONFIG, abi.SYS_PCI_WRITE_CONFIG => {
            const sid = service_registry.serviceIdForCapability(token) orelse return 0xFFFFFFFF;
            const kind = service_registry.getServiceKind(sid) orelse return 0xFFFFFFFF;
            if (kind != .storaged and kind != .netd) return 0xFFFFFFFF;
            const bus = @as(u8, @truncate(arg0 >> 24));
            const dev = @as(u8, @truncate(arg0 >> 16));
            const func = @as(u8, @truncate(arg0 >> 8));
            const off = @as(u8, @truncate(arg0));
            const size = @as(u8, @truncate(arg1 >> 32));
            var val = @as(u32, @truncate(arg1));

            // Least privilege: stay within real device/function numbers (a larger
            // `dev` would spill into the bus field of the CF8 address).
            if (!io_policy.pciConfigDeviceValid(dev, func)) return 0xFFFFFFFF;
            if (op == abi.SYS_PCI_WRITE_CONFIG) {
                // Config writes: command register only, and only on a device of the
                // service's own class. Successful writes claim the device for port I/O.
                const want_class = serviceClass(kind) orelse return 0xFFFFFFFF;
                if (!io_policy.configWriteAllowed(off, size)) {
                    serialWrite("[SECURITY] SYS_PCI_WRITE_CONFIG denied: only the command register is writable\n");
                    return 0xFFFFFFFF;
                }
                const dev_class: u8 = @truncate(pciCfgRead32(bus, dev, func, 0x08) >> 24);
                if (!io_policy.classMatches(want_class, dev_class)) {
                    serialWrite("[SECURITY] SYS_PCI_WRITE_CONFIG denied: device class mismatch\n");
                    return 0xFFFFFFFF;
                }
                const cur_cmd: u16 = @truncate(pciCfgRead32(bus, dev, func, 0x04));
                val = io_policy.mergeCommand(cur_cmd, val);
                const bdf = io_policy.ClaimTable.pack(bus, dev, func);
                pciAcquire();
                const already_claimed = pci_claims.has(sid, bdf);
                pciRelease();
                if (!already_claimed) {
                    const bars = probeDeviceMmioBars(bus, dev, func);
                    var existing_dma: [16]u64 = @splat(0);
                    const dma_count = service_registry.getDmaPages(sid, &existing_dma);
                    if (!@import("vtd.zig").attachServiceDevice(sid, bdf, existing_dma[0..dma_count])) {
                        serialWrite("[SECURITY] SYS_PCI_WRITE_CONFIG denied: VT-d domain attach failed\n");
                        return 0xFFFFFFFF;
                    }
                    pciAcquire();
                    const claimed = pci_claims.addWithBars(sid, bdf, bars);
                    pciRelease();
                    if (!claimed) {
                        @import("vtd.zig").detachService(sid);
                        return 0xFFFFFFFF;
                    }
                }
            }

            // Prefer PCIe ECAM MMIO (discovered via ACPI MCFG) when available; fall back to 0xCF8/0xCFC.
            const acpi_mod = @import("acpi.zig");
            if (acpi_mod.ecamPhysAddr(bus, dev, func, off)) |ecam_phys| {
                const ecam_va = ecam_phys + hhdm_offset;
                if (op == abi.SYS_PCI_READ_CONFIG) {
                    return switch (size) {
                        1 => @as(u64, @as(*volatile u8, @ptrFromInt(ecam_va)).*),
                        2 => if ((off & 1) == 0) @as(u64, @as(*volatile u16, @ptrFromInt(ecam_va)).*) else 0xFFFFFFFF,
                        4 => if ((off & 3) == 0) @as(u64, @as(*volatile u32, @ptrFromInt(ecam_va)).*) else 0xFFFFFFFF,
                        else => 0xFFFFFFFF,
                    };
                } else {
                    switch (size) {
                        1 => @as(*volatile u8, @ptrFromInt(ecam_va)).* = @as(u8, @truncate(val)),
                        2 => if ((off & 1) == 0) {
                            @as(*volatile u16, @ptrFromInt(ecam_va)).* = @as(u16, @truncate(val));
                        },
                        4 => if ((off & 3) == 0) {
                            @as(*volatile u32, @ptrFromInt(ecam_va)).* = val;
                        },
                        else => {},
                    }
                    return 0;
                }
            }

            pciAcquire();
            defer pciRelease();
            const addr = 0x80000000 | (@as(u32, bus) << 16) | (@as(u32, dev) << 11) | (@as(u32, func) << 8) | (off & 0xfc);
            cpu.outl(0xcf8, addr);
            const base_port: u16 = 0xcfc;
            if (op == abi.SYS_PCI_READ_CONFIG) {
                return switch (size) {
                    1 => @as(u64, cpu.inb(base_port + @as(u16, off & 3))),
                    2 => @as(u64, cpu.inw(base_port + @as(u16, off & 2))),
                    4 => @as(u64, cpu.inl(base_port)),
                    else => 0xFFFFFFFF,
                };
            } else {
                switch (size) {
                    1 => cpu.outb(base_port + @as(u16, off & 3), @as(u8, @truncate(val))),
                    2 => cpu.outw(base_port + @as(u16, off & 2), @as(u16, @truncate(val))),
                    4 => cpu.outl(base_port, val),
                    else => {},
                }
                return 0;
            }
        },
        abi.SYS_GET_KEY => {
            _ = service_registry.serviceIdForCapability(token) orelse return 0xFFFFFFFF;
            const kbd = @import("keyboard.zig");
            if (kbd.getRawScancode()) |scancode| {
                return scancode;
            }
            // No key buffered. Yield cooperatively, but return to user mode so
            // we do not sleep from inside the syscall trap context.
            scheduler.schedule();
            return 0xFFFFFFFF;
        },
        abi.SYS_YIELD => {
            _ = service_registry.serviceIdForCapability(token) orelse return 0xFFFFFFFF;
            scheduler.schedule();
            return 0;
        },
        // SYS_SERIAL_WRITE: atomically write a user-space buffer to COM1.
        // Validates user VA range and copies to a kernel stack buffer before acquiring serial_lock.
        // arg0 = pointer to buffer (user VA), arg1 = length.
        abi.SYS_SERIAL_WRITE => {
            const ptr = arg0;
            const len = arg1;
            if (ptr == 0 or len == 0 or len > 4096 or !accessOk(ptr, len)) {
                return 0xFFFFFFFF;
            }
            var kbuf: [512]u8 = undefined;
            var offset: usize = 0;
            const total: usize = @intCast(len);
            const cr3 = cpu.readCr3();
            while (offset < total) {
                const chunk = @min(total - offset, kbuf.len);
                // Software page-table walk: an unmapped/supervisor page yields an
                // error instead of a fatal Ring-0 page fault.
                if (!user_access.copyFromUser(hhdm_offset, cr3, kbuf[0..chunk], ptr + offset)) {
                    return 0xFFFFFFFF;
                }
                userSerialAcquire();
                for (kbuf[0..chunk]) |b| serialByte(b);
                userSerialRelease();
                offset += chunk;
            }
            return 0;
        },
        abi.SYS_PORT_IN, abi.SYS_PORT_OUT => {
            const sid = service_registry.serviceIdForCapability(token) orelse return 0xFFFFFFFF;
            const kind = service_registry.getServiceKind(sid) orelse return 0xFFFFFFFF;
            if (kind != .netd and kind != .storaged) return 0xFFFFFFFF;
            const port = @as(u16, @truncate(arg0));
            const size = @as(u8, @truncate(arg1 >> 32));
            const val = @as(u32, @truncate(arg1));

            // Only ports inside an I/O BAR of a PCI device this service has claimed.
            if (!portAllowedForService(sid, port, size)) {
                serialWrite("[SECURITY] SYS_PORT_IO denied: port outside claimed device BARs\n");
                return 0xFFFFFFFF;
            }

            if (op == abi.SYS_PORT_IN) {
                return switch (size) {
                    1 => @as(u64, cpu.inb(port)),
                    2 => @as(u64, cpu.inw(port)),
                    4 => @as(u64, cpu.inl(port)),
                    else => 0xFFFFFFFF,
                };
            } else { // SYS_PORT_OUT
                switch (size) {
                    1 => cpu.outb(port, @as(u8, @truncate(val))),
                    2 => cpu.outw(port, @as(u16, @truncate(val))),
                    4 => cpu.outl(port, val),
                    else => {},
                }
                return 0;
            }
        },
        abi.SYS_VARDE_INJECT => {
            const sid = service_registry.serviceIdForCapability(token) orelse return 0xFFFFFFFF;
            const kind = service_registry.getServiceKind(sid) orelse return 0xFFFFFFFF;
            if (kind != .windowd) return 0xFFFFFFFF;
            const vsh = @import("../../kernel/varde_shell.zig");
            vsh.handleChar(@as(u8, @truncate(arg0)));
            return 0;
        },
        // SYS_FB_GET_INFO: get framebuffer resolution.
        // Returns (width << 32) | height. Restricted to windowd.
        abi.SYS_FB_GET_INFO => {
            const sid = service_registry.serviceIdForCapability(token) orelse return 0xFFFFFFFF;
            const kind = service_registry.getServiceKind(sid) orelse return 0xFFFFFFFF;
            if (kind != .windowd) return 0xFFFFFFFF;
            const fb = @import("../../kernel/fb.zig");
            if (fb.getFramebufferInfo()) |info| {
                return (@as(u64, info.width) << 32) | info.height;
            }
            return 0;
        },
        // SYS_SPAWN_THREAD: spawn an additional Ring-3 thread for this service.
        // arg0 = user-space entry RIP, arg1 = user-space stack top VA.
        // Returns kernel thread ID on success, 0xFFFFFFFF on failure.
        abi.SYS_SPAWN_THREAD => {
            const sid = service_registry.serviceIdForCapability(token) orelse return 0xFFFFFFFF;
            const entry_va = arg0;
            const stack_va = arg1;
            if (!accessOk(entry_va, 8) or !accessOk(stack_va, 8)) {
                serialWrite("[SPAWN_THREAD] bad pointer\n");
                return 0xFFFFFFFF;
            }
            const tid = scheduler.spawnUserThread(sid, entry_va, stack_va) catch {
                serialWrite("[SPAWN_THREAD] spawnUserThread failed\n");
                return 0xFFFFFFFF;
            };
            return @as(u64, tid);
        },
        // op=28: SYS_GET_VM_CONSOLE_LOG — read circular console output log of a target MicroVM.
        // arg0 = physical address of destination DMA page (clamped to 4095 bytes output).
        // arg1 = target MicroVM instance_id (if 0, defaults to 1).
        // Returns number of bytes copied (clamped to 4095).
        // Restricted to windowd.
        abi.SYS_GET_VM_CONSOLE_LOG => {
            const sid = service_registry.serviceIdForCapability(token) orelse return 0;
            const kind = service_registry.getServiceKind(sid) orelse return 0;
            if (kind != .windowd) return 0;
            const page = arg0;
            if (page == 0 or (page & 0xFFF) != 0 or !service_registry.ownsDmaPage(sid, page)) return 0;
            const raw_vmid = @as(u32, @truncate(arg1));
            const vmid = if (raw_vmid == 0) 1 else raw_vmid;
            if (vmid > microvm_registry.TARGET_INSTANCES) return 0;
            const dest: [*]u8 = @ptrFromInt(page + hhdm_offset);
            const copied = microvm_registry.getConsoleLog(vmid, dest[0..4095]);
            dest[copied] = 0;
            return @as(u64, copied);
        },
        // op=29: SYS_VM_CONSOLE_INJECT — inject an ASCII keystroke into the target MicroVM's RX FIFO.
        // arg0 = target MicroVM instance_id (if 0, defaults to 1).
        // arg1 = character (u8).
        // Returns 0 on success, 0xFFFFFFFF on failure.
        // Restricted to windowd.
        abi.SYS_VM_CONSOLE_INJECT => {
            const sid = service_registry.serviceIdForCapability(token) orelse return 0xFFFFFFFF;
            const kind = service_registry.getServiceKind(sid) orelse return 0xFFFFFFFF;
            if (kind != .windowd) return 0xFFFFFFFF;
            const raw_vmid = @as(u32, @truncate(arg0));
            const vmid = if (raw_vmid == 0) 1 else raw_vmid;
            if (vmid > microvm_registry.TARGET_INSTANCES) return 0xFFFFFFFF;
            const ch = @as(u8, @truncate(arg1));
            if (!microvm_registry.injectConsoleInput(vmid, ch)) {
                return 0xFFFFFFFF;
            }
            return 0;
        },
        abi.SYS_CLOCK_NS => {
            return @import("timer.zig").monotonicNs();
        },
        abi.SYS_SLEEP_NS => {
            scheduler.sleepNs(arg0);
            return 0;
        },
        abi.SYS_GETRANDOM => {
            const ptr = arg0;
            const len = arg1;
            if (ptr == 0 or len == 0 or len > 256 or !accessOk(ptr, len)) {
                return 0xFFFFFFFF;
            }
            var kbuf: [256]u8 = undefined;
            const n: usize = @intCast(len);
            @import("../../kernel/entropy.zig").fillBytes(kbuf[0..n]);
            if (!user_access.copyToUser(hhdm_offset, cpu.readCr3(), ptr, kbuf[0..n])) return 0xFFFFFFFF;
            return len;
        },
        abi.SYS_MMAP => {
            const sid31 = service_registry.serviceIdForCapability(token) orelse return 0;
            const pml4_31 = service_registry.getTaskBoundAddressSpace(sid31) orelse return 0;
            const num_pages = @as(u32, @truncate(arg0));
            const base_va = service_registry.reserveHeapRange(sid31, num_pages) orelse return 0;
            var idx31: u32 = 0;
            while (idx31 < num_pages) : (idx31 += 1) {
                const va31 = base_va + @as(u64, idx31) * pmm.PAGE_SIZE;
                const frame = pmm.allocPage() orelse {
                    rollbackMmap(pml4_31, base_va, idx31);
                    return 0;
                };
                const frame_bytes: [*]u8 = @ptrFromInt(frame + hhdm_offset);
                @memset(frame_bytes[0..pmm.PAGE_SIZE], 0);
                task_loader.mapPageInAddressSpace(
                    pml4_31,
                    hhdm_offset,
                    va31,
                    frame,
                    task_loader.USER_DATA_PAGE_FLAGS,
                ) catch {
                    pmm.freePage(frame);
                    rollbackMmap(pml4_31, base_va, idx31);
                    return 0;
                };
            }
            cpu.writeCr3(pml4_31);
            return base_va;
        },
        abi.SYS_IRQ_BIND => {
            const sid32 = service_registry.serviceIdForCapability(token) orelse return 0;
            const kind32 = service_registry.getServiceKind(sid32) orelse return 0;
            if (kind32 != .netd and kind32 != .storaged) return 0;
            const irq_broker = @import("irq_broker.zig");
            const vec = irq_broker.bindVector(sid32) orelse return 0;
            return (@as(u64, vec) << 32) | irq_broker.MSI_ADDR_BSP_DEFAULT;
        },
        abi.SYS_IRQ_WAIT => {
            const sid33 = service_registry.serviceIdForCapability(token) orelse return 0xFFFFFFFF;
            const kind33 = service_registry.getServiceKind(sid33) orelse return 0xFFFFFFFF;
            if (kind33 != .netd and kind33 != .storaged) return 0xFFFFFFFF;
            const vec = @as(u8, @truncate(arg0));
            const irq_broker = @import("irq_broker.zig");
            return irq_broker.consumePending(sid33, vec) orelse 0xFFFFFFFF;
        },
        else => {
            return 0xFFFFFFFF;
        },
    }
}

pub export fn breakpointIsr() callconv(.naked) void {
    asm volatile (
        \\pushq %rax
        \\pushq %rcx
        \\pushq %rdx
        \\pushq %rsi
        \\pushq %rdi
        \\pushq %r8
        \\pushq %r9
        \\pushq %r10
        \\pushq %r11
        \\
        \\movq $0, %rdi
        \\movq $0, %rsi
        \\movq 72(%rsp), %rdx
        \\callq userModeBreakpointBridge
        \\
        \\popq %r11
        \\popq %r10
        \\popq %r9
        \\popq %r8
        \\popq %rdi
        \\popq %rsi
        \\popq %rdx
        \\popq %rcx
        \\popq %rax
        \\iretq
    );
}

pub export fn gpIsr() callconv(.naked) void {
    asm volatile (
        \\pushq %rax
        \\pushq %rcx
        \\pushq %rdx
        \\pushq %rsi
        \\pushq %rdi
        \\pushq %r8
        \\pushq %r9
        \\pushq %r10
        \\pushq %r11
        \\pushq %rbx
        \\pushq %rbp
        \\pushq %r12
        \\pushq %r13
        \\pushq %r14
        \\pushq %r15
        \\
        \\movq 120(%rsp), %rdi
        \\movq 128(%rsp), %rsi
        \\movq 136(%rsp), %rdx
        \\movq 144(%rsp), %rcx
        \\movq 152(%rsp), %r8
        \\movq 160(%rsp), %r9
        \\cld
        \\subq $8, %rsp
        \\callq userModeGpBridge
        \\addq $8, %rsp
        \\popq %r15
        \\popq %r14
        \\popq %r13
        \\popq %r12
        \\popq %rbp
        \\popq %rbx
        \\
        \\popq %r11
        \\popq %r10
        \\popq %r9
        \\popq %r8
        \\popq %rdi
        \\popq %rsi
        \\popq %rdx
        \\popq %rcx
        \\popq %rax
        \\addq $8, %rsp
        \\
        \\pushq %rax
        \\movq 16(%rsp), %rax
        \\andq $3, %rax
        \\cmpq $3, %rax
        \\jne 1f
        \\mov $0x23, %ax
        \\mov %ax, %ds
        \\mov %ax, %es
        \\1:
        \\popq %rax
        \\iretq
    );
}

pub export fn pfIsr() callconv(.naked) void {
    asm volatile (
        \\pushq %rax
        \\pushq %rcx
        \\pushq %rdx
        \\pushq %rsi
        \\pushq %rdi
        \\pushq %r8
        \\pushq %r9
        \\pushq %r10
        \\pushq %r11
        \\
        \\movq 72(%rsp), %rdi
        \\movq %cr2, %rsi
        \\movq 80(%rsp), %rdx
        \\movq 88(%rsp), %rcx
        \\cld
        \\subq $8, %rsp
        \\callq userModePfBridge
        \\addq $8, %rsp
        \\
        \\popq %r11
        \\popq %r10
        \\popq %r9
        \\popq %r8
        \\popq %rdi
        \\popq %rsi
        \\popq %rdx
        \\popq %rcx
        \\popq %rax
        \\addq $8, %rsp
        \\
        \\pushq %rax
        \\movq 16(%rsp), %rax
        \\andq $3, %rax
        \\cmpq $3, %rax
        \\jne 1f
        \\mov $0x23, %ax
        \\mov %ax, %ds
        \\mov %ax, %es
        \\1:
        \\popq %rax
        \\iretq
    );
}

pub export fn syscallIsr() callconv(.naked) void {
    asm volatile (
        \\pushq %rax
        \\pushq %rcx
        \\pushq %rdx
        \\pushq %rsi
        \\pushq %rdi
        \\pushq %r8
        \\pushq %r9
        \\pushq %r10
        \\pushq %r11
        \\pushq %rbx
        \\pushq %rbp
        \\pushq %r12
        \\pushq %r13
        \\pushq %r14
        \\pushq %r15
        \\
        \\movq 112(%rsp), %rdi
        \\movq 40(%rsp), %rsi
        \\movq 96(%rsp), %rdx
        \\movq 120(%rsp), %rcx
        \\movq 72(%rsp), %r8
        \\
        \\cld
        \\pushq %rbp
        \\movq %rsp, %rbp
        \\andq $-16, %rsp
        \\subq $512, %rsp
        \\fxsave64 (%rsp)
        \\callq userModeSyscallBridge
        \\fxrstor64 (%rsp)
        \\movq %rbp, %rsp
        \\popq %rbp
        \\
        \\popq %r15
        \\popq %r14
        \\popq %r13
        \\popq %r12
        \\popq %rbp
        \\popq %rbx
        \\popq %r11
        \\popq %r10
        \\popq %r9
        \\popq %r8
        \\popq %rdi
        \\popq %rsi
        \\popq %rdx
        \\popq %rcx
        \\addq $8, %rsp
        \\
        \\pushq %rcx
        \\movw $0x23, %cx
        \\movw %cx, %ds
        \\movw %cx, %es
        \\popq %rcx
        \\
        \\iretq
    );
}

pub export fn fastSyscallEntry() callconv(.naked) void {
    asm volatile (
        \\swapgs
        \\movq %rsp, %gs:8
        \\movq %gs:0, %rsp
        \\pushq %gs:8
        \\swapgs
        \\pushq %rcx
        \\pushq %r11
        \\pushq %rbx
        \\pushq %rbp
        \\pushq %r12
        \\pushq %r13
        \\pushq %r14
        \\pushq %r15
        \\pushq %rdi
        \\pushq %rsi
        \\pushq %rdx
        \\pushq %r8
        \\pushq %r9
        \\pushq %r10
        \\
        \\movq %rax, %rdi
        \\movq %rbx, %rsi
        \\movq 104(%rsp), %rcx
        \\
        \\cld
        \\pushq %rbp
        \\movq %rsp, %rbp
        \\andq $-16, %rsp
        \\subq $512, %rsp
        \\fxsave64 (%rsp)
        \\callq userModeSyscallBridge
        \\fxrstor64 (%rsp)
        \\movq %rbp, %rsp
        \\popq %rbp
        \\
        \\movq $~0x37100, %r10
        \\andq %r10, 96(%rsp)
        \\movq 104(%rsp), %r10
        \\shrq $47, %r10
        \\testq %r10, %r10
        \\jnz 1f
        \\
        \\popq %r10
        \\popq %r9
        \\popq %r8
        \\popq %rdx
        \\popq %rsi
        \\popq %rdi
        \\popq %r15
        \\popq %r14
        \\popq %r13
        \\popq %r12
        \\popq %rbp
        \\popq %rbx
        \\popq %r11
        \\popq %rcx
        \\cli
        \\popq %rsp
        \\sysretq
        \\1:
        \\movq 104(%rsp), %rdi
        \\andq $-16, %rsp
        \\callq userModeBadSysretBridge
    );
}
