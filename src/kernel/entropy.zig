const std = @import("std");
const builtin = @import("builtin");

/// Conditioned kernel CSPRNG backed by SHA-256 key ratcheting and hardware
/// entropy (`RDSEED` -> `RDRAND` -> `RDTSC` + boot seed fallback).
///
/// Every `fillBytes` call mixes fresh hardware entropy (when available) with the
/// current 256-bit state key and a monotonic counter, emits SHA-256 output blocks,
/// and ratchets the state key for backtracking resistance.

var state_key: [32]u8 = @splat(0);
var state_counter: u64 = 0;
var initialized: bool = false;
var rng_lock: bool = false;
var hw_source_used: bool = false;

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
    while (@atomicRmw(bool, &rng_lock, .Xchg, true, .seq_cst)) {
        if (!builtin.is_test) {
            @import("../arch.zig").cpu.pause();
        } else {
            std.atomic.spinLoopHint();
        }
    }
    return flags;
}

fn releaseLock(flags: u64) void {
    @atomicStore(bool, &rng_lock, false, .seq_cst);
    if (!builtin.is_test and comptime builtin.cpu.arch == .x86_64) {
        asm volatile (
            \\pushq %[flags]
            \\popfq
            :
            : [flags] "r" (flags),
        );
    }
}

fn sampleHardwareWord() u64 {
    if (comptime builtin.cpu.arch == .x86_64 and !builtin.is_test) {
        const cpu = @import("../arch/x86_64/cpu.zig");
        if (cpu.rdseed64()) |v| {
            hw_source_used = true;
            return v ^ cpu.rdtsc();
        }
        if (cpu.rdrand64()) |v| {
            hw_source_used = true;
            return v ^ cpu.rdtsc();
        }
        return cpu.rdtsc();
    }
    return 0x9E37_79B9_7F4A_7C15 +% state_counter;
}

fn reseedUnlocked(seed_hint: u64) void {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("CATENARY-CSPRNG-RESEED-V1");
    hasher.update(&state_key);
    hasher.update(std.mem.asBytes(&seed_hint));
    for (0..4) |_| {
        const sample = sampleHardwareWord();
        hasher.update(std.mem.asBytes(&sample));
    }
    state_counter +%= 1;
    hasher.update(std.mem.asBytes(&state_counter));
    hasher.final(&state_key);
    initialized = true;
}

pub fn init(seed_hint: u64) void {
    const flags = acquireLock();
    defer releaseLock(flags);
    reseedUnlocked(seed_hint);
}

pub fn hasHardwareEntropy() bool {
    return hw_source_used;
}

pub fn fillBytes(out: []u8) void {
    if (out.len == 0) return;
    const flags = acquireLock();
    defer releaseLock(flags);
    if (!initialized) {
        reseedUnlocked(0xC4A7_E9A2_5EED_0001);
    }

    var offset: usize = 0;
    while (offset < out.len) {
        state_counter +%= 1;
        const hw = sampleHardwareWord();
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update("CATENARY-CSPRNG-BLOCK-V1");
        hasher.update(&state_key);
        hasher.update(std.mem.asBytes(&state_counter));
        hasher.update(std.mem.asBytes(&hw));
        var block: [32]u8 = undefined;
        hasher.final(&block);

        const take = @min(block.len, out.len - offset);
        @memcpy(out[offset .. offset + take], block[0..take]);
        offset += take;
    }

    // Ratchet key after every call for backtracking resistance.
    state_counter +%= 1;
    var ratchet = std.crypto.hash.sha2.Sha256.init(.{});
    ratchet.update("CATENARY-CSPRNG-RATCHET-V1");
    ratchet.update(&state_key);
    ratchet.update(std.mem.asBytes(&state_counter));
    ratchet.final(&state_key);
}

pub fn randomU64() u64 {
    var buf: [8]u8 = undefined;
    fillBytes(&buf);
    return std.mem.readInt(u64, &buf, .little);
}

test "kernel entropy CSPRNG produces non-zero distinct ratcheted outputs" {
    init(0x1234_5678_9ABC_DEF0);
    var a: [32]u8 = @splat(0);
    var b: [32]u8 = @splat(0);
    fillBytes(&a);
    fillBytes(&b);
    const zero: [32]u8 = @splat(0);
    try std.testing.expect(!std.mem.eql(u8, &a, &zero));
    try std.testing.expect(!std.mem.eql(u8, &b, &zero));
    try std.testing.expect(!std.mem.eql(u8, &a, &b));

    const r1 = randomU64();
    const r2 = randomU64();
    try std.testing.expect(r1 != r2);
}
