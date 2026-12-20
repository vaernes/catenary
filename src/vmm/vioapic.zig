const std = @import("std");
const microvm_registry = @import("microvm_registry.zig");

pub const IOAPIC_MMIO_BASE: u64 = 0xFEC0_0000;
pub const IOAPIC_MMIO_SIZE: u64 = 0x1000;
pub const NUM_REDIR_ENTRIES: usize = 24;
pub const TARGET_INSTANCES: usize = microvm_registry.TARGET_INSTANCES;

pub const REG_IOREGSEL: u32 = 0x00;
pub const REG_IOWIN: u32 = 0x10;

pub const IOAPIC_ID_IDX: u32 = 0x00;
pub const IOAPIC_VER_IDX: u32 = 0x01;
pub const IOAPIC_ARB_IDX: u32 = 0x02;
pub const IOAPIC_REDTBL_BASE: u32 = 0x10;
pub const IOAPIC_REDTBL_END: u32 = IOAPIC_REDTBL_BASE + @as(u32, @intCast(NUM_REDIR_ENTRIES * 2));

pub const VioapicState = struct {
    ioregsel: u32 = 0,
    id: u32 = 0,
    redir: [NUM_REDIR_ENTRIES]u64 = @splat(1 << 16),

    pub fn reset(self: *VioapicState) void {
        self.ioregsel = 0;
        self.id = 0;
        self.redir = @splat(1 << 16);
    }

    pub fn readReg(self: *const VioapicState, idx: u32) u32 {
        return switch (idx) {
            IOAPIC_ID_IDX => self.id,
            IOAPIC_VER_IDX => ((@as(u32, @intCast(NUM_REDIR_ENTRIES - 1))) << 16) | 0x20,
            IOAPIC_ARB_IDX => 0,
            else => blk: {
                if (idx >= IOAPIC_REDTBL_BASE and idx < IOAPIC_REDTBL_END) {
                    const entry_idx = (idx - IOAPIC_REDTBL_BASE) >> 1;
                    const entry = self.redir[entry_idx];
                    break :blk if ((idx & 1) == 0)
                        @truncate(entry)
                    else
                        @truncate(entry >> 32);
                }
                break :blk 0;
            },
        };
    }

    pub fn writeReg(self: *VioapicState, idx: u32, val: u32) void {
        switch (idx) {
            IOAPIC_ID_IDX => self.id = val & 0x0F00_0000,
            IOAPIC_VER_IDX, IOAPIC_ARB_IDX => {},
            else => {
                if (idx >= IOAPIC_REDTBL_BASE and idx < IOAPIC_REDTBL_END) {
                    const entry_idx = (idx - IOAPIC_REDTBL_BASE) >> 1;
                    if ((idx & 1) == 0) {
                        // Preserve read-only delivery status (bit 12) and remote IRR (bit 14).
                        const preserved = self.redir[entry_idx] & ((@as(u64, 1) << 12) | (@as(u64, 1) << 14));
                        const ro_mask = ~((@as(u64, 1) << 12) | (@as(u64, 1) << 14));
                        self.redir[entry_idx] = (self.redir[entry_idx] & 0xFFFF_FFFF_0000_0000) |
                            ((@as(u64, val) & ro_mask) | preserved);
                    } else {
                        self.redir[entry_idx] = (self.redir[entry_idx] & 0x0000_0000_FFFF_FFFF) |
                            (@as(u64, val & 0xFF00_0000) << 32);
                    }
                }
            },
        }
    }

    pub fn readMmio(self: *const VioapicState, offset: u32) u32 {
        return switch (offset) {
            REG_IOREGSEL => self.ioregsel,
            REG_IOWIN => self.readReg(self.ioregsel),
            else => 0,
        };
    }

    pub fn writeMmio(self: *VioapicState, offset: u32, val: u32) void {
        switch (offset) {
            REG_IOREGSEL => self.ioregsel = val & 0xFF,
            REG_IOWIN => self.writeReg(self.ioregsel, val),
            else => {},
        }
    }

    pub fn raiseIrq(self: *const VioapicState, gsi: u8) ?u8 {
        if (gsi >= NUM_REDIR_ENTRIES) return null;
        const entry = self.redir[gsi];
        const masked = (entry & (1 << 16)) != 0;
        if (masked) return null;
        const vec: u8 = @truncate(entry & 0xFF);
        if (vec < 16) return null;
        return vec;
    }
};

