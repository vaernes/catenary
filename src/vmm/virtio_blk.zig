const std = @import("std");
const dipc = @import("../ipc/dipc.zig");
const identity = @import("../ipc/identity.zig");
const microvm_registry = @import("microvm_registry.zig");
const pmm = @import("../kernel/pmm.zig");
const router = @import("../ipc/router.zig");
const endpoint_table = @import("../ipc/endpoint_table.zig");

/// Virtio MMIO device and block-device specific registers.
pub const VirtioReg = enum(u16) {
    MagicValue = 0x000,
    Version = 0x004,
    DeviceID = 0x008,
    VendorID = 0x00c,
    DeviceFeatures = 0x010,
    DeviceFeaturesSel = 0x014,
    DriverFeatures = 0x020,
    DriverFeaturesSel = 0x024,
    QueueSel = 0x030,
    QueueNumMax = 0x034,
    QueueNum = 0x038,
    QueueReady = 0x044,
    QueueNotify = 0x050,
    InterruptStatus = 0x060,
    InterruptACK = 0x064,
    Status = 0x070,
    QueueDescLow = 0x080,
    QueueDescHigh = 0x084,
    QueueDriverLow = 0x090,
    QueueDriverHigh = 0x094,
    QueueDeviceLow = 0x0a0,
    QueueDeviceHigh = 0x0a4,
    ConfigGeneration = 0x0fc,
    _,
};

pub const VIRTIO_MAGIC: u32 = 0x74726976; // 'virt'
pub const VIRTIO_VERSION: u32 = 2;
pub const VIRTIO_DEVICE_BLOCK: u32 = 2;
pub const VIRTIO_VENDOR_ID: u32 = 0x554d4551; // 'QEMU'

/// Virtio-blk specific config (minimal)
pub const Config = extern struct {
    capacity: u64,
    size_max: u32,
    seg_max: u32,
};

/// Virtio-blk request header (sent in DIPC payload to storaged)
pub const RequestHeader = extern struct {
    type: u32,
    _reserved: u32 = 0,
    sector: u64,
};

pub const VIRTIO_BLK_T_IN: u32 = 0;
pub const VIRTIO_BLK_T_OUT: u32 = 1;
pub const VIRTIO_BLK_T_FLUSH: u32 = 4;
pub const VIRTIO_BLK_T_FUA: u32 = 1 << 4;
pub const VIRTIO_BLK_F_FLUSH: u32 = 1 << 9;

pub const VIRTIO_BLK_S_OK: u8 = 0;
pub const VIRTIO_BLK_S_IOERR: u8 = 1;
pub const VIRTIO_BLK_S_UNSUPP: u8 = 2;

pub const VIRTQ_DESC_F_NEXT: u16 = 1;
pub const VIRTQ_DESC_F_WRITE: u16 = 2;
pub const VIRTQ_DESC_F_INDIRECT: u16 = 4;

pub const VIRTQ_AVAIL_F_NO_INTERRUPT: u16 = 1;
pub const VIRTQ_USED_F_NO_NOTIFY: u16 = 1;
pub const VIRTIO_F_EVENT_IDX: u32 = 1 << 29;

const virtio_queue_size_max: u32 = 256;

/// Per-instance virtio-blk state.
pub const DeviceInstance = struct {
    vmid: u32,
    status: u32 = 0,
    device_features_sel: u32 = 0,
    driver_features_sel: u32 = 0,
    driver_features: u32 = 0,
    selected_queue: u32 = 0,
    queues: [1]QueueState = undefined, // Blk usually has 1 request queue
    interrupt_status: u32 = 0,
    capacity_sectors: u64 = 2048, // 1 MiB per-VM disk extent (matches partition_metadata.VM_DISK_SECTORS)

    pub fn hasEventIdx(self: *const DeviceInstance) bool {
        return (self.driver_features & VIRTIO_F_EVENT_IDX) != 0;
    }
};

pub const QueueState = struct {
    ready: bool = false,
    num: u32 = 0,
    desc_addr: u64 = 0,
    driver_addr: u64 = 0,
    device_addr: u64 = 0,
    last_avail_idx: u16 = 0,
    last_used_idx: u16 = 0,
};

