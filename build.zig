const std = @import("std");

/// Development-only default; production clusters must pass -Dcluster_secret.
const DEFAULT_CLUSTER_SECRET = "catenary-dev-cluster-secret";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const arch = target.result.cpu.arch;

    const kernel_target = b.resolveTargetQuery(.{
        .cpu_arch = arch,
        .os_tag = .freestanding,
        .abi = .none,
    });

    const opts = b.addOptions();
    const guest_image_blob = b.createModule(.{
        .root_source_file = b.path("assets/guest/guest_image_blob.zig"),
        .target = kernel_target,
        .optimize = optimize,
    });
    const guest_initramfs_blob = b.createModule(.{
        .root_source_file = b.path("assets/guest/guest_initramfs_blob.zig"),
        .target = kernel_target,
        .optimize = optimize,
    });
    // Unified OS Version & Metadata
    opts.addOption([]const u8, "os_version_str", b.option([]const u8, "os_version_str", "Override OS version string") orelse "0.1.0");
    const commit_id = blk: {
        var exit_code: u8 = 0;
        const out = b.runAllowFail(&[_][]const u8{ "git", "rev-parse", "--short", "HEAD" }, &exit_code, .ignore) catch break :blk "unknown";
        if (exit_code != 0) break :blk "unknown";
        break :blk std.mem.trim(u8, out, " \n\r");
    };
    opts.addOption([]const u8, "commit_id", commit_id);

    // Unified OS Service & VMM Options
    opts.addOption(bool, "services_active", b.option(bool, "services_active", "Enable Ring-3 service manager and auto-launch") orelse true);
    opts.addOption(bool, "vmm_active", b.option(bool, "vmm_active", "Enable VMX/HVM hypervisor subsystem") orelse false);
    const vmm_launch_val = b.option(bool, "vmm_launch_linux", "Launch Linux guest on boot") orelse false;
    opts.addOption(bool, "vmm_launch_linux", vmm_launch_val);
    const serial_keepalive = b.option(bool, "serial_syscall_keepalive", "Emit per-syscall UART keepalive for QEMU serial-file backends") orelse false;
    opts.addOption(bool, "serial_syscall_keepalive", serial_keepalive);
    const cluster_secret = b.option([]const u8, "cluster_secret", "Shared secret authenticating DIPC traffic between cluster nodes (all nodes must match)") orelse DEFAULT_CLUSTER_SECRET;
    const strict_secure_boot = b.option(bool, "strict_secure_boot", "Require every launched Ring-3 service to match a build-time SHA-256 manifest") orelse true;
    const production_mode = b.option(bool, "production", "Enforce production hardening (requires explicit non-default -Dcluster_secret)") orelse false;
    if (production_mode and std.mem.eql(u8, cluster_secret, DEFAULT_CLUSTER_SECRET)) {
        @panic("Production build (-Dproduction=true) requires an explicit -Dcluster_secret");
    }
    if (production_mode and !strict_secure_boot) {
        @panic("Production build (-Dproduction=true) requires -Dstrict_secure_boot=true");
    }
    opts.addOption([]const u8, "cluster_secret", cluster_secret);
    opts.addOption(bool, "strict_secure_boot", strict_secure_boot);
    opts.addOption(bool, "production", production_mode);
    opts.addOption(?[]const u8, "expected_kernel_hash", b.option([]const u8, "expected_kernel_hash", "Expected SHA-256 hash of the kernel for Secure Boot verification") orelse null);

    const syscall_abi_mod = b.createModule(.{
        .root_source_file = b.path("src/syscall_abi.zig"),
        .target = kernel_target,
        .optimize = optimize,
    });

    // --- User-Space Binaries (Phase 13/15/26) ---
    const user_names = [_][]const u8{ "netd", "storaged", "dashd", "containerd", "clusterd", "inputd", "windowd", "configd" };
    var user_exes: [user_names.len]*std.Build.Step.Compile = undefined;
    for (user_names, 0..) |name, idx| {
        const user_exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/user/{s}.zig", .{name})),
                .target = kernel_target,
                .optimize = optimize,
            }),
        });
        user_exe.root_module.addImport("syscall_abi", syscall_abi_mod);
        user_exe.root_module.addOptions("build_options", opts);
        user_exe.linkage = .static;
        user_exe.pie = false;
        user_exe.entry = .{ .symbol_name = "_user_start" };
        if (arch == .x86_64 or arch == .aarch64) {
            user_exe.use_llvm = true;
            user_exe.use_lld = true;
        }

        b.installArtifact(user_exe);
        user_exes[idx] = user_exe;
    }

    // Build-time SHA-256 manifest of all 8 Ring-3 services for strict Secure Boot
    const gen_manifest_exe = b.addExecutable(.{
        .name = "gen_service_manifest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gen_service_manifest.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
        }),
    });
    const gen_manifest_run = b.addRunArtifact(gen_manifest_exe);
    const service_manifest_file = gen_manifest_run.addOutputFileArg("service_manifest.zig");
    for (user_names, 0..) |name, idx| {
        gen_manifest_run.addArg(name);
        gen_manifest_run.addFileArg(user_exes[idx].getEmittedBin());
    }
    const service_manifest_mod = b.createModule(.{
        .root_source_file = service_manifest_file,
        .target = kernel_target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "kernel.elf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = kernel_target,
            .optimize = optimize,
            .code_model = if (arch == .x86_64) .kernel else .small,
        }),
    });

    exe.root_module.addOptions("build_options", opts);
    exe.root_module.addImport("guest_image_blob", guest_image_blob);
    exe.root_module.addImport("guest_initramfs_blob", guest_initramfs_blob);
    exe.root_module.addImport("syscall_abi", syscall_abi_mod);
    exe.root_module.addImport("service_manifest", service_manifest_mod);

    if (arch == .x86_64) {
        exe.root_module.single_threaded = true;
        exe.root_module.strip = false;
        exe.use_llvm = true;
        exe.use_lld = true;
        exe.entry = .{ .symbol_name = "_low_level_start" };
        exe.root_module.addAssemblyFile(b.path("src/arch/x86_64/entry.S"));
        exe.root_module.addAssemblyFile(b.path("src/arch/x86_64/switch_context.S"));
        exe.root_module.addAssemblyFile(b.path("src/arch/x86_64/user_enter.S"));
        exe.root_module.addAssemblyFile(b.path("src/arch/x86_64/tables.S"));
        exe.setLinkerScript(b.path("linker.ld"));
    } else if (arch == .aarch64) {
        exe.use_llvm = true;
        exe.use_lld = true;
        exe.entry = .{ .symbol_name = "_start" };
        exe.root_module.addAssemblyFile(b.path("src/arch/aarch64/entry.S"));
        exe.root_module.addAssemblyFile(b.path("src/arch/aarch64/exceptions.S"));
        exe.root_module.addAssemblyFile(b.path("src/arch/aarch64/switch_context.S"));
        exe.root_module.addAssemblyFile(b.path("src/arch/aarch64/user_enter.S"));
        exe.setLinkerScript(b.path("src/arch/aarch64/linker.ld"));
    }

    exe.linkage = .static;
    exe.pie = false;

    b.installArtifact(exe);

    const host_syscall_abi_mod = b.createModule(.{
        .root_source_file = b.path("src/syscall_abi.zig"),
        .target = target,
        .optimize = optimize,
    });
    const kernel_tests = b.addTest(.{
        .name = "kernel_tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    kernel_tests.root_module.addOptions("build_options", opts);
    kernel_tests.root_module.addImport("syscall_abi", host_syscall_abi_mod);

    if (arch == .x86_64) {
        kernel_tests.use_llvm = true;
        kernel_tests.use_lld = true;
        kernel_tests.root_module.addAssemblyFile(b.path("src/arch/x86_64/switch_context.S"));
        kernel_tests.root_module.addAssemblyFile(b.path("src/arch/x86_64/tables.S"));
    }

    const run_kernel_tests = b.addRunArtifact(kernel_tests);
    const test_kernel_step = b.step("test-kernel", "Run kernel unit tests");
    test_kernel_step.dependOn(&run_kernel_tests.step);
}
