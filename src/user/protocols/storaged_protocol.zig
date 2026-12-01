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