var instances: [microvm_registry.TARGET_INSTANCES]DeviceInstance = undefined;
var initialized: bool = false;

pub fn init() void {
    for (&instances) |*inst| {
        inst.* = .{ .vmid = 0 };
    }
    initialized = true;
}

pub fn getInstance(vmid: u32) ?*DeviceInstance {
    if (!initialized) init();
    for (&instances) |*inst| {
        if (inst.vmid == vmid) return inst;
        if (inst.vmid == 0) {
            inst.vmid = vmid;
            for (&inst.queues) |*q| {
                q.* = .{};
            }
            return inst;
        }
    }
    return null;
}

pub fn resetInstance(vmid: u32) void {
    const buffer_grant = @import("buffer_grant.zig");
    buffer_grant.releaseAllForVm(vmid);
    if (!initialized) return;
    for (&instances) |*inst| {
        if (inst.vmid == vmid) {
            inst.* = .{ .vmid = 0 };
        }
    }
}

pub fn handleRead(vmid: u32, offset: u64) u32 {
    const inst = getInstance(vmid) orelse return 0xFFFFFFFF;
    if (offset >= 0x100) {
        // Handle Config space (0x100+)
        const cfg_off = offset - 0x100;
        if (cfg_off == 0) return @as(u32, @truncate(inst.capacity_sectors));
        if (cfg_off == 4) return @as(u32, @truncate(inst.capacity_sectors >> 32));
        return 0;
    }

    const reg: VirtioReg = @fromBackingInt(@intCast(@as(u16, @truncate(offset))));
    return switch (reg) {
        .MagicValue => VIRTIO_MAGIC,
        .Version => VIRTIO_VERSION,
        .DeviceID => VIRTIO_DEVICE_BLOCK,
        .VendorID => VIRTIO_VENDOR_ID,
        .DeviceFeatures => if (inst.device_features_sel == 0) VIRTIO_F_EVENT_IDX | VIRTIO_BLK_F_FLUSH else 0,
        .QueueNumMax => virtio_queue_size_max,
        .QueueReady => if (inst.selected_queue < 1) (if (inst.queues[0].ready) @as(u32, 1) else 0) else 0,
        .InterruptStatus => inst.interrupt_status,
        .Status => inst.status,
        .ConfigGeneration => 0,
        else => 0,
    };
}

pub fn handleWrite(vmid: u32, offset: u64, val: u32) void {
    const inst = getInstance(vmid) orelse return;
    if (offset >= 0x100) return; // Read-only config for now

    const reg: VirtioReg = @fromBackingInt(@intCast(@as(u16, @truncate(offset))));
    switch (reg) {
        .DeviceFeaturesSel => inst.device_features_sel = val,
        .DriverFeaturesSel => inst.driver_features_sel = val,
        .DriverFeatures => {
            if (inst.driver_features_sel == 0) {
                inst.driver_features = val & (VIRTIO_F_EVENT_IDX | VIRTIO_BLK_F_FLUSH);
            }
        },
        .QueueSel => inst.selected_queue = val,
        .QueueNum => {
            if (inst.selected_queue < 1) inst.queues[0].num = if (val <= virtio_queue_size_max) val else 0;
        },
        .QueueReady => {
            if (inst.selected_queue < 1) inst.queues[0].ready = (val != 0);
        },
        .QueueNotify => {
            const microvm_bridge = @import("microvm_bridge.zig");
            microvm_bridge.routeVirtioBlkNotify(vmid, @as(u16, @truncate(val)));
        },
        .InterruptACK => inst.interrupt_status &= ~val,
        .Status => {
            inst.status = val;
            if (val == 0) {
                inst.device_features_sel = 0;
                inst.driver_features_sel = 0;
                inst.driver_features = 0;
                inst.selected_queue = 0;
                inst.interrupt_status = 0;
                for (&inst.queues) |*q| q.* = .{};
            }
        },
        .QueueDescLow => {
            if (inst.selected_queue < 1) inst.queues[0].desc_addr = (inst.queues[0].desc_addr & 0xFFFFFFFF_00000000) | val;
        },
        .QueueDescHigh => {
            if (inst.selected_queue < 1) inst.queues[0].desc_addr = (inst.queues[0].desc_addr & 0x00000000_FFFFFFFF) | (@as(u64, val) << 32);
        },
        .QueueDriverLow => {
            if (inst.selected_queue < 1) inst.queues[0].driver_addr = (inst.queues[0].driver_addr & 0xFFFFFFFF_00000000) | val;
        },
        .QueueDriverHigh => {
            if (inst.selected_queue < 1) inst.queues[0].driver_addr = (inst.queues[0].driver_addr & 0x00000000_FFFFFFFF) | (@as(u64, val) << 32);
        },
        .QueueDeviceLow => {
            if (inst.selected_queue < 1) inst.queues[0].device_addr = (inst.queues[0].device_addr & 0xFFFFFFFF_00000000) | val;
        },
        .QueueDeviceHigh => {
            if (inst.selected_queue < 1) inst.queues[0].device_addr = (inst.queues[0].device_addr & 0x00000000_FFFFFFFF) | (@as(u64, val) << 32);
        },
        else => {},
    }
}

