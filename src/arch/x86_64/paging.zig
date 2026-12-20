const std = @import("std");
const builtin = @import("builtin");
pub const cpu = @import("cpu.zig");
const pmm = @import("../../kernel/pmm.zig");
const limine = @import("../../kernel/limine.zig");

pub const UpdateError = error{ NotMapped, InvalidAddress, AlreadyMapped, OutOfMemory, LargePageConflict };

const ENTRY_PRESENT: u64 = 1 << 0;
const ENTRY_RW: u64 = 1 << 1;
const ENTRY_USER: u64 = 1 << 2;
const ENTRY_PWT: u64 = 1 << 3;
const ENTRY_PCD: u64 = 1 << 4;
const ENTRY_ACCESSED: u64 = 1 << 5;
const ENTRY_DIRTY: u64 = 1 << 6;
const ENTRY_LARGE: u64 = 1 << 7;
const ENTRY_NX: u64 = @as(u64, 1) << 63;
const PAGE_MASK: u64 = 0x000F_FFFF_FFFF_F000;
const PHYS_MASK_1G: u64 = 0x000F_FFFF_C000_0000;
const PHYS_MASK_2M: u64 = 0x000F_FFFF_FFE0_0000;
const LARGE_SPLIT_FLAGS_MASK: u64 = ENTRY_PRESENT | ENTRY_RW | ENTRY_USER | ENTRY_PWT | ENTRY_PCD | ENTRY_NX;

var paging_lock: bool = false;

fn acquirePagingLock() u64 {
    var flags: u64 = 0;
    if (comptime builtin.cpu.arch == .x86_64 and !builtin.is_test) {
        asm volatile (
            \\pushfq
            \\popq %[flags]
            \\cli
            : [flags] "=r" (flags),
        );
    }
    while (@atomicRmw(bool, &paging_lock, .Xchg, true, .seq_cst)) {
        if (comptime builtin.cpu.arch == .x86_64) {
            asm volatile ("pause");
        }
    }
    return flags;
}

fn releasePagingLock(flags: u64) void {
    @atomicStore(bool, &paging_lock, false, .seq_cst);
    if (comptime builtin.cpu.arch == .x86_64 and !builtin.is_test) {
        asm volatile (
            \\pushq %[flags]
            \\popfq
            :
            : [flags] "r" (flags),
        );
    }
}

pub fn isCanonical(addr: u64) bool {
    const sign = (addr >> 47) & 1;
    const upper = addr >> 48;
    return (sign == 0 and upper == 0) or (sign == 1 and upper == 0xFFFF);
}

pub fn translate1GiBLargePage(pdpte: u64, virt: u64) u64 {
    return (pdpte & PHYS_MASK_1G) | (virt & 0x3FFF_FFFF);
}

pub fn translate2MiBLargePage(pde: u64, virt: u64) u64 {
    return (pde & PHYS_MASK_2M) | (virt & 0x1F_FFFF);
}

/// Represents the virtual address range occupied by the kernel.
pub const KernelRange = struct {
    virtual_start: u64,
    virtual_end: u64,
    physical_start: u64,

    pub fn includes(self: KernelRange, virt: u64) bool {
        return virt >= self.virtual_start and virt < self.virtual_end;
    }
};

/// KASLR hook: tracks the kernel virtual slide applied at boot.
///
/// At boot Limine reports the actual virtual_base via KernelAddressRequest.
/// We record the slide (actual_virtual_base - KERNEL_DEFAULT_VIRT_BASE) here so
/// that any future code path that needs to re-derive a kernel virtual address
/// from a symbol or offset does so consistently.
///
/// A full KASLR implementation would pick slide_offset from boot-time entropy
/// and pass it to the bootloader. For now we record the slide Limine already
/// chose so callers have a single authoritative source to read.
pub const KasrlState = struct {
    /// Difference between the actual kernel virtual base and the link-time
    /// default (0xFFFF_FFFF_8100_0000). Zero if loaded at the default address.
    slide_offset: i64 = 0,
    /// Actual virtual base as reported by Limine KernelAddressRequest.
    virtual_base: u64 = 0,
    /// Whether init() has been called.
    initialized: bool = false,
};

/// Module-level singleton. Populated during early boot from Limine responses.
pub var kaslr: KasrlState = .{};

const KERNEL_DEFAULT_VIRT_BASE: u64 = 0xFFFF_FFFF_8100_0000;

