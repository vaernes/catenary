const std = @import("std");
const builtin = @import("builtin");
const pmm = @import("../kernel/pmm.zig");

// Capability-scoped buffer grant broker for Ring-3 device backends (storaged, netd).
// Implements the Track R1B-1 (#plan-grants) contract:
// - Per-grant kernel-owned staging pages (eliminating mutable guest GPA/HPA TOCTOU)
// - Service, endpoint, generation, VM, port, direction, and length binding
// - Per-VM and per-service in-flight quotas plus read-only fan-out references
// - VT-d IOMMU mapping/unmapping (RO for device reads, RW for device writes)
// - Quarantine until all references release, zero-on-alloc and zero-on-reclaim

pub const GrantDirection = enum(u8) {
    read = 1,
    write = 2,
    read_write = 3,
};

pub const GrantState = enum(u8) {
    free = 0,
    active = 1,
    completing = 2,
    quarantined = 3,
};

pub const GrantOutcome = enum(u8) {
    completed = 0,
    dropped = 1,
    cancelled = 2,
    revoked = 3,
};

pub const GrantStats = struct {
    acquired: u64 = 0,
    completed: u64 = 0,
    dropped: u64 = 0,
    cancelled: u64 = 0,
    revoked: u64 = 0,
    quota_rejected: u64 = 0,
    validation_rejected: u64 = 0,
    quarantined_pages: u64 = 0,
    reclaimed_pages: u64 = 0,
};

pub const StagingRequest = struct {
    vmid: u32,
    port_id: u32 = 0,
    chain_head: u16,
    owner_service_id: u32 = 0,
    owner_service_gen: u32 = 0,
    owner_endpoint: u64 = 0,
    gpa: u64,
    len: u32,
    direction: GrantDirection,
};

pub const AcquiredStagingGrant = struct {
    grant_id: u32,
    staging_hpa: u64,
    attachment_gen: u32,
};

pub const ClaimedGrant = struct {
    grant_id: u32,
    vmid: u32,
    gpa: u64,
    staging_hpa: u64,
    len: u32,
    direction: GrantDirection,
    owns_staging_page: bool,
};

pub const BufferGrant = struct {
    vmid: u32 = 0,
    port_id: u32 = 0,
    chain_head: u16 = 0,
    owner_service_id: u32 = 0,
    owner_service_gen: u32 = 0,
    owner_endpoint: u64 = 0,
    attachment_gen: u32 = 1,
    generation: u32 = 0,
    gpa: u64 = 0,
    hpa: u64 = 0,
    len: u32 = 0,
    direction: GrantDirection = .read,
    state: GrantState = .free,
    owns_staging_page: bool = false,
    staging_hhdm: u64 = 0,
    iommu_mapped: bool = false,
    primary_released: bool = false,
    ro_refs: u16 = 0,
};

const ReclaimInfo = struct {
    service_id: u32 = 0,
    hpa: u64 = 0,
    hhdm: u64 = 0,
    iommu_mapped: bool = false,
};

pub const MAX_GRANTS: usize = 32;
pub const MAX_GRANTS_PER_VM: usize = 8;
pub const MAX_GRANTS_PER_SERVICE: usize = 24;
pub const MAX_REFS_PER_GRANT: u16 = 8;
pub const MAX_STAGING_LEN: u32 = pmm.PAGE_SIZE;
pub const MAX_TRACKED_VMS: usize = 64;

pub var iommu_map_fn: ?*const fn (service_id: u32, phys_page: u64, writable: bool) bool = null;
pub var iommu_unmap_fn: ?*const fn (service_id: u32, phys_page: u64) void = null;

var grant_table: [MAX_GRANTS]BufferGrant = @splat(.{});
var vm_attachment_gens: [MAX_TRACKED_VMS]u32 = @splat(1);
var next_grant_id: u32 = 1;
var broker_hhdm_offset: u64 = 0;
var stats: GrantStats = .{};
var grant_lock: bool = false;

fn acquireLock() u64 {
    var flags: u64 = 0;
    if (!builtin.is_test and comptime builtin.cpu.arch == .x86_64) {
        asm volatile (
            \\pushfq
            \\popq %[flags]
            \\cli
            : [flags] "=r" (flags),
        );
    }
    while (@atomicRmw(bool, &grant_lock, .Xchg, true, .seq_cst)) {
        if (!builtin.is_test) {
            @import("../arch.zig").cpu.pause();
        } else {
            std.atomic.spinLoopHint();
        }
    }
    return flags;
}

