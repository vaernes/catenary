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
        // Intel/Sharp primary extended query table ("PRI") at the offset advertised in 0x15.
        0x31 => 'P',
        0x32 => 'R',
        0x33 => 'I',
        0x34 => '1', // major version
        0x35 => '1', // minor version
        0x36...0x39 => 0x00, // optional feature support: none (no suspend/lock/queued erase)
        0x3A => 0x00, // functions supported after suspend
        0x3B => 0x01, // block status register mask: lock-bit + (reserved) -> LSB only
        0x3C => 0x00,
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

    /// Width-aware read (1, 2 or 4 bytes, little-endian). Each byte is read through the
    /// current command state so array, status, query and ID modes all behave per-byte.
    pub fn read(self: *const PflashCfi, offset: usize, width: u8) u32 {
        var v: u32 = 0;
        var i: usize = 0;
        while (i < @min(width, 4)) : (i += 1) {
            v |= @as(u32, self.read8(offset + i)) << @intCast(8 * i);
        }
        return v;
    }

    /// Width-aware write. While a program command is pending, every byte of the access is
    /// programmed (NOR semantics); otherwise the low byte is the command/confirm code.
    pub fn write(self: *PflashCfi, offset: usize, val: u32, width: u8) void {
        if (self.state == .program_wait_data and width > 1) {
            var i: usize = 0;
            var last_ok = true;
            while (i < @min(width, 4)) : (i += 1) {
                if (offset + i >= FLASH_SIZE) {
                    last_ok = false;
                    break;
                }
                self.data[offset + i] &= @truncate(val >> @intCast(8 * i));
            }
            self.status = if (last_ok) STATUS_READY else STATUS_READY | STATUS_CMD_SEQ_ERR;
            self.state = .read_status;
            return;
        }
        self.write8(offset, @truncate(val));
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
                // Clears the status register only; the read mode is unchanged (per Intel CFI).
                self.status = STATUS_READY;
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
var vm_code_images: [TARGET_INSTANCES]?[]const u8 = @splat(null);
var flash_lock: bool = false;

fn lock() void {
    while (@atomicRmw(bool, &flash_lock, .Xchg, true, .acquire)) {
        std.atomic.spinLoopHint();
    }
}

fn unlock() void {
    @atomicStore(bool, &flash_lock, false, .release);
}

fn flashForVm(vm_id: u32) ?*PflashCfi {
    if (vm_id == 0 or vm_id > TARGET_INSTANCES) return null;
    return &vm_flashes[vm_id - 1];
}

pub fn resetVm(vm_id: u32) void {
    const f = flashForVm(vm_id) orelse return;
    lock();
    defer unlock();
    f.reset();
    vm_code_images[vm_id - 1] = null;
}

/// Copy the flash array out (for snapshot/persistence by a Ring-3 storage service).
pub fn exportImage(vm_id: u32, out: *[FLASH_SIZE]u8) bool {
    const f = flashForVm(vm_id) orelse return false;
    lock();
    defer unlock();
    out.* = f.data;
    return true;
}

/// Load a previously exported image and return the device to Read Array mode.
pub fn importImage(vm_id: u32, image: *const [FLASH_SIZE]u8) bool {
    const f = flashForVm(vm_id) orelse return false;
    lock();
    defer unlock();
    f.data = image.*;
    f.state = .read_array;
    f.status = STATUS_READY;
    f.pending_addr = 0;
    return true;
}

/// Read `width` bytes (1/2/4) at `offset` of the VM's flash window.
pub fn readMmio(vm_id: u32, offset: u64, width: u8) u32 {
    const f = flashForVm(vm_id) orelse return 0xFFFF_FFFF;
    if (offset >= FLASH_SIZE) return 0xFFFF_FFFF;
    lock();
    defer unlock();
    return f.read(@intCast(offset), width);
}

pub const PFLASH_CODE_BASE: u64 = 0xFFFC_0000;
pub const PFLASH_CODE_SIZE: u64 = 256 * 1024;
pub const MAX_CODE_IMAGE_SIZE: usize = 2 * 1024 * 1024;
pub const CODE_TOP_GPA: u64 = 0x1_0000_0000;

pub const CodeWindow = struct {
    base: u64,
    size: u64,
};

pub fn loadCodeImage(vm_id: u32, image: []const u8) bool {
    if (vm_id == 0 or vm_id > TARGET_INSTANCES) return false;
    if (image.len == 0 or (image.len & (SECTOR_SIZE - 1)) != 0 or image.len > MAX_CODE_IMAGE_SIZE) {
        return false;
    }
    lock();
    defer unlock();
    vm_code_images[vm_id - 1] = image;
    return true;
}

pub fn clearCodeImage(vm_id: u32) void {
    if (vm_id == 0 or vm_id > TARGET_INSTANCES) return;
    lock();
    defer unlock();
    vm_code_images[vm_id - 1] = null;
}

pub fn hasCodeImage(vm_id: u32) bool {
    if (vm_id == 0 or vm_id > TARGET_INSTANCES) return false;
    lock();
    defer unlock();
    return vm_code_images[vm_id - 1] != null;
}

fn codeWindowUnlocked(vm_id: u32) CodeWindow {
    if (vm_id != 0 and vm_id <= TARGET_INSTANCES) {
        if (vm_code_images[vm_id - 1]) |img| {
            const sz: u64 = @intCast(img.len);
            return .{ .base = CODE_TOP_GPA - sz, .size = sz };
        }
    }
    return .{ .base = PFLASH_CODE_BASE, .size = PFLASH_CODE_SIZE };
}

pub fn codeWindowForVm(vm_id: u32) CodeWindow {
    lock();
    defer unlock();
    return codeWindowUnlocked(vm_id);
}

pub fn isCodeAddress(vm_id: u32, gpa: u64) bool {
    const win = codeWindowForVm(vm_id);
    return gpa >= win.base and gpa < win.base + win.size;
}

/// Firmware-code window. NOTE: when no OVMF_CODE image is loaded, the array reads
/// as erased flash (0xFF) except the final 16 bytes (reset vector area), which hold a safe
/// `hlt; hlt; nop; nop` pattern so a guest that resets into it parks instead of executing garbage.
fn codeByte(offset: u64) u8 {
    if (offset >= PFLASH_CODE_SIZE) return 0xFF;
    if (offset >= PFLASH_CODE_SIZE - 16) {
        const pattern = [4]u8{ 0xF4, 0xF4, 0x90, 0x90 };
        return pattern[@intCast(offset & 3)];
    }
    return 0xFF;
}

pub fn readCodeMmio(offset: u64, width: u8) u32 {
    var v: u32 = 0;
    var i: u6 = 0;
    while (i < @min(width, 4)) : (i += 1) {
        v |= @as(u32, codeByte(offset + i)) << (8 * @as(u5, @intCast(i)));
    }
    return v;
}

pub fn readCodeMmioForVm(vm_id: u32, gpa: u64, width: u8) ?u32 {
    lock();
    defer unlock();
    const win = codeWindowUnlocked(vm_id);
    if (gpa < win.base or gpa >= win.base + win.size) return null;
    const offset = gpa - win.base;
    const maybe_img = if (vm_id != 0 and vm_id <= TARGET_INSTANCES) vm_code_images[vm_id - 1] else null;
    var v: u32 = 0;
    var i: u6 = 0;
    while (i < @min(width, 4)) : (i += 1) {
        const pos = offset + i;
        const b: u8 = if (maybe_img) |img|
            (if (pos < img.len) img[@intCast(pos)] else 0xFF)
        else
            codeByte(pos);
        v |= @as(u32, b) << (8 * @as(u5, @intCast(i)));
    }
    return v;
}

pub fn writeMmio(vm_id: u32, offset: u64, val: u32, width: u8) void {
    const f = flashForVm(vm_id) orelse return;
    if (offset >= FLASH_SIZE) return;
    lock();
    defer unlock();
    f.write(@intCast(offset), val, width);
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

test "pflash: width-aware access, PRI table, clear-status keeps mode, byte-lane programming" {
    const t = std.testing;
    var flash: PflashCfi = .{};
    flash.reset();

    // Dword program writes all four bytes (NOR AND semantics).
    flash.write(0x200, CMD_PROGRAM_BYTE, 1);
    flash.write(0x200, 0xA1B2_C3D4, 4);
    try t.expectEqual(STATUS_READY, flash.read8(0x200));
    flash.write(0, CMD_READ_ARRAY, 1);
    try t.expectEqual(@as(u32, 0xA1B2_C3D4), flash.read(0x200, 4));
    try t.expectEqual(@as(u32, 0xC3D4), flash.read(0x200, 2));
    try t.expectEqual(@as(u32, 0xD4), flash.read(0x200, 1));
    try t.expectEqual(@as(u32, 0xFFFF_FFFF), flash.read(0x300, 4));

    // A dword program that runs off the end flags a sequence error.
    flash.write(FLASH_SIZE - 2, CMD_PROGRAM_BYTE, 1);
    flash.write(FLASH_SIZE - 2, 0, 4);
    try t.expectEqual(STATUS_READY | STATUS_CMD_SEQ_ERR, flash.read8(0));

    // Clear Status does not leave Read Status mode.
    flash.write8(0, CMD_READ_STATUS);
    flash.write8(0, CMD_CLEAR_STATUS);
    try t.expectEqual(State.read_status, flash.state);
    try t.expectEqual(STATUS_READY, flash.read8(0));

    // CFI: extended-table pointer resolves to "PRI".
    flash.write8(0, CMD_READ_QUERY);
    const pri: usize = flash.read8(0x15);
    try t.expectEqual(@as(u8, 'P'), flash.read8(pri));
    try t.expectEqual(@as(u8, 'R'), flash.read8(pri + 1));
    try t.expectEqual(@as(u8, 'I'), flash.read8(pri + 2));
    try t.expectEqual(@as(u32, 0x0159_5251), flash.read(0x10, 4)); // 'Q' 'R' 'Y' 0x01
}

test "pflash: code window is byte/width consistent and image export/import round-trips" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 0x9090_F4F4), readCodeMmio(PFLASH_CODE_SIZE - 16, 4));
    try t.expectEqual(@as(u32, 0xF4), readCodeMmio(PFLASH_CODE_SIZE - 16, 1));
    try t.expectEqual(@as(u32, 0x9090), readCodeMmio(PFLASH_CODE_SIZE - 14, 2));
    try t.expectEqual(@as(u32, 0xFFFF_FFFF), readCodeMmio(0x1000, 4));
    try t.expectEqual(@as(u32, 0xFFFF_FFFF), readCodeMmio(PFLASH_CODE_SIZE, 4));

    resetVm(1);
    writeMmio(1, 0x40, CMD_PROGRAM_BYTE, 1);
    writeMmio(1, 0x40, 0x1234_5678, 4);
    writeMmio(1, 0, CMD_READ_ARRAY, 1);
    try t.expectEqual(@as(u32, 0x1234_5678), readMmio(1, 0x40, 4));

    var img: [FLASH_SIZE]u8 = undefined;
    try t.expect(exportImage(1, &img));
    resetVm(1);
    try t.expectEqual(@as(u32, 0xFFFF_FFFF), readMmio(1, 0x40, 4));
    try t.expect(importImage(1, &img));
    try t.expectEqual(@as(u32, 0x1234_5678), readMmio(1, 0x40, 4));
    try t.expect(!exportImage(0, &img));
    resetVm(1);
}

