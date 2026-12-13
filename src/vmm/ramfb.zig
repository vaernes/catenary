const std = @import("std");

pub const RAMFB_CFG_LEN: usize = 28;
pub const MAX_WIDTH: u32 = 4096;
pub const MAX_HEIGHT: u32 = 2160;

pub const DRM_FORMAT_XRGB8888: u32 = 0x34325258; // "XR24"
pub const DRM_FORMAT_ARGB8888: u32 = 0x34325241; // "AR24"
pub const DRM_FORMAT_XBGR8888: u32 = 0x34324258; // "XB24"
pub const DRM_FORMAT_RGB565: u32 = 0x36314752; // "RG16"

pub const RamfbError = error{
    InvalidBufferSize,
    UnsupportedFormat,
    InvalidDimensions,
    InvalidStride,
    InvalidFlags,
    OutOfGuestRam,
};

pub const RamfbCfg = struct {
    addr: u64,
    fourcc: u32,
    flags: u32,
    width: u32,
    height: u32,
    stride: u32,

    pub fn bytesPerPixel(fourcc: u32) ?u32 {
        return switch (fourcc) {
            DRM_FORMAT_XRGB8888, DRM_FORMAT_ARGB8888, DRM_FORMAT_XBGR8888 => 4,
            DRM_FORMAT_RGB565 => 2,
            else => null,
        };
    }

    pub fn framebufferBytes(self: *const RamfbCfg) ?u64 {
        return std.math.mul(u64, @as(u64, self.stride), @as(u64, self.height)) catch null;
    }
};

pub fn parseAndValidate(raw: []const u8, guest_ram_size: u64) RamfbError!RamfbCfg {
    if (raw.len < RAMFB_CFG_LEN) return error.InvalidBufferSize;

    const cfg = RamfbCfg{
        .addr = std.mem.readInt(u64, raw[0..8], .big),
        .fourcc = std.mem.readInt(u32, raw[8..12], .big),
        .flags = std.mem.readInt(u32, raw[12..16], .big),
        .width = std.mem.readInt(u32, raw[16..20], .big),
        .height = std.mem.readInt(u32, raw[20..24], .big),
        .stride = std.mem.readInt(u32, raw[24..28], .big),
    };

    if (cfg.flags != 0) return error.InvalidFlags;
    const bpp = RamfbCfg.bytesPerPixel(cfg.fourcc) orelse return error.UnsupportedFormat;
    if (cfg.width == 0 or cfg.height == 0 or cfg.width > MAX_WIDTH or cfg.height > MAX_HEIGHT) {
        return error.InvalidDimensions;
    }

    const min_stride = std.math.mul(u32, cfg.width, bpp) catch return error.InvalidStride;
    if (cfg.stride < min_stride) return error.InvalidStride;

    const fb_bytes = cfg.framebufferBytes() orelse return error.OutOfGuestRam;
    if (cfg.addr == 0 or cfg.addr > guest_ram_size) return error.OutOfGuestRam;
    if (fb_bytes > guest_ram_size - cfg.addr) return error.OutOfGuestRam;

    return cfg;
}

fn encodeTestCfg(addr: u64, fourcc: u32, flags: u32, width: u32, height: u32, stride: u32) [RAMFB_CFG_LEN]u8 {
    var raw: [RAMFB_CFG_LEN]u8 = undefined;
    std.mem.writeInt(u64, raw[0..8], addr, .big);
    std.mem.writeInt(u32, raw[8..12], fourcc, .big);
    std.mem.writeInt(u32, raw[12..16], flags, .big);
    std.mem.writeInt(u32, raw[16..20], width, .big);
    std.mem.writeInt(u32, raw[20..24], height, .big);
    std.mem.writeInt(u32, raw[24..28], stride, .big);
    return raw;
}

test "ramfb: big-endian etc/ramfb config validates dimensions, stride, fourcc, and guest RAM bounds" {
    const t = std.testing;
    const guest_ram: u64 = 64 * 1024 * 1024;

    const valid_raw = encodeTestCfg(0x0100_0000, DRM_FORMAT_XRGB8888, 0, 1024, 768, 1024 * 4);
    const cfg = try parseAndValidate(&valid_raw, guest_ram);
    try t.expectEqual(@as(u64, 0x0100_0000), cfg.addr);
    try t.expectEqual(DRM_FORMAT_XRGB8888, cfg.fourcc);
    try t.expectEqual(@as(u32, 1024), cfg.width);
    try t.expectEqual(@as(u32, 768), cfg.height);
    try t.expectEqual(@as(?u64, 1024 * 4 * 768), cfg.framebufferBytes());

    const short_buf: [12]u8 = @splat(0);
    try t.expectError(error.InvalidBufferSize, parseAndValidate(&short_buf, guest_ram));

    const bad_fourcc = encodeTestCfg(0x0100_0000, 0x12345678, 0, 800, 600, 800 * 4);
    try t.expectError(error.UnsupportedFormat, parseAndValidate(&bad_fourcc, guest_ram));

    const bad_stride = encodeTestCfg(0x0100_0000, DRM_FORMAT_ARGB8888, 0, 800, 600, 800 * 2);
    try t.expectError(error.InvalidStride, parseAndValidate(&bad_stride, guest_ram));

    const bad_dims = encodeTestCfg(0x0100_0000, DRM_FORMAT_RGB565, 0, 0, 600, 1200);
    try t.expectError(error.InvalidDimensions, parseAndValidate(&bad_dims, guest_ram));

    const oob_ram = encodeTestCfg(guest_ram - 4096, DRM_FORMAT_XRGB8888, 0, 64, 64, 64 * 4);
    try t.expectError(error.OutOfGuestRam, parseAndValidate(&oob_ram, guest_ram));
}
