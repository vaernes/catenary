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

pub const GCMD_WBF: u32 = 1 << 27; // Write Buffer Flush
pub const GSTS_WBFS: u32 = 1 << 27; // Write Buffer Flush Status
pub const GCMD_SRTP: u32 = 1 << 30; // Set Root Table Pointer
pub const GSTS_RTPS: u32 = 1 << 30; // Root Table Pointer Status
pub const GCMD_TE: u32 = 1 << 31; // Translation Enable
pub const GSTS_TES: u32 = 1 << 31; // Translation Enable Status
/// Intel VT-d spec: never write back one-shot status bits from GSTS into GCMD.
pub const GSTS_PRESERVE_MASK: u32 = 0x96FF_FFFF;
pub const CCMD_ICC: u64 = 1 << 63; // Invalidate Context-Cache
pub const CCMD_CIRG_GLOBAL: u64 = 1 << 61;
pub const IOTLB_IVT: u64 = 1 << 63; // Invalidate IOTLB
pub const IOTLB_IIRG_GLOBAL: u64 = 1 << 60;
pub const IOTLB_DR: u64 = 1 << 49; // Drain Reads
pub const IOTLB_DW: u64 = 1 << 48; // Drain Writes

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
    translation_enabled: bool = false,
};

const MAX_VTD_DOMAINS: usize = 16;
const MAX_DOMAIN_BDFS: usize = 8;

const ServiceDomain = struct {
    in_use: bool = false,
    sid: u32 = 0,
    domain_id: u16 = 0,
    domain: SlDomain = .{},
    bdfs: [MAX_DOMAIN_BDFS]u32 = @splat(0),
    bdf_count: usize = 0,
};

var vtd_lock: bool = false;
var g_report: InitReport = .{};
var g_hhdm_offset: u64 = 0;
var g_root_table_phys: u64 = 0;
var g_ctx_tables: [256]u64 = @splat(0);
var g_drhd_bases: [4]u64 = @splat(0);
var g_drhd_iotlb_off: [4]usize = @splat(0);
var g_drhd_rwbf: [4]bool = @splat(false);
var g_drhd_count: usize = 0;
var g_domains: [MAX_VTD_DOMAINS]ServiceDomain = @splat(.{});
var g_next_domain_id: u16 = 1;

fn lockVtd() u64 {
    var flags: u64 = 0;
    if (comptime builtin.cpu.arch == .x86_64 and !builtin.is_test) {
        asm volatile (
            \\pushfq
            \\popq %[flags]
            \\cli
            : [flags] "=r" (flags),
        );
    }
    while (@atomicRmw(bool, &vtd_lock, .Xchg, true, .seq_cst)) {
        if (comptime builtin.cpu.arch == .x86_64) {
            asm volatile ("pause");
        }
    }
    return flags;
}

fn unlockVtd(flags: u64) void {
    @atomicStore(bool, &vtd_lock, false, .seq_cst);
    if (comptime builtin.cpu.arch == .x86_64 and !builtin.is_test) {
        asm volatile (
            \\pushq %[flags]
            \\popfq
            :
            : [flags] "r" (flags),
        );
    }
}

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

fn flushDrhdCachesLocked() void {
    if (builtin.is_test or comptime builtin.cpu.arch != .x86_64) return;
    if (g_hhdm_offset == 0) return;
    for (0..g_drhd_count) |i| {
        const phys = g_drhd_bases[i];
        if (phys == 0 or phys >= 0x1_0000_0000) continue;
        const va = g_hhdm_offset + phys;
        if (g_drhd_rwbf[i]) {
            const gcmd = (mmioR32(va, REG_GSTS) & GSTS_PRESERVE_MASK) | GCMD_WBF;
            mmioW32(va, REG_GCMD, gcmd);
            var spin: u32 = 0;
            while ((mmioR32(va, REG_GSTS) & GSTS_WBFS) != 0 and spin < 100_000) : (spin += 1) {
                asm volatile ("pause");
            }
        }
        mmioW64(va, REG_CCMD, CCMD_ICC | CCMD_CIRG_GLOBAL);
        var spin: u32 = 0;
        while ((mmioR64(va, REG_CCMD) & CCMD_ICC) != 0 and spin < 100_000) : (spin += 1) {
            asm volatile ("pause");
        }
        if (g_drhd_iotlb_off[i] != 0) {
            mmioW64(va, g_drhd_iotlb_off[i], IOTLB_IVT | IOTLB_IIRG_GLOBAL | IOTLB_DR | IOTLB_DW);
            spin = 0;
            while ((mmioR64(va, g_drhd_iotlb_off[i]) & IOTLB_IVT) != 0 and spin < 100_000) : (spin += 1) {
                asm volatile ("pause");
            }
        }
    }
}

