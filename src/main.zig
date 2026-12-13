const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const service_manifest = @import("service_manifest");
const service_bootstrap = @import("services/service_bootstrap.zig");
const limine = @import("kernel/limine.zig");
const gdt = arch.gdt;
const idt = arch.idt;
const pmm = @import("kernel/pmm.zig");
const scheduler = @import("kernel/scheduler.zig");
const timer = if (builtin.cpu.arch == .x86_64) @import("arch/x86_64/timer.zig") else struct {
    pub fn init() void {}
};
const arch = @import("arch.zig");
const selftest = if (builtin.cpu.arch == .x86_64) @import("kernel/selftest.zig") else struct {
    pub fn run(_: anytype) bool {
        return true;
    }
};
const varde_shell = @import("kernel/varde_shell.zig");
const trust = @import("kernel/trust.zig");
const entropy = @import("kernel/entropy.zig");
const dipc = @import("ipc/dipc.zig");
const manager = @import("ipc/manager.zig");
const node_config = @import("ipc/node_config.zig");
const fb = @import("kernel/fb.zig");
const elf_loader = @import("services/elf_loader.zig");
const service_launch = if (builtin.cpu.arch == .x86_64) @import("services/service_launch.zig") else struct {};
const service_registry = @import("services/service_registry.zig");
const task_loader = if (builtin.cpu.arch == .x86_64) @import("services/task_loader.zig") else struct {};
const service_manager = if (builtin.cpu.arch == .x86_64) @import("services/service_manager.zig") else struct {
    pub fn bootAll(_: u64, _: anytype) !void {}
};
const keyboard = if (builtin.cpu.arch == .x86_64) @import("arch/x86_64/keyboard.zig") else struct {};
const user_mode = if (builtin.cpu.arch == .x86_64) @import("arch/x86_64/user_mode.zig") else struct {};
const hvm = if (builtin.cpu.arch == .x86_64) @import("arch/x86_64/hvm.zig") else struct {};
const smp = if (builtin.cpu.arch == .x86_64) @import("arch/x86_64/smp.zig") else struct {};
const acpi = if (builtin.cpu.arch == .x86_64) @import("arch/x86_64/acpi.zig") else struct {};
const ioapic = if (builtin.cpu.arch == .x86_64) @import("arch/x86_64/ioapic.zig") else struct {};
const vtd = if (builtin.cpu.arch == .x86_64) @import("arch/x86_64/vtd.zig") else struct {};
const stack_protector = @import("kernel/stack_protector.zig");
const wx_enforce = @import("kernel/wx_enforce.zig");

pub const OS_NAME = "Catenary OS";
pub const OS_VERSION = std.SemanticVersion.parse(build_options.os_version_str) catch std.SemanticVersion{ .major = 0, .minor = 0, .patch = 0 };
pub const OS_CODENAME = "Ready";
pub const BUILD_COMMIT = build_options.commit_id;

var uart_com1_present: bool = true;

pub export var limine_memmap_request: limine.MemmapRequest = .{};
pub export var limine_hhdm_request: limine.HhdmRequest = .{};
pub export var limine_kernel_file_request: limine.KernelFileRequest = .{};
pub export var limine_kernel_address_request: limine.KernelAddressRequest = .{};
pub export var limine_framebuffer_request: limine.FramebufferRequest = .{};
pub export var limine_rsdp_request: limine.RsdpRequest = .{};

var internal_mod_netd = limine.InternalModule{
    .path = "../modules/netd.elf",
    .cmdline = "",
    .flags = 1, // LIMINE_INTERNAL_MODULE_REQUIRED
};
var internal_mod_storaged = limine.InternalModule{
    .path = "../modules/storaged.elf",
    .cmdline = "",
    .flags = 1, // LIMINE_INTERNAL_MODULE_REQUIRED
};

var internal_mod_dashd = limine.InternalModule{
    .path = "../modules/dashd.elf",
    .cmdline = "",
    .flags = 1, // LIMINE_INTERNAL_MODULE_REQUIRED
};

