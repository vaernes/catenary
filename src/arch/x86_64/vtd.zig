const std = @import("std");
const builtin = @import("builtin");
const acpi = @import("acpi.zig");
const pmm = @import("../../kernel/pmm.zig");
const limine = @import("../../kernel/limine.zig");

/// Intel VT-d (IOMMU) DRHD Driver & 4-Level Second-Level Page Table Manager.
///
/// Consumes ACPI `DMAR` / DRHD units discovered by `acpi.zig`, allocates and binds
/// a 4 KiB Root Table (`RTADDR` + `GCMD.SRTP`) to each DRHD hardware unit, and
/// provides per-device 4-level Second-Level Page Table domains (`SlDomain`) so
/// Ring-3 PCIe drivers can be restricted strictly to their allocated DMA buffers.

pub const REG_VER: usize = 0x00;
pub const REG_CAP: usize = 0x08;
pub const REG_ECAP: usize = 0x10;
pub const REG_GCMD: usize = 0x18;
pub const REG_GSTS: usize = 0x1C;
pub const REG_RTADDR: usize = 0x20;
pub const REG_CCMD: usize = 0x28;

pub const GCMD_SRTP: u32 = 1 << 30; // Set Root Table Pointer
pub const GSTS_RTPS: u32 = 1 << 30; // Root Table Pointer Status
pub const GCMD_TE: u32 = 1 << 31; // Translation Enable
pub const GSTS_TES: u32 = 1 << 31; // Translation Enable Status
pub const CCMD_ICC: u64 = 1 << 63; // Invalidate Context-Cache
pub const CCMD_CIRG_GLOBAL: u64 = 1 << 61;

pub const SL_READ: u64 = 1 << 0;
pub const SL_WRITE: u64 = 1 << 1;
pub const SL_EXEC: u64 = 1 << 2;
pub const SL_ADDR_MASK: u64 = 0x000F_FFFF_FFFF_F000;

pub const RootEntry = extern struct {
    lo: u64 = 0,
    hi: u64 = 0,

    pub fn present(ctx_table_phys: u64) RootEntry {
        return .{
            .lo = (ctx_table_phys & SL_ADDR_MASK) | 1,
            .hi = 0,
        };
    }

    pub fn isPresent(self: RootEntry) bool {
        return (self.lo & 1) != 0;
    }

    pub fn contextTablePhys(self: RootEntry) u64 {
        return self.lo & SL_ADDR_MASK;
    }
};

pub const ContextEntry = extern struct {
    lo: u64 = 0,
    hi: u64 = 0,

    /// Build a Present 48-bit (4-level AGAW = 010b) untranslated-only Context Entry.
    pub fn bindSlDomain(slpt_pml4_phys: u64, domain_id: u16) ContextEntry {
        return .{
            .lo = (slpt_pml4_phys & SL_ADDR_MASK) | 1, // P=1, T=00b (untranslated)
            .hi = (@as(u64, domain_id) << 8) | 0b010, // AW = 010b (48-bit 4-level SLPT)
        };
    }

    pub fn isPresent(self: ContextEntry) bool {
        return (self.lo & 1) != 0;
    }

    pub fn domainId(self: ContextEntry) u16 {
        return @truncate((self.hi >> 8) & 0xFFFF);
    }

    pub fn addressWidthBits(self: ContextEntry) u8 {
        return @truncate(self.hi & 0x7);
    }
};

comptime {
    if (@sizeOf(RootEntry) != 16) @compileError("VT-d RootEntry must be 16 bytes");
    if (@sizeOf(ContextEntry) != 16) @compileError("VT-d ContextEntry must be 16 bytes");
}

pub const InitReport = struct {
    present: bool = false,
    drhd_count: usize = 0,
    root_table_bound: bool = false,
    translation_ready: bool = false,
};

var g_report: InitReport = .{};
var g_root_table_phys: u64 = 0;

pub fn getReport() InitReport {
    return g_report;
}

pub const SlTranslateResult = struct {
    hpa: u64,
    writable: bool,
};

pub const SlError = error{
    UnalignedAddress,
    OutOfMemory,
};

