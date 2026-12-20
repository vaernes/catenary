/// smp.zig — Symmetric Multi-Processing (SMP) AP core bring-up for Catenary OS.
///
/// Uses standard xAPIC MMIO via Limine HHDM at 0xFEE00000.
/// APs start via INIT-SIPI-SIPI at physical page 0x8000 (trampoline).
/// Trampoline transitions 16-bit real mode -> 32-bit protected mode -> 64-bit long mode.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const vmx = @import("vmx.zig");
const cpu = @import("cpu.zig");
const acpi = @import("acpi.zig");
const timer = @import("timer.zig");
const paging = @import("paging.zig");
const idt = @import("idt.zig");
const gdt = @import("gdt.zig");

pub const MAX_CPUS: usize = 8;

pub const CpuCore = struct {
    id: u32,
    lapic_id: u32,
    online: bool,
    is_bsp: bool,
};

var cpus: [MAX_CPUS]CpuCore = @splat(.{
    .id = 0,
    .lapic_id = 0,
    .online = false,
    .is_bsp = false,
});

var cpu_count: usize = 1;

// ---------------------------------------------------------------------------
// Synchronization and Serial Helpers
// ---------------------------------------------------------------------------

var ap_online_flag: bool = false;
var serial_lock: bool = false;
var serial_lock_depth: [MAX_CPUS]u32 = @splat(0);
var serial_saved_flags: [MAX_CPUS]u64 = @splat(0);

pub fn serialAcquire() void {
    var flags: u64 = 0;
    if (comptime builtin.cpu.arch == .x86_64) {
        asm volatile (
            \\pushfq
            \\popq %[flags]
            \\cli
            : [flags] "=r" (flags),
        );
    }
    const cpu_id = getCurrentCpuId();
    if (serial_lock_depth[cpu_id] > 0) {
        serial_lock_depth[cpu_id] += 1;
        return;
    }
    while (@atomicRmw(bool, &serial_lock, .Xchg, true, .seq_cst)) {
        asm volatile ("pause");
    }
    serial_saved_flags[cpu_id] = flags;
    serial_lock_depth[cpu_id] = 1;
}

pub fn serialRelease() void {
    const cpu_id = getCurrentCpuId();
    if (serial_lock_depth[cpu_id] > 1) {
        serial_lock_depth[cpu_id] -= 1;
        return;
    }
    serial_lock_depth[cpu_id] = 0;
    const flags = serial_saved_flags[cpu_id];
    @atomicStore(bool, &serial_lock, false, .seq_cst);
    if (comptime builtin.cpu.arch == .x86_64) {
        asm volatile (
            \\pushq %[flags]
            \\popfq
            :
            : [flags] "r" (flags),
        );
    }
}

fn serialWrite(s: []const u8) void {
    for (s) |c| cpu.outb(0x3F8, c);
}

fn serialWriteDec(n: u64) void {
    if (n == 0) {
        cpu.outb(0x3F8, '0');
        return;
    }
    var buf: [20]u8 = undefined;
    var i: usize = 20;
    var v = n;
    while (v > 0) {
        i -= 1;
        buf[i] = @as(u8, @intCast(v % 10)) + '0';
        v /= 10;
    }
    for (buf[i..]) |c| cpu.outb(0x3F8, c);
}

fn serialWriteHex(n: u64) void {
    const hex = "0123456789ABCDEF";
    var shift: u6 = 60;
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        cpu.outb(0x3F8, hex[@as(usize, @intCast((n >> shift) & 0xF))]);
        if (shift >= 4) shift -= 4;
    }
}

// ---------------------------------------------------------------------------
// Accurate RDTSC Timing Helpers
// ---------------------------------------------------------------------------

fn delayMs(ms: u64) void {
    const start = cpu.rdtsc();
    const target = ms * 2_500_000;
    while (cpu.rdtsc() -% start < target) {
        asm volatile ("pause");
    }
}

fn delay10ms() void {
    delayMs(10);
}

fn delay200us() void {
    const start = cpu.rdtsc();
    const target = 500_000;
    while (cpu.rdtsc() -% start < target) {
        asm volatile ("pause");
    }
}

// ---------------------------------------------------------------------------
// xAPIC MMIO via HHDM
// ---------------------------------------------------------------------------

