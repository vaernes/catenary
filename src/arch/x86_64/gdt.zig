const cpu = @import("cpu.zig");

pub const Tss = packed struct {
    reserved0: u32 = 0,
    rsp0: u64 = 0,
    rsp1: u64 = 0,
    rsp2: u64 = 0,
    reserved1: u64 = 0,
    ist1: u64 = 0,
    ist2: u64 = 0,
    ist3: u64 = 0,
    ist4: u64 = 0,
    ist5: u64 = 0,
    ist6: u64 = 0,
    ist7: u64 = 0,
    reserved2: u64 = 0,
    reserved3: u16 = 0,
    iopb_offset: u16 = 104,
};

pub const MAX_CPUS: usize = 8;

pub const SyscallCpuData = extern struct {
    kernel_rsp: u64 = 0,
    user_rsp: u64 = 0,
};

var gdt: [6 + MAX_CPUS * 2]u64 align(16) = undefined;
pub var gdtr: cpu.DescriptorTablePointer = undefined;

// Dedicated IST stacks per CPU. Must survive for the entire kernel lifetime.
// IST1: #DF (16KB), IST2: NMI (8KB), IST3: #DB (8KB), IST4: #MC (8KB).
var per_cpu_ist1_stacks: [MAX_CPUS][16384]u8 align(16) linksection(".bss") = undefined;
var per_cpu_ist2_stacks: [MAX_CPUS][8192]u8 align(16) linksection(".bss") = undefined;
var per_cpu_ist3_stacks: [MAX_CPUS][8192]u8 align(16) linksection(".bss") = undefined;
var per_cpu_ist4_stacks: [MAX_CPUS][8192]u8 align(16) linksection(".bss") = undefined;
var per_cpu_syscall_data: [MAX_CPUS]SyscallCpuData align(16) = @splat(.{});

var per_cpu_tss: [MAX_CPUS]Tss align(16) = @splat(.{
    .iopb_offset = @sizeOf(Tss),
});

pub fn syscallCpuDataAddr(cpu_id: usize) u64 {
    const id = if (cpu_id < MAX_CPUS) cpu_id else 0;
    return @intFromPtr(&per_cpu_syscall_data[id]);
}

pub fn tssSelectorForCpu(cpu_id: usize) u16 {
    const id = if (cpu_id < MAX_CPUS) cpu_id else 0;
    return @as(u16, @intCast(0x30 + id * 16));
}

pub fn initTssForCpu(cpu_id: usize) void {
    if (cpu_id >= MAX_CPUS) return;
    per_cpu_tss[cpu_id].ist1 = @intFromPtr(&per_cpu_ist1_stacks[cpu_id]) + per_cpu_ist1_stacks[cpu_id].len;
    per_cpu_tss[cpu_id].ist2 = @intFromPtr(&per_cpu_ist2_stacks[cpu_id]) + per_cpu_ist2_stacks[cpu_id].len;
    per_cpu_tss[cpu_id].ist3 = @intFromPtr(&per_cpu_ist3_stacks[cpu_id]) + per_cpu_ist3_stacks[cpu_id].len;
    per_cpu_tss[cpu_id].ist4 = @intFromPtr(&per_cpu_ist4_stacks[cpu_id]) + per_cpu_ist4_stacks[cpu_id].len;
    per_cpu_tss[cpu_id].iopb_offset = @sizeOf(Tss);

    const tss_ptr = @intFromPtr(&per_cpu_tss[cpu_id]);
    const tss_limit = @as(u64, @sizeOf(Tss) - 1);
    const gdt_idx = 6 + cpu_id * 2;

    gdt[gdt_idx] = (tss_limit & 0xFFFF) |
        ((tss_ptr & 0xFFFFFF) << 16) |
        (0x89 << 40) | // Present, Type 9 (Available 64-bit TSS)
        (((tss_limit >> 16) & 0x0F) << 48) |
        (((tss_ptr >> 24) & 0xFF) << 56);
    gdt[gdt_idx + 1] = (tss_ptr >> 32);
}

pub fn init() void {
    gdt[0] = 0; // Null descriptor
    gdt[1] = 0x00af9a000000ffff; // Kernel code (0x08)
    gdt[2] = 0x00af92000000ffff; // Kernel data (0x10)
    gdt[3] = 0x00affb0000000000; // User code (0x18) - DPL 3, Long Mode, Readable
    gdt[4] = 0x00aff30000000000; // User data (0x20) - DPL 3, Writable, Long Mode (Ignored but present)
    gdt[5] = 0x00affb0000000000; // User code64 for SYSRET (0x28 -> 0x2B)

    // Pre-initialize TSS descriptors for all supported cores (0..MAX_CPUS-1)
    for (0..MAX_CPUS) |i| {
        initTssForCpu(i);
    }

    gdtr = cpu.DescriptorTablePointer{
        .limit = @as(u16, ((6 + MAX_CPUS * 2) * 8) - 1),
        .base = @intFromPtr(&gdt),
    };

    cpu.lgdt(&gdtr);

    // Reload segments because Limine might have loaded CS=0x28, which overlaps with our TSS!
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

    cpu.ltr(tssSelectorForCpu(0));
}

pub const USER_CODE_SELECTOR: u16 = 0x18;
pub const USER_DATA_SELECTOR: u16 = 0x20;
pub const USER_CODE64_SELECTOR: u16 = 0x28;
pub const KERNEL_CODE_SELECTOR: u16 = 0x08;
pub const KERNEL_DATA_SELECTOR: u16 = 0x10;

pub fn getCurrentCpuId() usize {
    return @import("smp.zig").getCurrentCpuId();
}

pub fn setKernelRsp0(rsp: u64) void {
    const cpu_id = getCurrentCpuId();
    per_cpu_tss[cpu_id].rsp0 = rsp;
    per_cpu_syscall_data[cpu_id].kernel_rsp = rsp;
}

pub fn setKernelRsp0ForCpu(cpu_id: usize, rsp: u64) void {
    if (cpu_id < MAX_CPUS) {
        per_cpu_tss[cpu_id].rsp0 = rsp;
        per_cpu_syscall_data[cpu_id].kernel_rsp = rsp;
    }
}

pub fn getKernelRsp0() u64 {
    const cpu_id = getCurrentCpuId();
    return per_cpu_tss[cpu_id].rsp0;
}

fn printHex(n: u64) void {
    const hex = "0123456789ABCDEF";
    var buf: [16]u8 = undefined;
    for (0..16) |i| {
        buf[15 - i] = hex[@as(u8, @intCast((n >> @as(u6, @intCast(i * 4))) & 0xF))];
    }
    for (buf) |c| cpu.outb(0x3F8, c);
}

/// Returns the 64-bit linear base address of the Task State Segment (TSS)
/// for the specified CPU core. Clamps out-of-range IDs to core 0.
pub fn tssBaseForCpu(cpu_id: usize) u64 {
    const id = if (cpu_id < MAX_CPUS) cpu_id else 0;
    return @intFromPtr(&per_cpu_tss[id]);
}

/// Backwards-compatible alias returning Core 0's TSS base.
pub fn tssBase() u64 {
    return tssBaseForCpu(0);
}