/// 4-level Second-Level Page Table domain (`SL-PML4 -> SL-PDPT -> SL-PD -> SL-PT`).
pub const SlDomain = struct {
    domain_id: u16 = 1,
    pml4_phys: u64 = 0,

    fn allocZeroPage(hhdm_offset: u64) SlError!u64 {
        const phys = pmm.allocPage() orelse return error.OutOfMemory;
        const ptr: [*]u8 = @ptrFromInt(hhdm_offset + phys);
        @memset(ptr[0..pmm.PAGE_SIZE], 0);
        return phys;
    }

    fn tablePtr(hhdm_offset: u64, phys: u64) [*]volatile u64 {
        return @ptrFromInt(hhdm_offset + (phys & SL_ADDR_MASK));
    }

    pub fn init(domain_id: u16, hhdm_offset: u64) SlError!SlDomain {
        return .{
            .domain_id = domain_id,
            .pml4_phys = try allocZeroPage(hhdm_offset),
        };
    }

    fn ensureChild(hhdm_offset: u64, parent_phys: u64, index: usize) SlError!u64 {
        const entries = tablePtr(hhdm_offset, parent_phys);
        const cur = entries[index];
        if ((cur & SL_READ) != 0) {
            return cur & SL_ADDR_MASK;
        }
        const child = try allocZeroPage(hhdm_offset);
        entries[index] = child | SL_READ | SL_WRITE;
        return child;
    }

    pub fn mapPage(self: *const SlDomain, hhdm_offset: u64, iova: u64, hpa: u64, writable: bool) SlError!void {
        if ((iova & 0xFFF) != 0 or (hpa & 0xFFF) != 0 or self.pml4_phys == 0) {
            return error.UnalignedAddress;
        }
        const pml4_idx: usize = @intCast((iova >> 39) & 0x1FF);
        const pdpt_idx: usize = @intCast((iova >> 30) & 0x1FF);
        const pd_idx: usize = @intCast((iova >> 21) & 0x1FF);
        const pt_idx: usize = @intCast((iova >> 12) & 0x1FF);

        const pdpt_phys = try ensureChild(hhdm_offset, self.pml4_phys, pml4_idx);
        const pd_phys = try ensureChild(hhdm_offset, pdpt_phys, pdpt_idx);
        const pt_phys = try ensureChild(hhdm_offset, pd_phys, pd_idx);

        const pt = tablePtr(hhdm_offset, pt_phys);
        pt[pt_idx] = (hpa & SL_ADDR_MASK) | SL_READ | (if (writable) SL_WRITE else 0);
    }

    pub fn unmapPage(self: *const SlDomain, hhdm_offset: u64, iova: u64) bool {
        if ((iova & 0xFFF) != 0 or self.pml4_phys == 0) return false;
        const pml4_idx: usize = @intCast((iova >> 39) & 0x1FF);
        const pdpt_idx: usize = @intCast((iova >> 30) & 0x1FF);
        const pd_idx: usize = @intCast((iova >> 21) & 0x1FF);
        const pt_idx: usize = @intCast((iova >> 12) & 0x1FF);

        const pml4e = tablePtr(hhdm_offset, self.pml4_phys)[pml4_idx];
        if ((pml4e & SL_READ) == 0) return false;
        const pdpte = tablePtr(hhdm_offset, pml4e)[pdpt_idx];
        if ((pdpte & SL_READ) == 0) return false;
        const pde = tablePtr(hhdm_offset, pdpte)[pd_idx];
        if ((pde & SL_READ) == 0) return false;
        const pt = tablePtr(hhdm_offset, pde);
        if ((pt[pt_idx] & SL_READ) == 0) return false;
        pt[pt_idx] = 0;
        return true;
    }

    pub fn translate(self: *const SlDomain, hhdm_offset: u64, iova: u64) ?SlTranslateResult {
        if (self.pml4_phys == 0) return null;
        const pml4_idx: usize = @intCast((iova >> 39) & 0x1FF);
        const pdpt_idx: usize = @intCast((iova >> 30) & 0x1FF);
        const pd_idx: usize = @intCast((iova >> 21) & 0x1FF);
        const pt_idx: usize = @intCast((iova >> 12) & 0x1FF);

        const pml4e = tablePtr(hhdm_offset, self.pml4_phys)[pml4_idx];
        if ((pml4e & SL_READ) == 0) return null;
        const pdpte = tablePtr(hhdm_offset, pml4e)[pdpt_idx];
        if ((pdpte & SL_READ) == 0) return null;
        const pde = tablePtr(hhdm_offset, pdpte)[pd_idx];
        if ((pde & SL_READ) == 0) return null;
        const pte = tablePtr(hhdm_offset, pde)[pt_idx];
        if ((pte & SL_READ) == 0) return null;

        return .{
            .hpa = (pte & SL_ADDR_MASK) | (iova & 0xFFF),
            .writable = (pte & SL_WRITE) != 0,
        };
    }

    pub fn destroy(self: *SlDomain, hhdm_offset: u64) void {
        if (self.pml4_phys == 0) return;
        const pml4 = tablePtr(hhdm_offset, self.pml4_phys);
        for (0..512) |idx4| {
            const pml4e = pml4[idx4];
            if ((pml4e & SL_READ) == 0) continue;
            const pdpt = tablePtr(hhdm_offset, pml4e);
            for (0..512) |idx3| {
                const pdpte = pdpt[idx3];
                if ((pdpte & SL_READ) == 0) continue;
                const pd = tablePtr(hhdm_offset, pdpte);
                for (0..512) |idx2| {
                    const pde = pd[idx2];
                    if ((pde & SL_READ) == 0) continue;
                    pmm.freePage(pde & SL_ADDR_MASK);
                }
                pmm.freePage(pdpte & SL_ADDR_MASK);
            }
            pmm.freePage(pml4e & SL_ADDR_MASK);
        }
        pmm.freePage(self.pml4_phys);
        self.pml4_phys = 0;
    }
};

fn mmioR32(va: u64, off: usize) u32 {
    return @as(*volatile u32, @ptrFromInt(va + off)).*;
}