var internal_mod_containerd = limine.InternalModule{
    .path = "../modules/containerd.elf",
    .cmdline = "",
    .flags = 1, // LIMINE_INTERNAL_MODULE_REQUIRED
};

var internal_mod_clusterd = limine.InternalModule{
    .path = "../modules/clusterd.elf",
    .cmdline = "",
    .flags = 1, // LIMINE_INTERNAL_MODULE_REQUIRED
};

var internal_mod_inputd = limine.InternalModule{
    .path = "../modules/inputd.elf",
    .cmdline = "",
    .flags = 1, // LIMINE_INTERNAL_MODULE_REQUIRED
};

var internal_mod_windowd = limine.InternalModule{
    .path = "../modules/windowd.elf",
    .cmdline = "",
    .flags = 1, // LIMINE_INTERNAL_MODULE_REQUIRED
};

var internal_mod_configd = limine.InternalModule{
    .path = "../modules/configd.elf",
    .cmdline = "",
    .flags = 1, // LIMINE_INTERNAL_MODULE_REQUIRED
};

var module_array = [_]?[*]limine.InternalModule{
    @ptrCast(&internal_mod_netd),
    @ptrCast(&internal_mod_storaged),
    @ptrCast(&internal_mod_dashd),
    @ptrCast(&internal_mod_containerd),
    @ptrCast(&internal_mod_clusterd),
    @ptrCast(&internal_mod_inputd),
    @ptrCast(&internal_mod_windowd),
    @ptrCast(&internal_mod_configd),
};

pub export var limine_module_request: limine.ModuleRequest = if (build_options.services_active) .{
    .revision = 1,
    .response = null,
    .internal_module_count = module_array.len,
    .internal_modules = @ptrCast(&module_array),
} else .{};

pub export var limine_stack_request: limine.StackSizeRequest = .{ .stack_size = 65536 };

pub fn serialWrite(s: []const u8) void {
    if (comptime builtin.cpu.arch == .x86_64) {
        @import("arch/x86_64/smp.zig").serialAcquire();
        defer @import("arch/x86_64/smp.zig").serialRelease();
        for (s) |c| {
            if (uart_com1_present) {
                outb(0x3F8, c);
            } else {
                outb(0xE9, c);
            }
        }
    }
}

fn measureKernel(hhdm_offset: u64, phys_base: u64, size: u64) [32]u8 {
    var out: [32]u8 = undefined;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    const ptr: [*]const u8 = @ptrFromInt(phys_base + hhdm_offset);
    hash.update(ptr[0..size]);
    hash.final(&out);
    return out;
}

fn measureKernelFile(addr: [*]const u8, size: u64) [32]u8 {
    var out: [32]u8 = undefined;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(addr[0..size]);
    hash.final(&out);
    return out;
}

fn extractGoldenHashFromCmdline(cmdline_raw: [*:0]const u8) ?[]const u8 {
    const cmdline = std.mem.span(cmdline_raw);
    const key = "golden_hash=";
    const idx = std.mem.indexOf(u8, cmdline, key) orelse return null;
    const rest = cmdline[idx + key.len ..];
    var len: usize = 0;
    while (len < rest.len and rest[len] != ' ' and rest[len] != '\t' and rest[len] != '\r' and rest[len] != '\n') : (len += 1) {}
    if (len != 64) return null;
    return rest[0..64];
}

fn bootLog(s: []const u8) void {
    serialWrite(s);
    if (comptime builtin.cpu.arch == .x86_64) {
        fb.printString(s);
    }
}

pub inline fn outb(port: u16, val: u8) void {
    if (comptime builtin.cpu.arch == .x86_64) {
        asm volatile ("outb %[val], %[port]"
            :
            : [val] "{al}" (val),
              [port] "{dx}" (port),
        );
    }
}

