/// storaged DIPC protocol
///
/// Endpoint: ReservedEndpoint.storaged (4)
///
/// storaged is the block-device owner. It authorizes containerd's host-local
/// metadata workflow and enforces host-assigned per-VM disk extents attached
/// by local configd.
///
/// Message format:
///   PageHeader   (lib.DIPC_HEADER_SIZE bytes)
///   BlkRequest   (request) or BlkResponse (reply)
pub const MAGIC: u32 = 0x53544F52; // 'STOR'
pub const VERSION: u16 = 1;
pub const HOST_METADATA_VMID: u32 = 0xC0DE_0001;
pub const CLUSTER_JOURNAL_VMID: u32 = 0xFFFF_FFFE;

// ---------------------------------------------------------------------------
// Request (sent TO storaged)
// ---------------------------------------------------------------------------

pub const ReqType = enum(u32) {
    /// Read sectors from the block device.
    read = 0,
    /// Write sectors to the block device.
    write = 1,
    /// Flush the write cache / ensure durability.
    flush = 4,
    /// Write sectors and do not complete until the write is flushed.
    write_fua = 17,
    /// Host control: attach a per-VM disk extent (sector = start_lba, data_len = sector_count).
    attach_vm_disk = 32,
    /// Host control: detach a per-VM disk extent.
    detach_vm_disk = 33,
    /// Host control: snapshot a per-VM disk extent at a generation (sector = generation).
    snapshot_vm_disk = 34,
    /// Host control: restore a per-VM disk extent from a snapshot generation (sector = generation).
    restore_vm_disk = 35,
    /// Host/cluster control: fence storage writes for a VM (vmid > 0) or entire node (vmid == 0) at epoch (sector).
    fence_storage = 36,
    /// Host/cluster control: stage and flush a Span-Weave immutable extent copy.
    sw_stage_extent = 37,
    /// Host/cluster control: perform a Span-Weave sentinel audit read/check.
    sw_audit_extent = 38,
    /// Host/cluster control: flush a Span-Weave repair extent copy.
    sw_repair_extent = 39,
};

/// Block I/O request.  The physical address of the data buffer (for reads:
/// destination; for writes: source) is given in data_hpa.  The kernel maps
/// this address into the DMA window before the request is issued.
pub const BlkRequest = extern struct {
    /// Request type (see ReqType).
    req_type: u32,
    _reserved: u32 = 0,
    /// Starting logical block address (512-byte sectors).
    sector: u64,
    /// Host metadata workflow ID, or a MicroVM ID with an assigned disk extent.
    vmid: u32,
    /// Virtqueue chain head index (used for VMM completions; set 0 for host).
    chain_head: u16,
    /// Number of bytes to transfer (must be a multiple of 512).
    data_len: u16,
    /// Host physical address of the data buffer.
    data_hpa: u64,
};

// ---------------------------------------------------------------------------
// Response (sent FROM storaged back to the requester's endpoint)
// ---------------------------------------------------------------------------

pub const StatusCode = enum(u8) {
    ok = 0,
    io_error = 1,
    unsupported = 2,
};

/// Block I/O completion.  storaged sends this to the endpoint stored in the
/// request's PageHeader.src after the NVMe command completes.
pub const BlkResponse = extern struct {
    /// Mirror of BlkRequest.vmid so the recipient can demultiplex.
    vmid: u32,
    /// Mirror of BlkRequest.chain_head for VMM virtqueue completion.
    chain_head: u16,
    /// Completion status.
    status: StatusCode,
    _pad: u8 = 0,
    /// Number of bytes actually transferred (may be less than requested on error).
    transferred: u32,
    _pad2: u32 = 0,
};

pub const NvmePrpPair = struct {
    prp1: u64,
    prp2: u64,
    list_entries: usize,
};

