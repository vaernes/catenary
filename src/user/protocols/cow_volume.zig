const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Bounded Thin-Provisioned Copy-on-Write Extent Volume Manager.
/// Manages fixed-size extents across logical virtual volumes with reference-counted
/// O(1) snapshots and write-break CoW allocation, enabling crash-safe local VM disks
/// and container layer volumes without dynamic heap allocation.

pub const EXTENT_SECTORS: u32 = 128; // 64 KiB per extent
pub const MAX_PHYS_EXTENTS: usize = 256;
pub const MAX_VOLUMES: usize = 16;
pub const MAX_LOGICAL_EXTENTS: usize = 64;
pub const UNMAPPED: u16 = 0xFFFF;
pub const METADATA_MAGIC: u32 = 0x434F5731; // "COW1"
pub const METADATA_PAGE_BYTES: usize = 4096;

pub const CowError = error{
    InvalidVolume,
    OutOfRange,
    NoFreeExtents,
};

pub const WriteAction = struct {
    phys_extent: u16,
    copy_from: ?u16,
};

pub const Volume = struct {
    in_use: bool = false,
    id: u32 = 0,
    logical_extents: u32 = 0,
    map: [MAX_LOGICAL_EXTENTS]u16 = @splat(UNMAPPED),
};

pub const CowPool = struct {
    refcount: [MAX_PHYS_EXTENTS]u16 = @splat(0),
    volumes: [MAX_VOLUMES]Volume = @splat(.{}),
    next_vol_id: u32 = 1,

    pub fn usedPhysicalExtents(self: *const CowPool) usize {
        var count: usize = 0;
        for (self.refcount) |rc| {
            if (rc > 0) count += 1;
        }
        return count;
    }

    fn allocPhysicalExtent(self: *CowPool) CowError!u16 {
        for (&self.refcount, 0..) |*rc, i| {
            if (rc.* == 0) {
                rc.* = 1;
                return @intCast(i);
            }
        }
        return error.NoFreeExtents;
    }

    fn findVolume(self: *CowPool, vol_id: u32) ?*Volume {
        if (vol_id == 0) return null;
        for (&self.volumes) |*v| {
            if (v.in_use and v.id == vol_id) return v;
        }
        return null;
    }

    fn findVolumeConst(self: *const CowPool, vol_id: u32) ?*const Volume {
        if (vol_id == 0) return null;
        for (&self.volumes) |*v| {
            if (v.in_use and v.id == vol_id) return v;
        }
        return null;
    }

    /// Create a thin-provisioned CoW volume (0 physical extents allocated upfront).
    pub fn createVolume(self: *CowPool, logical_extents: u32) ?u32 {
        if (logical_extents == 0 or logical_extents > MAX_LOGICAL_EXTENTS) return null;
        for (&self.volumes) |*v| {
            if (!v.in_use) {
                const id = self.next_vol_id;
                self.next_vol_id +%= 1;
                if (self.next_vol_id == 0) self.next_vol_id = 1;
                v.* = .{
                    .in_use = true,
                    .id = id,
                    .logical_extents = logical_extents,
                };
                return id;
            }
        }
        return null;
    }

    /// Look up the physical extent backing `logical_idx` (or `null` if unallocated zero hole).
    pub fn readExtent(self: *const CowPool, vol_id: u32, logical_idx: u32) ?u16 {
        const vol = self.findVolumeConst(vol_id) orelse return null;
        if (logical_idx >= vol.logical_extents) return null;
        const p = vol.map[logical_idx];
        return if (p == UNMAPPED) null else p;
    }

    /// Resolve a write to `logical_idx`:
    /// - unmapped -> allocates fresh physical extent (`copy_from = null`)
    /// - refcount == 1 -> in-place write (`copy_from = null`)
    /// - refcount > 1 -> CoW write-break: allocates new physical extent and returns `copy_from = old_phys`
    pub fn writeExtent(self: *CowPool, vol_id: u32, logical_idx: u32) CowError!WriteAction {
        const vol = self.findVolume(vol_id) orelse return error.InvalidVolume;
        if (logical_idx >= vol.logical_extents) return error.OutOfRange;

        const cur = vol.map[logical_idx];
        if (cur == UNMAPPED) {
            const p = try self.allocPhysicalExtent();
            vol.map[logical_idx] = p;
            return .{ .phys_extent = p, .copy_from = null };
        }
        if (self.refcount[cur] == 1) {
            return .{ .phys_extent = cur, .copy_from = null };
        }

        const new_p = try self.allocPhysicalExtent();
        self.refcount[cur] -= 1;
        vol.map[logical_idx] = new_p;
        return .{ .phys_extent = new_p, .copy_from = cur };
    }

    /// Create an O(1) reference-counted CoW snapshot clone of `src_vol_id`.
    pub fn cloneSnapshot(self: *CowPool, src_vol_id: u32) ?u32 {
        const src_idx: usize = for (&self.volumes, 0..) |*v, i| {
            if (v.in_use and v.id == src_vol_id) break i;
        } else return null;

        const dst_idx: usize = for (&self.volumes, 0..) |*v, i| {
            if (!v.in_use) break i;
        } else return null;

        const id = self.next_vol_id;
        self.next_vol_id +%= 1;
        if (self.next_vol_id == 0) self.next_vol_id = 1;

        var cloned = self.volumes[src_idx];
        cloned.id = id;
        for (0..cloned.logical_extents) |li| {
            const p = cloned.map[li];
            if (p != UNMAPPED) {
                self.refcount[p] += 1;
            }
        }
        self.volumes[dst_idx] = cloned;
        return id;
    }

    /// Delete a volume or snapshot, decrementing refcounts and freeing unshared extents.
    pub fn deleteVolume(self: *CowPool, vol_id: u32) bool {
        const vol = self.findVolume(vol_id) orelse return false;
        for (0..vol.logical_extents) |li| {
            const p = vol.map[li];
            if (p != UNMAPPED and self.refcount[p] > 0) {
                self.refcount[p] -= 1;
            }
        }
        vol.* = .{};
        return true;
    }

    /// Serialize CoW pool state into a 4 KiB page protected by SHA-256.
    pub fn serializeMetadata(self: *const CowPool, out: *[METADATA_PAGE_BYTES]u8) void {
        @memset(out, 0);
        std.mem.writeInt(u32, out[0..4], METADATA_MAGIC, .little);
        std.mem.writeInt(u32, out[4..8], self.next_vol_id, .little);
        var pos: usize = 16;
        for (self.refcount) |rc| {
            std.mem.writeInt(u16, out[pos..][0..2], rc, .little);
            pos += 2;
        }
        for (self.volumes) |v| {
            out[pos] = if (v.in_use) 1 else 0;
            pos += 4;
            std.mem.writeInt(u32, out[pos..][0..4], v.id, .little);
            pos += 4;
            std.mem.writeInt(u32, out[pos..][0..4], v.logical_extents, .little);
            pos += 4;
            for (v.map) |ext| {
                std.mem.writeInt(u16, out[pos..][0..2], ext, .little);
                pos += 2;
            }
        }
        var digest: [32]u8 = undefined;
        Sha256.hash(out[0 .. METADATA_PAGE_BYTES - 32], &digest, .{});
        @memcpy(out[METADATA_PAGE_BYTES - 32 ..], &digest);
    }

    /// Verify magic and SHA-256 digest and restore CoW pool state from a 4 KiB page.
    pub fn deserializeMetadata(self: *CowPool, raw: *const [METADATA_PAGE_BYTES]u8) bool {
        if (std.mem.readInt(u32, raw[0..4], .little) != METADATA_MAGIC) return false;
        var expected: [32]u8 = undefined;
        Sha256.hash(raw[0 .. METADATA_PAGE_BYTES - 32], &expected, .{});
        if (!std.mem.eql(u8, &expected, raw[METADATA_PAGE_BYTES - 32 ..])) return false;

        var parsed = CowPool{
            .next_vol_id = std.mem.readInt(u32, raw[4..8], .little),
        };
        if (parsed.next_vol_id == 0) parsed.next_vol_id = 1;
        var pos: usize = 16;
        for (&parsed.refcount) |*rc| {
            rc.* = std.mem.readInt(u16, raw[pos..][0..2], .little);
            pos += 2;
        }
        for (&parsed.volumes) |*v| {
            v.in_use = raw[pos] != 0;
            pos += 4;
            v.id = std.mem.readInt(u32, raw[pos..][0..4], .little);
            pos += 4;
            v.logical_extents = std.mem.readInt(u32, raw[pos..][0..4], .little);
            pos += 4;
            if (v.logical_extents > MAX_LOGICAL_EXTENTS) return false;
            for (&v.map) |*ext| {
                const e = std.mem.readInt(u16, raw[pos..][0..2], .little);
                if (e != UNMAPPED and e >= MAX_PHYS_EXTENTS) return false;
                ext.* = e;
                pos += 2;
            }
        }
        self.* = parsed;
        return true;
    }
};