fn mmioW32(va: u64, off: usize, val: u32) void {
    @as(*volatile u32, @ptrFromInt(va + off)).* = val;
}

fn mmioR64(va: u64, off: usize) u64 {
    const lo: u64 = mmioR32(va, off);
    const hi: u64 = mmioR32(va, off + 4);
    return lo | (hi << 32);
}

fn mmioW64(va: u64, off: usize, val: u64) void {
    mmioW32(va, off, @truncate(val));
    mmioW32(va, off + 4, @truncate(val >> 32));
}

pub fn init(hhdm_offset: u64) InitReport {
    g_report = .{};
    const topo = acpi.getTopology();
    if (!topo.dmar_present or topo.drhd_count == 0) {
        return g_report;
    }
    g_report.present = true;
    g_report.drhd_count = topo.drhd_count;

    if (builtin.is_test or comptime builtin.cpu.arch != .x86_64) {
        return g_report;
    }

    if (g_root_table_phys == 0) {
        g_root_table_phys = pmm.allocPage() orelse return g_report;
        const root_ptr: [*]u8 = @ptrFromInt(hhdm_offset + g_root_table_phys);
        @memset(root_ptr[0..pmm.PAGE_SIZE], 0);
    }

    var all_bound = true;
    for (topo.drhd_bases[0..topo.drhd_count]) |phys| {
        if (phys == 0 or phys >= 0x1_0000_0000) {
            all_bound = false;
            continue;
        }
        const va = hhdm_offset + phys;
        mmioW64(va, REG_RTADDR, g_root_table_phys);
        const cur_gsts = mmioR32(va, REG_GSTS);
        mmioW32(va, REG_GCMD, cur_gsts | GCMD_SRTP);

        var spin: u32 = 0;
        while ((mmioR32(va, REG_GSTS) & GSTS_RTPS) == 0 and spin < 100_000) : (spin += 1) {
            asm volatile ("pause");
        }
        if ((mmioR32(va, REG_GSTS) & GSTS_RTPS) == 0) {
            all_bound = false;
            continue;
        }

        // Global context-cache invalidation
        mmioW64(va, REG_CCMD, CCMD_ICC | CCMD_CIRG_GLOBAL);
        spin = 0;
        while ((mmioR64(va, REG_CCMD) & CCMD_ICC) != 0 and spin < 100_000) : (spin += 1) {
            asm volatile ("pause");
        }
    }

    g_report.root_table_bound = all_bound;
    g_report.translation_ready = all_bound;
    return g_report;
}

test "vtd: RootEntry and ContextEntry descriptor encoding" {
    const root = RootEntry.present(0x1234_5000);
    try std.testing.expect(root.isPresent());
    try std.testing.expectEqual(@as(u64, 0x1234_5000), root.contextTablePhys());

    const ctx = ContextEntry.bindSlDomain(0xABCD_0000, 7);
    try std.testing.expect(ctx.isPresent());
    try std.testing.expectEqual(@as(u16, 7), ctx.domainId());
    try std.testing.expectEqual(@as(u8, 0b010), ctx.addressWidthBits());
}

test "vtd: SlDomain 4-level mapPage, translate permissions, unmapPage, and destroy" {
    const TestMem = struct {
        var backing: [16][4096]u8 align(4096) = undefined;
    };
    @memset(std.mem.asBytes(&TestMem.backing), 0);
    const hhdm = @intFromPtr(&TestMem.backing);

    var entry = limine.MemmapEntry{
        .base = 0,
        .length = @sizeOf(@TypeOf(TestMem.backing)),
        .kind = limine.MEMMAP_USABLE,
    };
    var entries = [_]*limine.MemmapEntry{&entry};
    var memmap = limine.MemmapResponse{
        .revision = 0,
        .entry_count = 1,
        .entries = @ptrCast(&entries),
    };
    pmm.init(&memmap, hhdm);
    const free_before = pmm.getFreePages();

    var dom = try SlDomain.init(3, hhdm);
    try dom.mapPage(hhdm, 0x0040_2000, 0x2000_F000, true);
    try dom.mapPage(hhdm, 0x0040_3000, 0x3000_8000, false);

    // Unaligned address must be rejected
    try std.testing.expectError(error.UnalignedAddress, dom.mapPage(hhdm, 0x0040_2004, 0x2000_F000, true));

    const r_rw = dom.translate(hhdm, 0x0040_2ABC) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0x2000_FABC), r_rw.hpa);
    try std.testing.expect(r_rw.writable);

    const r_ro = dom.translate(hhdm, 0x0040_3000) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0x3000_8000), r_ro.hpa);
    try std.testing.expect(!r_ro.writable);

    try std.testing.expect(dom.unmapPage(hhdm, 0x0040_2000));
    try std.testing.expectEqual(@as(?SlTranslateResult, null), dom.translate(hhdm, 0x0040_2000));
    try std.testing.expect(dom.translate(hhdm, 0x0040_3000) != null);

    dom.destroy(hhdm);
    try std.testing.expectEqual(free_before, pmm.getFreePages());
}