fn releaseLock(flags: u64) void {
    @atomicStore(bool, &grant_lock, false, .seq_cst);
    if (!builtin.is_test and comptime builtin.cpu.arch == .x86_64) {
        asm volatile (
            \\pushq %[flags]
            \\popfq
            :
            : [flags] "r" (flags),
        );
    }
}

fn currentVmGenLocked(vmid: u32) u32 {
    if (vmid >= 1 and vmid <= MAX_TRACKED_VMS) {
        return vm_attachment_gens[vmid - 1];
    }
    return 1;
}

fn bumpVmGenLocked(vmid: u32) void {
    if (vmid >= 1 and vmid <= MAX_TRACKED_VMS) {
        var gen = vm_attachment_gens[vmid - 1] +% 1;
        if (gen == 0) gen = 1;
        vm_attachment_gens[vmid - 1] = gen;
    }
}

fn mapGrantIommu(service_id: u32, phys_page: u64, writable: bool) bool {
    if (iommu_map_fn) |cb| {
        return cb(service_id, phys_page, writable);
    }
    if (!builtin.is_test and comptime builtin.cpu.arch == .x86_64) {
        if (service_id != 0) {
            const vtd = @import("../arch/x86_64/vtd.zig");
            return vtd.mapServiceDmaPage(service_id, phys_page, writable);
        }
    }
    return true;
}

fn unmapGrantIommu(service_id: u32, phys_page: u64) void {
    if (iommu_unmap_fn) |cb| {
        cb(service_id, phys_page);
        return;
    }
    if (!builtin.is_test and comptime builtin.cpu.arch == .x86_64) {
        if (service_id != 0) {
            const vtd = @import("../arch/x86_64/vtd.zig");
            vtd.unmapServiceDmaPage(service_id, phys_page);
        }
    }
}

fn recordOutcomeLocked(outcome: GrantOutcome) void {
    switch (outcome) {
        .completed => stats.completed += 1,
        .dropped => stats.dropped += 1,
        .cancelled => stats.cancelled += 1,
        .revoked => stats.revoked += 1,
    }
}

fn zeroPage(hhdm: u64, hpa: u64) void {
    if (hhdm == 0 or hpa == 0) return;
    const ptr: [*]u8 = @ptrFromInt(hhdm + hpa);
    @memset(ptr[0..pmm.PAGE_SIZE], 0);
}

fn reclaimPageOutsideLock(info: ReclaimInfo) void {
    if (info.hpa == 0) return;
    if (info.iommu_mapped) {
        unmapGrantIommu(info.service_id, info.hpa);
    }
    zeroPage(info.hhdm, info.hpa);
    pmm.freePage(info.hpa);
    const flags = acquireLock();
    stats.reclaimed_pages += 1;
    releaseLock(flags);
}

fn nextGrantIdLocked() u32 {
    const gid = next_grant_id;
    next_grant_id +%= 1;
    if (next_grant_id == 0) next_grant_id = 1;
    return gid;
}

fn directionMatches(granted: GrantDirection, required: GrantDirection) bool {
    return granted == .read_write or granted == required;
}

fn ownerMatches(entry: *const BufferGrant, owner_endpoint: u64, owner_service_gen: u32) bool {
    if (entry.owner_endpoint != 0 and entry.owner_endpoint != owner_endpoint) return false;
    if (entry.owner_service_gen != 0 and entry.owner_service_gen != owner_service_gen) return false;
    return true;
}

pub fn setHhdmOffset(hhdm: u64) void {
    const flags = acquireLock();
    broker_hhdm_offset = hhdm;
    releaseLock(flags);
}

pub fn resetForTest() void {
    const flags = acquireLock();
    grant_table = @splat(.{});
    vm_attachment_gens = @splat(1);
    next_grant_id = 1;
    broker_hhdm_offset = 0;
    stats = .{};
    releaseLock(flags);
    iommu_map_fn = null;
    iommu_unmap_fn = null;
}