/// Record the kernel virtual base reported by the bootloader and compute the
/// KASLR slide. Must be called before any bounds check that uses KasrlState.
pub fn initKasrl(actual_virtual_base: u64) void {
    kaslr.virtual_base = actual_virtual_base;
    kaslr.slide_offset = @as(i64, @bitCast(actual_virtual_base)) -
        @as(i64, @bitCast(KERNEL_DEFAULT_VIRT_BASE));
    kaslr.initialized = true;
}

/// Check that `virt` falls inside `range`. Returns false for any address
/// outside the kernel's mapped region (potential out-of-bounds access).
///
/// Use this at kernel/user privilege transitions and before following any
/// pointer derived from user-supplied data. Does not replace hardware SMEP/SMAP
/// enforcement but adds an explicit software bounds assertion.
pub fn checkKernelBounds(range: KernelRange, virt: u64) bool {
    return range.includes(virt);
}

fn splitPdpteLargePage(hhdm_offset: u64, pdpte: *u64) UpdateError!void {
    const entry = pdpte.*;
    const base_phys = entry & PHYS_MASK_1G;
    const flags = (entry & LARGE_SPLIT_FLAGS_MASK) | ENTRY_LARGE;
    const pd_phys = try allocPageTable(hhdm_offset);
    const pd = tablePtr(pd_phys, hhdm_offset);
    const step: u64 = 2 * 1024 * 1024;
    for (0..512) |i| {
        pd[i] = (base_phys + @as(u64, @intCast(i)) * step) | flags;
    }
    const parent_flags = (entry & (ENTRY_PRESENT | ENTRY_RW | ENTRY_USER));
    pdpte.* = (pd_phys & PAGE_MASK) | parent_flags;
}

fn splitPdeLargePage(hhdm_offset: u64, pde: *u64) UpdateError!void {
    const entry = pde.*;
    const base_phys = entry & PHYS_MASK_2M;
    const flags = entry & LARGE_SPLIT_FLAGS_MASK;
    const pt_phys = try allocPageTable(hhdm_offset);
    const pt = tablePtr(pt_phys, hhdm_offset);
    for (0..512) |i| {
        pt[i] = (base_phys + @as(u64, @intCast(i)) * pmm.PAGE_SIZE) | flags;
    }
    const parent_flags = (entry & (ENTRY_PRESENT | ENTRY_RW | ENTRY_USER));
    pde.* = (pt_phys & PAGE_MASK) | parent_flags;
}

/// Unmap a 4 KiB guard page in `pml4_phys`, splitting any enclosing 1 GiB or 2 MiB
/// large page (such as Limine's HHDM mappings) so surrounding pages stay mapped.
pub fn mapGuardPageInPml4(hhdm_offset: u64, pml4_phys: u64, virt: u64) UpdateError!void {
    if (!isCanonical(virt)) return error.InvalidAddress;

    const pml4 = tablePtr(pml4_phys, hhdm_offset);
    const pml4e = &pml4[@as(usize, @intCast((virt >> 39) & 0x1FF))];
    if ((pml4e.* & ENTRY_PRESENT) == 0) return error.NotMapped;

    const pdpt = tablePtr(pml4e.*, hhdm_offset);
    const pdpte = &pdpt[@as(usize, @intCast((virt >> 30) & 0x1FF))];
    if ((pdpte.* & ENTRY_PRESENT) == 0) return error.NotMapped;
    if ((pdpte.* & ENTRY_LARGE) != 0) {
        try splitPdpteLargePage(hhdm_offset, pdpte);
    }

    const pd = tablePtr(pdpte.*, hhdm_offset);
    const pde = &pd[@as(usize, @intCast((virt >> 21) & 0x1FF))];
    if ((pde.* & ENTRY_PRESENT) == 0) return error.NotMapped;
    if ((pde.* & ENTRY_LARGE) != 0) {
        try splitPdeLargePage(hhdm_offset, pde);
    }

    const pt = tablePtr(pde.*, hhdm_offset);
    const pt_idx: usize = @intCast((virt >> 12) & 0x1FF);
    pt[pt_idx] = 0;
    if (!builtin.is_test and comptime builtin.cpu.arch == .x86_64) {
        invlpg(virt);
    }
}

