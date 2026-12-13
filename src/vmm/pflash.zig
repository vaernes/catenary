const std = @import("std");
const microvm_registry = @import("microvm_registry.zig");

pub const PFLASH_MMIO_BASE: u64 = 0xFFC0_0000;
pub const FLASH_SIZE: usize = 64 * 1024;
pub const PFLASH_MMIO_SIZE: u64 = FLASH_SIZE;
pub const SECTOR_SIZE: usize = 4096;
pub const SECTOR_COUNT: usize = FLASH_SIZE / SECTOR_SIZE;
pub const TARGET_INSTANCES: usize = microvm_registry.TARGET_INSTANCES;

pub const CMD_READ_ARRAY: u8 = 0xFF;
pub const CMD_READ_ID: u8 = 0x90;
pub const CMD_READ_QUERY: u8 = 0x98;
pub const CMD_READ_STATUS: u8 = 0x70;
pub const CMD_CLEAR_STATUS: u8 = 0x50;
pub const CMD_PROGRAM_BYTE: u8 = 0x40;
pub const CMD_PROGRAM_ALT: u8 = 0x10;
pub const CMD_BLOCK_ERASE: u8 = 0x20;
pub const CMD_ERASE_CONFIRM: u8 = 0xD0;

pub const STATUS_READY: u8 = 0x80;
pub const STATUS_CMD_SEQ_ERR: u8 = 0x30;

pub const State = enum {
    read_array,
    read_query,
    read_id,
    read_status,
    program_wait_data,
    erase_wait_confirm,
};

fn cfiQueryByte(addr: usize) u8 {
    return switch (addr) {
        0x10 => 'Q',
        0x11 => 'R',
        0x12 => 'Y',
        0x13 => 0x01, // Primary vendor command set LSB (Intel/Sharp Extended)
        0x14 => 0x00,
        0x15 => 0x31, // Primary extended query table offset LSB
        0x16 => 0x00,
        0x27 => 0x10, // log2(65536) = 16
        0x28 => 0x00, // x8 interface
        0x29 => 0x00,
        0x2C => 0x01, // Number of erase block regions
        0x2D => @intCast((SECTOR_COUNT - 1) & 0xFF),
        0x2E => @intCast(((SECTOR_COUNT - 1) >> 8) & 0xFF),
        0x2F => @intCast((SECTOR_SIZE / 256) & 0xFF),
        0x30 => @intCast(((SECTOR_SIZE / 256) >> 8) & 0xFF),
        else => 0x00,
    };
}

pub const PflashCfi = struct {
    data: [FLASH_SIZE]u8 = @splat(0xFF),
    state: State = .read_array,
    status: u8 = STATUS_READY,
    pending_addr: usize = 0,

    pub fn reset(self: *PflashCfi) void {
        @memset(&self.data, 0xFF);
        self.state = .read_array;
        self.status = STATUS_READY;
        self.pending_addr = 0;
    }

    pub fn read8(self: *const PflashCfi, offset: usize) u8 {
        if (offset >= FLASH_SIZE) return 0xFF;
        return switch (self.state) {
            .read_array => self.data[offset],
            .read_status, .program_wait_data, .erase_wait_confirm => self.status,
            .read_query => cfiQueryByte(offset & 0xFF),
            .read_id => switch (offset & 0xFF) {
                0x00 => 0x89, // Intel CFI manufacturer ID
                0x01 => 0x18, // CFI flash device ID
                0x02 => 0x00, // Block unlocked
                else => cfiQueryByte(offset & 0xFF),
            },
        };
    }

    pub fn write8(self: *PflashCfi, offset: usize, val: u8) void {
        if (offset >= FLASH_SIZE) return;
        switch (self.state) {
            .program_wait_data => {
                // NOR flash programming can only transition bits 1 -> 0.
                self.data[offset] &= val;
                self.status = STATUS_READY;
                self.state = .read_status;
                return;
            },
            .erase_wait_confirm => {
                if (val == CMD_ERASE_CONFIRM) {
                    const sector_base = offset & ~(SECTOR_SIZE - 1);
                    @memset(self.data[sector_base .. sector_base + SECTOR_SIZE], 0xFF);
                    self.status = STATUS_READY;
                } else {
                    self.status = STATUS_READY | STATUS_CMD_SEQ_ERR;
                }
                self.state = .read_status;
                return;
            },
            else => {},
        }

        switch (val) {
            CMD_READ_ARRAY => self.state = .read_array,
            CMD_READ_QUERY => self.state = .read_query,
            CMD_READ_ID => self.state = .read_id,
            CMD_READ_STATUS => self.state = .read_status,
            CMD_CLEAR_STATUS => {
                self.status = STATUS_READY;
                self.state = .read_array;
            },
            CMD_PROGRAM_BYTE, CMD_PROGRAM_ALT => {
                self.pending_addr = offset;
                self.state = .program_wait_data;
            },
            CMD_BLOCK_ERASE => {
                self.pending_addr = offset;
                self.state = .erase_wait_confirm;
            },
            else => {},
        }
    }
};