pub fn getStats() GrantStats {
    const flags = acquireLock();
    defer releaseLock(flags);
    return stats;
}

pub fn attachmentGenerationForVm(vmid: u32) u32 {
    const flags = acquireLock();
    defer releaseLock(flags);
    return currentVmGenLocked(vmid);
}

/// Allocate a kernel-owned zeroed staging page, map it into the owning service's
/// VT-d domain (RO for device reads, RW for device writes), and register a scoped grant.
/// Never holds `grant_lock` across PMM or VT-d operations.
pub fn acquireStagingGrant(hhdm: u64, req: StagingRequest) ?AcquiredStagingGrant {
    if (req.vmid == 0 or req.len == 0 or req.len > MAX_STAGING_LEN or hhdm == 0) {
        const flags = acquireLock();
        stats.validation_rejected += 1;
        releaseLock(flags);
        return null;
    }

    const staging_hpa = pmm.allocPage() orelse {
        const flags = acquireLock();
        stats.quota_rejected += 1;
        releaseLock(flags);
        return null;
    };
    zeroPage(hhdm, staging_hpa);

    const should_map_iommu = (iommu_map_fn != null) or (req.owner_service_id != 0);
    if (should_map_iommu) {
        const writable = req.direction != .read;
        if (!mapGrantIommu(req.owner_service_id, staging_hpa, writable)) {
            pmm.freePage(staging_hpa);
            const flags = acquireLock();
            stats.validation_rejected += 1;
            releaseLock(flags);
            return null;
        }
    }

    const flags = acquireLock();
    var vm_count: usize = 0;
    var svc_count: usize = 0;
    var free_idx: ?usize = null;
    var duplicate = false;

    for (&grant_table, 0..) |*entry, idx| {
        if (entry.state == .free) {
            if (free_idx == null) free_idx = idx;
            continue;
        }
        if (entry.state == .active or entry.state == .completing) {
            if (entry.vmid == req.vmid) {
                vm_count += 1;
                if (entry.port_id == req.port_id and entry.chain_head == req.chain_head) {
                    duplicate = true;
                }
            }
            if (req.owner_service_id != 0 and entry.owner_service_id == req.owner_service_id) {
                svc_count += 1;
            }
        }
    }

    if (duplicate or vm_count >= MAX_GRANTS_PER_VM or
        (req.owner_service_id != 0 and svc_count >= MAX_GRANTS_PER_SERVICE) or
        free_idx == null)
    {
        stats.quota_rejected += 1;
        releaseLock(flags);
        if (should_map_iommu) unmapGrantIommu(req.owner_service_id, staging_hpa);
        pmm.freePage(staging_hpa);
        return null;
    }

    const gid = nextGrantIdLocked();
    const attach_gen = currentVmGenLocked(req.vmid);
    grant_table[free_idx.?] = .{
        .vmid = req.vmid,
        .port_id = req.port_id,
        .chain_head = req.chain_head,
        .owner_service_id = req.owner_service_id,
        .owner_service_gen = req.owner_service_gen,
        .owner_endpoint = req.owner_endpoint,
        .attachment_gen = attach_gen,
        .generation = gid,
        .gpa = req.gpa,
        .hpa = staging_hpa,
        .len = req.len,
        .direction = req.direction,
        .state = .active,
        .owns_staging_page = true,
        .staging_hhdm = hhdm,
        .iommu_mapped = should_map_iommu,
        .primary_released = false,
        .ro_refs = 0,
    };
    stats.acquired += 1;
    releaseLock(flags);

    return .{
        .grant_id = gid,
        .staging_hpa = staging_hpa,
        .attachment_gen = attach_gen,
    };
}