fn initUartCom1() void {
    if (comptime builtin.cpu.arch != .x86_64) return;

    const scratch_port: u16 = 0x3FB;
    const scratch_old = arch.cpu.inb(scratch_port);
    outb(scratch_port, 0x5A);
    if (arch.cpu.inb(scratch_port) != 0x5A) {
        uart_com1_present = false;
        return;
    }
    outb(scratch_port, scratch_old);
    uart_com1_present = true;

    // Disable interrupts while programming UART.
    outb(0x3F9, 0x00);
    // Enable DLAB to set baud divisor.
    outb(0x3FB, 0x80);
    // 115200 / 3 = 38400 baud.
    outb(0x3F8, 0x03);
    outb(0x3F9, 0x00);
    // 8 bits, no parity, one stop bit.
    outb(0x3FB, 0x03);
    // Enable FIFO, clear queues, 14-byte threshold.
    outb(0x3FA, 0xC7);
    // IRQs disabled, RTS/DSR set.
    outb(0x3FC, 0x03);
}

var timer_initialized_early: bool = false;

fn printHardeningState(name: []const u8, enabled: bool, supported: bool) void {
    bootLog("Hardening ");
    bootLog(name);
    bootLog(": ");
    if (enabled) {
        bootLog("enabled\n");
    } else if (supported) {
        bootLog("supported, deferred\n");
    } else {
        bootLog("unsupported\n");
    }
}

fn reportHardeningBaseline(report: arch.hardening.BaselineReport) void {
    printHardeningState("NXE", report.nx_enabled, report.nx_supported);
    printHardeningState("SMEP", report.smep_enabled, report.smep_supported);
    printHardeningState("SMAP", report.smap_enabled, report.smap_supported);
    printHardeningState("UMIP", report.umip_enabled, report.umip_supported);
}

const KERNEL_LINKER_VIRT_BASE: u64 = 0xFFFF_FFFF_8100_0000;

fn printHex(n: u64) void {
    const hex = "0123456789ABCDEF";
    // Write directly via outb to avoid stack-allocated buf + slice call chain.
    var shift: u6 = 60;
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        const nibble: usize = @intCast((n >> shift) & 0xF);
        if (uart_com1_present) {
            outb(0x3F8, hex[nibble]);
        } else {
            outb(0xE9, hex[nibble]);
        }
        if (shift >= 4) shift -= 4;
    }
}

fn printDec(n: u64) void {
    if (n == 0) {
        if (uart_com1_present) outb(0x3F8, '0') else outb(0xE9, '0');
        return;
    }
    var buf: [20]u8 = undefined;
    var i: usize = 0;
    var temp = n;
    while (temp > 0) {
        buf[i] = @as(u8, @intCast(temp % 10)) + '0';
        temp /= 10;
        i += 1;
    }
    while (i > 0) {
        i -= 1;
        const c = buf[i];
        if (uart_com1_present) {
            outb(0x3F8, c);
        } else {
            outb(0xE9, c);
        }
    }
}

export fn memset(dest: [*]u8, c: u8, n: usize) [*]u8 {
    for (0..n) |i| {
        dest[i] = c;
    }
    return dest;
}

export fn memcpy(dest: [*]u8, src: [*]const u8, n: usize) [*]u8 {
    if (@intFromPtr(dest) == 0) {
        serialWrite("memcpy: FATAL NULL dest! n=0x");
        printHex(n);
        serialWrite(" src=0x");
        printHex(@intFromPtr(src));
        serialWrite("\n");
        while (true) arch.cpu.halt();
    }
    for (0..n) |i| {
        dest[i] = src[i];
    }
    return dest;
}

var hhdm_offset_global: u64 = 0;

