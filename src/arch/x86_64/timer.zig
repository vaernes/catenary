const cpu = @import("cpu.zig");
const smp = @import("smp.zig");
const scheduler = @import("../../kernel/scheduler.zig");

const PIT_CMD_PORT: u16 = 0x43;
const PIT_CH0_PORT: u16 = 0x40;
const PIT_BASE_HZ: u32 = 1_193_182;
const TICK_HZ: u32 = 100;

var g_tsc_khz: u64 = 2_000_000; // Default 2.0 GHz until calibrated via PIT/CPUID
var g_boot_tsc: u64 = 0;

pub fn setCalibratedTscKhz(khz: u64) void {
    if (khz >= 100_000 and khz <= 10_000_000) {
        @atomicStore(u64, &g_tsc_khz, khz, .release);
    }
    if (@atomicLoad(u64, &g_boot_tsc, .acquire) == 0) {
        @atomicStore(u64, &g_boot_tsc, cpu.rdtsc(), .release);
    }
}

pub fn getCalibratedTscKhz() u64 {
    return @atomicLoad(u64, &g_tsc_khz, .acquire);
}

/// Returns monotonic nanoseconds since boot using calibrated TSC.
pub fn monotonicNs() u64 {
    const base = @atomicLoad(u64, &g_boot_tsc, .acquire);
    const khz = @atomicLoad(u64, &g_tsc_khz, .acquire);
    const now = cpu.rdtsc();
    const delta = if (base == 0) now else (now -% base);
    return @intCast((@as(u128, delta) * 1_000_000) / @as(u128, if (khz == 0) 2_000_000 else khz));
}

pub fn init() void {
    if (@atomicLoad(u64, &g_boot_tsc, .acquire) == 0) {
        @atomicStore(u64, &g_boot_tsc, cpu.rdtsc(), .release);
    }
    // PIT channel 0, lobyte/hibyte, mode 2 (rate generator), binary mode.
    const divisor_u32 = PIT_BASE_HZ / TICK_HZ;
    const divisor: u16 = @as(u16, @intCast(if (divisor_u32 == 0) 1 else divisor_u32));
    cpu.outb(PIT_CMD_PORT, 0x34);
    cpu.outb(PIT_CH0_PORT, @as(u8, @truncate(divisor & 0xFF)));
    cpu.outb(PIT_CH0_PORT, @as(u8, @truncate((divisor >> 8) & 0xFF)));
}

pub export fn catenary_timerInterruptBridge() callconv(.c) void {
    cpu.outb(0x20, 0x20);
    scheduler.schedule();
}

pub export fn catenary_lapicTimerInterruptBridge() callconv(.c) void {
    smp.lapicEoi();
    scheduler.schedule();
}

pub fn lapicTimerInterrupt() callconv(.naked) void {
    asm volatile (
        \\pushq %rax
        \\pushq %rcx
        \\pushq %rdx
        \\pushq %rbx
        \\pushq %rbp
        \\pushq %rsi
        \\pushq %rdi
        \\pushq %r8
        \\pushq %r9
        \\pushq %r10
        \\pushq %r11
        \\pushq %r12
        \\pushq %r13
        \\pushq %r14
        \\pushq %r15
        \\
        \\cld
        \\pushq %rbp
        \\movq %rsp, %rbp
        \\andq $-16, %rsp
        \\subq $512, %rsp
        \\fxsave64 (%rsp)
        \\callq catenary_lapicTimerInterruptBridge
        \\fxrstor64 (%rsp)
        \\movq %rbp, %rsp
        \\popq %rbp
        \\
        \\popq %r15
        \\popq %r14
        \\popq %r13
        \\popq %r12
        \\popq %r11
        \\popq %r10
        \\popq %r9
        \\popq %r8
        \\popq %rdi
        \\popq %rsi
        \\popq %rbp
        \\popq %rbx
        \\popq %rdx
        \\popq %rcx
        \\popq %rax
        \\iretq
    );
}

pub fn timerInterrupt() callconv(.naked) void {
    asm volatile (
        \\pushq %rax
        \\pushq %rcx
        \\pushq %rdx
        \\pushq %rbx
        \\pushq %rbp
        \\pushq %rsi
        \\pushq %rdi
        \\pushq %r8
        \\pushq %r9
        \\pushq %r10
        \\pushq %r11
        \\pushq %r12
        \\pushq %r13
        \\pushq %r14
        \\pushq %r15
        \\
        \\pushq %rbp
        \\movq %rsp, %rbp
        \\andq $-16, %rsp
        \\subq $512, %rsp
        \\fxsave64 (%rsp)
        \\callq catenary_timerInterruptBridge
        \\fxrstor64 (%rsp)
        \\movq %rbp, %rsp
        \\popq %rbp
        \\
        \\popq %r15
        \\popq %r14
        \\popq %r13
        \\popq %r12
        \\popq %r11
        \\popq %r10
        \\popq %r9
        \\popq %r8
        \\popq %rdi
        \\popq %rsi
        \\popq %rbp
        \\popq %rbx
        \\popq %rdx
        \\popq %rcx
        \\popq %rax
        \\iretq
    );
}