/// Atomically transition an active grant to `.completing` after validating VM,
/// attachment generation, endpoint, service generation, length, and direction.
/// Guarantees at-most-once completion processing.
pub fn claimForCompletion(
    grant_id: u32,
    vmid: u32,
    owner_endpoint: u64,
    owner_service_gen: u32,
    required_len: u32,
    required_dir: GrantDirection,
) ?ClaimedGrant {
    const flags = acquireLock();
    defer releaseLock(flags);

    for (&grant_table) |*entry| {
        if (entry.state == .active and entry.generation == grant_id) {
            if (entry.vmid != vmid or
                entry.attachment_gen != currentVmGenLocked(vmid) or
                entry.len < required_len or
                !directionMatches(entry.direction, required_dir) or
                !ownerMatches(entry, owner_endpoint, owner_service_gen))
            {
                stats.validation_rejected += 1;
                return null;
            }
            entry.state = .completing;
            return .{
                .grant_id = entry.generation,
                .vmid = entry.vmid,
                .gpa = entry.gpa,
                .staging_hpa = entry.hpa,
                .len = entry.len,
                .direction = entry.direction,
                .owns_staging_page = entry.owns_staging_page,
            };
        }
    }
    stats.validation_rejected += 1;
    return null;
}

/// Release the primary owner of a grant and record its terminal outcome.
/// If read-only fan-out references remain, the staging page is quarantined
/// until the final reference drops.
pub fn finishReclaim(grant_id: u32, outcome: GrantOutcome) void {
    var reclaim: ?ReclaimInfo = null;
    const flags = acquireLock();
    for (&grant_table) |*entry| {
        if (entry.generation == grant_id and (entry.state == .completing or entry.state == .active)) {
            recordOutcomeLocked(outcome);
            entry.primary_released = true;
            if (entry.ro_refs == 0) {
                if (entry.owns_staging_page) {
                    reclaim = .{
                        .service_id = entry.owner_service_id,
                        .hpa = entry.hpa,
                        .hhdm = entry.staging_hhdm,
                        .iommu_mapped = entry.iommu_mapped,
                    };
                }
                entry.* = .{};
            } else {
                entry.state = .quarantined;
                stats.quarantined_pages += 1;
            }
            break;
        }
    }
    releaseLock(flags);

    if (reclaim) |info| {
        reclaimPageOutsideLock(info);
    }
}

/// Acquire a bounded read-only fan-out reference on an active immutable `.read` grant.
pub fn acquireReadRef(grant_id: u32, vmid: u32, required_len: u32) ?u64 {
    const flags = acquireLock();
    defer releaseLock(flags);

    for (&grant_table) |*entry| {
        if (entry.state == .active and entry.generation == grant_id) {
            if (entry.direction != .read or
                entry.vmid != vmid or
                entry.attachment_gen != currentVmGenLocked(vmid) or
                entry.len < required_len or
                entry.ro_refs >= MAX_REFS_PER_GRANT)
            {
                stats.validation_rejected += 1;
                return null;
            }
            entry.ro_refs += 1;
            return entry.hpa;
        }
    }
    stats.validation_rejected += 1;
    return null;
}

/// Release a read-only fan-out reference; if the primary owner already released
/// and this was the last reference, reclaim the quarantined staging page.
pub fn releaseReadRef(grant_id: u32, vmid: u32) bool {
    var reclaim: ?ReclaimInfo = null;
    var released = false;
    const flags = acquireLock();
    for (&grant_table) |*entry| {
        if (entry.state != .free and entry.generation == grant_id and entry.vmid == vmid and entry.ro_refs > 0) {
            entry.ro_refs -= 1;
            released = true;
            if (entry.ro_refs == 0 and entry.primary_released) {
                if (entry.state == .quarantined and stats.quarantined_pages > 0) {
                    stats.quarantined_pages -= 1;
                }
                if (entry.owns_staging_page) {
                    reclaim = .{
                        .service_id = entry.owner_service_id,
                        .hpa = entry.hpa,
                        .hhdm = entry.staging_hhdm,
                        .iommu_mapped = entry.iommu_mapped,
                    };
                }
                entry.* = .{};
            }
            break;
        }
    }
    releaseLock(flags);

    if (reclaim) |info| {
        reclaimPageOutsideLock(info);
    }
    return released;
}