/// Restore a previously unmapped 4 KiB HHDM guard page mapping before freeing the frame.
pub fn restoreGuardPageInPml4(hhdm_offset: u64, pml4_phys: u64, virt: u64, phys: u64) UpdateError!void {
    if (!isCanonical(virt)) return error.InvalidAddress;

    const pml4 = tablePtr(pml4_phys, hhdm_offset);
    const pml4e = &pml4[@as(usize, @intCast((virt >> 39) & 0x1FF))];
    if ((pml4e.* & ENTRY_PRESENT) == 0) return error.NotMapped;

    const pdpt = tablePtr(pml4e.*, hhdm_offset);
    const pdpte = &pdpt[@as(usize, @intCast((virt >> 30) & 0x1FF))];
    if ((pdpte.* & ENTRY_PRESENT) == 0) return error.NotMapped;
    if ((pdpte.* & ENTRY_LARGE) != 0) return;

    const pd = tablePtr(pdpte.*, hhdm_offset);
    const pde = &pd[@as(usize, @intCast((virt >> 21) & 0x1FF))];
    if ((pde.* & ENTRY_PRESENT) == 0) return error.NotMapped;
    if ((pde.* & ENTRY_LARGE) != 0) return;

    const pt = tablePtr(pde.*, hhdm_offset);
    const pt_idx: usize = @intCast((virt >> 12) & 0x1FF);
    pt[pt_idx] = (phys & PAGE_MASK) | ENTRY_PRESENT | ENTRY_RW | ENTRY_NX;
    if (!builtin.is_test and comptime builtin.cpu.arch == .x86_64) {
        invlpg(virt);
    }
}

/// Create an unmapped guard page at `virt` in the active address space.
///
/// Splits 1 GiB / 2 MiB HHDM large pages as needed and broadcasts a synchronous
/// TLB shootdown across peer CPUs.
pub fn mapGuardPage(hhdm_offset: u64, virt: u64) void {
    const flags = acquirePagingLock();
    mapGuardPageInPml4(hhdm_offset, cpu.readCr3(), virt) catch {};
    releasePagingLock(flags);
    if (!builtin.is_test and comptime builtin.cpu.arch == .x86_64) {
        @import("smp.zig").broadcastTlbShootdown(virt);
    }
}

/// Restore a previously guarded 4 KiB HHDM page in the active address space.
pub fn restoreGuardPage(hhdm_offset: u64, virt: u64, phys: u64) void {
    const flags = acquirePagingLock();
    restoreGuardPageInPml4(hhdm_offset, cpu.readCr3(), virt, phys) catch {};
    releasePagingLock(flags);
}

/// Unmap both leading and trailing HHDM guard frames of a `pmm.GuardedRegion`.
pub fn applyGuardPages(hhdm_offset: u64, region: pmm.GuardedRegion) void {
    if (builtin.is_test) return;
    mapGuardPage(hhdm_offset, region.guard_low_phys + hhdm_offset);
    mapGuardPage(hhdm_offset, region.guard_high_phys + hhdm_offset);
}

/// Restore both leading and trailing HHDM guard frames before calling `pmm.freeGuardedRegion`.
pub fn unapplyGuardPages(hhdm_offset: u64, region: pmm.GuardedRegion) void {
    if (builtin.is_test) return;
    restoreGuardPage(hhdm_offset, region.guard_low_phys + hhdm_offset, region.guard_low_phys);
    restoreGuardPage(hhdm_offset, region.guard_high_phys + hhdm_offset, region.guard_high_phys);
}

fn tablePtr(table_phys: u64, hhdm_offset: u64) [*]u64 {
    return @ptrFromInt((table_phys & PAGE_MASK) + hhdm_offset);
}

fn allocPageTable(hhdm_offset: u64) UpdateError!u64 {
    const table_phys = pmm.allocPage() orelse return error.OutOfMemory;
    const table = tablePtr(table_phys, hhdm_offset);
    for (0..512) |i| {
        table[i] = 0;
    }
    return table_phys;
}

fn ensureChildTable(entry: *u64, hhdm_offset: u64, inherit_user: bool) UpdateError![*]u64 {
    if ((entry.* & ENTRY_PRESENT) == 0) {
        const child_phys = try allocPageTable(hhdm_offset);
        entry.* = (child_phys & PAGE_MASK) | ENTRY_PRESENT | ENTRY_RW;
        if (inherit_user) entry.* |= ENTRY_USER;
    } else if ((entry.* & ENTRY_LARGE) != 0) {
        return error.LargePageConflict;
    }
    return tablePtr(entry.*, hhdm_offset);
}

fn invlpg(addr: u64) void {
    asm volatile ("invlpg (%[addr])"
        :
        : [addr] "r" (@as(*const u8, @ptrFromInt(addr))),
        : .{ .memory = true });
}

