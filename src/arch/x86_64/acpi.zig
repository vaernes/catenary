/// Host ACPI table parser (RSDP -> RSDT/XSDT -> MADT, HPET, MCFG, DMAR).
///
/// Parses real firmware-supplied ACPI tables via Limine's RSDP request and HHDM,
/// replacing hardcoded APIC ID guesses and bus-0 assumptions with hardware truth.
const std = @import("std");

pub const MAX_ACPI_CPUS: usize = 64;

pub const RsdpV1 = extern struct {
    signature: [8]u8,
    checksum: u8,
    oem_id: [6]u8,
    revision: u8,
    rsdt_address: u32,
};

pub const RsdpV2 = extern struct {
    v1: RsdpV1,
    length: u32,
    xsdt_address: u64,
    extended_checksum: u8,
    reserved: [3]u8,
};

pub const SdtHeader = extern struct {
    signature: [4]u8,
    length: u32,
    revision: u8,
    checksum: u8,
    oem_id: [6]u8,
    oem_table_id: [8]u8,
    oem_revision: u32,
    creator_id: u32,
    creator_revision: u32,
};

pub const MadtHeader = extern struct {
    sdt: SdtHeader,
    lapic_address: u32,
    flags: u32,
};

pub const PlatformTopology = struct {
    valid: bool = false,
    acpi_revision: u8 = 0,
    lapic_phys_base: u64 = 0xFEE0_0000,
    apic_ids: [MAX_ACPI_CPUS]u32 = @splat(0),
    cpu_count: usize = 0,
    ioapic_present: bool = false,
    ioapic_id: u8 = 0,
    ioapic_phys_base: u64 = 0,
    ioapic_gsi_base: u32 = 0,
    hpet_present: bool = false,
    hpet_phys_base: u64 = 0,
    mcfg_present: bool = false,
    ecam_phys_base: u64 = 0,
    ecam_start_bus: u8 = 0,
    ecam_end_bus: u8 = 0,
    dmar_present: bool = false,
    dmar_phys: u64 = 0,
    dmar_host_addr_width: u8 = 0,
    dmar_flags: u8 = 0,
    drhd_bases: [4]u64 = @splat(0),
    drhd_count: usize = 0,
};

var g_topology: PlatformTopology = .{};

pub fn getTopology() *const PlatformTopology {
    return &g_topology;
}

/// Compute the physical PCIe ECAM address for (bus, dev, func, off) if MCFG was parsed
/// and the ECAM window resides within Limine's 4 GiB HHDM coverage.
pub fn ecamPhysAddr(bus: u8, dev: u8, func: u8, off: u16) ?u64 {
    if (!g_topology.mcfg_present or g_topology.ecam_phys_base == 0) return null;
    if (g_topology.ecam_phys_base >= 0x1_0000_0000) return null;
    if (dev >= 32 or func >= 8 or off >= 4096) return null;
    if (bus < g_topology.ecam_start_bus or bus > g_topology.ecam_end_bus) return null;
    const bus_off = @as(u64, bus - g_topology.ecam_start_bus) << 20;
    const dev_off = @as(u64, dev) << 15;
    const func_off = @as(u64, func) << 12;
    return g_topology.ecam_phys_base + bus_off + dev_off + func_off + off;
}

pub fn validateChecksum(bytes: []const u8) bool {
    var sum: u8 = 0;
    for (bytes) |b| sum +%= b;
    return sum == 0;
}