/// Virtio-PCI v1.0 (`virtio_pci_common_cfg`) read/write handlers mapped at BAR0+0x0800.
pub fn handlePciCommonRead(vmid: u32, offset: u64) u32 {
    const inst = getInstance(vmid) orelse return 0;
    const off: u32 = @truncate(offset);
    return switch (off) {
        0x00 => inst.device_features_sel,
        0x04 => if (inst.device_features_sel == 0) (VIRTIO_F_EVENT_IDX | VIRTIO_BLK_F_FLUSH) else 0,
        0x08 => inst.driver_features_sel,
        0x0C => if (inst.driver_features_sel == 0) inst.driver_features else 0,
        0x10 => 0xFFFF | (@as(u32, 1) << 16), // config_msix_vector=0xFFFF, num_queues=1
        0x12 => 1,
        0x14 => inst.status & 0xFF,
        0x16 => inst.selected_queue,
        0x18 => if (inst.selected_queue < 1) inst.queues[0].num else 0,
        0x1A => 0xFFFF,
        0x1C => if (inst.selected_queue < 1 and inst.queues[0].ready) 1 else 0,
        0x1E => 0,
        0x20 => if (inst.selected_queue < 1) @truncate(inst.queues[0].desc_addr) else 0,
        0x24 => if (inst.selected_queue < 1) @truncate(inst.queues[0].desc_addr >> 32) else 0,
        0x28 => if (inst.selected_queue < 1) @truncate(inst.queues[0].driver_addr) else 0,
        0x2C => if (inst.selected_queue < 1) @truncate(inst.queues[0].driver_addr >> 32) else 0,
        0x30 => if (inst.selected_queue < 1) @truncate(inst.queues[0].device_addr) else 0,
        0x34 => if (inst.selected_queue < 1) @truncate(inst.queues[0].device_addr >> 32) else 0,
        else => 0,
    };
}

pub fn handlePciCommonWrite(vmid: u32, offset: u64, value: u32) void {
    const inst = getInstance(vmid) orelse return;
    const off: u32 = @truncate(offset);
    switch (off) {
        0x00 => inst.device_features_sel = value,
        0x08 => inst.driver_features_sel = value,
        0x0C => {
            if (inst.driver_features_sel == 0) {
                inst.driver_features = value & (VIRTIO_F_EVENT_IDX | VIRTIO_BLK_F_FLUSH);
            }
        },
        0x14 => handleWrite(vmid, @backingInt(VirtioReg.Status), value & 0xFF),
        0x16 => inst.selected_queue = value & 0xFFFF,
        0x18 => {
            if (inst.selected_queue < 1) {
                const qn = value & 0xFFFF;
                inst.queues[0].num = if (qn <= virtio_queue_size_max) qn else 0;
            }
        },
        0x1C => {
            if (inst.selected_queue < 1) {
                inst.queues[0].ready = (value & 0xFFFF) != 0;
            }
        },
        0x20 => handleWrite(vmid, @backingInt(VirtioReg.QueueDescLow), value),
        0x24 => handleWrite(vmid, @backingInt(VirtioReg.QueueDescHigh), value),
        0x28 => handleWrite(vmid, @backingInt(VirtioReg.QueueDriverLow), value),
        0x2C => handleWrite(vmid, @backingInt(VirtioReg.QueueDriverHigh), value),
        0x30 => handleWrite(vmid, @backingInt(VirtioReg.QueueDeviceLow), value),
        0x34 => handleWrite(vmid, @backingInt(VirtioReg.QueueDeviceHigh), value),
        else => {},
    }
}

