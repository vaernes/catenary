//! Safe user-memory access for syscalls.
//!
//! Syscall handlers must never dereference a user-supplied pointer directly:
//! a canonical-but-unmapped address would raise a Ring-0 #PF. Instead the
//! page tables of the calling address space are walked in software and the
//! data is copied through the kernel's HHDM alias of the backing frame.
//! Every page in the range must be present and user-accessible (and writable
//! for stores), so a service can never make the kernel write to its own
//! read-only/code pages either.

const std = @import("std");

const PRESENT: u64 = 1 << 0;
const WRITABLE: u64 = 1 << 1;
const USER: u64 = 1 << 2;
const LARGE: u64 = 1 << 7;
const NX: u64 = 1 << 63;
const ADDR_MASK: u64 = 0x000F_FFFF_FFFF_F000;
pub const USER_LIMIT: u64 = 0x0000_8000_0000_0000;

fn table(phys: u64, hhdm: u64) *const [512]u64 {
    return @ptrFromInt((phys & ADDR_MASK) + hhdm);
}

/// Translate a user VA to a physical address, requiring USER (and WRITABLE
/// if `write`) at every paging level. Returns null if not accessible.
pub fn translateUser(hhdm: u64, pml4_phys: u64, va: u64, write: bool) ?u64 {
    if (va >= USER_LIMIT) return null;
    const need: u64 = PRESENT | USER | (if (write) WRITABLE else 0);

    const e4 = table(pml4_phys, hhdm)[@intCast((va >> 39) & 0x1FF)];
    if ((e4 & need) != need) return null;
    const e3 = table(e4, hhdm)[@intCast((va >> 30) & 0x1FF)];
    if ((e3 & need) != need) return null;
    if ((e3 & LARGE) != 0) return (e3 & 0x000F_FFFF_C000_0000) | (va & 0x3FFF_FFFF);
    const e2 = table(e3, hhdm)[@intCast((va >> 21) & 0x1FF)];
    if ((e2 & need) != need) return null;
    if ((e2 & LARGE) != 0) return (e2 & 0x000F_FFFF_FFE0_0000) | (va & 0x1F_FFFF);
    const e1 = table(e2, hhdm)[@intCast((va >> 12) & 0x1FF)];
    if ((e1 & need) != need) return null;
    return (e1 & ADDR_MASK) | (va & 0xFFF);
}

/// Returns true iff every byte of [va, va+len) is user-accessible.
pub fn rangeOk(hhdm: u64, pml4_phys: u64, va: u64, len: u64, write: bool) bool {
    if (len == 0) return true;
    if (va >= USER_LIMIT) return false;
    const end = std.math.add(u64, va, len) catch return false;
    if (end > USER_LIMIT) return false;
    var page = va & ~@as(u64, 0xFFF);
    while (page < end) : (page += 4096) {
        if (translateUser(hhdm, pml4_phys, page, write) == null) return false;
    }
    return true;
}

/// Copy `dst.len` bytes from user memory. Returns false (nothing guaranteed
/// about `dst`) if any page is inaccessible.
pub fn copyFromUser(hhdm: u64, pml4_phys: u64, dst: []u8, va: u64) bool {
    if (!rangeOk(hhdm, pml4_phys, va, dst.len, false)) return false;
    var done: usize = 0;
    while (done < dst.len) {
        const cur = va + done;
        const phys = translateUser(hhdm, pml4_phys, cur, false) orelse return false;
        const chunk = @min(dst.len - done, 4096 - @as(usize, @intCast(cur & 0xFFF)));
        const src: [*]const u8 = @ptrFromInt(phys + hhdm);
        @memcpy(dst[done .. done + chunk], src[0..chunk]);
        done += chunk;
    }
    return true;
}