pub fn parseMadtBytes(madt_bytes: []const u8, out: *PlatformTopology) bool {
    if (madt_bytes.len < @sizeOf(MadtHeader)) return false;
    if (!validateChecksum(madt_bytes)) return false;

    const hdr: *align(1) const MadtHeader = @ptrCast(madt_bytes.ptr);
    if (!std.mem.eql(u8, &hdr.sdt.signature, "APIC")) return false;
    if (hdr.sdt.length > madt_bytes.len or hdr.sdt.length < @sizeOf(MadtHeader)) return false;

    out.lapic_phys_base = hdr.lapic_address;
    out.cpu_count = 0;

    var off: usize = @sizeOf(MadtHeader);
    const end: usize = hdr.sdt.length;
    while (off + 2 <= end) {
        const entry_type = madt_bytes[off];
        const entry_len = madt_bytes[off + 1];
        if (entry_len < 2 or off + entry_len > end) break;

        switch (entry_type) {
            // Type 0: Processor Local APIC
            0 => {
                if (entry_len >= 8) {
                    const apic_id = madt_bytes[off + 3];
                    const flags = std.mem.readInt(u32, madt_bytes[off + 4 ..][0..4], .little);
                    // Bit 0: Enabled, Bit 1: Online Capable
                    if ((flags & 0x3) != 0 and out.cpu_count < MAX_ACPI_CPUS) {
                        out.apic_ids[out.cpu_count] = apic_id;
                        out.cpu_count += 1;
                    }
                }
            },
            // Type 1: I/O APIC
            1 => {
                if (entry_len >= 12 and !out.ioapic_present) {
                    out.ioapic_present = true;
                    out.ioapic_id = madt_bytes[off + 2];
                    out.ioapic_phys_base = std.mem.readInt(u32, madt_bytes[off + 4 ..][0..4], .little);
                    out.ioapic_gsi_base = std.mem.readInt(u32, madt_bytes[off + 8 ..][0..4], .little);
                }
            },
            // Type 5: Local APIC Address Override (64-bit)
            5 => {
                if (entry_len >= 12) {
                    out.lapic_phys_base = std.mem.readInt(u64, madt_bytes[off + 4 ..][0..8], .little);
                }
            },
            // Type 9: Processor Local x2APIC
            9 => {
                if (entry_len >= 16) {
                    const x2apic_id = std.mem.readInt(u32, madt_bytes[off + 4 ..][0..4], .little);
                    const flags = std.mem.readInt(u32, madt_bytes[off + 8 ..][0..4], .little);
                    if ((flags & 0x3) != 0 and out.cpu_count < MAX_ACPI_CPUS) {
                        out.apic_ids[out.cpu_count] = x2apic_id;
                        out.cpu_count += 1;
                    }
                }
            },
            else => {},
        }
        off += entry_len;
    }
    return true;
}

pub fn parseHpetBytes(hpet_bytes: []const u8, out: *PlatformTopology) bool {
    // ACPI HPET table is 56 bytes: 36B SDT + 4B event_timer_block_id + 12B GAS (addr at offset 44) + 4B tail
    if (hpet_bytes.len < 56) return false;
    if (!validateChecksum(hpet_bytes)) return false;
    if (!std.mem.eql(u8, hpet_bytes[0..4], "HPET")) return false;
    const addr = std.mem.readInt(u64, hpet_bytes[44..52], .little);
    if (addr == 0) return false;
    out.hpet_present = true;
    out.hpet_phys_base = addr;
    return true;
}

pub fn parseMcfgBytes(mcfg_bytes: []const u8, out: *PlatformTopology) bool {
    // MCFG: 36B SDT + 8B reserved + N * 16B allocation entries (first entry at offset 44)
    if (mcfg_bytes.len < 60) return false;
    if (!validateChecksum(mcfg_bytes)) return false;
    if (!std.mem.eql(u8, mcfg_bytes[0..4], "MCFG")) return false;
    const base_addr = std.mem.readInt(u64, mcfg_bytes[44..52], .little);
    const start_bus = mcfg_bytes[54];
    const end_bus = mcfg_bytes[55];
    if (base_addr == 0 or end_bus < start_bus) return false;
    out.mcfg_present = true;
    out.ecam_phys_base = base_addr;
    out.ecam_start_bus = start_bus;
    out.ecam_end_bus = end_bus;
    return true;
}