/// Revoke all active/completing grants owned by `service_id`.
/// Grants with live read-only refs are quarantined until their refs release.
pub fn revokeAllForService(service_id: u32) usize {
    if (service_id == 0) return 0;
    var to_reclaim: [MAX_GRANTS]ReclaimInfo = @splat(.{});
    var reclaim_count: usize = 0;
    var revoked_count: usize = 0;

    const flags = acquireLock();
    for (&grant_table) |*entry| {
        if (entry.state == .free or entry.owner_service_id != service_id) continue;
        if (entry.state == .quarantined) continue;
        entry.primary_released = true;
        stats.revoked += 1;
        revoked_count += 1;
        if (entry.ro_refs == 0) {
            if (entry.owns_staging_page) {
                to_reclaim[reclaim_count] = .{
                    .service_id = entry.owner_service_id,
                    .hpa = entry.hpa,
                    .hhdm = entry.staging_hhdm,
                    .iommu_mapped = entry.iommu_mapped,
                };
                reclaim_count += 1;
            }
            entry.* = .{};
        } else {
            entry.state = .quarantined;
            stats.quarantined_pages += 1;
        }
    }
    releaseLock(flags);

    for (to_reclaim[0..reclaim_count]) |info| {
        reclaimPageOutsideLock(info);
    }
    return revoked_count;
}

/// Backwards-compatible metadata-only grant registration (does not allocate a staging page).
pub fn acquireGrant(vmid: u32, chain_head: u16, gpa: u64, hpa: u64, len: u32, direction: GrantDirection) ?u32 {
    if (vmid == 0 or len == 0 or hpa == 0) return null;
    const flags = acquireLock();
    defer releaseLock(flags);

    var vm_count: usize = 0;
    var free_idx: ?usize = null;
    for (&grant_table, 0..) |*entry, idx| {
        if (entry.state == .free) {
            if (free_idx == null) free_idx = idx;
            continue;
        }
        if ((entry.state == .active or entry.state == .completing) and entry.vmid == vmid) {
            vm_count += 1;
        }
    }
    if (vm_count >= MAX_GRANTS_PER_VM or free_idx == null) {
        stats.quota_rejected += 1;
        return null;
    }

    const gid = nextGrantIdLocked();
    grant_table[free_idx.?] = .{
        .vmid = vmid,
        .chain_head = chain_head,
        .attachment_gen = currentVmGenLocked(vmid),
        .generation = gid,
        .gpa = gpa,
        .hpa = hpa,
        .len = len,
        .direction = direction,
        .state = .active,
        .owns_staging_page = false,
        .staging_hhdm = broker_hhdm_offset,
    };
    stats.acquired += 1;
    return gid;
}

pub fn validateGrant(grant_id: u32, vmid: u32, required_len: u32, required_dir: GrantDirection) ?u64 {
    const flags = acquireLock();
    defer releaseLock(flags);

    for (&grant_table) |*entry| {
        if (entry.state == .active and entry.generation == grant_id) {
            if (entry.vmid != vmid or
                entry.attachment_gen != currentVmGenLocked(vmid) or
                entry.len < required_len or
                !directionMatches(entry.direction, required_dir))
            {
                stats.validation_rejected += 1;
                return null;
            }
            return entry.hpa;
        }
    }
    return null;
}

pub fn validateGrantForChain(vmid: u32, chain_head: u16, required_len: u32, required_dir: GrantDirection) ?u64 {
    const flags = acquireLock();
    defer releaseLock(flags);

    for (&grant_table) |*entry| {
        if (entry.state == .active and entry.vmid == vmid and entry.chain_head == chain_head) {
            if (entry.attachment_gen != currentVmGenLocked(vmid) or
                entry.len < required_len or
                !directionMatches(entry.direction, required_dir))
            {
                stats.validation_rejected += 1;
                return null;
            }
            return entry.hpa;
        }
    }
    return null;
}

pub fn releaseGrant(grant_id: u32, vmid: u32) bool {
    var reclaim: ?ReclaimInfo = null;
    var found = false;
    const flags = acquireLock();
    for (&grant_table) |*entry| {
        if ((entry.state == .active or entry.state == .completing) and
            entry.generation == grant_id and entry.vmid == vmid)
        {
            found = true;
            entry.primary_released = true;
            stats.completed += 1;
            if (entry.ro_refs == 0) {
                if (entry.owns_staging_page) {
                    reclaim = .{
                        .service_id = entry.owner_service_id,
                        .hpa = entry.hpa,
                        .hhdm = entry.staging_hhdm,
                        .iommu_mapped = entry.iommu_mapped,
                    };
                }
                entry.* = .{};
            } else {
                entry.state = .quarantined;
                stats.quarantined_pages += 1;
            }
            break;
        }
    }
    releaseLock(flags);

    if (reclaim) |info| {
        reclaimPageOutsideLock(info);
    }
    return found;
}