fn findOrAllocDomainLocked(sid: u32) ?*ServiceDomain {
    for (&g_domains) |*d| {
        if (d.in_use and d.sid == sid) return d;
    }
    for (&g_domains) |*d| {
        if (!d.in_use) {
            const dom_id = g_next_domain_id;
            g_next_domain_id +%= 1;
            if (g_next_domain_id == 0) g_next_domain_id = 1;
            const sl = SlDomain.init(dom_id, g_hhdm_offset) catch return null;
            d.* = .{
                .in_use = true,
                .sid = sid,
                .domain_id = dom_id,
                .domain = sl,
                .bdfs = @splat(0),
                .bdf_count = 0,
            };
            return d;
        }
    }
    return null;
}

fn findDomainLocked(sid: u32) ?*ServiceDomain {
    for (&g_domains) |*d| {
        if (d.in_use and d.sid == sid) return d;
    }
    return null;
}

fn ensureContextTableLocked(bus: u8) ?u64 {
    if (g_root_table_phys == 0 or g_hhdm_offset == 0) return null;
    if (g_ctx_tables[bus] != 0) return g_ctx_tables[bus];
    const ctx_phys = pmm.allocPage() orelse return null;
    const ctx_ptr: [*]u8 = @ptrFromInt(g_hhdm_offset + ctx_phys);
    @memset(ctx_ptr[0..pmm.PAGE_SIZE], 0);
    const root_entries: [*]volatile RootEntry = @ptrFromInt(g_hhdm_offset + g_root_table_phys);
    root_entries[bus] = RootEntry.present(ctx_phys);
    g_ctx_tables[bus] = ctx_phys;
    return ctx_phys;
}

/// Bind a claimed PCI BDF to `sid`'s isolated VT-d SLPT domain and map any
/// already-allocated DMA pages identity-mapped (IOVA == HPA).
/// Returns true cleanly on hosts without VT-d hardware.
pub fn attachServiceDevice(sid: u32, bdf: u32, existing_dma_pages: []const u64) bool {
    if (!g_report.present or !g_report.root_table_bound) return true;
    const flags = lockVtd();
    defer unlockVtd(flags);

    const dom = findOrAllocDomainLocked(sid) orelse return false;
    const bus: u8 = @truncate(bdf >> 8);
    const devfn: usize = @intCast(bdf & 0xFF);
    const ctx_phys = ensureContextTableLocked(bus) orelse return false;

    for (existing_dma_pages) |p| {
        if (p == 0) continue;
        dom.domain.mapPage(g_hhdm_offset, p & SL_ADDR_MASK, p & SL_ADDR_MASK, true) catch return false;
    }

    const ctx_entries: [*]volatile ContextEntry = @ptrFromInt(g_hhdm_offset + ctx_phys);
    ctx_entries[devfn] = ContextEntry.bindSlDomain(dom.domain.pml4_phys, dom.domain_id);

    var recorded = false;
    for (dom.bdfs[0..dom.bdf_count]) |b| {
        if (b == bdf) {
            recorded = true;
            break;
        }
    }
    if (!recorded and dom.bdf_count < MAX_DOMAIN_BDFS) {
        dom.bdfs[dom.bdf_count] = bdf;
        dom.bdf_count += 1;
    }

    flushDrhdCachesLocked();
    return true;
}

/// Map a newly allocated physical DMA frame into `sid`'s VT-d domain (IOVA == HPA).
pub fn mapServiceDmaPage(sid: u32, phys_page: u64, writable: bool) bool {
    if (!g_report.present or !g_report.root_table_bound) return true;
    const flags = lockVtd();
    defer unlockVtd(flags);
    const dom = findDomainLocked(sid) orelse return true;
    dom.domain.mapPage(g_hhdm_offset, phys_page & SL_ADDR_MASK, phys_page & SL_ADDR_MASK, writable) catch return false;
    flushDrhdCachesLocked();
    return true;
}