pub fn parseDmarBytes(dmar_bytes: []const u8, out: *PlatformTopology) bool {
    // ACPI DMAR header: 36B SDT + 1B Host Address Width + 1B Flags + 10B Reserved = 48 bytes.
    if (dmar_bytes.len < 48) return false;
    if (!validateChecksum(dmar_bytes)) return false;
    if (!std.mem.eql(u8, dmar_bytes[0..4], "DMAR")) return false;
    const tbl_len = std.mem.readInt(u32, dmar_bytes[4..8], .little);
    if (tbl_len < 48 or tbl_len > dmar_bytes.len) return false;

    out.dmar_present = true;
    out.dmar_host_addr_width = dmar_bytes[36];
    out.dmar_flags = dmar_bytes[37];
    out.drhd_count = 0;

    var off: usize = 48;
    while (off + 4 <= tbl_len) {
        const entry_type = std.mem.readInt(u16, dmar_bytes[off..][0..2], .little);
        const entry_len = std.mem.readInt(u16, dmar_bytes[off + 2 ..][0..2], .little);
        if (entry_len < 4 or off + entry_len > tbl_len) break;
        // Type 0: DRHD (DMA Remapping Hardware Unit Definition), reg base at offset +8
        if (entry_type == 0 and entry_len >= 16 and out.drhd_count < out.drhd_bases.len) {
            const reg_base = std.mem.readInt(u64, dmar_bytes[off + 8 ..][0..8], .little);
            if (reg_base != 0) {
                out.drhd_bases[out.drhd_count] = reg_base;
                out.drhd_count += 1;
            }
        }
        off += entry_len;
    }
    return true;
}

fn physToPtr(phys: u64, hhdm_offset: u64) [*]const u8 {
    return @ptrFromInt(phys + hhdm_offset);
}

fn inspectTable(table_phys: u64, hhdm_offset: u64, out: *PlatformTopology) void {
    if (table_phys == 0) return;
    const ptr = physToPtr(table_phys, hhdm_offset);
    const sdt: *align(1) const SdtHeader = @ptrCast(ptr);
    if (sdt.length < @sizeOf(SdtHeader) or sdt.length > 65536) return;
    const bytes = ptr[0..sdt.length];

    if (std.mem.eql(u8, &sdt.signature, "APIC")) {
        _ = parseMadtBytes(bytes, out);
    } else if (std.mem.eql(u8, &sdt.signature, "HPET")) {
        _ = parseHpetBytes(bytes, out);
    } else if (std.mem.eql(u8, &sdt.signature, "MCFG")) {
        _ = parseMcfgBytes(bytes, out);
    } else if (std.mem.eql(u8, &sdt.signature, "DMAR")) {
        if (parseDmarBytes(bytes, out)) {
            out.dmar_phys = table_phys;
        }
    }
}

