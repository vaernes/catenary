//! Minimal x86 instruction decoder for trapped guest MMIO accesses (EPT violations).
//!
//! The VMM must complete a trapped load by writing the loaded value into the
//! *instruction's destination register* with the correct width semantics
//! (32-bit results zero-extend, 16/8-bit results merge, high-byte registers),
//! and a trapped store must source the correct register/immediate and width.
//! Only the load/store forms compilers and firmware emit for MMIO are decoded;
//! anything else returns null and the caller falls back to RAX handling.

const std = @import("std");

pub const ReadOp = struct {
    /// Destination GPR index 0..15 (rax, rcx, rdx, rbx, rsp, rbp, rsi, rdi, r8..r15).
    reg: u8,
    /// Destination operand width in bytes: 1, 2, 4 or 8.
    dest: u8,
    /// Width of the value read from the device: 1, 2 or 4.
    src: u8,
    sign_extend: bool = false,
    /// Destination is AH/CH/DH/BH (legacy high-byte register).
    high_byte: bool = false,
};

pub const WriteSrc = union(enum) {
    reg: struct { idx: u8, width: u8, high_byte: bool },
    imm: u32,
};

pub const WriteOp = struct {
    src: WriteSrc,
    /// Store width in bytes: 1, 2 or 4 (8-byte stores are truncated to 4 by the device model).
    width: u8,
};

const Prefix = struct {
    len: usize = 0,
    opsize16: bool = false,
    rex: u8 = 0,

    fn w(self: Prefix) bool {
        return (self.rex & 0x08) != 0;
    }
    fn r(self: Prefix) u8 {
        return if ((self.rex & 0x04) != 0) 8 else 0;
    }
};

fn parsePrefix(b: []const u8) ?Prefix {
    var p: Prefix = .{};
    while (p.len < b.len and p.len < 14) {
        switch (b[p.len]) {
            0x66 => p.opsize16 = true,
            0x67, 0xF2, 0xF3, 0x2E, 0x36, 0x3E, 0x26, 0x64, 0x65, 0xF0 => {},
            else => break,
        }
        p.len += 1;
    }
    if (p.len < b.len and b[p.len] >= 0x40 and b[p.len] <= 0x4F) {
        p.rex = b[p.len];
        p.len += 1;
    }
    if (p.len >= b.len) return null;
    return p;
}

fn operandWidth(p: Prefix) u8 {
    return if (p.w()) 8 else if (p.opsize16) 2 else 4;
}

/// Bytes occupied by ModRM + SIB + displacement starting at b[0].
fn modrmLen(b: []const u8) ?usize {
    if (b.len == 0) return null;
    const modrm = b[0];
    const mod = modrm >> 6;
    const rm = modrm & 7;
    var n: usize = 1;
    if (mod != 3 and rm == 4) {
        if (b.len < 2) return null;
        n += 1;
        if (mod == 0 and (b[1] & 7) == 5) n += 4;
    }
    switch (mod) {
        0 => if (rm == 5) {
            n += 4;
        },
        1 => n += 1,
        2 => n += 4,
        else => {},
    }
    return n;
}

pub fn decodeRead(b: []const u8) ?ReadOp {
    const p = parsePrefix(b) orelse return null;
    const op = b[p.len];
    const rest = b[p.len + 1 ..];
    const ow = operandWidth(p);
    switch (op) {
        0x8B => {
            if (rest.len == 0) return null;
            return .{ .reg = ((rest[0] >> 3) & 7) + p.r(), .dest = ow, .src = @min(ow, 4) };
        },
        0x8A => {
            if (rest.len == 0) return null;
            const idx = (rest[0] >> 3) & 7;
            const legacy_high = p.rex == 0 and idx >= 4;
            return .{
                .reg = if (legacy_high) idx - 4 else idx + p.r(),
                .dest = 1,
                .src = 1,
                .high_byte = legacy_high,
            };
        },
        0xA1 => return .{ .reg = 0, .dest = ow, .src = @min(ow, 4) },
        0xA0 => return .{ .reg = 0, .dest = 1, .src = 1 },
        0x0F => {
            if (rest.len < 2) return null;
            const sub = rest[0];
            const idx = ((rest[1] >> 3) & 7) + p.r();
            switch (sub) {
                0xB6 => return .{ .reg = idx, .dest = ow, .src = 1 },
                0xB7 => return .{ .reg = idx, .dest = ow, .src = 2 },
                0xBE => return .{ .reg = idx, .dest = ow, .src = 1, .sign_extend = true },
                0xBF => return .{ .reg = idx, .dest = ow, .src = 2, .sign_extend = true },
                else => return null,
            }
        },
        else => return null,
    }
}

