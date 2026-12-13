const std = @import("std");
const entropy = @import("../kernel/entropy.zig");

/// Virtio-MMIO v2 Entropy Device (VIRTIO_ID_RNG = 4).
/// Provides hardware-backed conditioned CSPRNG bytes to Linux MicroVMs
/// via a single request virtqueue (queue 0) without blocking guest crng init.

pub const MMIO_BASE_GPA: u64 = 0xD000_2000;
pub const MMIO_SIZE: u64 = 0x1000;

pub const VIRTIO_MMIO_MAGIC: u32 = 0x7472_6976; // "virt"
pub const VIRTIO_MMIO_VERSION: u32 = 2;
pub const VIRTIO_DEVICE_ID_RNG: u32 = 4;
pub const VIRTIO_VENDOR_ID: u32 = 0x4341_5445; // "CATE"

pub const VIRTIO_F_VERSION_1: u64 = 1 << 32;
pub const VIRTQ_DESC_F_WRITE: u16 = 2;

const MAX_VMS: usize = 8;
const QUEUE_NUM_MAX: u32 = 16;
const MAX_ENTROPY_BYTES_PER_DESC: u32 = 4096;

pub const QueueState = struct {
    num: u32 = 0,
    ready: bool = false,
    desc_addr: u64 = 0,
    driver_addr: u64 = 0,
    device_addr: u64 = 0,
    last_avail_idx: u16 = 0,
    last_used_idx: u16 = 0,
};

pub const DeviceInstance = struct {
    in_use: bool = false,
    vmid: u32 = 0,
    device_features_sel: u32 = 0,
    driver_features_sel: u32 = 0,
    driver_features: u64 = 0,
    queue_sel: u32 = 0,
    status: u32 = 0,
    interrupt_status: u32 = 0,
    queue: QueueState = .{},
    bytes_served: u64 = 0,
};

var instances: [MAX_VMS]DeviceInstance = @splat(.{});

pub fn init() void {
    instances = @splat(.{});
}

pub fn getInstance(vmid: u32) ?*DeviceInstance {
    if (vmid == 0 or vmid > MAX_VMS) return null;
    const slot = &instances[vmid - 1];
    if (!slot.in_use) {
        slot.* = .{ .in_use = true, .vmid = vmid };
    }
    return slot;
}

pub fn resetInstance(vmid: u32) void {
    if (vmid == 0 or vmid > MAX_VMS) return;
    instances[vmid - 1] = .{};
}

pub fn mmioRead(vmid: u32, offset: u64) u32 {
    const inst = getInstance(vmid) orelse return 0;
    return switch (offset) {
        0x000 => VIRTIO_MMIO_MAGIC,
        0x004 => VIRTIO_MMIO_VERSION,
        0x008 => VIRTIO_DEVICE_ID_RNG,
        0x00C => VIRTIO_VENDOR_ID,
        0x010 => blk: {
            const feats = VIRTIO_F_VERSION_1;
            break :blk if (inst.device_features_sel == 0)
                @truncate(feats)
            else if (inst.device_features_sel == 1)
                @truncate(feats >> 32)
            else
                0;
        },
        0x034 => if (inst.queue_sel == 0) QUEUE_NUM_MAX else 0,
        0x044 => if (inst.queue_sel == 0 and inst.queue.ready) 1 else 0,
        0x060 => inst.interrupt_status,
        0x070 => inst.status,
        0x0FC => 0, // config generation
        else => 0,
    };
}