/// Initialize host ACPI topology from Limine's RSDP pointer.
/// Note: Limine protocol revision >= 1 supplies a virtual (HHDM) address in RsdpResponse.address;
/// physical addresses below hhdm_offset are transparently offset by hhdm_offset.
pub fn init(rsdp_ptr: ?*const anyopaque, hhdm_offset: u64) bool {
    g_topology = .{};
    const raw = rsdp_ptr orelse return false;
    const raw_addr = @intFromPtr(raw);
    const rsdp_virt: [*]const u8 = if (raw_addr < hhdm_offset)
        @ptrFromInt(raw_addr + hhdm_offset)
    else
        @ptrCast(raw);

    const v1: *align(1) const RsdpV1 = @ptrCast(rsdp_virt);
    if (!std.mem.eql(u8, &v1.signature, "RSD PTR ")) return false;
    if (!validateChecksum(rsdp_virt[0..@sizeOf(RsdpV1)])) return false;

    g_topology.acpi_revision = v1.revision;

    if (v1.revision >= 2) {
        const v2: *align(1) const RsdpV2 = @ptrCast(rsdp_virt);
        if (v2.length >= @sizeOf(RsdpV2) and v2.length <= 256 and
            validateChecksum(rsdp_virt[0..v2.length]) and v2.xsdt_address != 0)
        {
            const xsdt_ptr = physToPtr(v2.xsdt_address, hhdm_offset);
            const xsdt_hdr: *align(1) const SdtHeader = @ptrCast(xsdt_ptr);
            if (std.mem.eql(u8, &xsdt_hdr.signature, "XSDT") and
                xsdt_hdr.length >= @sizeOf(SdtHeader) and xsdt_hdr.length <= 65536 and
                validateChecksum(xsdt_ptr[0..xsdt_hdr.length]))
            {
                const entry_bytes = xsdt_hdr.length - @sizeOf(SdtHeader);
                const count = entry_bytes / 8;
                var i: usize = 0;
                while (i < count) : (i += 1) {
                    const entry_off = @sizeOf(SdtHeader) + i * 8;
                    const tbl_phys = std.mem.readInt(u64, xsdt_ptr[entry_off..][0..8], .little);
                    inspectTable(tbl_phys, hhdm_offset, &g_topology);
                }
                g_topology.valid = true;
                return true;
            }
        }
    }

    if (v1.rsdt_address != 0) {
        const rsdt_ptr = physToPtr(v1.rsdt_address, hhdm_offset);
        const rsdt_hdr: *align(1) const SdtHeader = @ptrCast(rsdt_ptr);
        if (std.mem.eql(u8, &rsdt_hdr.signature, "RSDT") and
            rsdt_hdr.length >= @sizeOf(SdtHeader) and rsdt_hdr.length <= 65536 and
            validateChecksum(rsdt_ptr[0..rsdt_hdr.length]))
        {
            const entry_bytes = rsdt_hdr.length - @sizeOf(SdtHeader);
            const count = entry_bytes / 4;
            var i: usize = 0;
            while (i < count) : (i += 1) {
                const entry_off = @sizeOf(SdtHeader) + i * 4;
                const tbl_phys = std.mem.readInt(u32, rsdt_ptr[entry_off..][0..4], .little);
                inspectTable(tbl_phys, hhdm_offset, &g_topology);
            }
            g_topology.valid = true;
            return true;
        }
    }

    return false;
}

fn finalizeChecksum(buf: []u8, checksum_offset: usize) void {
    buf[checksum_offset] = 0;
    var sum: u8 = 0;
    for (buf) |b| sum +%= b;
    buf[checksum_offset] = 0 -% sum;
}

test "acpi: MADT parser extracts non-contiguous APIC IDs, IOAPIC, and rejects bad checksum" {
    var madt: [44 + 8 + 8 + 8 + 12]u8 = @splat(0);
    @memcpy(madt[0..4], "APIC");
    std.mem.writeInt(u32, madt[4..8], madt.len, .little);
    std.mem.writeInt(u32, madt[36..40], 0xFEE0_0000, .little);

    // Entry 0: LAPIC ID 0 (enabled)
    madt[44] = 0;
    madt[45] = 8;
    madt[47] = 0;
    std.mem.writeInt(u32, madt[48..52], 1, .little);

    // Entry 1: LAPIC ID 4 (enabled, non-contiguous)
    madt[52] = 0;
    madt[53] = 8;
    madt[55] = 4;
    std.mem.writeInt(u32, madt[56..60], 1, .little);

    // Entry 2: LAPIC ID 6 (disabled -> must be skipped)
    madt[60] = 0;
    madt[61] = 8;
    madt[63] = 6;
    std.mem.writeInt(u32, madt[64..68], 0, .little);

    // Entry 3: IOAPIC at 0xFEC0_0000
    madt[68] = 1;
    madt[69] = 12;
    madt[70] = 2;
    std.mem.writeInt(u32, madt[72..76], 0xFEC0_0000, .little);
    std.mem.writeInt(u32, madt[76..80], 0, .little);

    finalizeChecksum(&madt, 9);

    var topo = PlatformTopology{};
    try std.testing.expect(parseMadtBytes(&madt, &topo));
    try std.testing.expectEqual(@as(usize, 2), topo.cpu_count);
    try std.testing.expectEqual(@as(u32, 0), topo.apic_ids[0]);
    try std.testing.expectEqual(@as(u32, 4), topo.apic_ids[1]);
    try std.testing.expect(topo.ioapic_present);
    try std.testing.expectEqual(@as(u64, 0xFEC0_0000), topo.ioapic_phys_base);

    // Corrupt checksum -> must reject
    madt[9] ^= 0xFF;
    try std.testing.expect(!parseMadtBytes(&madt, &topo));
}