/// Build NVMe PRP1/PRP2 fields for a contiguous physical buffer `[base_phys, base_phys + byte_len)`.
/// - Within a single 4 KiB page: `prp2 = 0`
/// - Spanning 2 pages: `prp2 = second_page_phys` (direct PRP2)
/// - Spanning 3..(prp_list_buf.len + 1) pages: populates `prp_list_buf` with remaining page addresses
///   and returns `prp2 = prp_list_phys`.
pub fn buildNvmePrp(
    base_phys: u64,
    byte_len: u64,
    prp_list_phys: u64,
    prp_list_buf: ?[]u64,
) ?NvmePrpPair {
    if (base_phys == 0 or byte_len == 0) return null;
    const page_size: u64 = 4096;
    const page_off = base_phys & (page_size - 1);
    const first_chunk = page_size - page_off;
    if (byte_len <= first_chunk) {
        return .{ .prp1 = base_phys, .prp2 = 0, .list_entries = 0 };
    }
    const remaining = byte_len - first_chunk;
    const next_page = (base_phys & ~(page_size - 1)) + page_size;
    if (remaining <= page_size) {
        return .{ .prp1 = base_phys, .prp2 = next_page, .list_entries = 0 };
    }
    const extra_pages: usize = @intCast((remaining + page_size - 1) / page_size);
    const list = prp_list_buf orelse return null;
    if (prp_list_phys == 0 or (prp_list_phys & (page_size - 1)) != 0) return null;
    if (extra_pages > list.len) return null;
    for (0..extra_pages) |i| {
        list[i] = next_page + @as(u64, i) * page_size;
    }
    return .{ .prp1 = base_phys, .prp2 = prp_list_phys, .list_entries = extra_pages };
}

test "nvme PRP builder handles single-page, unaligned page-crossing, 2-page, and PRP-list transfers" {
    const std = @import("std");
    var prp_list: [512]u64 = @splat(0);
    const list_phys: u64 = 0x9000_0000;

    // 1. Single aligned 4 KiB page -> prp2 = 0
    const p1 = buildNvmePrp(0x1000_0000, 4096, list_phys, &prp_list).?;
    try std.testing.expectEqual(@as(u64, 0x1000_0000), p1.prp1);
    try std.testing.expectEqual(@as(u64, 0), p1.prp2);
    try std.testing.expectEqual(@as(usize, 0), p1.list_entries);

    // 2. Unaligned 1024-byte buffer at +0xE00 crosses into next page -> direct prp2
    const p_cross = buildNvmePrp(0x1000_0E00, 1024, list_phys, &prp_list).?;
    try std.testing.expectEqual(@as(u64, 0x1000_0E00), p_cross.prp1);
    try std.testing.expectEqual(@as(u64, 0x1000_1000), p_cross.prp2);
    try std.testing.expectEqual(@as(usize, 0), p_cross.list_entries);

    // 3. Two full pages (8 KiB) -> direct prp2
    const p2 = buildNvmePrp(0x2000_0000, 8192, list_phys, &prp_list).?;
    try std.testing.expectEqual(@as(u64, 0x2000_0000), p2.prp1);
    try std.testing.expectEqual(@as(u64, 0x2000_1000), p2.prp2);
    try std.testing.expectEqual(@as(usize, 0), p2.list_entries);

    // 4. Four full pages (16 KiB) -> PRP list with 3 entries
    const p4 = buildNvmePrp(0x3000_0000, 16384, list_phys, &prp_list).?;
    try std.testing.expectEqual(@as(u64, 0x3000_0000), p4.prp1);
    try std.testing.expectEqual(list_phys, p4.prp2);
    try std.testing.expectEqual(@as(usize, 3), p4.list_entries);
    try std.testing.expectEqual(@as(u64, 0x3000_1000), prp_list[0]);
    try std.testing.expectEqual(@as(u64, 0x3000_2000), prp_list[1]);
    try std.testing.expectEqual(@as(u64, 0x3000_3000), prp_list[2]);

    // 5. Rejects zero length, zero base, or oversized transfer
    try std.testing.expectEqual(@as(?NvmePrpPair, null), buildNvmePrp(0, 4096, list_phys, &prp_list));
    try std.testing.expectEqual(@as(?NvmePrpPair, null), buildNvmePrp(0x1000, 0, list_phys, &prp_list));
    try std.testing.expectEqual(@as(?NvmePrpPair, null), buildNvmePrp(0x1000, 514 * 4096, list_phys, &prp_list));
}
