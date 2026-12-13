const std = @import("std");
const microvm_registry = @import("microvm_registry.zig");
const ramfb = @import("ramfb.zig");

pub const FW_CFG_PORT_SEL: u16 = 0x510;
pub const FW_CFG_PORT_DATA: u16 = 0x511;
pub const FW_CFG_PORT_DMA_HI: u16 = 0x514;
pub const FW_CFG_PORT_DMA_LO: u16 = 0x518;

pub const FW_CFG_SIGNATURE: u16 = 0x0000;
pub const FW_CFG_ID: u16 = 0x0001;
pub const FW_CFG_FILE_DIR: u16 = 0x0019;
pub const FW_CFG_RAMFB_SEL: u16 = 0x0020;

pub const TARGET_INSTANCES: usize = microvm_registry.TARGET_INSTANCES;
pub const FILE_DIR_LEN: usize = 4 + 64;

fn buildFileDir() [FILE_DIR_LEN]u8 {
    var dir: [FILE_DIR_LEN]u8 = @splat(0);
    std.mem.writeInt(u32, dir[0..4], 1, .big); // 1 file
    std.mem.writeInt(u32, dir[4..8], @intCast(ramfb.RAMFB_CFG_LEN), .big);
    std.mem.writeInt(u16, dir[8..10], FW_CFG_RAMFB_SEL, .big);
    // reserved dir[10..12] = 0
    const name = "etc/ramfb";
    @memcpy(dir[12 .. 12 + name.len], name);
    return dir;
}

const RAMFB_FILE_DIR: [FILE_DIR_LEN]u8 = buildFileDir();

pub const FwCfgState = struct {
    selector: u16 = 0,
    offset: usize = 0,
    dma_addr_hi: u32 = 0,
    dma_addr_lo: u32 = 0,
    ramfb_raw: [ramfb.RAMFB_CFG_LEN]u8 = @splat(0),
    ramfb_write_pos: usize = 0,
    ramfb_cfg: ?ramfb.RamfbCfg = null,

    pub fn reset(self: *FwCfgState) void {
        self.* = .{};
    }

    pub fn ioWrite(self: *FwCfgState, port: u16, size: u8, val: u32, guest_ram_size: u64) void {
        switch (port) {
            FW_CFG_PORT_SEL => {
                _ = size;
                self.selector = @truncate(val);
                self.offset = 0;
                if (self.selector == FW_CFG_RAMFB_SEL) {
                    self.ramfb_write_pos = 0;
                }
            },
            FW_CFG_PORT_DATA => {
                if (self.selector == FW_CFG_RAMFB_SEL and self.ramfb_write_pos < ramfb.RAMFB_CFG_LEN) {
                    self.ramfb_raw[self.ramfb_write_pos] = @truncate(val);
                    self.ramfb_write_pos += 1;
                    if (self.ramfb_write_pos == ramfb.RAMFB_CFG_LEN) {
                        _ = self.submitRamfbDma(&self.ramfb_raw, guest_ram_size);
                    }
                }
            },
            FW_CFG_PORT_DMA_HI => self.dma_addr_hi = val,
            FW_CFG_PORT_DMA_LO => self.dma_addr_lo = val,
            else => {},
        }
    }

    pub fn ioRead8(self: *FwCfgState) u8 {
        const idx = self.offset;
        self.offset +%= 1;
        return switch (self.selector) {
            FW_CFG_SIGNATURE => blk: {
                const sig = "QEMU";
                break :blk if (idx < sig.len) sig[idx] else 0;
            },
            FW_CFG_ID => blk: {
                // Bit 0: traditional interface, Bit 1: DMA interface.
                const id_bytes = [_]u8{ 0x03, 0x00, 0x00, 0x00 };
                break :blk if (idx < id_bytes.len) id_bytes[idx] else 0;
            },
            FW_CFG_FILE_DIR => if (idx < RAMFB_FILE_DIR.len) RAMFB_FILE_DIR[idx] else 0,
            FW_CFG_RAMFB_SEL => if (idx < self.ramfb_raw.len) self.ramfb_raw[idx] else 0,
            else => 0,
        };
    }

    pub fn submitRamfbDma(self: *FwCfgState, raw: []const u8, guest_ram_size: u64) bool {
        if (raw.len < ramfb.RAMFB_CFG_LEN) return false;
        if (raw.ptr != @as([*]const u8, &self.ramfb_raw)) {
            @memcpy(&self.ramfb_raw, raw[0..ramfb.RAMFB_CFG_LEN]);
        }
        if (ramfb.parseAndValidate(raw, guest_ram_size)) |cfg| {
            self.ramfb_cfg = cfg;
            return true;
        } else |_| {
            self.ramfb_cfg = null;
            return false;
        }
    }
};

