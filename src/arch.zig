// Architecture dispatch layer.
//
// All architecture-specific kernel subsystems are accessed through this file.
// To add a new architecture: create src/arch/<name>/arch.zig that exposes the
// same public symbols, then add a branch below.
//
// Currently only x86_64 is implemented.

const builtin = @import("builtin");

pub const gdt = switch (builtin.cpu.arch) {
    .x86_64 => @import("arch/x86_64/gdt.zig"),
    .aarch64 => struct {
        pub fn init() void {}
        pub fn setKernelRsp0ForCpu(_: usize, _: u64) void {}
    },
    else => @compileError("Unsupported arch for GDT"),
};

pub const idt = switch (builtin.cpu.arch) {
    .x86_64 => @import("arch/x86_64/idt.zig"),
    .aarch64 => struct {
        pub fn init() void {}
    },
    else => @compileError("Unsupported arch for IDT"),
};

pub const paging = switch (builtin.cpu.arch) {
    .x86_64 => @import("arch/x86_64/paging.zig"),
    else => struct {
        const pmm = @import("kernel/pmm.zig");
        pub fn initKasrl(_: u64) void {}
        pub fn isCanonical(_: u64) bool {
            return true;
        }
        pub fn applyGuardPages(_: u64, _: pmm.GuardedRegion) void {}
        pub fn unapplyGuardPages(_: u64, _: pmm.GuardedRegion) void {}
    },
};

pub const cpu = switch (builtin.cpu.arch) {
    .x86_64 => @import("arch/x86_64/cpu.zig"),
    .aarch64 => @import("arch/aarch64/cpu.zig"),
    else => @compileError("Unsupported arch for CPU"),
};

pub const smp = switch (builtin.cpu.arch) {
    .x86_64 => @import("arch/x86_64/smp.zig"),
    else => struct {
        pub const MAX_CPUS: usize = 1;
        pub fn getCurrentCpuId() usize {
            return 0;
        }
        pub fn getCpuCount() usize {
            return 1;
        }
        pub fn serialAcquire() void {}
        pub fn serialRelease() void {}
        pub fn servicePendingTlbShootdown() void {}
        pub fn servicePendingVmxMaint() void {}
    },
};

pub const hardening = switch (builtin.cpu.arch) {
    .x86_64 => @import("arch/x86_64/hardening.zig"),
    else => struct {
        pub const BaselineReport = struct {
            nx_enabled: bool = false,
            nx_supported: bool = false,
            smep_enabled: bool = false,
            smep_supported: bool = false,
            smap_enabled: bool = false,
            smap_supported: bool = false,
            umip_enabled: bool = false,
            umip_supported: bool = false,
        };
        pub fn applyBaseline() BaselineReport {
            return .{};
        }
    },
};