var vm_ioapics: [TARGET_INSTANCES]VioapicState = @splat(.{});

fn stateForVm(vm_id: u32) ?*VioapicState {
    if (vm_id == 0 or vm_id > TARGET_INSTANCES) return null;
    return &vm_ioapics[vm_id - 1];
}

pub fn resetVm(vm_id: u32) void {
    const st = stateForVm(vm_id) orelse return;
    st.reset();
}

pub fn readMmio(vm_id: u32, offset: u32) u32 {
    const st = stateForVm(vm_id) orelse return 0;
    return st.readMmio(offset);
}

pub fn writeMmio(vm_id: u32, offset: u32, val: u32) void {
    const st = stateForVm(vm_id) orelse return;
    st.writeMmio(offset, val);
}

pub const Delivery = struct {
    vector: u8,
    dest_vcpu: u32,
};

pub fn routeIrq(vm_id: u32, gsi: u8) ?Delivery {
    const st = stateForVm(vm_id) orelse return null;
    if (gsi >= NUM_REDIR_ENTRIES) return null;
    const entry = st.redir[gsi];
    const masked = (entry & (1 << 16)) != 0;
    if (masked) return null;
    const vec: u8 = @truncate(entry & 0xFF);
    if (vec < 16) return null;
    const raw_dest: u32 = @truncate((entry >> 56) & 0xFF);
    const dest_vcpu: u32 = if (raw_dest < microvm_registry.MAX_VCPUS) raw_dest else 0;
    return .{ .vector = vec, .dest_vcpu = dest_vcpu };
}

pub fn raiseIrq(vm_id: u32, gsi: u8) ?u8 {
    return if (routeIrq(vm_id, gsi)) |d| d.vector else null;
}

test "vioapic: ID, VER, and 64-bit redirection table read/write via IOREGSEL/IOWIN" {
    const t = std.testing;
    resetVm(1);

    // Check IOAPICVER (24 entries => max redir = 23 = 0x17, version = 0x20).
    writeMmio(1, REG_IOREGSEL, IOAPIC_VER_IDX);
    try t.expectEqual(@as(u32, 0x0017_0020), readMmio(1, REG_IOWIN));

    // Program GSI 4 low & high halves.
    writeMmio(1, REG_IOREGSEL, IOAPIC_REDTBL_BASE + 4 * 2);
    writeMmio(1, REG_IOWIN, 0x0000_0034);
    try t.expectEqual(@as(u32, 0x0000_0034), readMmio(1, REG_IOWIN));

    writeMmio(1, REG_IOREGSEL, IOAPIC_REDTBL_BASE + 4 * 2 + 1);
    writeMmio(1, REG_IOWIN, 0x0100_0000);
    try t.expectEqual(@as(u32, 0x0100_0000), readMmio(1, REG_IOWIN));
}

test "vioapic: raiseIrq respects mask bit and programmed vector" {
    const t = std.testing;
    resetVm(1);

    // Masked by default after reset.
    try t.expectEqual(@as(?u8, null), raiseIrq(1, 5));
    try t.expectEqual(@as(?u8, null), raiseIrq(1, 24));

    // Unmask GSI 5 with vector 0x45.
    writeMmio(1, REG_IOREGSEL, IOAPIC_REDTBL_BASE + 5 * 2);
    writeMmio(1, REG_IOWIN, 0x0000_0045);
    try t.expectEqual(@as(?u8, 0x45), raiseIrq(1, 5));

    // Re-mask GSI 5.
    writeMmio(1, REG_IOWIN, (1 << 16) | 0x0045);
    try t.expectEqual(@as(?u8, null), raiseIrq(1, 5));

    // Verify routeIrq returns both programmed vector and destination APIC ID / vCPU.
    writeMmio(1, REG_IOREGSEL, IOAPIC_REDTBL_BASE + 11 * 2);
    writeMmio(1, REG_IOWIN, 0x0000_005B);
    writeMmio(1, REG_IOREGSEL, IOAPIC_REDTBL_BASE + 11 * 2 + 1);
    writeMmio(1, REG_IOWIN, 0x0100_0000);
    const d = routeIrq(1, 11) orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(u8, 0x5B), d.vector);
    try t.expectEqual(@as(u32, 1), d.dest_vcpu);
}