pub fn unmap(hhdm_offset: u64, virt: u64) UpdateError!void {
    const pml4 = tablePtr(cpu.readCr3(), hhdm_offset);
    const pml4_idx = (virt >> 39) & 0x1FF;
    const pml4e = &pml4[@as(usize, @intCast(pml4_idx))];
    if ((pml4e.* & ENTRY_PRESENT) == 0) return error.NotMapped;

    const pdpt = tablePtr(pml4e.*, hhdm_offset);
    const pdpt_idx = (virt >> 30) & 0x1FF;
    const pdpte = &pdpt[@as(usize, @intCast(pdpt_idx))];
    if ((pdpte.* & ENTRY_PRESENT) == 0) return error.NotMapped;

    const pd = tablePtr(pdpte.*, hhdm_offset);
    const pd_idx = (virt >> 21) & 0x1FF;
    const pde = &pd[@as(usize, @intCast(pd_idx))];
    if ((pde.* & ENTRY_PRESENT) == 0) return error.NotMapped;

    const pt = tablePtr(pde.*, hhdm_offset);
    const pt_idx = (virt >> 12) & 0x1FF;
    const pte = &pt[@as(usize, @intCast(pt_idx))];
    if ((pte.* & ENTRY_PRESENT) == 0) return error.NotMapped;

    pte.* = 0;
    invlpg(virt);
}

// Marks an already-mapped linear address as user-accessible in the current host page tables.
// This is intentionally narrow and only used for the bring-up CPL3 demo.
pub fn markUserAccessible(hhdm_offset: u64, virt: u64) UpdateError!void {
    const pml4 = tablePtr(cpu.readCr3(), hhdm_offset);
    const pml4e = &pml4[@as(usize, @intCast((virt >> 39) & 0x1FF))];
    if ((pml4e.* & 1) == 0) return error.NotMapped;
    pml4e.* |= ENTRY_USER;
    // Ensure NX is set for user data pages by default unless explicitly executable
    pml4e.* |= ENTRY_NX;

    const pdpt = tablePtr(pml4e.*, hhdm_offset);
    const pdpte = &pdpt[@as(usize, @intCast((virt >> 30) & 0x1FF))];
    if ((pdpte.* & 1) == 0) return error.NotMapped;
    pdpte.* |= ENTRY_USER;
    pdpte.* |= ENTRY_NX;
    // If PDPT maps a 1GiB large page, stop here and do not descend to PDE/PTE.
    if ((pdpte.* & ENTRY_LARGE) != 0) {
        invlpg(virt);
        return;
    }

    const pd = tablePtr(pdpte.*, hhdm_offset);
    const pde = &pd[@as(usize, @intCast((virt >> 21) & 0x1FF))];
    if ((pde.* & 1) == 0) return error.NotMapped;
    pde.* |= ENTRY_USER;
    pde.* |= ENTRY_NX;
    if ((pde.* & ENTRY_LARGE) != 0) {
        invlpg(virt);
        return;
    }

    const pt = tablePtr(pde.*, hhdm_offset);
    const pte = &pt[@as(usize, @intCast((virt >> 12) & 0x1FF))];
    if ((pte.* & 1) == 0) return error.NotMapped;
    pte.* |= ENTRY_USER;
    pte.* |= ENTRY_NX; // Default to NX for user mappings
    invlpg(virt);
}

pub fn mapUserPage(hhdm_offset: u64, pml4_phys: u64, virt: u64, phys: u64, flags: u64) UpdateError!void {
    if (!isCanonical(virt)) return error.InvalidAddress;
    const is_user = (flags & ENTRY_USER) != 0;

    const pml4 = tablePtr(pml4_phys, hhdm_offset);
    const pml4_idx = (virt >> 39) & 0x1FF;
    const pml4e = &pml4[@as(usize, @intCast(pml4_idx))];

    // Ensure PML4E is user-accessible if this is a user mapping
    if (is_user) pml4e.* |= ENTRY_USER;
    const pdpt = try ensureChildTable(pml4e, hhdm_offset, is_user);

    const pdpt_idx = (virt >> 30) & 0x1FF;
    const pdpte = &pdpt[@as(usize, @intCast(pdpt_idx))];
    if (is_user) pdpte.* |= ENTRY_USER;
    const pd = try ensureChildTable(pdpte, hhdm_offset, is_user);

    const pd_idx = (virt >> 21) & 0x1FF;
    const pde = &pd[@as(usize, @intCast(pd_idx))];
    if (is_user) pde.* |= ENTRY_USER;
    const pt = try ensureChildTable(pde, hhdm_offset, is_user);

    const pt_idx = (virt >> 12) & 0x1FF;
    const pte = &pt[@as(usize, @intCast(pt_idx))];

    if ((pte.* & ENTRY_PRESENT) != 0) return error.AlreadyMapped;

    pte.* = (phys & PAGE_MASK) | flags | ENTRY_PRESENT;
    invlpg(virt);
}