pub fn handlePciIsrRead(vmid: u32) u32 {
    const inst = getInstance(vmid) orelse return 0;
    const st = inst.interrupt_status;
    inst.interrupt_status = 0;
    return st;
}

/// Unified BAR0 dispatcher: serves Virtio-MMIO v2 at `0x0000..0x01FF` and
/// Virtio-PCI v1.0 caps at `0x0800..0x0BFF` without overlapping.
pub fn handleBar0Read(vmid: u32, offset: u64) u32 {
    const off = offset & 0xFFF;
    if (off >= 0x0800 and off < 0x0838) return handlePciCommonRead(vmid, off - 0x0800);
    if (off >= 0x0A00 and off < 0x0A04) return handlePciIsrRead(vmid);
    if (off >= 0x0B00 and off < 0x0B40) return handleRead(vmid, 0x100 + (off - 0x0B00));
    return handleRead(vmid, off);
}

pub fn handleBar0Write(vmid: u32, offset: u64, value: u32) void {
    const off = offset & 0xFFF;
    if (off >= 0x0800 and off < 0x0838) {
        handlePciCommonWrite(vmid, off - 0x0800, value);
        return;
    }
    if (off >= 0x0900 and off < 0x0904) {
        handleWrite(vmid, @backingInt(VirtioReg.QueueNotify), value & 0xFFFF);
        return;
    }
    handleWrite(vmid, off, value);
}

test "virtio-blk advertises and masks flush feature negotiation" {
    init();
    const vmid: u32 = 0xF1;
    const features = handleRead(vmid, @backingInt(VirtioReg.DeviceFeatures));
    try std.testing.expect(features & VIRTIO_BLK_F_FLUSH != 0);

    handleWrite(vmid, @backingInt(VirtioReg.DriverFeaturesSel), 0);
    handleWrite(vmid, @backingInt(VirtioReg.DriverFeatures), VIRTIO_BLK_F_FLUSH | 0x8000_0000);
    const inst = getInstance(vmid).?;
    try std.testing.expectEqual(VIRTIO_BLK_F_FLUSH, inst.driver_features);
}

test "virtio-blk Virtio-PCI v1.0 BAR0 common/isr/device config dispatch" {
    init();
    const vmid: u32 = 0xF2;
    const inst = getInstance(vmid).?;

    try std.testing.expectEqual(@as(u32, 1), handleBar0Read(vmid, 0x0812));
    handleBar0Write(vmid, 0x0800, 0);
    try std.testing.expect((handleBar0Read(vmid, 0x0804) & VIRTIO_BLK_F_FLUSH) != 0);
    handleBar0Write(vmid, 0x0808, 0);
    handleBar0Write(vmid, 0x080C, VIRTIO_BLK_F_FLUSH | 0x8000_0000);
    try std.testing.expectEqual(VIRTIO_BLK_F_FLUSH, inst.driver_features);

    handleBar0Write(vmid, 0x0816, 0);
    handleBar0Write(vmid, 0x0818, 8);
    handleBar0Write(vmid, 0x0820, 0x2000);
    handleBar0Write(vmid, 0x081C, 1);
    try std.testing.expect(inst.queues[0].ready);
    try std.testing.expectEqual(@as(u32, 8), inst.queues[0].num);
    try std.testing.expectEqual(@as(u64, 0x2000), inst.queues[0].desc_addr);

    inst.interrupt_status = 1;
    try std.testing.expectEqual(@as(u32, 1), handleBar0Read(vmid, 0x0A00));
    try std.testing.expectEqual(@as(u32, 0), handleBar0Read(vmid, 0x0A00));
    try std.testing.expectEqual(handleRead(vmid, 0x100), handleBar0Read(vmid, 0x0B00));
}