const LAPIC_PHYS_BASE: u64 = 0xFEE0_0000;
var g_lapic_va: u64 = 0;
var g_lapic_ticks_per_10ms: u32 = 100_000;
const EOI: usize = 0x0B0;
const SVR: usize = 0x0F0;
const ICR_LOW: usize = 0x300;
const ICR_HIGH: usize = 0x310;
const LVT_TIMER: usize = 0x320;
const TIMER_INIT: usize = 0x380;
const TIMER_CURR: usize = 0x390;
const TIMER_DIV: usize = 0x3E0;
pub const LAPIC_TIMER_VECTOR: u8 = 0xEF;
pub const TLB_SHOOTDOWN_VECTOR: u8 = 0xEE;
pub const VMX_MAINT_VECTOR: u8 = 0xED;

pub const VmxMaintOp = enum(u8) {
    none = 0,
    vmclear = 1,
    invept = 2,
};

pub var vmx_maint_handler: ?*const fn (op: VmxMaintOp, arg: u64) void = null;

var tlb_shootdown_lock: bool = false;
var tlb_shootdown_vaddr: u64 = 0;
var tlb_shootdown_seq: u64 = 0;
var tlb_cpu_acked_seq: [MAX_CPUS]u64 = @splat(0);

const VMX_MAINT_TARGET_ALL: usize = std.math.maxInt(usize);
var vmx_maint_lock: bool = false;
var vmx_maint_op: VmxMaintOp = .none;
var vmx_maint_arg: u64 = 0;
var vmx_maint_target_cpu: usize = VMX_MAINT_TARGET_ALL;
var vmx_maint_seq: u64 = 0;
var vmx_maint_acked_seq: [MAX_CPUS]u64 = @splat(0);

pub fn lapicEoi() void {
    if (g_lapic_va != 0) {
        lapicWrite(EOI, 0);
    }
}

/// Service any pending TLB shootdown targeting this CPU. Safe to call both from
/// the `TLB_SHOOTDOWN_VECTOR` ISR and from IRQ-disabled spin-wait loops to
/// prevent mutual-shootdown / lock-wait deadlocks.
pub fn servicePendingTlbShootdown() void {
    if (builtin.is_test or comptime builtin.cpu.arch != .x86_64) return;
    const seq = @atomicLoad(u64, &tlb_shootdown_seq, .seq_cst);
    if (seq == 0) return;
    const my_cpu = getCurrentCpuId();
    if (my_cpu >= MAX_CPUS) return;
    if (@atomicLoad(u64, &tlb_cpu_acked_seq[my_cpu], .seq_cst) >= seq) return;

    const va = @atomicLoad(u64, &tlb_shootdown_vaddr, .seq_cst);
    if (va == 0) {
        cpu.writeCr3(cpu.readCr3());
    } else {
        asm volatile ("invlpg (%[va])"
            :
            : [va] "r" (va),
            : .{ .memory = true });
    }
    @atomicStore(u64, &tlb_cpu_acked_seq[my_cpu], seq, .seq_cst);
}

pub export fn catenary_tlbShootdownBridge() void {
    servicePendingTlbShootdown();
    lapicEoi();
}

/// Service any pending cross-CPU VMX maintenance request (`VMCLEAR` / `INVEPT`).
/// Safe to call from both `VMX_MAINT_VECTOR` ISR and IRQ-disabled spin-wait loops.
pub fn servicePendingVmxMaint() void {
    if (builtin.is_test or comptime builtin.cpu.arch != .x86_64) return;
    const seq = @atomicLoad(u64, &vmx_maint_seq, .seq_cst);
    if (seq == 0) return;
    const my_cpu = getCurrentCpuId();
    if (my_cpu >= MAX_CPUS) return;
    if (@atomicLoad(u64, &vmx_maint_acked_seq[my_cpu], .seq_cst) >= seq) return;

    const target = @atomicLoad(usize, &vmx_maint_target_cpu, .seq_cst);
    if (target == VMX_MAINT_TARGET_ALL or target == my_cpu) {
        const op = @atomicLoad(VmxMaintOp, &vmx_maint_op, .seq_cst);
        const arg = @atomicLoad(u64, &vmx_maint_arg, .seq_cst);
        if (vmx_maint_handler) |cb| {
            if (op != .none) cb(op, arg);
        }
    }
    @atomicStore(u64, &vmx_maint_acked_seq[my_cpu], seq, .seq_cst);
}

pub export fn catenary_vmxMaintBridge() void {
    servicePendingVmxMaint();
    lapicEoi();
}