/// Handles a Virtio-MMIO write. Returns `true` if `QUEUE_NOTIFY` (0x050) was kicked for queue 0.
pub fn mmioWrite(vmid: u32, offset: u64, val: u32) bool {
    const inst = getInstance(vmid) orelse return false;
    switch (offset) {
        0x014 => inst.device_features_sel = val,
        0x020 => {
            if (inst.driver_features_sel == 0) {
                inst.driver_features = (inst.driver_features & 0xFFFF_FFFF_0000_0000) | val;
            } else if (inst.driver_features_sel == 1) {
                inst.driver_features = (inst.driver_features & 0x0000_0000_FFFF_FFFF) | (@as(u64, val) << 32);
            }
        },
        0x024 => inst.driver_features_sel = val,
        0x030 => inst.queue_sel = val,
        0x038 => if (inst.queue_sel == 0 and val <= QUEUE_NUM_MAX) {
            inst.queue.num = val;
        },
        0x044 => if (inst.queue_sel == 0) {
            inst.queue.ready = (val != 0);
        },
        0x050 => {
            if (val == 0 and inst.queue.ready and inst.queue.num > 0) {
                return true;
            }
        },
        0x064 => inst.interrupt_status &= ~val,
        0x070 => {
            if (val == 0) {
                inst.* = .{ .in_use = true, .vmid = vmid };
            } else {
                inst.status = val;
            }
        },
        0x080 => if (inst.queue_sel == 0) {
            inst.queue.desc_addr = (inst.queue.desc_addr & 0xFFFF_FFFF_0000_0000) | val;
        },
        0x084 => if (inst.queue_sel == 0) {
            inst.queue.desc_addr = (inst.queue.desc_addr & 0x0000_0000_FFFF_FFFF) | (@as(u64, val) << 32);
        },
        0x090 => if (inst.queue_sel == 0) {
            inst.queue.driver_addr = (inst.queue.driver_addr & 0xFFFF_FFFF_0000_0000) | val;
        },
        0x094 => if (inst.queue_sel == 0) {
            inst.queue.driver_addr = (inst.queue.driver_addr & 0x0000_0000_FFFF_FFFF) | (@as(u64, val) << 32);
        },
        0x0A0 => if (inst.queue_sel == 0) {
            inst.queue.device_addr = (inst.queue.device_addr & 0xFFFF_FFFF_0000_0000) | val;
        },
        0x0A4 => if (inst.queue_sel == 0) {
            inst.queue.device_addr = (inst.queue.device_addr & 0x0000_0000_FFFF_FFFF) | (@as(u64, val) << 32);
        },
        else => {},
    }
    return false;
}

pub const TranslateFn = *const fn (vmid: u32, gpa: u64) ?u64;

fn readGuestBytes(hhdm: u64, vmid: u32, translate: TranslateFn, gpa: u64, out: []u8) bool {
    var done: usize = 0;
    while (done < out.len) {
        const cur = gpa + done;
        const page_off: usize = @intCast(cur & 0xFFF);
        const chunk = @min(4096 - page_off, out.len - done);
        const hpa = translate(vmid, cur & ~@as(u64, 0xFFF)) orelse return false;
        const src: [*]const u8 = @ptrFromInt(hhdm + hpa + page_off);
        @memcpy(out[done .. done + chunk], src[0..chunk]);
        done += chunk;
    }
    return true;
}

fn writeGuestBytes(hhdm: u64, vmid: u32, translate: TranslateFn, gpa: u64, data: []const u8) bool {
    var done: usize = 0;
    while (done < data.len) {
        const cur = gpa + done;
        const page_off: usize = @intCast(cur & 0xFFF);
        const chunk = @min(4096 - page_off, data.len - done);
        const hpa = translate(vmid, cur & ~@as(u64, 0xFFF)) orelse return false;
        const dst: [*]u8 = @ptrFromInt(hhdm + hpa + page_off);
        @memcpy(dst[0..chunk], data[done .. done + chunk]);
        done += chunk;
    }
    return true;
}