/// Unmap a DMA frame from `sid`'s VT-d domain and invalidate IOTLB before freeing.
pub fn unmapServiceDmaPage(sid: u32, phys_page: u64) void {
    if (!g_report.present or !g_report.root_table_bound) return;
    const flags = lockVtd();
    defer unlockVtd(flags);
    const dom = findDomainLocked(sid) orelse return;
    if (dom.domain.unmapPage(g_hhdm_offset, phys_page & SL_ADDR_MASK)) {
        flushDrhdCachesLocked();
    }
}

/// Clear all VT-d context entries belonging to `sid`, flush IOMMU caches, and
/// destroy its SLPT domain.
pub fn detachService(sid: u32) void {
    if (!g_report.present or !g_report.root_table_bound) return;
    const flags = lockVtd();
    defer unlockVtd(flags);
    const dom = findDomainLocked(sid) orelse return;
    for (dom.bdfs[0..dom.bdf_count]) |bdf| {
        const bus: u8 = @truncate(bdf >> 8);
        const devfn: usize = @intCast(bdf & 0xFF);
        const ctx_phys = g_ctx_tables[bus];
        if (ctx_phys != 0) {
            const ctx_entries: [*]volatile ContextEntry = @ptrFromInt(g_hhdm_offset + ctx_phys);
            ctx_entries[devfn] = .{};
        }
    }
    flushDrhdCachesLocked();
    dom.domain.destroy(g_hhdm_offset);
    dom.* = .{};
}

/// Initialize software VT-d tables against a backing buffer for host unit tests.
pub fn initForTest(hhdm_offset: u64) bool {
    const flags = lockVtd();
    defer unlockVtd(flags);
    g_hhdm_offset = hhdm_offset;
    g_root_table_phys = pmm.allocPage() orelse return false;
    const root_ptr: [*]u8 = @ptrFromInt(hhdm_offset + g_root_table_phys);
    @memset(root_ptr[0..pmm.PAGE_SIZE], 0);
    g_ctx_tables = @splat(0);
    g_drhd_count = 0;
    g_domains = @splat(.{});
    g_next_domain_id = 1;
    g_report = .{
        .present = true,
        .drhd_count = 1,
        .root_table_bound = true,
        .translation_ready = true,
        .translation_enabled = false,
    };
    return true;
}

pub fn resetForTest() void {
    const flags = lockVtd();
    defer unlockVtd(flags);
    for (0..256) |b| {
        if (g_ctx_tables[b] != 0) {
            pmm.freePage(g_ctx_tables[b]);
            g_ctx_tables[b] = 0;
        }
    }
    if (g_root_table_phys != 0) {
        pmm.freePage(g_root_table_phys);
        g_root_table_phys = 0;
    }
    g_domains = @splat(.{});
    g_report = .{};
    g_hhdm_offset = 0;
}