pub fn unmapUserPage(hhdm_offset: u64, target_cr3: u64, virt: u64) UpdateError!void {
    if (!isCanonical(virt)) return error.InvalidAddress;

    const pml4 = tablePtr(target_cr3, hhdm_offset);
    const pml4_idx = (virt >> 39) & 0x1FF;
    const pml4e = pml4[@as(usize, @intCast(pml4_idx))];
    if ((pml4e & ENTRY_PRESENT) == 0) return;

    const pdpt = tablePtr(pml4e, hhdm_offset);
    const pdpt_idx = (virt >> 30) & 0x1FF;
    const pdpte = pdpt[@as(usize, @intCast(pdpt_idx))];
    if ((pdpte & ENTRY_PRESENT) == 0) return;

    const pd = tablePtr(pdpte, hhdm_offset);
    const pd_idx = (virt >> 21) & 0x1FF;
    const pde = pd[@as(usize, @intCast(pd_idx))];
    if ((pde & ENTRY_PRESENT) == 0) return;

    const pt = tablePtr(pde, hhdm_offset);
    const pt_idx = (virt >> 12) & 0x1FF;
    const pte = &pt[@as(usize, @intCast(pt_idx))];

    pte.* = 0;
    invlpg(virt);
}

pub fn map(hhdm_offset: u64, virt: u64, phys: u64, flags: u64) UpdateError!void {
    if (!isCanonical(virt)) return error.InvalidAddress;
    const is_user = (flags & ENTRY_USER) != 0;

    const pml4 = tablePtr(cpu.readCr3(), hhdm_offset);
    const pml4_idx = (virt >> 39) & 0x1FF;
    const pml4e = &pml4[@as(usize, @intCast(pml4_idx))];
    const pdpt = try ensureChildTable(pml4e, hhdm_offset, is_user);

    const pdpt_idx = (virt >> 30) & 0x1FF;
    const pdpte = &pdpt[@as(usize, @intCast(pdpt_idx))];
    const pd = try ensureChildTable(pdpte, hhdm_offset, is_user);

    const pd_idx = (virt >> 21) & 0x1FF;
    const pde = &pd[@as(usize, @intCast(pd_idx))];
    const pt = try ensureChildTable(pde, hhdm_offset, is_user);

    const pt_idx = (virt >> 12) & 0x1FF;
    const pte = &pt[@as(usize, @intCast(pt_idx))];

    if ((pte.* & ENTRY_PRESENT) != 0) return error.AlreadyMapped;

    pte.* = (phys & PAGE_MASK) | flags | ENTRY_PRESENT;
    invlpg(virt);
}

pub fn translate(hhdm_offset: u64, virt: u64) ?u64 {
    if (!isCanonical(virt)) return null;

    const pml4 = tablePtr(cpu.readCr3(), hhdm_offset);
    const pml4_idx = (virt >> 39) & 0x1FF;
    const pml4e = pml4[@as(usize, @intCast(pml4_idx))];
    if ((pml4e & 1) == 0) return null;

    const pdpt = tablePtr(pml4e, hhdm_offset);
    const pdpt_idx = (virt >> 30) & 0x1FF;
    const pdpte = pdpt[@as(usize, @intCast(pdpt_idx))];
    if ((pdpte & 1) == 0) return null;
    if ((pdpte & ENTRY_LARGE) != 0) return translate1GiBLargePage(pdpte, virt);

    const pd = tablePtr(pdpte, hhdm_offset);
    const pd_idx = (virt >> 21) & 0x1FF;
    const pde = pd[@as(usize, @intCast(pd_idx))];
    if ((pde & 1) == 0) return null;
    if ((pde & ENTRY_LARGE) != 0) return translate2MiBLargePage(pde, virt);

    const pt = tablePtr(pde, hhdm_offset);
    const pt_idx = (virt >> 12) & 0x1FF;
    const pte = pt[@as(usize, @intCast(pt_idx))];
    if ((pte & 1) == 0) return null;

    return (pte & PAGE_MASK) | (virt & 0xFFF);
}