test "pflash: loadCodeImage validates bounds/alignment and serves top-of-4GiB ROM window" {
    const t = std.testing;
    resetVm(1);

    var empty: [0]u8 = .{};
    var unaligned: [100]u8 = @splat(0xAA);
    var rom: [2 * SECTOR_SIZE]u8 = @splat(0x90);
    rom[0] = 0x55;
    rom[1] = 0xAA;
    rom[2] = 0xDE;
    rom[3] = 0xAD;
    rom[rom.len - 4] = 0xEA;
    rom[rom.len - 3] = 0x00;
    rom[rom.len - 2] = 0xE0;
    rom[rom.len - 1] = 0xFF;

    try t.expect(!loadCodeImage(0, &rom));
    try t.expect(!loadCodeImage(1, &empty));
    try t.expect(!loadCodeImage(1, &unaligned));
    try t.expect(!hasCodeImage(1));

    try t.expect(loadCodeImage(1, &rom));
    try t.expect(hasCodeImage(1));
    const win = codeWindowForVm(1);
    try t.expectEqual(@as(u64, 0xFFFF_E000), win.base);
    try t.expectEqual(@as(u64, 8192), win.size);
    try t.expect(!isCodeAddress(1, 0xFFFF_DFFF));
    try t.expect(isCodeAddress(1, 0xFFFF_E000));
    try t.expectEqual(@as(?u32, null), readCodeMmioForVm(1, 0xFFFF_DFFF, 4));
    try t.expectEqual(@as(?u32, 0xADDE_AA55), readCodeMmioForVm(1, 0xFFFF_E000, 4));
    try t.expectEqual(@as(?u32, 0xAA55), readCodeMmioForVm(1, 0xFFFF_E000, 2));
    try t.expectEqual(@as(?u32, 0xDE), readCodeMmioForVm(1, 0xFFFF_E002, 1));
    try t.expectEqual(@as(?u32, 0xFFE0_00EA), readCodeMmioForVm(1, 0xFFFF_FFFC, 4));

    resetVm(1);
    try t.expect(!hasCodeImage(1));
    const def_win = codeWindowForVm(1);
    try t.expectEqual(PFLASH_CODE_BASE, def_win.base);
    try t.expectEqual(PFLASH_CODE_SIZE, def_win.size);
    try t.expectEqual(@as(?u32, 0x9090_F4F4), readCodeMmioForVm(1, CODE_TOP_GPA - 16, 4));
}