pub fn releaseGrantForChain(vmid: u32, chain_head: u16) bool {
    var reclaim: ?ReclaimInfo = null;
    var found = false;
    const flags = acquireLock();
    for (&grant_table) |*entry| {
        if ((entry.state == .active or entry.state == .completing) and
            entry.vmid == vmid and entry.chain_head == chain_head)
        {
            found = true;
            entry.primary_released = true;
            stats.cancelled += 1;
            if (entry.ro_refs == 0) {
                if (entry.owns_staging_page) {
                    reclaim = .{
                        .service_id = entry.owner_service_id,
                        .hpa = entry.hpa,
                        .hhdm = entry.staging_hhdm,
                        .iommu_mapped = entry.iommu_mapped,
                    };
                }
                entry.* = .{};
            } else {
                entry.state = .quarantined;
                stats.quarantined_pages += 1;
            }
            break;
        }
    }
    releaseLock(flags);

    if (reclaim) |info| {
        reclaimPageOutsideLock(info);
    }
    return found;
}

pub fn releaseAllForVm(vmid: u32) void {
    var to_reclaim: [MAX_GRANTS]ReclaimInfo = @splat(.{});
    var reclaim_count: usize = 0;

    const flags = acquireLock();
    bumpVmGenLocked(vmid);
    for (&grant_table) |*entry| {
        if (entry.state == .free or entry.vmid != vmid) continue;
        if (entry.state == .quarantined) continue;
        entry.primary_released = true;
        stats.revoked += 1;
        if (entry.ro_refs == 0) {
            if (entry.owns_staging_page) {
                to_reclaim[reclaim_count] = .{
                    .service_id = entry.owner_service_id,
                    .hpa = entry.hpa,
                    .hhdm = entry.staging_hhdm,
                    .iommu_mapped = entry.iommu_mapped,
                };
                reclaim_count += 1;
            }
            entry.* = .{};
        } else {
            entry.state = .quarantined;
            stats.quarantined_pages += 1;
        }
    }
    releaseLock(flags);

    for (to_reclaim[0..reclaim_count]) |info| {
        reclaimPageOutsideLock(info);
    }
}

pub fn getActiveCountForVm(vmid: u32) usize {
    const flags = acquireLock();
    defer releaseLock(flags);

    var count: usize = 0;
    for (&grant_table) |*entry| {
        if ((entry.state == .active or entry.state == .completing) and entry.vmid == vmid) count += 1;
    }
    return count;
}

pub fn getActiveCountForService(service_id: u32) usize {
    const flags = acquireLock();
    defer releaseLock(flags);

    var count: usize = 0;
    for (&grant_table) |*entry| {
        if ((entry.state == .active or entry.state == .completing) and entry.owner_service_id == service_id) count += 1;
    }
    return count;
}

const limine = @import("../kernel/limine.zig");

test "buffer_grant: acquire, validate direction/bounds, and release" {
    resetForTest();
    const gid = acquireGrant(1, 4, 0x1000, 0x4000_1000, 512, .read) orelse return error.TestUnexpectedResult;

    // Correct validation by grant ID
    try std.testing.expectEqual(@as(?u64, 0x4000_1000), validateGrant(gid, 1, 512, .read));

    // Correct validation by chain head
    try std.testing.expectEqual(@as(?u64, 0x4000_1000), validateGrantForChain(1, 4, 512, .read));

    // Wrong direction rejected
    try std.testing.expectEqual(@as(?u64, null), validateGrant(gid, 1, 512, .write));
    try std.testing.expectEqual(@as(?u64, null), validateGrantForChain(1, 4, 512, .write));

    // Length overrun rejected
    try std.testing.expectEqual(@as(?u64, null), validateGrant(gid, 1, 1024, .read));

    // Wrong VM rejected
    try std.testing.expectEqual(@as(?u64, null), validateGrant(gid, 2, 512, .read));

    // Active count
    try std.testing.expectEqual(@as(usize, 1), getActiveCountForVm(1));
    try std.testing.expectEqual(@as(usize, 0), getActiveCountForVm(2));

    // Release by chain
    try std.testing.expect(releaseGrantForChain(1, 4));
    try std.testing.expectEqual(@as(?u64, null), validateGrant(gid, 1, 512, .read));
    try std.testing.expectEqual(@as(usize, 0), getActiveCountForVm(1));
}