pub fn vmxMaintInterrupt() callconv(.naked) void {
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
        \\cld
        \\pushq %rbp
        \\movq %rsp, %rbp
        \\andq $-16, %rsp
        \\callq catenary_vmxMaintBridge
        \\movq %rbp, %rsp
        \\popq %rbp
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

/// Broadcast a synchronous cross-CPU VMX maintenance IPI (`VMCLEAR` or `INVEPT`).
/// When `target_cpu` is null, all other online CPUs execute `op(arg)`.
/// When `target_cpu` is non-null, only that online peer executes `op(arg)`.
pub fn broadcastVmxMaint(op: VmxMaintOp, arg: u64, target_cpu: ?usize) void {
    if (builtin.is_test or comptime builtin.cpu.arch != .x86_64) return;
    if (g_lapic_va == 0 or op == .none) return;
    const online = @atomicLoad(usize, &cpu_count, .seq_cst);
    if (online <= 1) return;

    const self_cpu = getCurrentCpuId();
    var has_peer = false;
    for (0..online) |c| {
        if (c == self_cpu or !cpus[c].online) continue;
        if (target_cpu == null or target_cpu.? == c) {
            has_peer = true;
            break;
        }
    }
    if (!has_peer) return;

    while (@atomicRmw(bool, &vmx_maint_lock, .Xchg, true, .seq_cst)) {
        servicePendingTlbShootdown();
        servicePendingVmxMaint();
        asm volatile ("pause");
    }
    defer @atomicStore(bool, &vmx_maint_lock, false, .seq_cst);

    servicePendingTlbShootdown();
    servicePendingVmxMaint();

    const target_seq = @atomicLoad(u64, &vmx_maint_seq, .seq_cst) + 1;
    @atomicStore(VmxMaintOp, &vmx_maint_op, op, .seq_cst);
    @atomicStore(u64, &vmx_maint_arg, arg, .seq_cst);
    @atomicStore(usize, &vmx_maint_target_cpu, target_cpu orelse VMX_MAINT_TARGET_ALL, .seq_cst);
    if (self_cpu < MAX_CPUS) {
        @atomicStore(u64, &vmx_maint_acked_seq[self_cpu], target_seq, .seq_cst);
    }
    @atomicStore(u64, &vmx_maint_seq, target_seq, .seq_cst);

    lapicWaitIdle();
    if (target_cpu) |tc| {
        if (tc < online) {
            lapicWrite(ICR_HIGH, cpus[tc].lapic_id << 24);
            lapicWrite(ICR_LOW, (1 << 14) | @as(u32, VMX_MAINT_VECTOR));
        }
    } else {
        lapicWrite(ICR_HIGH, 0);
        lapicWrite(ICR_LOW, (3 << 18) | (1 << 14) | @as(u32, VMX_MAINT_VECTOR));
    }
    lapicWaitIdle();

    for (0..online) |c| {
        if (c == self_cpu or !cpus[c].online) continue;
        if (target_cpu != null and target_cpu.? != c) continue;
        while (@atomicLoad(u64, &vmx_maint_acked_seq[c], .seq_cst) < target_seq) {
            servicePendingTlbShootdown();
            asm volatile ("pause");
        }
    }
}

pub fn tlbShootdownInterrupt() callconv(.naked) void {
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
        \\cld
        \\pushq %rbp
        \\movq %rsp, %rbp
        \\andq $-16, %rsp
        \\callq catenary_tlbShootdownBridge
        \\movq %rbp, %rsp
        \\popq %rbp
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

/// Broadcast a synchronous TLB shootdown IPI (`TLB_SHOOTDOWN_VECTOR`) to all
/// other online CPUs and wait until every online peer acknowledges completion
/// before returning (so subsequent `pmm.freePage()` cannot suffer stale-TLB UAF).
/// `vaddr == 0` triggers a full CR3 flush; non-zero invalidates that single page via `invlpg`.
/// Spin-waiting cores call `servicePendingTlbShootdown()` to prevent deadlocks
/// when IRQs are masked.
pub fn broadcastTlbShootdown(vaddr: u64) void {
    if (builtin.is_test or comptime builtin.cpu.arch != .x86_64) return;
    if (g_lapic_va == 0) return;
    const online = @atomicLoad(usize, &cpu_count, .seq_cst);
    if (online <= 1) return;

    const self_cpu = getCurrentCpuId();
    var has_peer = false;
    for (0..online) |c| {
        if (c != self_cpu and cpus[c].online) {
            has_peer = true;
            break;
        }
    }
    if (!has_peer) return;

    while (@atomicRmw(bool, &tlb_shootdown_lock, .Xchg, true, .seq_cst)) {
        servicePendingTlbShootdown();
        servicePendingVmxMaint();
        asm volatile ("pause");
    }
    defer @atomicStore(bool, &tlb_shootdown_lock, false, .seq_cst);

    // Clear any earlier shootdown that targeted this core before starting ours.
    servicePendingTlbShootdown();
    servicePendingVmxMaint();

    const target_seq = @atomicLoad(u64, &tlb_shootdown_seq, .seq_cst) + 1;
    @atomicStore(u64, &tlb_shootdown_vaddr, vaddr, .seq_cst);
    if (self_cpu < MAX_CPUS) {
        @atomicStore(u64, &tlb_cpu_acked_seq[self_cpu], target_seq, .seq_cst);
    }
    @atomicStore(u64, &tlb_shootdown_seq, target_seq, .seq_cst);

    // ICR_LOW: Destination Shorthand = 11b (All Excluding Self), Level = Assert (1<<14),
    // Delivery Mode = Fixed (000b), Vector = TLB_SHOOTDOWN_VECTOR (0xEE).
    lapicWaitIdle();
    lapicWrite(ICR_HIGH, 0);
    lapicWrite(ICR_LOW, (3 << 18) | (1 << 14) | @as(u32, TLB_SHOOTDOWN_VECTOR));
    lapicWaitIdle();

    for (0..online) |c| {
        if (c == self_cpu or !cpus[c].online) continue;
        while (@atomicLoad(u64, &tlb_cpu_acked_seq[c], .seq_cst) < target_seq) {
            asm volatile ("pause");
        }
    }
}

fn calibrateLapicAndTsc() void {
    if (g_lapic_va == 0) return;

    // Configure PIT channel 2 for a 10ms one-shot gate (11932 ticks @ 1.193182 MHz).
    const pit_gate = cpu.inb(0x61);
    cpu.outb(0x61, (pit_gate & 0xFD) | 0x01); // speaker off, ch2 gate enabled
    cpu.outb(0x43, 0xB0); // ch2, lobyte/hibyte, mode 0 (one-shot), binary
    const pit_count: u16 = 11_932;
    cpu.outb(0x42, @truncate(pit_count & 0xFF));
    cpu.outb(0x42, @truncate(pit_count >> 8));

    // Start LAPIC timer (divide by 16, masked) and snapshot TSC.
    lapicWrite(TIMER_DIV, 0x3);
    lapicWrite(LVT_TIMER, 1 << 16);
    const tsc_start = cpu.rdtsc();
    lapicWrite(TIMER_INIT, 0xFFFF_FFFF);

    // Wait for PIT channel 2 output bit (bit 5 of port 0x61) with bounded safety limit.
    var guard: u32 = 0;
    while ((cpu.inb(0x61) & 0x20) == 0 and guard < 20_000_000) : (guard += 1) {
        asm volatile ("pause");
    }

    const lapic_curr = lapicRead(TIMER_CURR);
    const tsc_end = cpu.rdtsc();
    lapicWrite(TIMER_INIT, 0);
    cpu.outb(0x61, pit_gate & 0xFC);

    if (guard < 20_000_000) {
        const lapic_elapsed = 0xFFFF_FFFF -% lapic_curr;
        if (lapic_elapsed >= 1_000 and lapic_elapsed <= 100_000_000) {
            g_lapic_ticks_per_10ms = lapic_elapsed;
        }
        const tsc_elapsed = tsc_end -% tsc_start;
        // 10ms elapsed -> tsc_khz = tsc_elapsed / 10
        timer.setCalibratedTscKhz(tsc_elapsed / 10);
    } else {
        timer.setCalibratedTscKhz(2_000_000);
    }
}

fn enableApLapicTimer() void {
    if (g_lapic_va == 0) return;
    // Software-enable this AP's LAPIC and arm a 100 Hz (10ms) periodic preemption timer.
    const svr = lapicRead(SVR);
    lapicWrite(SVR, svr | 0x100 | 0xFF);
    lapicWrite(TIMER_DIV, 0x3); // divide by 16
    lapicWrite(LVT_TIMER, @as(u32, LAPIC_TIMER_VECTOR) | (1 << 17)); // periodic mode
    lapicWrite(TIMER_INIT, g_lapic_ticks_per_10ms);
}

fn lapicRead(offset: usize) u32 {
    const reg: *volatile u32 = @ptrFromInt(g_lapic_va + offset);
    return reg.*;
}

fn lapicWrite(offset: usize, val: u32) void {
    const reg: *volatile u32 = @ptrFromInt(g_lapic_va + offset);
    reg.* = val;
}

fn lapicWaitIdle() void {
    var i: u32 = 0;
    while (i < 100_000) : (i += 1) {
        if ((lapicRead(ICR_LOW) & (1 << 12)) == 0) return;
        asm volatile ("pause");
    }
}

// ---------------------------------------------------------------------------
// Per-AP Stacks
// ---------------------------------------------------------------------------

const AP_STACK_SIZE: usize = 16384;
var ap_stacks: [7][AP_STACK_SIZE]u8 align(16) = @splat(@splat(0));

// ---------------------------------------------------------------------------
// AP Entry Point (called from 64-bit trampoline stub)
// ---------------------------------------------------------------------------

export fn apEntry(ap_idx: u64) callconv(.c) noreturn {
    // 1. Load kernel IDT
    cpu.lidt(&idt.idtr);

    // 2. Load kernel GDT
    cpu.lgdt(&gdt.gdtr);

    // 3. Reload segment registers with kernel descriptors:
    // - Data segments (DS, ES, FS, GS, SS) reloaded with 0x10 (Kernel Data DPL 0)
    // - Code segment (CS) reloaded with 0x08 (Kernel Code DPL 0) via 64-bit far return
    asm volatile (
        \\mov $0x10, %ax
        \\mov %ax, %ds
        \\mov %ax, %es
        \\mov %ax, %fs
        \\mov %ax, %gs
        \\mov %ax, %ss
        \\pushq $0x08
        \\leaq 1f(%rip), %rax
        \\pushq %rax
        \\lretq
        \\1:
    );

    // 4. Load per-CPU Task Register (TR)
    cpu.ltr(gdt.tssSelectorForCpu(@as(usize, @intCast(ap_idx))));

    // 5. Ensure interrupts are disabled
    asm volatile ("cli");

    // 5. Enable SSE / FPU on AP
    var cr0 = cpu.readCr0();
    cr0 &= ~@as(u64, 1 << 2); // clear EM
    cr0 |= (1 << 1); // set MP
    cpu.writeCr0(cr0);

    var cr4 = cpu.readCr4();
    cr4 |= (1 << 9) | (1 << 10); // OSFXSR | OSXMMEXCPT
    cpu.writeCr4(cr4);

    // 5b. Enable NXE, SMEP, SMAP, UMIP and fast SYSCALL/SYSRET on AP cores to match BSP baseline
    _ = @import("hardening.zig").applyBaseline();
    if (!builtin.is_test) {
        @import("user_mode.zig").initFastSyscallForCpu(@as(usize, @intCast(ap_idx)));
    }

    // 6. Thread-safe serial logging: must match "smp: AP core"
    serialAcquire();
    serialWrite("smp: AP core ");
    serialWriteDec(ap_idx);
    serialWrite(" online\n");
    serialRelease();

    // 7. Initialize per-core VMX root state on AP core before entering scheduler
    if (build_options.vmm_active) {
        vmx.initApCore(@as(usize, @intCast(ap_idx)));
    }

    // 7b. Arm per-AP LAPIC 100 Hz periodic preemption timer (vector 0xEF)
    enableApLapicTimer();

    // 8. Handshake with BSP: mark online
    @atomicStore(bool, &ap_online_flag, true, .seq_cst);

    // 8. AP Scheduler Loop
    const scheduler = @import("../../kernel/scheduler.zig");
    scheduler.apScheduleLoop(@as(usize, @intCast(ap_idx)));
}

// ---------------------------------------------------------------------------
// Trampoline: 16 -> 32 -> 64-bit startup at physical 0x8000
// ---------------------------------------------------------------------------

fn writeTrampoline(hhdm: u64, bsp_cr3: u64) void {
    const base: u64 = hhdm + 0x8000;
    const t: [*]volatile u8 = @ptrFromInt(base);

    // Zero entire trampoline page
    for (0..0x1000) |i| t[i] = 0;

    // GDTR pointer at 0x80: limit=31 (0x1F), base=0x00008090
    t[0x80] = 0x1F;
    t[0x81] = 0x00;
    t[0x82] = 0x90;
    t[0x83] = 0x80;
    t[0x84] = 0x00;
    t[0x85] = 0x00;

    // GDT table at 0x90:
    const gdt_slice: [*]volatile u64 = @ptrFromInt(base + 0x90);
    gdt_slice[0] = 0x0000000000000000;
    gdt_slice[1] = 0x00CF9A000000FFFF;
    gdt_slice[2] = 0x00CF92000000FFFF;
    gdt_slice[3] = 0x00AF9A000000FFFF;

    // Data slots
    @as(*volatile u64, @ptrFromInt(base + 0xB0)).* = bsp_cr3;
    @as(*volatile u64, @ptrFromInt(base + 0xB8)).* = @intFromPtr(&apEntry);

    // 16-bit real-mode stub at 0x00
    const s16 = [_]u8{
        0xFA, // cli
        0xFC, // cld
        0x31, 0xC0, // xor ax, ax
        0x8E, 0xD8, // mov ds, ax
        0x8E, 0xC0, // mov es, ax
        0x8E, 0xD0, // mov ss, ax
        0x0F, 0x01, 0x16, 0x80, 0x80, // lgdt [0x8080]
        0x0F, 0x20, 0xC0, // mov eax, cr0
        0x0C, 0x01, // or al, 1
        0x0F, 0x22, 0xC0, // mov cr0, eax
        0x66, 0xEA, 0x30, 0x80, 0x00, 0x00, 0x08, 0x00, // jmpf 0x08:0x8030
    };
    for (s16, 0..) |b, i| t[i] = b;

    // 32-bit protected-mode stub at 0x30
    // Order per Intel SDM 9.8.5: PAE -> EFER.LME|NXE -> CR3 -> CR0.PG -> Long Mode Jump
    const s32 = [_]u8{
        0x66, 0xB8, 0x10, 0x00, // mov ax, 0x10
        0x8E, 0xD8, // mov ds, ax
        0x8E, 0xC0, // mov es, ax
        0x8E, 0xD0, // mov ss, ax
        0x0F, 0x20, 0xE0, // mov eax, cr4
        0x83, 0xC8, 0x20, // or eax, 0x20 (enable CR4.PAE)
        0x0F, 0x22, 0xE0, // mov cr4, eax
        0xB9, 0x80, 0x00, 0x00, 0xC0, // mov ecx, 0xC0000080 (IA32_EFER MSR)
        0x0F, 0x32, // rdmsr
        0x0D, 0x00, 0x09, 0x00, 0x00, // or eax, 0x900 (enable EFER.LME | EFER.NXE)
        0x0F, 0x30, // wrmsr
        0xA1, 0xB0, 0x80, 0x00, 0x00, // mov eax, [0x80B0] (load CR3 physical address)
        0x0F, 0x22, 0xD8, // mov cr3, eax
        0x0F, 0x20, 0xC0, // mov eax, cr0
        0x0D, 0x01, 0x00, 0x00, 0x80, // or eax, 0x80000001 (enable CR0.PG and CR0.PE)
        0x0F, 0x22, 0xC0, // mov cr0, eax
        0xEA, 0x00, 0x81, 0x00, 0x00, 0x18, 0x00, // jmpf 0x18:0x8100
    };
    for (s32, 0..) |b, i| t[0x30 + i] = b;

    // 64-bit long-mode stub at 0x100
    const s64 = [_]u8{
        0x48, 0xB8, 0xC0, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // mov rax, 0x80C0
        0x48, 0x8B, 0x20, // mov rsp, [rax]
        0x48, 0x83, 0xEC, 0x08, // sub rsp, 8 (align for SysV ABI)
        0x48, 0xB8, 0xC8, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // mov rax, 0x80C8
        0x48, 0x8B, 0x38, // mov rdi, [rax]
        0x48, 0xB8, 0xB8, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // mov rax, 0x80B8
        0x48, 0x8B, 0x00, // mov rax, [rax]
        0xFF, 0xE0, // jmp rax
        0xF4, 0xEB, 0xFD, // hlt; jmp -3
    };
    for (s64, 0..) |b, i| t[0x100 + i] = b;
}

fn setApParams(hhdm: u64, stack_top: u64, ap_idx: u64) void {
    const base: u64 = hhdm + 0x8000;
    @as(*volatile u64, @ptrFromInt(base + 0xC0)).* = stack_top;
    @as(*volatile u64, @ptrFromInt(base + 0xC8)).* = ap_idx;
}

// ---------------------------------------------------------------------------
// Public Init: AP bring-up via INIT-SIPI-SIPI
// ---------------------------------------------------------------------------

pub fn init(hhdm_offset: u64) void {
    if (build_options.vmm_active) {
        vmx.setHhdmOffset(hhdm_offset);
    }

    const c1 = cpu.cpuid(1, 0);
    const bsp_apic_id: u32 = @truncate(c1.ebx >> 24);
    const max_ids: u8 = @truncate((c1.ebx >> 16) & 0xFF);
    cpus[0] = .{
        .id = 0,
        .lapic_id = bsp_apic_id,
        .online = true,
        .is_bsp = true,
    };

    const topo = acpi.getTopology();
    const lapic_phys = if (topo.valid and topo.lapic_phys_base != 0) topo.lapic_phys_base else LAPIC_PHYS_BASE;

    // Set up xAPIC MMIO via Limine HHDM and calibrate LAPIC + TSC against PIT ch2.
    g_lapic_va = hhdm_offset + lapic_phys;
    const svr = lapicRead(SVR);
    lapicWrite(SVR, svr | 0x100 | 0xFF);
    calibrateLapicAndTsc();

    var target_ap_ids: [7]u32 = @splat(0);
    var ap_count: usize = 0;
    if (topo.valid and topo.cpu_count > 1) {
        for (topo.apic_ids[0..topo.cpu_count]) |apic_id| {
            if (apic_id == bsp_apic_id) continue;
            if (ap_count >= target_ap_ids.len) break;
            target_ap_ids[ap_count] = apic_id;
            ap_count += 1;
        }
    } else if (max_ids > 1) {
        const fallback_aps = @min(@as(usize, max_ids - 1), target_ap_ids.len);
        for (0..fallback_aps) |idx| {
            target_ap_ids[idx] = @intCast(idx + 1);
        }
        ap_count = fallback_aps;
    }

    serialAcquire();
    serialWrite("SMP: BSP LAPIC_ID=0x");
    serialWriteHex(bsp_apic_id);
    serialWrite(" source=");
    serialWrite(if (topo.valid and topo.cpu_count > 1) "ACPI-MADT" else "CPUID");
    serialWrite(" aps=");
    serialWriteDec(ap_count);
    serialWrite(" tsc_khz=");
    serialWriteDec(timer.getCalibratedTscKhz());
    serialWrite("\n");
    serialRelease();

    if (ap_count == 0) {
        serialAcquire();
        serialWrite("SMP: single-core, skipping AP bringup\n");
        serialRelease();
        return;
    }

    // Identity-map physical page 0x8000 in PML4 so AP can execute trampoline after paging is enabled
    paging.map(hhdm_offset, 0x8000, 0x8000, 0x03) catch |err| {
        if (err != error.AlreadyMapped) {
            serialAcquire();
            serialWrite("SMP: failed to identity map trampoline\n");
            serialRelease();
            return;
        }
    };

    // Read BSP CR3 to share page tables with APs, masking PCID/cache flags
    const bsp_cr3 = cpu.readCr3() & ~@as(u64, 0xFFF);

    // Prepare trampoline at physical 0x8000
    if (build_options.vmm_active) {
        vmx.setHhdmOffset(hhdm_offset);
    }
    writeTrampoline(hhdm_offset, bsp_cr3);

    serialAcquire();
    serialWrite("SMP: trampoline prepared at phys 0x8000\n");
    serialRelease();

    var online_count: u32 = 0;

    // Sequentially bring up each AP using real MADT APIC IDs
    var i: usize = 0;
    while (i < ap_count) : (i += 1) {
        const ap_idx: u64 = i + 1;
        const target_apic_id: u32 = target_ap_ids[i];
        const stack_top: u64 = @intFromPtr(&ap_stacks[i]) + AP_STACK_SIZE;

        // Pre-populate APIC ID -> logical CPU slot before INIT/SIPI so apEntry
        // resolves its own logical index immediately upon startup.
        cpus[i + 1] = .{
            .id = @as(u32, @intCast(i + 1)),
            .lapic_id = target_apic_id,
            .online = false,
            .is_bsp = false,
        };

        setApParams(hhdm_offset, stack_top, ap_idx);
        @atomicStore(bool, &ap_online_flag, false, .seq_cst);

        // Targeted INIT IPI
        lapicWaitIdle();
        lapicWrite(ICR_HIGH, target_apic_id << 24);
        lapicWrite(ICR_LOW, 0x00004500);
        lapicWaitIdle();
        delay10ms();

        // Targeted SIPI #1 (vector 0x08 -> physical 0x8000)
        lapicWrite(ICR_HIGH, target_apic_id << 24);
        lapicWrite(ICR_LOW, 0x00004608);
        lapicWaitIdle();

        // Wait up to 10ms for AP to acknowledge SIPI #1
        var waited: u32 = 0;
        while (waited < 10) : (waited += 1) {
            if (@atomicLoad(bool, &ap_online_flag, .seq_cst)) break;
            delay10ms();
        }

        // Only send SIPI #2 if AP did not respond to SIPI #1
        if (!@atomicLoad(bool, &ap_online_flag, .seq_cst)) {
            lapicWrite(ICR_HIGH, target_apic_id << 24);
            lapicWrite(ICR_LOW, 0x00004608);
            lapicWaitIdle();

            waited = 0;
            while (waited < 10) : (waited += 1) {
                if (@atomicLoad(bool, &ap_online_flag, .seq_cst)) break;
                delay10ms();
            }
        }

        if (@atomicLoad(bool, &ap_online_flag, .seq_cst)) {
            cpus[i + 1].online = true;
            online_count += 1;
        } else {
            cpus[i + 1] = .{
                .id = 0,
                .lapic_id = 0,
                .online = false,
                .is_bsp = false,
            };
            serialAcquire();
            serialWrite("SMP: AP core ");
            serialWriteDec(ap_idx);
            serialWrite(" failed to respond to SIPI\n");
            serialRelease();
        }
    }

    cpu_count = 1 + online_count;
    // Unmap the lower-half RWX SMP trampoline now that all APs are running in higher-half.
    paging.unmap(hhdm_offset, 0x8000) catch {};
    serialAcquire();
    serialWrite("SMP: ");
    serialWriteDec(online_count);
    serialWrite("/");
    serialWriteDec(ap_count);
    serialWrite(" AP(s) online, total=");
    serialWriteDec(cpu_count);
    serialWrite("\n");
    serialRelease();
}

pub fn getCpuCount() usize {
    return cpu_count;
}

pub fn isBsp() bool {
    return getCurrentCpuId() == 0;
}

pub fn logicalCpuForLapicId(lapic_id: u32) usize {
    for (0..MAX_CPUS) |i| {
        if ((i == 0 or cpus[i].id != 0) and cpus[i].lapic_id == lapic_id) {
            return i;
        }
    }
    return 0;
}

pub fn getCurrentCpuId() usize {
    if (builtin.is_test) return 0;
    if (comptime builtin.cpu.arch == .x86_64) {
        const c1 = cpu.cpuid(1, 0);
        const lapic_id: u32 = @as(u32, @intCast((c1.ebx >> 24) & 0xFF));
        return logicalCpuForLapicId(lapic_id);
    }
    return 0;
}

test "smp: logicalCpuForLapicId maps non-contiguous APIC IDs safely" {
    const saved_cpus = cpus;
    const saved_count = cpu_count;
    defer {
        cpus = saved_cpus;
        cpu_count = saved_count;
    }

    cpus = @splat(.{ .id = 0, .lapic_id = 0, .online = false, .is_bsp = false });
    cpus[0] = .{ .id = 0, .lapic_id = 0, .online = true, .is_bsp = true };
    cpus[1] = .{ .id = 1, .lapic_id = 2, .online = true, .is_bsp = false };
    cpus[2] = .{ .id = 2, .lapic_id = 4, .online = true, .is_bsp = false };
    cpus[3] = .{ .id = 3, .lapic_id = 8, .online = true, .is_bsp = false };
    cpus[4] = .{ .id = 4, .lapic_id = 12, .online = false, .is_bsp = false };
    cpu_count = 4;

    try std.testing.expectEqual(@as(usize, 0), logicalCpuForLapicId(0));
    try std.testing.expectEqual(@as(usize, 1), logicalCpuForLapicId(2));
    try std.testing.expectEqual(@as(usize, 2), logicalCpuForLapicId(4));
    try std.testing.expectEqual(@as(usize, 3), logicalCpuForLapicId(8));
    // Pre-populated AP during bring-up resolves before online=true
    try std.testing.expectEqual(@as(usize, 4), logicalCpuForLapicId(12));
    // Unknown APIC ID safely falls back to 0 rather than indexing out of bounds
    try std.testing.expectEqual(@as(usize, 0), logicalCpuForLapicId(99));
}
