//! Least-privilege policy for the Ring-3 driver I/O syscalls
//! (SYS_PCI_WRITE_CONFIG, SYS_PORT_IN/OUT).
//!
//! A driver service may only:
//!   * write the PCI *command* register (offset 0x04, 16-bit, bits IO/MEM/BusMaster/INTx-disable)
//!     of a device whose class matches the service (netd -> network, storaged -> mass storage);
//!   * access I/O ports that lie inside an I/O BAR of a device it has claimed that way.
//! Everything else (arbitrary config space, BAR reprogramming, legacy ports such as the
//! PIC/PIT/CMOS/reset/serial/PCI-config ports) is refused.

const std = @import("std");

pub const PCI_CLASS_MASS_STORAGE: u8 = 0x01;
pub const PCI_CLASS_NETWORK: u8 = 0x02;

pub const CMD_OFFSET: u8 = 0x04;
/// I/O space, memory space, bus master, interrupt disable.
pub const CMD_ALLOWED_BITS: u16 = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 10);

/// Window assumed for a legacy I/O BAR (size cannot be probed without writing the BAR).
pub const IO_BAR_WINDOW: u32 = 0x40;
pub const MAX_CLAIMS = 8;

pub fn pciConfigDeviceValid(dev: u8, func: u8) bool {
    return dev < 32 and func < 8;
}

/// Only a 16-bit write to the command register is permitted.
pub fn configWriteAllowed(off: u8, size: u8) bool {
    return off == CMD_OFFSET and size == 2;
}

/// Apply only the permitted bits of `requested` to the `current` command value.
pub fn mergeCommand(current: u16, requested: u32) u16 {
    return (current & ~CMD_ALLOWED_BITS) | (@as(u16, @truncate(requested)) & CMD_ALLOWED_BITS);
}

pub fn classMatches(service_class: u8, device_class: u8) bool {
    return service_class == device_class;
}

/// True iff `bar` is an I/O-space BAR and [port, port+size) lies in its window.
pub fn ioBarContains(bar: u32, port: u16, size: u8) bool {
    if ((bar & 1) == 0) return false; // memory BAR
    if (size != 1 and size != 2 and size != 4) return false;
    const base: u32 = bar & 0xFFFC;
    if (base == 0) return false;
    const p: u32 = port;
    return p >= base and p + size <= base + IO_BAR_WINDOW;
}

pub const Claim = struct { sid: u32 = 0, bdf: u32 = 0, used: bool = false };

pub const ClaimTable = struct {
    entries: [MAX_CLAIMS]Claim = @splat(.{}),

    pub fn pack(bus: u8, dev: u8, func: u8) u32 {
        return (@as(u32, bus) << 8) | (@as(u32, dev) << 3) | func;
    }

    pub fn add(self: *ClaimTable, sid: u32, bdf: u32) bool {
        for (self.entries) |e| if (e.used and e.sid == sid and e.bdf == bdf) return true;
        for (&self.entries) |*e| {
            if (!e.used) {
                e.* = .{ .sid = sid, .bdf = bdf, .used = true };
                return true;
            }
        }
        return false;
    }

    pub fn has(self: *const ClaimTable, sid: u32, bdf: u32) bool {
        for (self.entries) |e| if (e.used and e.sid == sid and e.bdf == bdf) return true;
        return false;
    }
};

test "io_policy: only the command register is writable and only permitted bits change" {
    try std.testing.expect(configWriteAllowed(0x04, 2));
    try std.testing.expect(!configWriteAllowed(0x04, 4)); // would clobber RW1C status
    try std.testing.expect(!configWriteAllowed(0x10, 4)); // BAR reprogramming
    try std.testing.expect(!configWriteAllowed(0x3C, 1));
    // Existing reserved/SERR bits are preserved; disallowed requested bits are dropped.
    try std.testing.expectEqual(@as(u16, 0x0107), mergeCommand(0x0100, 0xFFFF_0007 | 0x0100));
    try std.testing.expectEqual(@as(u16, 0x0100), mergeCommand(0x0100, 0xFBF8));
    try std.testing.expect(!pciConfigDeviceValid(32, 0));
    try std.testing.expect(!pciConfigDeviceValid(0, 8));
}

test "io_policy: port access is confined to a claimed device's I/O BAR" {
    const bar: u32 = 0xC041; // I/O BAR at 0xC040
    try std.testing.expect(ioBarContains(bar, 0xC040, 4));
    try std.testing.expect(ioBarContains(bar, 0xC07E, 2));
    try std.testing.expect(!ioBarContains(bar, 0xC07E, 4)); // runs past window
    try std.testing.expect(!ioBarContains(bar, 0xC03F, 1));
    try std.testing.expect(!ioBarContains(bar, 0x0CF8, 4)); // PCI config address port
    try std.testing.expect(!ioBarContains(bar, 0x0604, 2)); // ACPI reset/sleep
    try std.testing.expect(!ioBarContains(0xFEBC_0000, 0xC040, 4)); // memory BAR
    try std.testing.expect(!ioBarContains(bar, 0xC040, 3));
    try std.testing.expect(!ioBarContains(0x1, 0x0, 1)); // unassigned BAR
}

test "io_policy: claims are per-service and bounded" {
    var t: ClaimTable = .{};
    const bdf = ClaimTable.pack(0, 3, 0);
    try std.testing.expect(!t.has(5, bdf));
    try std.testing.expect(t.add(5, bdf));
    try std.testing.expect(t.has(5, bdf));
    try std.testing.expect(!t.has(6, bdf));
    try std.testing.expect(t.add(5, bdf)); // idempotent
    var i: u32 = 1;
    while (i < MAX_CLAIMS) : (i += 1) try std.testing.expect(t.add(5, ClaimTable.pack(0, @intCast(i + 3), 0)));
    try std.testing.expect(!t.add(5, ClaimTable.pack(9, 9, 0))); // full
}