test "buffer_grant: staging lifecycle, IOMMU RO/RW, zeroing, and duplicate completion rejection" {
    const TestState = struct {
        var backing: [16][4096]u8 align(4096) = undefined;
        var map_calls: usize = 0;
        var unmap_calls: usize = 0;
        var last_map_writable: bool = false;
        var last_mapped_hpa: u64 = 0;

        fn mockMap(_: u32, phys: u64, writable: bool) bool {
            map_calls += 1;
            last_map_writable = writable;
            last_mapped_hpa = phys;
            return true;
        }
        fn mockUnmap(_: u32, phys: u64) void {
            if (phys == last_mapped_hpa) unmap_calls += 1;
        }
    };

    @memset(std.mem.asBytes(&TestState.backing), 0xA5);
    const hhdm = @intFromPtr(&TestState.backing);
    var entry = limine.MemmapEntry{
        .base = 0,
        .length = @sizeOf(@TypeOf(TestState.backing)),
        .kind = limine.MEMMAP_USABLE,
    };
    var entries = [_]*limine.MemmapEntry{&entry};
    var memmap = limine.MemmapResponse{ .revision = 0, .entry_count = 1, .entries = @ptrCast(&entries) };
    pmm.init(&memmap, hhdm);

    resetForTest();
    defer resetForTest();
    iommu_map_fn = TestState.mockMap;
    iommu_unmap_fn = TestState.mockUnmap;
    TestState.map_calls = 0;
    TestState.unmap_calls = 0;

    const free_before = pmm.getFreePages();

    // Device-read staging page (guest WRITE) must be mapped RO in IOMMU and zero-initialized.
    const rd = acquireStagingGrant(hhdm, .{
        .vmid = 1,
        .chain_head = 3,
        .owner_service_id = 7,
        .owner_service_gen = 2,
        .owner_endpoint = 4,
        .gpa = 0x2000,
        .len = 512,
        .direction = .read,
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), TestState.map_calls);
    try std.testing.expectEqual(false, TestState.last_map_writable);
    try std.testing.expectEqual(@as(usize, 1), getActiveCountForService(7));

    const stage_ptr: [*]u8 = @ptrFromInt(hhdm + rd.staging_hpa);
    for (stage_ptr[0..pmm.PAGE_SIZE]) |b| try std.testing.expectEqual(@as(u8, 0), b);
    @memset(stage_ptr[0..512], 0x5A);

    // Wrong endpoint and stale service generation rejected.
    try std.testing.expectEqual(@as(?ClaimedGrant, null), claimForCompletion(rd.grant_id, 1, 99, 2, 512, .read));
    try std.testing.expectEqual(@as(?ClaimedGrant, null), claimForCompletion(rd.grant_id, 1, 4, 1, 512, .read));

    // Valid claim succeeds; duplicate claim rejected.
    const claimed = claimForCompletion(rd.grant_id, 1, 4, 2, 512, .read) orelse return error.TestUnexpectedResult;
    try std.testing.expect(claimed.owns_staging_page);
    try std.testing.expectEqual(@as(?ClaimedGrant, null), claimForCompletion(rd.grant_id, 1, 4, 2, 512, .read));

    finishReclaim(rd.grant_id, .completed);
    try std.testing.expectEqual(@as(usize, 1), TestState.unmap_calls);
    try std.testing.expectEqual(free_before, pmm.getFreePages());
    for (stage_ptr[0..512]) |b| try std.testing.expectEqual(@as(u8, 0), b);

    // Device-write staging page (guest READ) must be mapped RW in IOMMU.
    const wr = acquireStagingGrant(hhdm, .{
        .vmid = 1,
        .chain_head = 4,
        .owner_service_id = 7,
        .owner_service_gen = 2,
        .owner_endpoint = 4,
        .gpa = 0x3000,
        .len = 1024,
        .direction = .write,
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(true, TestState.last_map_writable);
    finishReclaim(wr.grant_id, .dropped);
    try std.testing.expectEqual(free_before, pmm.getFreePages());
}

test "buffer_grant: read-only fan-out quarantine, per-VM quota, and service revocation" {
    const TestState = struct {
        var backing: [24][4096]u8 align(4096) = undefined;
    };

    @memset(std.mem.asBytes(&TestState.backing), 0);
    const hhdm = @intFromPtr(&TestState.backing);
    var entry = limine.MemmapEntry{
        .base = 0,
        .length = @sizeOf(@TypeOf(TestState.backing)),
        .kind = limine.MEMMAP_USABLE,
    };
    var entries = [_]*limine.MemmapEntry{&entry};
    var memmap = limine.MemmapResponse{ .revision = 0, .entry_count = 1, .entries = @ptrCast(&entries) };
    pmm.init(&memmap, hhdm);

    resetForTest();
    defer resetForTest();

    const free_before = pmm.getFreePages();

    // 1. Read-only fan-out allowed on .read, rejected on .write; quarantine delays free.
    const g_ro = acquireStagingGrant(hhdm, .{
        .vmid = 2,
        .chain_head = 0,
        .owner_service_id = 10,
        .owner_service_gen = 1,
        .owner_endpoint = 4,
        .gpa = 0x1000,
        .len = 512,
        .direction = .read,
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u64, g_ro.staging_hpa), acquireReadRef(g_ro.grant_id, 2, 512));
    try std.testing.expectEqual(@as(?u64, g_ro.staging_hpa), acquireReadRef(g_ro.grant_id, 2, 256));

    const g_rw = acquireStagingGrant(hhdm, .{
        .vmid = 2,
        .chain_head = 1,
        .owner_service_id = 11,
        .owner_service_gen = 1,
        .owner_endpoint = 5,
        .gpa = 0x2000,
        .len = 512,
        .direction = .write,
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u64, null), acquireReadRef(g_rw.grant_id, 2, 512));

    // Revoking service 10 quarantines g_ro without freeing or touching service 11.
    try std.testing.expectEqual(@as(usize, 1), revokeAllForService(10));
    try std.testing.expectEqual(@as(usize, 0), getActiveCountForService(10));
    try std.testing.expectEqual(@as(usize, 1), getActiveCountForService(11));
    try std.testing.expectEqual(@as(u64, 1), getStats().quarantined_pages);
    try std.testing.expectEqual(free_before - 2, pmm.getFreePages());

    // First ref drop keeps it quarantined; final ref drop reclaims it.
    try std.testing.expect(releaseReadRef(g_ro.grant_id, 2));
    try std.testing.expectEqual(@as(u64, 1), getStats().quarantined_pages);
    try std.testing.expectEqual(free_before - 2, pmm.getFreePages());

    try std.testing.expect(releaseReadRef(g_ro.grant_id, 2));
    try std.testing.expectEqual(@as(u64, 0), getStats().quarantined_pages);
    try std.testing.expectEqual(free_before - 1, pmm.getFreePages());

    // 2. Per-VM quota exhaustion (MAX_GRANTS_PER_VM).
    var i: u16 = 2;
    while (i < MAX_GRANTS_PER_VM + 1) : (i += 1) {
        try std.testing.expect(acquireStagingGrant(hhdm, .{
            .vmid = 2,
            .chain_head = i,
            .owner_service_id = 11,
            .owner_service_gen = 1,
            .owner_endpoint = 5,
            .gpa = 0x2000,
            .len = 512,
            .direction = .read,
        }) != null);
    }
    try std.testing.expectEqual(@as(?AcquiredStagingGrant, null), acquireStagingGrant(hhdm, .{
        .vmid = 2,
        .chain_head = 99,
        .owner_service_id = 11,
        .owner_service_gen = 1,
        .owner_endpoint = 5,
        .gpa = 0x2000,
        .len = 512,
        .direction = .read,
    }));

    // 3. releaseAllForVm bumps attachment generation and reclaims all staging pages.
    const gen_before = attachmentGenerationForVm(2);
    releaseAllForVm(2);
    try std.testing.expect(attachmentGenerationForVm(2) != gen_before);
    try std.testing.expectEqual(@as(usize, 0), getActiveCountForVm(2));
    try std.testing.expectEqual(free_before, pmm.getFreePages());
}
