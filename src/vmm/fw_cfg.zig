const std = @import("std");
const microvm_registry = @import("microvm_registry.zig");
const ramfb = @import("ramfb.zig");
const pc_platform = @import("pc_platform.zig");

pub const FW_CFG_PORT_SEL: u16 = 0x510;
pub const FW_CFG_PORT_DATA: u16 = 0x511;
pub const FW_CFG_PORT_DMA_HI: u16 = 0x514;
pub const FW_CFG_PORT_DMA_LO: u16 = 0x518;

pub const FW_CFG_SIGNATURE: u16 = 0x0000;
pub const FW_CFG_ID: u16 = 0x0001;
pub const FW_CFG_FILE_DIR: u16 = 0x0019;
pub const FW_CFG_RAMFB_SEL: u16 = 0x0020;
pub const FW_CFG_ACPI_RSDP_SEL: u16 = 0x0021;
pub const FW_CFG_ACPI_TABLES_SEL: u16 = 0x0022;

pub const FW_CFG_DMA_CTL_ERROR: u32 = 1 << 0;
pub const FW_CFG_DMA_CTL_READ: u32 = 1 << 1;
pub const FW_CFG_DMA_CTL_SKIP: u32 = 1 << 2;
pub const FW_CFG_DMA_CTL_SELECT: u32 = 1 << 3;
pub const FW_CFG_DMA_CTL_WRITE: u32 = 1 << 4;

pub const FWCfgDmaAccess = struct {
    control: u32,
    length: u32,
    address: u64,
};

pub const TARGET_INSTANCES: usize = microvm_registry.TARGET_INSTANCES;
pub const ACPI_RSDP_LEN: usize = 36;
pub const ACPI_TABLES_LEN: usize = 256;
pub const FILE_DIR_LEN: usize = 4 + 3 * 64;

fn acpiChecksumByte(bytes: []const u8) u8 {
    var sum: u8 = 0;
    for (bytes) |b| sum +%= b;
    return 0 -% sum;
}

fn buildAcpiRsdp() [ACPI_RSDP_LEN]u8 {
    var rsdp: [ACPI_RSDP_LEN]u8 = @splat(0);
    @memcpy(rsdp[0..8], "RSD PTR ");
    @memcpy(rsdp[9..15], "CTNRY ");
    rsdp[15] = 2; // ACPI 2.0+
    std.mem.writeInt(u32, rsdp[20..24], ACPI_RSDP_LEN, .little);
    std.mem.writeInt(u64, rsdp[24..32], 0x0010_0000, .little);
    rsdp[8] = acpiChecksumByte(rsdp[0..20]);
    rsdp[32] = acpiChecksumByte(rsdp[0..ACPI_RSDP_LEN]);
    return rsdp;
}

fn writeAcpiHeader(buf: []u8, sig: *const [4]u8, len: u32, rev: u8) void {
    @memcpy(buf[0..4], sig);
    std.mem.writeInt(u32, buf[4..8], len, .little);
    buf[8] = rev;
    @memcpy(buf[10..16], "CTNRY ");
    @memcpy(buf[16..24], "CATENARY");
    std.mem.writeInt(u32, buf[24..28], 1, .little);
    @memcpy(buf[28..32], "CTRY");
    std.mem.writeInt(u32, buf[32..36], 1, .little);
    buf[9] = acpiChecksumByte(buf[0..len]);
}

fn buildAcpiTables() [ACPI_TABLES_LEN]u8 {
    var tbl: [ACPI_TABLES_LEN]u8 = @splat(0);
    const madt_off: usize = 64;
    const mcfg_off: usize = 192;
    const xsdt_gpa: u64 = 0x0010_0000;

    // XSDT (52 bytes) at offset 0 pointing to MADT & MCFG.
    std.mem.writeInt(u64, tbl[36..44], xsdt_gpa + madt_off, .little);
    std.mem.writeInt(u64, tbl[44..52], xsdt_gpa + mcfg_off, .little);
    writeAcpiHeader(tbl[0..], "XSDT", 52, 1);

    // MADT (64 bytes) at offset 64: LAPIC 0xFEE00000 + Local APIC #0 + IOAPIC 0xFEC00000.
    std.mem.writeInt(u32, tbl[madt_off + 36 ..][0..4], 0xFEE0_0000, .little);
    std.mem.writeInt(u32, tbl[madt_off + 40 ..][0..4], 1, .little);
    // Processor Local APIC (type=0, len=8)
    tbl[madt_off + 44] = 0;
    tbl[madt_off + 45] = 8;
    std.mem.writeInt(u32, tbl[madt_off + 48 ..][0..4], 1, .little); // Enabled
    // IOAPIC (type=1, len=12)
    tbl[madt_off + 52] = 1;
    tbl[madt_off + 53] = 12;
    std.mem.writeInt(u32, tbl[madt_off + 56 ..][0..4], 0xFEC0_0000, .little);
    writeAcpiHeader(tbl[madt_off..], "APIC", 64, 3);

    // MCFG (60 bytes) at offset 192 pointing to PCIE_ECAM_BASE.
    std.mem.writeInt(u64, tbl[mcfg_off + 44 ..][0..8], pc_platform.PCIE_ECAM_BASE, .little);
    writeAcpiHeader(tbl[mcfg_off..], "MCFG", 60, 1);

    return tbl;
}