pub export fn _kernel_main() callconv(.c) noreturn {
    initUartCom1();
    bootLog(OS_NAME);
    bootLog(" v");
    printDec(OS_VERSION.major);
    bootLog(".");
    printDec(OS_VERSION.minor);
    bootLog(".");
    printDec(OS_VERSION.patch);
    bootLog(" (");
    bootLog(OS_CODENAME);
    bootLog(") (rev ");
    bootLog(BUILD_COMMIT);
    bootLog(") booting...\n");
    bootLog("Boot config: services=");
    bootLog(if (build_options.services_active) "on" else "off");
    bootLog(" vmm=");
    bootLog(if (build_options.vmm_active) "on" else "off");
    bootLog(" linux_guest=");
    bootLog(if (build_options.vmm_launch_linux) "on" else "off");
    bootLog("\n");

    gdt.init();
    bootLog("GDT initialized.\n");

    idt.init();
    bootLog("IDT initialized.\n");

    if (comptime builtin.cpu.arch == .x86_64) {
        keyboard.init();
        bootLog("Keyboard initialized.\n");
    }

    const hardening = arch.hardening.applyBaseline();
    reportHardeningBaseline(hardening);

    // Seed the stack canary with hardware entropy as early as possible.
    stack_protector.initCanary();
    bootLog("Stack canary seeded.\n");

    fb.init(&limine_framebuffer_request, bootLog);
    fb.clear(0x004A4E69); // Sea Gray background
    fb.drawRect(0, 0, 800, 20, 0x00E2725B); // Terracotta bar

    if (limine_stack_request.response) |_| {
        bootLog("Stack size request: OK\n");
    } else {
        bootLog("Stack size request: No response\n");
    }

    if (limine_memmap_request.response) |memmap| {
        if (limine_hhdm_request.response) |hhdm| {
            hhdm_offset_global = hhdm.offset;
            pmm.init(memmap, hhdm.offset);
            pmm.setHhdmOffset(hhdm.offset);
            bootLog("PMM initialized.\n");

            scheduler.init(hhdm.offset);
            bootLog("Scheduler initialized.\n");

            const ent = arch.cpu.rdtsc();
            // Define the manifest outside the loop.
            var virtual_base: u64 = 0xFFFFFFFF80000000;
            var physical_base: u64 = 0x1000000;
            var kernel_size: u64 = 0x50000;

            var kfile_ptr: ?[*]const u8 = null;
            var kfile_size: u64 = 0;
            var kfile_cmdline: ?[*:0]const u8 = null;

            if (limine_kernel_file_request.response) |kfile_resp| {
                if (kfile_resp.kernel_file) |kfile| {
                    kfile_ptr = kfile.address;
                    kfile_size = kfile.size;
                    kfile_cmdline = kfile.cmdline;
                    physical_base = @intFromPtr(kfile.address);
                    kernel_size = kfile.size;
                    bootLog("Kernel image identified.\n");
                }
            }

            if (limine_kernel_address_request.response) |kaddr_resp| {
                virtual_base = kaddr_resp.virtual_base;
                physical_base = kaddr_resp.physical_base;
                // Record the KASLR slide so paging checks have a single
                // authoritative source for the kernel virtual base.
                arch.paging.initKasrl(virtual_base);
                bootLog("Kernel address identified.\n");
            }

            entropy.init(ent);
            const boot_entropy = entropy.randomU64();
            const cap_seed = entropy.randomU64();
            var manifest = trust.KernelManifest{
                .kernel_base_physical = physical_base,
                .kernel_size = kernel_size,
                .boot_time_entropy = boot_entropy,
                .capability_seed = cap_seed,
                .load_address_virtual = virtual_base,
                .entry_point_virtual = virtual_base,
                .kernel_hash = if (kfile_ptr) |ptr|
                    (if (kfile_size > 0) measureKernelFile(ptr, kfile_size) else measureKernel(hhdm.offset, physical_base, kernel_size))
                else
                    measureKernel(hhdm.offset, physical_base, kernel_size),
            };
            for (service_manifest.entries, 0..) |entry, idx| {
                if (idx >= trust.MAX_SERVICE_HASHES) break;
                const kind: ?service_bootstrap.ServiceKind = if (std.mem.eql(u8, entry.name, "netd"))
                    .netd
                else if (std.mem.eql(u8, entry.name, "storaged"))
                    .storaged
                else if (std.mem.eql(u8, entry.name, "dashd"))
                    .dashd
                else if (std.mem.eql(u8, entry.name, "containerd"))
                    .containerd
                else if (std.mem.eql(u8, entry.name, "clusterd"))
                    .clusterd
                else if (std.mem.eql(u8, entry.name, "inputd"))
                    .inputd
                else if (std.mem.eql(u8, entry.name, "windowd"))
                    .windowd
                else if (std.mem.eql(u8, entry.name, "configd"))
                    .configd
                else
                    null;
                if (kind) |k| {
                    manifest.service_hashes[idx] = .{
                        .kind = k,
                        .hash = entry.hash,
                        .is_valid = true,
                    };
                }
            }
            _ = trust.storeManifest(manifest);
            bootLog("Kernel measurement (SHA-256): ");
            for (manifest.kernel_hash) |b| {
                const hex = "0123456789ABCDEF";
                outb(0x3F8, hex[b >> 4]);
                outb(0x3F8, hex[b & 0xF]);
            }
            bootLog("\n");

            const expected_hex_opt: ?[]const u8 = build_options.expected_kernel_hash orelse
                (if (kfile_cmdline) |c| extractGoldenHashFromCmdline(c) else null);

            if (expected_hex_opt) |expected_hex| {
                bootLog("SECURE BOOT: Verifying kernel integrity...\n");
                var expected_bytes: [32]u8 = @splat(0);
                var ok = true;
                if (expected_hex.len == 64) {
                    for (0..32) |idx| {
                        const h = std.fmt.charToDigit(expected_hex[idx * 2], 16) catch {
                            ok = false;
                            break;
                        };
                        const l = std.fmt.charToDigit(expected_hex[idx * 2 + 1], 16) catch {
                            ok = false;
                            break;
                        };
                        expected_bytes[idx] = @as(u8, @intCast(h << 4 | l));
                    }
                } else {
                    ok = false;
                }

                if (!ok) {
                    bootLog("SECURE BOOT ERROR: Invalid golden hash format!\n");
                    while (true) arch.cpu.halt();
                }

                if (!std.mem.eql(u8, &manifest.kernel_hash, &expected_bytes)) {
                    bootLog("SECURE BOOT FATAL: Kernel integrity check FAILED!\n");
                    bootLog("Expected: ");
                    bootLog(expected_hex);
                    bootLog("\n");
                    while (true) arch.cpu.halt();
                }
                bootLog("SECURE BOOT: Integrity verified. Kernel trusted.\n");
            } else if (build_options.production) {
                bootLog("SECURE BOOT FATAL: Missing kernel golden hash in production build!\n");
                while (true) arch.cpu.halt();
            } else {
                bootLog("SECURE BOOT WARNING: No golden hash provided. Booting in permissive mode.\n");
            }

            dipc.setClusterSecret(build_options.cluster_secret);
            if (std.mem.eql(u8, build_options.cluster_secret, "catenary-dev-cluster-secret")) {
                bootLog("SECURITY WARNING: default cluster secret in use (pass -Dcluster_secret).\n");
            }
            dipc.setAuthKey(manifest.capability_seed ^ 0xD19C_A77E_2045_B68F);
            service_registry.init();
            if (comptime builtin.cpu.arch == .x86_64) {
                user_mode.installHandlers(hhdm.offset);
                user_mode.ensureKernelEntryStack() catch |err| {
                    bootLog("Failed to ensure kernel entry stack: ");
                    bootLog(@errorName(err));
                    bootLog("\n");
                };
            }
            manager.init(hhdm.offset);
            varde_shell.init();
            if (build_options.services_active) {
                service_manager.bootAll(hhdm.offset, node_config.getLocalNode()) catch |err| {
                    bootLog("Service Manager bootAll failed: ");
                    bootLog(@errorName(err));
                    bootLog("\n");
                };
            }
            bootLog("Service Manager finished.\n");
            bootLog("Manifest stored.\n");

            // Verify kernel mappings canonicality
            if (arch.paging.isCanonical(virtual_base)) {
                // bootLog("Kernel address is canonical.\n");
            } else {
                bootLog("CRITICAL: Kernel virtual base is non-canonical!\n");
                while (true) arch.cpu.halt();
            }

            if (virtual_base != KERNEL_LINKER_VIRT_BASE) {
                bootLog("CRITICAL: KASLR/linker base mismatch: ");
                printHex(virtual_base);
                bootLog(" expected ");
                printHex(KERNEL_LINKER_VIRT_BASE);
                bootLog("\n");
                while (true) arch.cpu.halt();
            }

            if (!selftest.run(bootLog)) {
                bootLog("selftest: fatal\n");
                while (true) arch.cpu.halt();
            }

            // W^X enforcement: audit kernel page tables and fix any page
            // that is simultaneously writable and executable.
            const wx_result = wx_enforce.enforce(hhdm.offset);
            if (wx_result.violations_found > 0) {
                bootLog("W^X: fixed violations in kernel mappings\n");
            } else {
                bootLog("W^X: kernel mappings clean\n");
            }

            if (comptime builtin.cpu.arch == .x86_64) {
                const rsdp_ptr: ?*const anyopaque = if (limine_rsdp_request.response) |r| r.address else null;
                if (acpi.init(rsdp_ptr, hhdm.offset)) {
                    const topo = acpi.getTopology();
                    bootLog("ACPI: parsed rev=");
                    printDec(topo.acpi_revision);
                    bootLog(" cpus=");
                    printDec(topo.cpu_count);
                    bootLog(" ioapic=");
                    bootLog(if (topo.ioapic_present) "yes" else "no");
                    bootLog(" hpet=");
                    bootLog(if (topo.hpet_present) "yes" else "no");
                    bootLog(" mcfg=");
                    bootLog(if (topo.mcfg_present) "yes" else "no");
                    bootLog(" dmar=");
                    bootLog(if (topo.dmar_present) "yes" else "no");
                    bootLog("\n");
                    if (ioapic.init(hhdm.offset)) {
                        bootLog("IOAPIC: initialized entries=");
                        printDec(ioapic.maxEntries());
                        bootLog("\n");
                    }
                    const vtd_rep = vtd.init(hhdm.offset);
                    if (vtd_rep.present) {
                        bootLog("VT-d: drhds=");
                        printDec(vtd_rep.drhd_count);
                        bootLog(" root_bound=");
                        bootLog(if (vtd_rep.root_table_bound) "yes" else "no");
                        bootLog("\n");
                    }
                } else {
                    bootLog("ACPI: RSDP unavailable, using CPUID fallback\n");
                }
                smp.init(hhdm.offset);
                if (build_options.vmm_active) {
                    hvm.init(memmap, hhdm.offset, manager.endpointTable());
                }
            }
        } else {
            bootLog("HHDM request failed.\n");
        }
    } else {
        bootLog("Memmap request failed.\n");
    }

    if (!timer_initialized_early) {
        timer.init();
        bootLog("Timer initialized.\n");
    }

    bootLog("Catenary OS checks complete. Starting scheduler...\n");
    scheduler.start();

    // Idle loop: enable interrupts, poll serial shell for operator input.
    // The shell is polled on every iteration; CPU halts between polls to
    // avoid monopolising the bus. An interrupt-driven serial driver and a
    // proper scheduler yield belong to a later phase.
    varde_shell.init();
    if (comptime builtin.cpu.arch == .x86_64) {
        idt.enableInterrupts();
    }

    const vmm_bridge = @import("vmm/microvm_bridge.zig");
    vmm_bridge.init();
    vmm_bridge.setBridgeContext(hhdm_offset_global, manager.endpointTable());

    while (true) {
        varde_shell.poll();
        scheduler.schedule();

        // Only broadcast telemetry periodically to save cycles
        const current_tsc = arch.cpu.rdtsc();
        const tsc_diff = current_tsc -% last_telemetry_tsc;
        if (tsc_diff > 200_000_000) { // Approx every 100ms at 2GHz
            vmm_bridge.broadcastTelemetry(hhdm_offset_global, manager.endpointTable());
            if (comptime builtin.cpu.arch == .x86_64) {
                _ = service_manager.superviseFaultedServices(hhdm_offset_global, node_config.getLocalNode());
            }
            last_telemetry_tsc = current_tsc;
        }

        arch.cpu.halt();
    }
}

var last_telemetry_tsc: u64 = 0;

pub export var limine_base_revision: [3]u64 = .{
    0xf9562b2d5c95a6c8,
    0x6a7b384944536bdc,
    1,
};

pub export var limine_requests_start: u64 linksection(".limine_requests_start") = 0;
pub export var limine_requests_end: u64 linksection(".limine_requests_end") = 0;