/// New 64-bit register value after completing the load `d` with device value `value`.
pub fn applyRead(old: u64, value: u32, d: ReadOp) u64 {
    const src_bits: u6 = @intCast(@as(u32, @min(d.src, 4)) * 8);
    const mask: u64 = if (src_bits >= 32) 0xFFFF_FFFF else (@as(u64, 1) << src_bits) - 1;
    var raw: u64 = @as(u64, value) & mask;
    if (d.sign_extend) {
        const sign_bit = @as(u64, 1) << (src_bits - 1);
        if ((raw & sign_bit) != 0) raw |= ~mask;
    }
    return switch (d.dest) {
        8 => raw,
        4 => raw & 0xFFFF_FFFF, // 32-bit writes zero the upper half
        2 => (old & ~@as(u64, 0xFFFF)) | (raw & 0xFFFF),
        else => if (d.high_byte)
            (old & ~@as(u64, 0xFF00)) | ((raw & 0xFF) << 8)
        else
            (old & ~@as(u64, 0xFF)) | (raw & 0xFF),
    };
}

pub fn decodeWrite(b: []const u8) ?WriteOp {
    const p = parsePrefix(b) orelse return null;
    const op = b[p.len];
    const rest = b[p.len + 1 ..];
    const ow = operandWidth(p);
    switch (op) {
        0x89 => {
            if (rest.len == 0) return null;
            return .{ .width = @min(ow, 4), .src = .{ .reg = .{ .idx = ((rest[0] >> 3) & 7) + p.r(), .width = ow, .high_byte = false } } };
        },
        0x88 => {
            if (rest.len == 0) return null;
            const idx = (rest[0] >> 3) & 7;
            const legacy_high = p.rex == 0 and idx >= 4;
            return .{ .width = 1, .src = .{ .reg = .{
                .idx = if (legacy_high) idx - 4 else idx + p.r(),
                .width = 1,
                .high_byte = legacy_high,
            } } };
        },
        0xA3 => return .{ .width = @min(ow, 4), .src = .{ .reg = .{ .idx = 0, .width = ow, .high_byte = false } } },
        0xA2 => return .{ .width = 1, .src = .{ .reg = .{ .idx = 0, .width = 1, .high_byte = false } } },
        0xC7, 0xC6 => {
            const ml = modrmLen(rest) orelse return null;
            const imm = rest[ml..];
            if (op == 0xC6) {
                if (imm.len < 1) return null;
                return .{ .width = 1, .src = .{ .imm = imm[0] } };
            }
            if (ow == 2) {
                if (imm.len < 2) return null;
                return .{ .width = 2, .src = .{ .imm = std.mem.readInt(u16, imm[0..2], .little) } };
            }
            if (imm.len < 4) return null;
            return .{ .width = 4, .src = .{ .imm = std.mem.readInt(u32, imm[0..4], .little) } };
        },
        else => return null,
    }
}

/// Extract the stored value from a register given by `old` (full 64-bit register value).
pub fn storeValue(reg_value: u64, w: WriteOp) u32 {
    switch (w.src) {
        .imm => |v| return v,
        .reg => |r| {
            const v: u64 = if (r.high_byte) (reg_value >> 8) else reg_value;
            return switch (w.width) {
                1 => @as(u32, @truncate(v & 0xFF)),
                2 => @as(u32, @truncate(v & 0xFFFF)),
                else => @as(u32, @truncate(v)),
            };
        },
    }
}