fn writeDirEntry(entry: []u8, size: u32, select: u16, name: []const u8) void {
    std.mem.writeInt(u32, entry[0..4], size, .big);
    std.mem.writeInt(u16, entry[4..6], select, .big);
    @memcpy(entry[8 .. 8 + name.len], name);
}

fn buildFileDir() [FILE_DIR_LEN]u8 {
    var dir: [FILE_DIR_LEN]u8 = @splat(0);
    std.mem.writeInt(u32, dir[0..4], 3, .big);
    writeDirEntry(dir[4..68], @intCast(ramfb.RAMFB_CFG_LEN), FW_CFG_RAMFB_SEL, "etc/ramfb");
    writeDirEntry(dir[68..132], ACPI_RSDP_LEN, FW_CFG_ACPI_RSDP_SEL, "etc/acpi/rsdp");
    writeDirEntry(dir[132..196], ACPI_TABLES_LEN, FW_CFG_ACPI_TABLES_SEL, "etc/acpi/tables");
    return dir;
}

const RAMFB_FILE_DIR: [FILE_DIR_LEN]u8 = buildFileDir();
const GUEST_ACPI_RSDP: [ACPI_RSDP_LEN]u8 = buildAcpiRsdp();
const GUEST_ACPI_TABLES: [ACPI_TABLES_LEN]u8 = buildAcpiTables();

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

    fn readByteAt(self: *const FwCfgState, idx: usize) u8 {
        return switch (self.selector) {
            FW_CFG_SIGNATURE => blk: {
                const sig = "QEMU";
                break :blk if (idx < sig.len) sig[idx] else 0;
            },
            FW_CFG_ID => blk: {
                const id_bytes = [_]u8{ 0x03, 0x00, 0x00, 0x00 };
                break :blk if (idx < id_bytes.len) id_bytes[idx] else 0;
            },
            FW_CFG_FILE_DIR => if (idx < RAMFB_FILE_DIR.len) RAMFB_FILE_DIR[idx] else 0,
            FW_CFG_RAMFB_SEL => if (idx < self.ramfb_raw.len) self.ramfb_raw[idx] else 0,
            FW_CFG_ACPI_RSDP_SEL => if (idx < GUEST_ACPI_RSDP.len) GUEST_ACPI_RSDP[idx] else 0,
            FW_CFG_ACPI_TABLES_SEL => if (idx < GUEST_ACPI_TABLES.len) GUEST_ACPI_TABLES[idx] else 0,
            else => 0,
        };
    }

    pub fn ioRead8(self: *FwCfgState) u8 {
        const idx = self.offset;
        self.offset +%= 1;
        return self.readByteAt(idx);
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

    pub fn executeDma(self: *FwCfgState, desc_bytes: *const [16]u8, guest_buf: []u8, guest_ram_size: u64) bool {
        const control = std.mem.readInt(u32, desc_bytes[0..4], .big);
        const length = std.mem.readInt(u32, desc_bytes[4..8], .big);
        const address = std.mem.readInt(u64, desc_bytes[8..16], .big);

        if ((control & FW_CFG_DMA_CTL_SELECT) != 0) {
            self.selector = @truncate(control >> 16);
            self.offset = 0;
        }
        const xfer_len: usize = @intCast(length);
        if (xfer_len > guest_buf.len) return false;
        if (address > guest_ram_size or length > guest_ram_size - address) return false;

        if ((control & FW_CFG_DMA_CTL_SKIP) != 0) {
            self.offset +%= xfer_len;
            return true;
        }
        if ((control & FW_CFG_DMA_CTL_READ) != 0) {
            for (0..xfer_len) |i| {
                guest_buf[i] = self.readByteAt(self.offset);
                self.offset +%= 1;
            }
            return true;
        }
        if ((control & FW_CFG_DMA_CTL_WRITE) != 0) {
            if (self.selector == FW_CFG_RAMFB_SEL) {
                return self.submitRamfbDma(guest_buf[0..xfer_len], guest_ram_size);
            }
            return false;
        }
        return false;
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

    ioWrite(1, FW_CFG_PORT_SEL, 2, FW_CFG_SIGNATURE, guest_ram);
    var sig: [4]u8 = undefined;
    for (0..4) |i| sig[i] = @truncate(ioRead(1, FW_CFG_PORT_DATA));
    try t.expectEqualSlices(u8, "QEMU", &sig);

    ioWrite(1, FW_CFG_PORT_SEL, 2, FW_CFG_FILE_DIR, guest_ram);
    var dir_buf: [FILE_DIR_LEN]u8 = undefined;
    for (0..FILE_DIR_LEN) |i| dir_buf[i] = @truncate(ioRead(1, FW_CFG_PORT_DATA));
    try t.expectEqual(@as(u32, 3), std.mem.readInt(u32, dir_buf[0..4], .big));
    try t.expectEqual(@as(u16, FW_CFG_RAMFB_SEL), std.mem.readInt(u16, dir_buf[8..10], .big));
    try t.expectEqualSlices(u8, "etc/ramfb", dir_buf[12 .. 12 + 9]);
    try t.expectEqualSlices(u8, "etc/acpi/rsdp", dir_buf[76 .. 76 + 13]);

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

    std.mem.writeInt(u64, raw[0..8], guest_ram - 1024, .big);
    ioWrite(1, FW_CFG_PORT_SEL, 2, FW_CFG_RAMFB_SEL, guest_ram);
    for (raw) |b| ioWrite(1, FW_CFG_PORT_DATA, 1, b, guest_ram);
    try t.expectEqual(@as(?ramfb.RamfbCfg, null), getRamfb(1));
}

test "fw_cfg: DMA engine reads checksummed ACPI RSDP and writes etc/ramfb" {
    const t = std.testing;
    const guest_ram: u64 = 64 * 1024 * 1024;
    var st = FwCfgState{};

    var desc: [16]u8 = @splat(0);
    var rsdp_buf: [ACPI_RSDP_LEN]u8 = @splat(0);
    std.mem.writeInt(u32, desc[0..4], (@as(u32, FW_CFG_ACPI_RSDP_SEL) << 16) | FW_CFG_DMA_CTL_SELECT | FW_CFG_DMA_CTL_READ, .big);
    std.mem.writeInt(u32, desc[4..8], ACPI_RSDP_LEN, .big);
    std.mem.writeInt(u64, desc[8..16], 0x1000, .big);
    try t.expect(st.executeDma(&desc, &rsdp_buf, guest_ram));
    try t.expectEqualSlices(u8, "RSD PTR ", rsdp_buf[0..8]);
    var sum: u8 = 0;
    for (rsdp_buf[0..20]) |b| sum +%= b;
    try t.expectEqual(@as(u8, 0), sum);

    var ramfb_buf: [ramfb.RAMFB_CFG_LEN]u8 = undefined;
    std.mem.writeInt(u64, ramfb_buf[0..8], 0x0200_0000, .big);
    std.mem.writeInt(u32, ramfb_buf[8..12], ramfb.DRM_FORMAT_XRGB8888, .big);
    std.mem.writeInt(u32, ramfb_buf[12..16], 0, .big);
    std.mem.writeInt(u32, ramfb_buf[16..20], 800, .big);
    std.mem.writeInt(u32, ramfb_buf[20..24], 600, .big);
    std.mem.writeInt(u32, ramfb_buf[24..28], 800 * 4, .big);

    std.mem.writeInt(u32, desc[0..4], (@as(u32, FW_CFG_RAMFB_SEL) << 16) | FW_CFG_DMA_CTL_SELECT | FW_CFG_DMA_CTL_WRITE, .big);
    std.mem.writeInt(u32, desc[4..8], ramfb.RAMFB_CFG_LEN, .big);
    std.mem.writeInt(u64, desc[8..16], 0x2000, .big);
    try t.expect(st.executeDma(&desc, &ramfb_buf, guest_ram));
    try t.expectEqual(@as(u32, 800), st.ramfb_cfg.?.width);
}