var vm_fw_cfgs: [TARGET_INSTANCES]FwCfgState = @splat(.{});

fn stateForVm(vm_id: u32) ?*FwCfgState {
    if (vm_id == 0 or vm_id > TARGET_INSTANCES) return null;
    return &vm_fw_cfgs[vm_id - 1];
}

pub fn resetVm(vm_id: u32) void {
    const st = stateForVm(vm_id) orelse return;
    st.reset();
}

pub fn ioRead(vm_id: u32, port: u16) u32 {
    const st = stateForVm(vm_id) orelse return 0;
    return switch (port) {
        FW_CFG_PORT_DATA => st.ioRead8(),
        FW_CFG_PORT_DMA_HI => st.dma_addr_hi,
        FW_CFG_PORT_DMA_LO => st.dma_addr_lo,
        else => 0,
    };
}

pub fn ioWrite(vm_id: u32, port: u16, size: u8, val: u32, guest_ram_size: u64) void {
    const st = stateForVm(vm_id) orelse return;
    st.ioWrite(port, size, val, guest_ram_size);
}

pub fn getRamfb(vm_id: u32) ?ramfb.RamfbCfg {
    const st = stateForVm(vm_id) orelse return null;
    return st.ramfb_cfg;
}

test "fw_cfg: exposes QEMU signature, etc/ramfb directory entry, and validates submitted ramfb config" {
    const t = std.testing;
    resetVm(1);
    const guest_ram: u64 = 64 * 1024 * 1024;

    // 1. Signature = "QEMU".
    ioWrite(1, FW_CFG_PORT_SEL, 2, FW_CFG_SIGNATURE, guest_ram);
    var sig: [4]u8 = undefined;
    for (0..4) |i| sig[i] = @truncate(ioRead(1, FW_CFG_PORT_DATA));
    try t.expectEqualSlices(u8, "QEMU", &sig);

    // 2. Directory lists 1 entry: "etc/ramfb" at selector FW_CFG_RAMFB_SEL.
    ioWrite(1, FW_CFG_PORT_SEL, 2, FW_CFG_FILE_DIR, guest_ram);
    var dir_buf: [FILE_DIR_LEN]u8 = undefined;
    for (0..FILE_DIR_LEN) |i| dir_buf[i] = @truncate(ioRead(1, FW_CFG_PORT_DATA));
    try t.expectEqual(@as(u32, 1), std.mem.readInt(u32, dir_buf[0..4], .big));
    try t.expectEqual(@as(u16, FW_CFG_RAMFB_SEL), std.mem.readInt(u16, dir_buf[8..10], .big));
    try t.expectEqualSlices(u8, "etc/ramfb", dir_buf[12 .. 12 + 9]);

    // 3. Submit valid 1024x768 XR24 ramfb config over selector FW_CFG_RAMFB_SEL.
    var raw: [ramfb.RAMFB_CFG_LEN]u8 = undefined;
    std.mem.writeInt(u64, raw[0..8], 0x0100_0000, .big);
    std.mem.writeInt(u32, raw[8..12], ramfb.DRM_FORMAT_XRGB8888, .big);
    std.mem.writeInt(u32, raw[12..16], 0, .big);
    std.mem.writeInt(u32, raw[16..20], 1024, .big);
    std.mem.writeInt(u32, raw[20..24], 768, .big);
    std.mem.writeInt(u32, raw[24..28], 1024 * 4, .big);

    ioWrite(1, FW_CFG_PORT_SEL, 2, FW_CFG_RAMFB_SEL, guest_ram);
    for (raw) |b| ioWrite(1, FW_CFG_PORT_DATA, 1, b, guest_ram);
    const cfg = getRamfb(1).?;
    try t.expectEqual(@as(u32, 1024), cfg.width);
    try t.expectEqual(@as(u32, 768), cfg.height);

    // 4. Reject invalid ramfb config (out-of-RAM framebuffer).
    std.mem.writeInt(u64, raw[0..8], guest_ram - 1024, .big);
    ioWrite(1, FW_CFG_PORT_SEL, 2, FW_CFG_RAMFB_SEL, guest_ram);
    for (raw) |b| ioWrite(1, FW_CFG_PORT_DATA, 1, b, guest_ram);
    try t.expectEqual(@as(?ramfb.RamfbCfg, null), getRamfb(1));
}