test "mmio_decode: loads write the real destination register with correct width" {
    // mov ecx, [rax]  (8B 08): upper half of rcx zeroed
    const d1 = decodeRead(&.{ 0x8B, 0x08 }).?;
    try std.testing.expectEqual(@as(u8, 1), d1.reg);
    try std.testing.expectEqual(@as(u64, 0x0000_0000_1234_5678), applyRead(0xFFFF_FFFF_FFFF_FFFF, 0x1234_5678, d1));

    // mov r9d, [rbx] (44 8B 0B)
    const d2 = decodeRead(&.{ 0x44, 0x8B, 0x0B }).?;
    try std.testing.expectEqual(@as(u8, 9), d2.reg);

    // mov dx, [rax] (66 8B 10): only low 16 bits change
    const d3 = decodeRead(&.{ 0x66, 0x8B, 0x10 }).?;
    try std.testing.expectEqual(@as(u8, 2), d3.reg);
    try std.testing.expectEqual(@as(u64, 0xAAAA_BBBB_CCCC_9876), applyRead(0xAAAA_BBBB_CCCC_DDDD, 0x1234_9876, d3));

    // mov bl, [rax] (8A 18): low byte merge; mov ch, [rax] (8A 28): high byte of rcx
    const d4 = decodeRead(&.{ 0x8A, 0x18 }).?;
    try std.testing.expectEqual(@as(u8, 3), d4.reg);
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_77AB), applyRead(0x1122_3344_5566_7788, 0xAB, d4));
    const d5 = decodeRead(&.{ 0x8A, 0x28 }).?;
    try std.testing.expectEqual(@as(u8, 1), d5.reg);
    try std.testing.expect(d5.high_byte);
    try std.testing.expectEqual(@as(u64, 0x0000_0000_0000_AB11), applyRead(0x0000_0000_0000_0011, 0xAB, d5));

    // movzx eax, byte [rbx] (0F B6 03) and movsx eax, byte [rbx] (0F BE 03)
    const d6 = decodeRead(&.{ 0x0F, 0xB6, 0x03 }).?;
    try std.testing.expectEqual(@as(u64, 0x80), applyRead(~@as(u64, 0), 0xFFFF_FF80, d6));
    const d7 = decodeRead(&.{ 0x0F, 0xBE, 0x03 }).?;
    try std.testing.expectEqual(@as(u64, 0xFFFF_FF80), applyRead(0, 0x80, d7));

    // mov rax, [rbx] (48 8B 03) with REX.W; moffs load (A1)
    try std.testing.expectEqual(@as(u8, 8), decodeRead(&.{ 0x48, 0x8B, 0x03 }).?.dest);
    try std.testing.expectEqual(@as(u8, 0), decodeRead(&.{ 0xA1, 0, 0, 0, 0 }).?.reg);

    // Unknown opcodes and truncated encodings are rejected (caller falls back).
    try std.testing.expect(decodeRead(&.{0x90}) == null);
    try std.testing.expect(decodeRead(&.{0x8B}) == null);
    try std.testing.expect(decodeRead(&.{}) == null);
}

test "mmio_decode: stores pick the right source, width and immediates" {
    // mov [rax], edx (89 10)
    const w1 = decodeWrite(&.{ 0x89, 0x10 }).?;
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), storeValue(0x1_DEAD_BEEF, w1));
    // mov [rax], r10d (44 89 10)
    try std.testing.expectEqual(@as(u8, 10), decodeWrite(&.{ 0x44, 0x89, 0x10 }).?.src.reg.idx);
    // mov [rax], dx (66 89 10) -> 16-bit store
    const w3 = decodeWrite(&.{ 0x66, 0x89, 0x10 }).?;
    try std.testing.expectEqual(@as(u8, 2), w3.width);
    try std.testing.expectEqual(@as(u32, 0xBEEF), storeValue(0xDEAD_BEEF, w3));
    // mov [rax], ch (88 28) -> byte 1 of rcx
    const w4 = decodeWrite(&.{ 0x88, 0x28 }).?;
    try std.testing.expectEqual(@as(u32, 0xAB), storeValue(0xAB00, w4));
    // mov dword [rax], 0x11223344 (C7 00 imm32) and with disp8 (C7 40 08 imm32)
    try std.testing.expectEqual(@as(u32, 0x1122_3344), storeValue(0, decodeWrite(&.{ 0xC7, 0x00, 0x44, 0x33, 0x22, 0x11 }).?));
    try std.testing.expectEqual(@as(u32, 0x1122_3344), storeValue(0, decodeWrite(&.{ 0xC7, 0x40, 0x08, 0x44, 0x33, 0x22, 0x11 }).?));
    // mov dword [rax+rbx*4+0x10], imm (C7 44 98 10 imm32): SIB + disp8
    try std.testing.expectEqual(@as(u32, 5), storeValue(0, decodeWrite(&.{ 0xC7, 0x44, 0x98, 0x10, 5, 0, 0, 0 }).?));
    // mov byte [rax], 0x7F (C6 00 7F)
    const w8 = decodeWrite(&.{ 0xC6, 0x00, 0x7F }).?;
    try std.testing.expectEqual(@as(u8, 1), w8.width);
    try std.testing.expectEqual(@as(u32, 0x7F), storeValue(0, w8));
    // Truncated immediates are rejected.
    try std.testing.expect(decodeWrite(&.{ 0xC7, 0x00, 0x44 }) == null);
    try std.testing.expect(decodeWrite(&.{0x90}) == null);
}