pub fn translateInAddressSpace(hhdm_offset: u64, pml4_phys: u64, virt: u64) ?u64 {
    if (!isCanonical(virt)) return null;

    const pml4 = tablePtr(pml4_phys, hhdm_offset);
    const pml4_idx = (virt >> 39) & 0x1FF;
    const pml4e = pml4[@as(usize, @intCast(pml4_idx))];
    if ((pml4e & 1) == 0) return null;

    const pdpt = tablePtr(pml4e, hhdm_offset);
    const pdpt_idx = (virt >> 30) & 0x1FF;
    const pdpte = pdpt[@as(usize, @intCast(pdpt_idx))];
    if ((pdpte & 1) == 0) return null;
    if ((pdpte & ENTRY_LARGE) != 0) return translate1GiBLargePage(pdpte, virt);

    const pd = tablePtr(pdpte, hhdm_offset);
    const pd_idx = (virt >> 21) & 0x1FF;
    const pde = pd[@as(usize, @intCast(pd_idx))];
    if ((pde & 1) == 0) return null;
    if ((pde & ENTRY_LARGE) != 0) return translate2MiBLargePage(pde, virt);

    const pt = tablePtr(pde, hhdm_offset);
    const pt_idx = (virt >> 12) & 0x1FF;
    const pte = pt[@as(usize, @intCast(pt_idx))];
    if ((pte & 1) == 0) return null;

    return (pte & PAGE_MASK) | (virt & 0xFFF);
}

pub fn cloneKernelPml4(hhdm_offset: u64) ?u64 {
    const kernel_pml4_phys = cpu.readCr3() & PAGE_MASK;
    const new_pml4_phys = pmm.allocPage() orelse return null;

    const src = tablePtr(kernel_pml4_phys, hhdm_offset);
    const dst = tablePtr(new_pml4_phys, hhdm_offset);

    // Copy all 512 entries to clone the kernel mapping (including HHDM)
    for (0..512) |i| {
        dst[i] = src[i];
    }

    return new_pml4_phys;
}

pub fn loadPml4(pml4_phys: u64) void {
    cpu.writeCr3(pml4_phys & PAGE_MASK);
}

test "paging: mapGuardPageInPml4 splits 1GiB and 2MiB large pages and restores cleanly" {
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

    const pml4_phys = pmm.allocPage() orelse return error.TestUnexpectedResult;
    const pdpt_phys = pmm.allocPage() orelse return error.TestUnexpectedResult;
    const pml4 = tablePtr(pml4_phys, hhdm);
    const pdpt = tablePtr(pdpt_phys, hhdm);

    // Map 0xFFFF_8000_0000_0000 as a 1 GiB large page covering phys 0x0..0x4000_0000.
    const virt_base: u64 = 0xFFFF_8000_0000_0000;
    const pml4_idx: usize = @intCast((virt_base >> 39) & 0x1FF);
    const pdpt_idx: usize = @intCast((virt_base >> 30) & 0x1FF);
    pml4[pml4_idx] = pdpt_phys | ENTRY_PRESENT | ENTRY_RW;
    pdpt[pdpt_idx] = 0x0000_0000 | ENTRY_PRESENT | ENTRY_RW | ENTRY_LARGE | ENTRY_NX;

    const guard_virt: u64 = virt_base + 0x0020_5000; // Inside 2nd 2 MiB slice, 4 KiB page 5
    try mapGuardPageInPml4(hhdm, pml4_phys, guard_virt);

    // Guard page is unmapped; adjacent 4 KiB pages remain mapped to their physical addresses.
    const testing = std.testing;
    try testing.expectEqual(@as(?u64, null), translateInAddressSpace(hhdm, pml4_phys, guard_virt));
    try testing.expectEqual(@as(?u64, 0x0020_4000), translateInAddressSpace(hhdm, pml4_phys, guard_virt - 0x1000));
    try testing.expectEqual(@as(?u64, 0x0020_6000), translateInAddressSpace(hhdm, pml4_phys, guard_virt + 0x1000));
    // A page inside a completely different 2 MiB slice stays mapped too.
    try testing.expectEqual(@as(?u64, 0x0000_1000), translateInAddressSpace(hhdm, pml4_phys, virt_base + 0x1000));

    // Restoring the guard page makes it reachable again.
    try restoreGuardPageInPml4(hhdm, pml4_phys, guard_virt, 0x0020_5000);
    try testing.expectEqual(@as(?u64, 0x0020_5000), translateInAddressSpace(hhdm, pml4_phys, guard_virt));
}