pub fn init(hhdm_offset: u64) InitReport {
    g_report = .{};
    g_hhdm_offset = hhdm_offset;
    g_drhd_count = 0;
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
    var all_enabled = true;
    for (topo.drhd_bases[0..topo.drhd_count]) |phys| {
        if (phys == 0 or phys >= 0x1_0000_0000) {
            all_bound = false;
            all_enabled = false;
            continue;
        }
        const va = hhdm_offset + phys;
        const cap = mmioR64(va, REG_CAP);
        const ecap = mmioR64(va, REG_ECAP);
        const sagaw_48bit = (cap & (1 << 10)) != 0; // 4-level 48-bit SLPT
        const rwbf = (cap & (1 << 4)) != 0;
        const iro: usize = @intCast(((ecap >> 8) & 0x3FF) * 16);
        const iotlb_off: usize = iro + 8;

        if (g_drhd_count < g_drhd_bases.len) {
            g_drhd_bases[g_drhd_count] = phys;
            g_drhd_iotlb_off[g_drhd_count] = iotlb_off;
            g_drhd_rwbf[g_drhd_count] = rwbf;
            g_drhd_count += 1;
        }

        mmioW64(va, REG_RTADDR, g_root_table_phys);
        const base_gcmd = mmioR32(va, REG_GSTS) & GSTS_PRESERVE_MASK;
        mmioW32(va, REG_GCMD, base_gcmd | GCMD_SRTP);

        var spin: u32 = 0;
        while ((mmioR32(va, REG_GSTS) & GSTS_RTPS) == 0 and spin < 100_000) : (spin += 1) {
            asm volatile ("pause");
        }
        if ((mmioR32(va, REG_GSTS) & GSTS_RTPS) == 0) {
            all_bound = false;
            all_enabled = false;
            continue;
        }

        if (rwbf) {
            mmioW32(va, REG_GCMD, (mmioR32(va, REG_GSTS) & GSTS_PRESERVE_MASK) | GCMD_WBF);
            spin = 0;
            while ((mmioR32(va, REG_GSTS) & GSTS_WBFS) != 0 and spin < 100_000) : (spin += 1) {
                asm volatile ("pause");
            }
        }

        // Global context-cache invalidation
        mmioW64(va, REG_CCMD, CCMD_ICC | CCMD_CIRG_GLOBAL);
        spin = 0;
        while ((mmioR64(va, REG_CCMD) & CCMD_ICC) != 0 and spin < 100_000) : (spin += 1) {
            asm volatile ("pause");
        }

        // Global IOTLB invalidation
        mmioW64(va, iotlb_off, IOTLB_IVT | IOTLB_IIRG_GLOBAL | IOTLB_DR | IOTLB_DW);
        spin = 0;
        while ((mmioR64(va, iotlb_off) & IOTLB_IVT) != 0 and spin < 100_000) : (spin += 1) {
            asm volatile ("pause");
        }

        if (sagaw_48bit) {
            const enable_cmd = (mmioR32(va, REG_GSTS) & GSTS_PRESERVE_MASK) | GCMD_TE;
            mmioW32(va, REG_GCMD, enable_cmd);
            spin = 0;
            while ((mmioR32(va, REG_GSTS) & GSTS_TES) == 0 and spin < 100_000) : (spin += 1) {
                asm volatile ("pause");
            }
            if ((mmioR32(va, REG_GSTS) & GSTS_TES) == 0) {
                all_enabled = false;
            }
        } else {
            all_enabled = false;
        }
    }

    g_report.root_table_bound = all_bound;
    g_report.translation_ready = all_bound;
    g_report.translation_enabled = all_bound and all_enabled;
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

test "vtd: attachServiceDevice, DMA map/unmap, and detachService leak no frames" {
    const TestMem = struct {
        var backing: [24][4096]u8 align(4096) = undefined;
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

    try std.testing.expect(initForTest(hhdm));
    const bdf: u32 = (0 << 8) | (4 << 3) | 0; // 00:04.0
    const initial_dma = [_]u64{0x0010_0000};
    try std.testing.expect(attachServiceDevice(9, bdf, &initial_dma));

    const root_entries: [*]const RootEntry = @ptrFromInt(hhdm + g_root_table_phys);
    try std.testing.expect(root_entries[0].isPresent());
    const ctx_entries: [*]const ContextEntry = @ptrFromInt(hhdm + root_entries[0].contextTablePhys());
    try std.testing.expect(ctx_entries[bdf & 0xFF].isPresent());

    try std.testing.expect(mapServiceDmaPage(9, 0x0010_1000, true));
    const dom = findDomainLocked(9) orelse return error.TestUnexpectedResult;
    try std.testing.expect(dom.domain.translate(hhdm, 0x0010_0000) != null);
    try std.testing.expect(dom.domain.translate(hhdm, 0x0010_1000) != null);

    unmapServiceDmaPage(9, 0x0010_1000);
    try std.testing.expectEqual(@as(?SlTranslateResult, null), dom.domain.translate(hhdm, 0x0010_1000));

    detachService(9);
    try std.testing.expect(!ctx_entries[bdf & 0xFF].isPresent());
    try std.testing.expectEqual(@as(?*ServiceDomain, null), findDomainLocked(9));

    resetForTest();
    try std.testing.expectEqual(free_before, pmm.getFreePages());
}