test "cow_volume: thin provisioning, O(1) snapshot clone, CoW write-break, and extent reclamation" {
    var pool = CowPool{};

    // Thin provisioning starts with 0 physical extents allocated
    const base_vol = pool.createVolume(8) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), pool.usedPhysicalExtents());
    try std.testing.expectEqual(@as(?u16, null), pool.readExtent(base_vol, 0));

    // Initial write allocates 1 extent; second write on same extent stays in-place
    const w0 = try pool.writeExtent(base_vol, 0);
    try std.testing.expectEqual(@as(?u16, null), w0.copy_from);
    try std.testing.expectEqual(@as(usize, 1), pool.usedPhysicalExtents());
    const w0_again = try pool.writeExtent(base_vol, 0);
    try std.testing.expectEqual(w0.phys_extent, w0_again.phys_extent);
    try std.testing.expectEqual(@as(?u16, null), w0_again.copy_from);

    // Snapshot shares extent 0 without allocating any new physical extent
    const snap = pool.cloneSnapshot(base_vol) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), pool.usedPhysicalExtents());
    try std.testing.expectEqual(@as(?u16, w0.phys_extent), pool.readExtent(snap, 0));
    try std.testing.expectEqual(@as(u16, 2), pool.refcount[w0.phys_extent]);

    // Writing to base_vol extent 0 triggers CoW write-break while snapshot keeps original extent
    const w0_cow = try pool.writeExtent(base_vol, 0);
    try std.testing.expect(w0_cow.phys_extent != w0.phys_extent);
    try std.testing.expectEqual(@as(?u16, w0.phys_extent), w0_cow.copy_from);
    try std.testing.expectEqual(@as(?u16, w0.phys_extent), pool.readExtent(snap, 0));
    try std.testing.expectEqual(@as(usize, 2), pool.usedPhysicalExtents());

    // Deleting base_vol leaves snapshot's extent intact; deleting snapshot frees everything
    try std.testing.expect(pool.deleteVolume(base_vol));
    try std.testing.expectEqual(@as(usize, 1), pool.usedPhysicalExtents());
    try std.testing.expect(pool.deleteVolume(snap));
    try std.testing.expectEqual(@as(usize, 0), pool.usedPhysicalExtents());
}

test "cow_volume: metadata serialization round-trips state and rejects SHA-256 corruption" {
    var pool = CowPool{};
    const v1 = pool.createVolume(4) orelse return error.TestUnexpectedResult;
    const w0 = try pool.writeExtent(v1, 2);
    const snap = pool.cloneSnapshot(v1) orelse return error.TestUnexpectedResult;

    var page: [METADATA_PAGE_BYTES]u8 = undefined;
    pool.serializeMetadata(&page);

    var restored = CowPool{};
    try std.testing.expect(restored.deserializeMetadata(&page));
    try std.testing.expectEqual(@as(?u16, w0.phys_extent), restored.readExtent(v1, 2));
    try std.testing.expectEqual(@as(?u16, w0.phys_extent), restored.readExtent(snap, 2));
    try std.testing.expectEqual(@as(u16, 2), restored.refcount[w0.phys_extent]);

    // Flipping any byte must fail SHA-256 verification and preserve current state.
    page[42] ^= 0xFF;
    try std.testing.expect(!restored.deserializeMetadata(&page));
}