/// Copy `src` to user memory. All pages are validated writable before any
/// byte is stored, so a failure leaves user memory untouched.
pub fn copyToUser(hhdm: u64, pml4_phys: u64, va: u64, src: []const u8) bool {
    if (!rangeOk(hhdm, pml4_phys, va, src.len, true)) return false;
    var done: usize = 0;
    while (done < src.len) {
        const cur = va + done;
        const phys = translateUser(hhdm, pml4_phys, cur, true) orelse return false;
        const chunk = @min(src.len - done, 4096 - @as(usize, @intCast(cur & 0xFFF)));
        const dst: [*]u8 = @ptrFromInt(phys + hhdm);
        @memcpy(dst[0..chunk], src[done .. done + chunk]);
        done += chunk;
    }
    return true;
}

const TestTables = struct {
    pml4: [512]u64 align(4096) = @splat(0),
    pdpt: [512]u64 align(4096) = @splat(0),
    pd: [512]u64 align(4096) = @splat(0),
    pt: [512]u64 align(4096) = @splat(0),
    page_rw: [4096]u8 align(4096) = @splat(0),
    page_ro: [4096]u8 align(4096) = @splat(0),
    page_kern: [4096]u8 align(4096) = @splat(0),
};

fn buildTestTables(t: *TestTables) void {
    t.* = .{};
    t.pml4[0] = @intFromPtr(&t.pdpt) | PRESENT | WRITABLE | USER;
    t.pdpt[0] = @intFromPtr(&t.pd) | PRESENT | WRITABLE | USER;
    t.pd[0] = @intFromPtr(&t.pt) | PRESENT | WRITABLE | USER;
    t.pt[0] = @intFromPtr(&t.page_rw) | PRESENT | WRITABLE | USER;
    t.pt[1] = @intFromPtr(&t.page_ro) | PRESENT | USER;
    t.pt[2] = @intFromPtr(&t.page_kern) | PRESENT | WRITABLE; // supervisor-only
    // pt[3] unmapped
}

test "user_access: unmapped, supervisor and read-only pages are rejected" {
    var t: TestTables = undefined;
    buildTestTables(&t);
    const root = @intFromPtr(&t.pml4);

    try std.testing.expect(translateUser(0, root, 0x0, true) != null);
    try std.testing.expect(translateUser(0, root, 0x1000, false) != null);
    try std.testing.expect(translateUser(0, root, 0x1000, true) == null); // RO
    try std.testing.expect(translateUser(0, root, 0x2000, false) == null); // supervisor
    try std.testing.expect(translateUser(0, root, 0x3000, false) == null); // unmapped
    try std.testing.expect(translateUser(0, root, 0xFFFF_8000_0000_0000, false) == null);
    try std.testing.expect(rangeOk(0, root, 0x0FF0, 0x20, false)); // rw+ro readable
    try std.testing.expect(!rangeOk(0, root, 0x1FF0, 0x20, false)); // crosses into supervisor
    try std.testing.expect(!rangeOk(0, root, USER_LIMIT - 8, 16, false));
    try std.testing.expect(!rangeOk(0, root, std.math.maxInt(u64) - 4, 16, false));
}

test "user_access: copy across a page boundary and write protection" {
    var t: TestTables = undefined;
    buildTestTables(&t);
    const root = @intFromPtr(&t.pml4);

    @memset(&t.page_ro, 0x77);
    const msg = "hello";
    // Straddles rw page -> ro page: write must fail and leave rw page untouched.
    try std.testing.expect(!copyToUser(0, root, 0x0FFD, msg));
    try std.testing.expectEqual(@as(u8, 0), t.page_rw[0xFFD]);

    try std.testing.expect(copyToUser(0, root, 0x0100, msg));
    var out: [5]u8 = undefined;
    try std.testing.expect(copyFromUser(0, root, &out, 0x0100));
    try std.testing.expectEqualStrings(msg, &out);

    // Read straddling rw -> ro succeeds.
    var span: [4]u8 = undefined;
    try std.testing.expect(copyFromUser(0, root, &span, 0x0FFE));
    try std.testing.expectEqual(@as(u8, 0x77), span[3]);

    // Unmapped source.
    try std.testing.expect(!copyFromUser(0, root, &span, 0x3000));
}