/// Process all newly available descriptors on queue 0, filling each writable
/// guest buffer with conditioned CSPRNG bytes and advancing the used ring.
/// Returns the number of descriptors completed.
pub fn processQueue(hhdm: u64, vmid: u32, translate: TranslateFn) usize {
    const inst = getInstance(vmid) orelse return 0;
    const q = &inst.queue;
    if (!q.ready or q.num == 0 or q.num > QUEUE_NUM_MAX) return 0;

    var avail_idx_bytes: [2]u8 = undefined;
    if (!readGuestBytes(hhdm, vmid, translate, q.driver_addr + 2, &avail_idx_bytes)) return 0;
    const avail_idx = std.mem.readInt(u16, &avail_idx_bytes, .little);

    var completed: usize = 0;
    while (q.last_avail_idx != avail_idx and completed < q.num) {
        const ring_slot: u64 = q.last_avail_idx % @as(u16, @intCast(q.num));
        var head_bytes: [2]u8 = undefined;
        if (!readGuestBytes(hhdm, vmid, translate, q.driver_addr + 4 + ring_slot * 2, &head_bytes)) break;
        const desc_idx = std.mem.readInt(u16, &head_bytes, .little);
        q.last_avail_idx +%= 1;
        if (desc_idx >= q.num) continue;

        var desc_raw: [16]u8 = undefined;
        if (!readGuestBytes(hhdm, vmid, translate, q.desc_addr + @as(u64, desc_idx) * 16, &desc_raw)) break;
        const buf_gpa = std.mem.readInt(u64, desc_raw[0..8], .little);
        const buf_len = std.mem.readInt(u32, desc_raw[8..12], .little);
        const flags = std.mem.readInt(u16, desc_raw[12..14], .little);

        var written: u32 = 0;
        if ((flags & VIRTQ_DESC_F_WRITE) != 0 and buf_len > 0) {
            const capped: usize = @intCast(@min(buf_len, MAX_ENTROPY_BYTES_PER_DESC));
            var tmp: [256]u8 = undefined;
            var off: usize = 0;
            var ok = true;
            while (off < capped) {
                const chunk = @min(tmp.len, capped - off);
                entropy.fillBytes(tmp[0..chunk]);
                if (!writeGuestBytes(hhdm, vmid, translate, buf_gpa + off, tmp[0..chunk])) {
                    ok = false;
                    break;
                }
                off += chunk;
            }
            if (ok) {
                written = @intCast(capped);
                inst.bytes_served += capped;
            }
        }

        // Write used ring entry (id: u32, len: u32) and increment used.idx
        const used_slot: u64 = q.last_used_idx % @as(u16, @intCast(q.num));
        var used_elem: [8]u8 = undefined;
        std.mem.writeInt(u32, used_elem[0..4], desc_idx, .little);
        std.mem.writeInt(u32, used_elem[4..8], written, .little);
        if (!writeGuestBytes(hhdm, vmid, translate, q.device_addr + 4 + used_slot * 8, &used_elem)) break;

        q.last_used_idx +%= 1;
        var used_idx_bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &used_idx_bytes, q.last_used_idx, .little);
        if (!writeGuestBytes(hhdm, vmid, translate, q.device_addr + 2, &used_idx_bytes)) break;

        inst.interrupt_status |= 1;
        completed += 1;
    }
    return completed;
}

test "virtio-rng MMIO handshake and descriptor entropy fill" {
    const TestMem = struct {
        var backing: [4][4096]u8 align(4096) = undefined;
        fn translate(_: u32, gpa: u64) ?u64 {
            const page = gpa & ~@as(u64, 0xFFF);
            return switch (page) {
                0x1000 => 0,
                0x2000 => 4096,
                else => null,
            };
        }
    };

    @memset(std.mem.asBytes(&TestMem.backing), 0);
    init();
    entropy.init(0xA5A5_5A5A_1122_3344);

    // MMIO identification
    try std.testing.expectEqual(VIRTIO_MMIO_MAGIC, mmioRead(1, 0x000));
    try std.testing.expectEqual(VIRTIO_MMIO_VERSION, mmioRead(1, 0x004));
    try std.testing.expectEqual(VIRTIO_DEVICE_ID_RNG, mmioRead(1, 0x008));

    // Configure queue 0
    _ = mmioWrite(1, 0x030, 0);
    _ = mmioWrite(1, 0x038, 8);
    _ = mmioWrite(1, 0x080, 0x1000); // desc_addr
    _ = mmioWrite(1, 0x090, 0x1200); // driver_addr (avail)
    _ = mmioWrite(1, 0x0A0, 0x1400); // device_addr (used)
    _ = mmioWrite(1, 0x044, 1); // queue_ready = 1

    // Descriptor 0: writable 64-byte buffer at GPA 0x2000
    std.mem.writeInt(u64, TestMem.backing[0][0..8], 0x2000, .little);
    std.mem.writeInt(u32, TestMem.backing[0][8..12], 64, .little);
    std.mem.writeInt(u16, TestMem.backing[0][12..14], VIRTQ_DESC_F_WRITE, .little);
    // Avail ring: idx = 1, ring[0] = 0
    std.mem.writeInt(u16, TestMem.backing[0][0x202..0x204], 1, .little);
    std.mem.writeInt(u16, TestMem.backing[0][0x204..0x206], 0, .little);

    try std.testing.expect(mmioWrite(1, 0x050, 0)); // QUEUE_NOTIFY
    const hhdm = @intFromPtr(&TestMem.backing);
    try std.testing.expectEqual(@as(usize, 1), processQueue(hhdm, 1, TestMem.translate));

    const zero64: [64]u8 = @splat(0);
    try std.testing.expect(!std.mem.eql(u8, TestMem.backing[1][0..64], &zero64));
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, TestMem.backing[0][0x402..0x404], .little));
    try std.testing.expectEqual(@as(u32, 64), std.mem.readInt(u32, TestMem.backing[0][0x408..0x40C], .little));
    try std.testing.expectEqual(@as(u32, 1), mmioRead(1, 0x060));
}