test "acpi: HPET and MCFG table parsers extract MMIO/ECAM bases" {
    var hpet: [56]u8 = @splat(0);
    @memcpy(hpet[0..4], "HPET");
    std.mem.writeInt(u32, hpet[4..8], hpet.len, .little);
    std.mem.writeInt(u64, hpet[44..52], 0xFED0_0000, .little);
    finalizeChecksum(&hpet, 9);

    var mcfg: [60]u8 = @splat(0);
    @memcpy(mcfg[0..4], "MCFG");
    std.mem.writeInt(u32, mcfg[4..8], mcfg.len, .little);
    std.mem.writeInt(u64, mcfg[44..52], 0xB000_0000, .little);
    mcfg[54] = 0;
    mcfg[55] = 255;
    finalizeChecksum(&mcfg, 9);

    var topo = PlatformTopology{};
    try std.testing.expect(parseHpetBytes(&hpet, &topo));
    try std.testing.expect(topo.hpet_present);
    try std.testing.expectEqual(@as(u64, 0xFED0_0000), topo.hpet_phys_base);

    try std.testing.expect(parseMcfgBytes(&mcfg, &topo));
    try std.testing.expect(topo.mcfg_present);
    try std.testing.expectEqual(@as(u64, 0xB000_0000), topo.ecam_phys_base);
    try std.testing.expectEqual(@as(u8, 255), topo.ecam_end_bus);

    g_topology = topo;
    try std.testing.expectEqual(@as(?u64, 0xB000_0000 + (2 << 20) + (3 << 15) + (1 << 12) + 0x10), ecamPhysAddr(2, 3, 1, 0x10));
    try std.testing.expectEqual(@as(?u64, null), ecamPhysAddr(0, 32, 0, 0));
    g_topology = .{};
}

test "acpi: DMAR parser extracts Intel VT-d host address width and DRHD register bases" {
    var dmar: [48 + 16]u8 = @splat(0);
    @memcpy(dmar[0..4], "DMAR");
    std.mem.writeInt(u32, dmar[4..8], dmar.len, .little);
    dmar[36] = 38; // 39-bit host address width (N+1)
    dmar[37] = 1; // INTR_REMAP
    // DRHD entry (type=0, len=16, register base = 0xFED9_0000)
    std.mem.writeInt(u16, dmar[48..50], 0, .little);
    std.mem.writeInt(u16, dmar[50..52], 16, .little);
    std.mem.writeInt(u64, dmar[56..64], 0xFED9_0000, .little);
    finalizeChecksum(&dmar, 9);

    var topo = PlatformTopology{};
    try std.testing.expect(parseDmarBytes(&dmar, &topo));
    try std.testing.expect(topo.dmar_present);
    try std.testing.expectEqual(@as(u8, 38), topo.dmar_host_addr_width);
    try std.testing.expectEqual(@as(usize, 1), topo.drhd_count);
    try std.testing.expectEqual(@as(u64, 0xFED9_0000), topo.drhd_bases[0]);
}