var vm_flashes: [TARGET_INSTANCES]PflashCfi = @splat(.{});

fn flashForVm(vm_id: u32) ?*PflashCfi {
    if (vm_id == 0 or vm_id > TARGET_INSTANCES) return null;
    return &vm_flashes[vm_id - 1];
}

pub fn resetVm(vm_id: u32) void {
    const f = flashForVm(vm_id) orelse return;
    f.reset();
}

pub fn readMmio(vm_id: u32, offset: u64) u32 {
    const f = flashForVm(vm_id) orelse return 0xFFFF_FFFF;
    const off: usize = @intCast(offset);
    return f.read8(off);
}

pub const PFLASH_CODE_BASE: u64 = 0xFFFC_0000;
pub const PFLASH_CODE_SIZE: u64 = 256 * 1024;

pub fn readCodeMmio(offset: u64) u32 {
    if (offset >= PFLASH_CODE_SIZE) return 0xFFFF_FFFF;
    // Reset vector window (0xFFFF_FFF0) returns safe `hlt; hlt; nop; nop` stub.
    if (offset >= PFLASH_CODE_SIZE - 16) return 0x9090_F4F4;
    return 0xFFFF_FFFF;
}

pub fn writeMmio(vm_id: u32, offset: u64, val: u32) void {
    const f = flashForVm(vm_id) orelse return;
    const off: usize = @intCast(offset);
    f.write8(off, @truncate(val));
}

test "pflash: CFI query, byte program, NOR readback, and sector erase state machine" {
    const t = std.testing;
    var flash: PflashCfi = .{};
    flash.reset();

    // 1. CFI query returns 'Q', 'R', 'Y' and 64 KiB log2 size.
    flash.write8(0, CMD_READ_QUERY);
    try t.expectEqual(@as(u8, 'Q'), flash.read8(0x10));
    try t.expectEqual(@as(u8, 'R'), flash.read8(0x11));
    try t.expectEqual(@as(u8, 'Y'), flash.read8(0x12));
    try t.expectEqual(@as(u8, 0x10), flash.read8(0x27));

    // Return to Read Array and verify erased NOR bytes are 0xFF.
    flash.write8(0, CMD_READ_ARRAY);
    try t.expectEqual(@as(u8, 0xFF), flash.read8(0x100));
    try t.expectEqual(@as(u8, 0xFF), flash.read8(SECTOR_SIZE + 4));

    // 2. Program bytes in sector 0 and sector 1, verify status ready, then read array back.
    flash.write8(0x100, CMD_PROGRAM_BYTE);
    flash.write8(0x100, 0xA5);
    try t.expectEqual(STATUS_READY, flash.read8(0x100));
    flash.write8(0x100, CMD_PROGRAM_ALT);
    flash.write8(0x100, 0x0F); // 0xA5 & 0x0F = 0x05 (NOR 1->0)
    flash.write8(SECTOR_SIZE + 4, CMD_PROGRAM_BYTE);
    flash.write8(SECTOR_SIZE + 4, 0x5A);
    flash.write8(0, CMD_READ_ARRAY);
    try t.expectEqual(@as(u8, 0x05), flash.read8(0x100));
    try t.expectEqual(@as(u8, 0x5A), flash.read8(SECTOR_SIZE + 4));

    // 3. Block erase sector 0 leaves sector 1 intact.
    flash.write8(0x100, CMD_BLOCK_ERASE);
    flash.write8(0x100, CMD_ERASE_CONFIRM);
    try t.expectEqual(STATUS_READY, flash.read8(0x100));
    flash.write8(0, CMD_READ_ARRAY);
    try t.expectEqual(@as(u8, 0xFF), flash.read8(0x100));
    try t.expectEqual(@as(u8, 0x5A), flash.read8(SECTOR_SIZE + 4));
}
