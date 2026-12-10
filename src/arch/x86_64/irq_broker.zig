/// Kernel MSI/MSI-X & IOAPIC IRQ broker for Ring-3 drivers (`netd`, `storaged`).
///
/// Reserves IDT vectors 0x40..0x4F (16 slots). Each slot is bound to a single
/// Ring-3 service_id; hardware interrupts increment an atomic pending counter,
/// issue LAPIC EOI, and let the owning driver consume notifications via SYS_IRQ_WAIT.
const std = @import("std");
const builtin = @import("builtin");

pub const IRQ_VECTOR_BASE: u8 = 0x40;
pub const IRQ_SLOT_COUNT: usize = 16;

/// Standard x86_64 MSI message address targeting BSP (LAPIC ID 0, physical destination mode).
pub const MSI_ADDR_BSP_DEFAULT: u32 = 0xFEE0_0000;

var g_slot_owner_sid: [IRQ_SLOT_COUNT]u32 = @splat(0);
var g_slot_pending: [IRQ_SLOT_COUNT]u64 = @splat(0);
var g_broker_lock: bool = false;

fn lock() void {
    while (@atomicRmw(bool, &g_broker_lock, .Xchg, true, .seq_cst)) {
        if (comptime builtin.cpu.arch == .x86_64 and !builtin.is_test) {
            asm volatile ("pause");
        }
    }
}

fn unlock() void {
    @atomicStore(bool, &g_broker_lock, false, .seq_cst);
}

pub fn reset() void {
    lock();
    defer unlock();
    g_slot_owner_sid = @splat(0);
    g_slot_pending = @splat(0);
}

/// Allocate and bind a hardware IRQ vector (0x40..0x4F) to `service_id`.
/// Returns the allocated vector number, or null if all 16 slots are in use.
pub fn bindVector(service_id: u32) ?u8 {
    if (service_id == 0) return null;
    lock();
    defer unlock();
    for (0..IRQ_SLOT_COUNT) |i| {
        if (g_slot_owner_sid[i] == 0) {
            g_slot_owner_sid[i] = service_id;
            @atomicStore(u64, &g_slot_pending[i], 0, .release);
            return IRQ_VECTOR_BASE + @as(u8, @intCast(i));
        }
    }
    return null;
}

/// Release all IRQ vectors owned by `service_id` (e.g. on service fault/exit).
pub fn releaseAllForService(service_id: u32) void {
    if (service_id == 0) return;
    lock();
    defer unlock();
    for (0..IRQ_SLOT_COUNT) |i| {
        if (g_slot_owner_sid[i] == service_id) {
            g_slot_owner_sid[i] = 0;
            @atomicStore(u64, &g_slot_pending[i], 0, .release);
        }
    }
}

/// Atomically consume and return the pending interrupt count for `vector` if owned by `service_id`.
/// Returns null if `vector` is out of range or not owned by `service_id`.
pub fn consumePending(service_id: u32, vector: u8) ?u64 {
    if (vector < IRQ_VECTOR_BASE) return null;
    const slot: usize = vector - IRQ_VECTOR_BASE;
    if (slot >= IRQ_SLOT_COUNT) return null;
    if (@atomicLoad(u32, &g_slot_owner_sid[slot], .acquire) != service_id) return null;
    return @atomicRmw(u64, &g_slot_pending[slot], .Xchg, 0, .acq_rel);
}

/// Called from IDT hardware IRQ stubs for vectors 0x40..0x4F.
pub export fn catenary_brokerIrqDispatch(slot: u64) callconv(.c) void {
    if (slot < IRQ_SLOT_COUNT) {
        _ = @atomicRmw(u64, &g_slot_pending[@intCast(slot)], .Add, 1, .acq_rel);
    }
    if (comptime builtin.cpu.arch == .x86_64 and !builtin.is_test) {
        @import("smp.zig").lapicEoi();
    }
}

fn makeIrqStub(comptime slot: usize) fn () callconv(.naked) void {
    return struct {
        fn stub() callconv(.naked) void {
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
                \\movq %[slot_num], %rdi
                \\callq catenary_brokerIrqDispatch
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
                :
                : [slot_num] "i" (slot),
            );
        }
    }.stub;
}

pub const irq_stubs: [IRQ_SLOT_COUNT]*const fn () callconv(.naked) void = blk: {
    var table: [IRQ_SLOT_COUNT]*const fn () callconv(.naked) void = undefined;
    for (0..IRQ_SLOT_COUNT) |i| {
        table[i] = makeIrqStub(i);
    }
    break :blk table;
};

test "irq_broker: bindVector, dispatch, consumePending, and cross-service isolation" {
    reset();
    const vec = bindVector(1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, IRQ_VECTOR_BASE), vec);

    // Foreign service cannot consume service 1's IRQ vector
    try std.testing.expectEqual(@as(?u64, null), consumePending(2, vec));
    try std.testing.expectEqual(@as(?u64, 0), consumePending(1, vec));

    catenary_brokerIrqDispatch(0);
    catenary_brokerIrqDispatch(0);
    try std.testing.expectEqual(@as(?u64, 2), consumePending(1, vec));
    try std.testing.expectEqual(@as(?u64, 0), consumePending(1, vec));

    releaseAllForService(1);
    try std.testing.expectEqual(@as(?u64, null), consumePending(1, vec));
}
