/// Host x86_64 I/O APIC MMIO driver.
///
/// Initialized from ACPI MADT (`acpi.getTopology()`). Masks unused GSIs on boot
/// and supports routing hardware GSIs to arbitrary IDT vectors + destination APIC IDs.
const std = @import("std");
const acpi = @import("acpi.zig");

const IOREGSEL: usize = 0x00;
const IOWIN: usize = 0x10;

const REG_ID: u8 = 0x00;
const REG_VER: u8 = 0x01;
const REG_REDTBL_BASE: u8 = 0x10;

pub const REDIR_MASKED: u64 = 1 << 16;
pub const REDIR_LEVEL: u64 = 1 << 15;
pub const REDIR_ACTIVE_LOW: u64 = 1 << 13;

var g_ioapic_va: u64 = 0;
var g_max_redirs: u8 = 0;
var g_gsi_base: u32 = 0;
var g_initialized: bool = false;

fn readReg(reg: u8) u32 {
    const sel: *volatile u32 = @ptrFromInt(g_ioapic_va + IOREGSEL);
    const win: *volatile u32 = @ptrFromInt(g_ioapic_va + IOWIN);
    sel.* = reg;
    return win.*;
}

fn writeReg(reg: u8, val: u32) void {
    const sel: *volatile u32 = @ptrFromInt(g_ioapic_va + IOREGSEL);
    const win: *volatile u32 = @ptrFromInt(g_ioapic_va + IOWIN);
    sel.* = reg;
    win.* = val;
}

pub fn encodeRedirectionEntry(
    vector: u8,
    dest_apic_id: u8,
    active_low: bool,
    level_triggered: bool,
    masked: bool,
) u64 {
    var entry: u64 = vector;
    if (active_low) entry |= REDIR_ACTIVE_LOW;
    if (level_triggered) entry |= REDIR_LEVEL;
    if (masked) entry |= REDIR_MASKED;
    entry |= (@as(u64, dest_apic_id) << 56);
    return entry;
}

pub fn init(hhdm_offset: u64) bool {
    const topo = acpi.getTopology();
    if (!topo.valid or !topo.ioapic_present or topo.ioapic_phys_base == 0) {
        g_initialized = false;
        return false;
    }

    g_ioapic_va = hhdm_offset + topo.ioapic_phys_base;
    g_gsi_base = topo.ioapic_gsi_base;
    const ver = readReg(REG_VER);
    g_max_redirs = @as(u8, @truncate((ver >> 16) & 0xFF)) +| 1;

    // Mask all IOAPIC redirection entries by default (legacy PIC handles IRQ0/1 until migrated).
    var i: u8 = 0;
    while (i < g_max_redirs) : (i += 1) {
        const reg = REG_REDTBL_BASE + i * 2;
        const lo = readReg(reg);
        writeReg(reg, lo | @as(u32, @truncate(REDIR_MASKED)));
    }
    g_initialized = true;
    return true;
}

pub fn isInitialized() bool {
    return g_initialized;
}

pub fn maxEntries() u8 {
    return g_max_redirs;
}

pub fn routeIrq(
    gsi: u32,
    vector: u8,
    dest_apic_id: u8,
    active_low: bool,
    level_triggered: bool,
) bool {
    if (!g_initialized or gsi < g_gsi_base) return false;
    const pin = gsi - g_gsi_base;
    if (pin >= g_max_redirs) return false;

    const entry = encodeRedirectionEntry(vector, dest_apic_id, active_low, level_triggered, false);
    const reg = REG_REDTBL_BASE + @as(u8, @intCast(pin)) * 2;
    // Write high dword first, then low dword (unmasking last) to avoid spurious delivery.
    writeReg(reg + 1, @truncate(entry >> 32));
    writeReg(reg, @truncate(entry & 0xFFFF_FFFF));
    return true;
}

pub fn maskIrq(gsi: u32) bool {
    if (!g_initialized or gsi < g_gsi_base) return false;
    const pin = gsi - g_gsi_base;
    if (pin >= g_max_redirs) return false;
    const reg = REG_REDTBL_BASE + @as(u8, @intCast(pin)) * 2;
    const lo = readReg(reg);
    writeReg(reg, lo | @as(u32, @truncate(REDIR_MASKED)));
    return true;
}

test "ioapic: encodeRedirectionEntry sets vector, polarity, trigger, mask, and dest APIC ID" {
    const masked_entry = encodeRedirectionEntry(0x40, 0x02, true, true, true);
    try std.testing.expectEqual(@as(u8, 0x40), @as(u8, @truncate(masked_entry)));
    try std.testing.expect((masked_entry & REDIR_ACTIVE_LOW) != 0);
    try std.testing.expect((masked_entry & REDIR_LEVEL) != 0);
    try std.testing.expect((masked_entry & REDIR_MASKED) != 0);
    try std.testing.expectEqual(@as(u8, 0x02), @as(u8, @truncate(masked_entry >> 56)));

    const unmasked_edge = encodeRedirectionEntry(0x45, 0x00, false, false, false);
    try std.testing.expectEqual(@as(u64, 0x45), unmasked_edge);
}
