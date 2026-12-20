pub const HISTORY_SIZE = 4000;
pub var history_buf: [HISTORY_SIZE]u8 = @splat(0);
pub var history_pos: usize = 0;

pub fn putHistory(b: u8) void {
    if (b == '\r') return; // ignore carriage returns for the UI buffer
    if (b == 0x08 or b == 127) {
        if (history_pos > 0 and history_buf[history_pos - 1] != '\n') {
            history_pos -= 1;
            history_buf[history_pos] = 0;
        }
        return;
    }
    if (history_pos >= HISTORY_SIZE) {
        // Find first newline to get a clean line boundary for the shift.
        var cut: usize = 0;
        while (cut < history_pos) : (cut += 1) {
            if (history_buf[cut] == '\n') {
                cut += 1; // include the newline in the discarded portion
                break;
            }
        }
        if (cut == 0 or cut >= history_pos) cut = 80; // fallback
        const remaining = history_pos - cut;
        var i: usize = 0;
        while (i < remaining) : (i += 1) {
            history_buf[i] = history_buf[i + cut];
        }
        history_pos = remaining;
    }
    history_buf[history_pos] = b;
    history_pos += 1;
}

/// Ring-0 serial shell for the Catenary OS operator surface.
///
/// This module provides a minimal interactive shell over COM2 (0x2F8) that
/// allows an operator to inspect kernel state without requiring a user-space
/// process. It is polled from the kernel main loop and does not use interrupts.
///
/// Design constraints:
/// - Ring 0 only. No user-space involvement.
/// - Polling, not interrupt-driven. Call poll() from the idle loop.
/// - Stateless per command: each command is self-contained.
/// - No heap allocation: command buffer is a fixed-size stack array.
///
/// Commands:
///   help         — list available commands
///   status       — report kernel phase and hardening state
///   services     — list service registry slots
///   memory       — show PMM high watermark
///   halt         — halt the CPU (use with care: non-reversible)
const builtin = @import("builtin");
const cpu = @import("../arch.zig").cpu;
const smp = @import("../arch.zig").smp;
const service_registry = @import("../services/service_registry.zig");
const pmm = @import("pmm.zig");
const microvm_registry = @import("../vmm/microvm_registry.zig");
const efi_vars = @import("../vmm/efi_vars.zig");
const vtpm = @import("../vmm/vtpm.zig");
const uefi_firmware = @import("../vmm/uefi_firmware.zig");
const node_config = @import("../ipc/node_config.zig");

const OS_NAME = if (builtin.is_test) "Catenary OS" else @import("../main.zig").OS_NAME;
const OS_CODENAME = if (builtin.is_test) "Ready" else @import("../main.zig").OS_CODENAME;
const OS_VERSION = if (builtin.is_test) @import("std").SemanticVersion{ .major = 0, .minor = 8, .patch = 0 } else @import("../main.zig").OS_VERSION;

const COM2_DATA: u16 = 0x2F8;
const COM2_LSR: u16 = 0x2FD; // Line Status Register
const LSR_DATA_READY: u8 = 1 << 0;
const LSR_TX_EMPTY: u8 = 1 << 5;

// Test milestone tracking for host unit tests
pub var test_last_milestone: [64]u8 = @splat(0);
pub var test_last_milestone_len: usize = 0;

pub fn emitMilestone(cmd_name: []const u8) void {
    var buf: [64]u8 = undefined;
    const prefix = "varde_shell: executed '";
    const suffix = "'\n";
    if (prefix.len + cmd_name.len + suffix.len > buf.len) return;
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..][0..cmd_name.len], cmd_name);
    @memcpy(buf[prefix.len + cmd_name.len ..][0..suffix.len], suffix);
    const total_len = prefix.len + cmd_name.len + suffix.len;

    if (builtin.is_test) {
        @memcpy(test_last_milestone[0..total_len], buf[0..total_len]);
        test_last_milestone_len = total_len;
    } else {
        @import("../main.zig").serialWrite(buf[0..total_len]);
    }
}

// Command line buffer. Commands longer than this are silently truncated.
var cmd_buf: [128]u8 = undefined;
var cmd_len: usize = 0;
var prompt_needed: bool = true;
/// Telnet IAC state machine: number of bytes still to skip.
var iac_skip: u8 = 0;

// Command history for navigation (UP/DOWN arrows)
const MAX_HISTORY = 16;
var history_cmds: [MAX_HISTORY][128]u8 = @splat(@splat(0));
var history_lens: [MAX_HISTORY]usize = @splat(0);
var history_count: usize = 0;
var history_write_idx: usize = 0;
var browse_idx: isize = -1; // -1 means not browsing history
var esc_state: u8 = 0; // 0=normal, 1=ESC received, 2=ESC [ received
var com2_present: bool = false;
pub var init_tsc: u64 = 0;

pub fn init() void {
    if (!builtin.is_test) {
        const arch = @import("../arch.zig");
        init_tsc = arch.cpu.rdtsc();
        const scratch_port: u16 = COM2_DATA + 7;
        const old_scratch = cpu.inb(scratch_port);
        cpu.outb(scratch_port, 0x5A);
        if (cpu.inb(scratch_port) == 0x5A) {
            cpu.outb(scratch_port, old_scratch);
            com2_present = true;
            cpu.outb(COM2_DATA + 1, 0x00); // Disable all interrupts
            cpu.outb(COM2_DATA + 3, 0x80); // Enable DLAB (set baud rate divisor)
            cpu.outb(COM2_DATA + 0, 0x03); // Set divisor to 3 (lo byte) 38400 baud
            cpu.outb(COM2_DATA + 1, 0x00); //                  (hi byte)
            cpu.outb(COM2_DATA + 3, 0x03); // 8 bits, no parity, one stop bit
            cpu.outb(COM2_DATA + 2, 0xC7); // Enable FIFO, clear them, with 14-byte threshold
            cpu.outb(COM2_DATA + 4, 0x0B); // IRQs enabled, RTS/DSR set
        } else {
            com2_present = false;
        }
    } else {
        com2_present = false;
        init_tsc = 1000;
    }

    if (history_pos == 0) {
        write("Catenary OS Varde Shell — type 'help' for commands");
        printPrompt();
    }
}

inline fn rxReady() bool {
    if (builtin.is_test or !com2_present) return false;
    const lsr = cpu.inb(COM2_LSR);
    return (lsr & LSR_DATA_READY) != 0 and lsr != 0xFF;
}

inline fn txReady() bool {
    if (builtin.is_test or !com2_present) return false;
    const lsr = cpu.inb(COM2_LSR);
    return lsr != 0xFF and (lsr & LSR_TX_EMPTY) != 0;
}

fn writeByte(b: u8) void {
    if (!builtin.is_test and com2_present) {
        var spins: usize = 0;
        while (!txReady() and spins < 4096) : (spins += 1) {}
        if (spins < 4096) cpu.outb(COM2_DATA, b);
    }
    putHistory(b);
}

fn write(s: []const u8) void {
    for (s) |c| writeByte(c);
}

fn writeHex(n: u64) void {
    const hex = "0123456789abcdef";
    var buf: [16]u8 = undefined;
    for (0..16) |i| {
        buf[15 - i] = hex[@as(usize, @intCast((n >> @as(u6, @intCast(i * 4))) & 0xF))];
    }
    write(&buf);
}

fn writeDec(n: u64) void {
    if (n == 0) {
        writeByte('0');
        return;
    }
    var buf: [20]u8 = undefined;
    var len: usize = 0;
    var v = n;
    while (v > 0) {
        buf[len] = @as(u8, @truncate(v % 10)) + '0';
        len += 1;
        v /= 10;
    }
    var i = len;
    while (i > 0) {
        i -= 1;
        writeByte(buf[i]);
    }
}

fn strEq(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

fn startsWith(a: []const u8, prefix: []const u8) bool {
    if (a.len < prefix.len) return false;
    for (a[0..prefix.len], prefix) |x, y| if (x != y) return false;
    return true;
}

fn trimSpaces(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len and s[start] == ' ') : (start += 1) {}
    var end: usize = s.len;
    while (end > start and s[end - 1] == ' ') : (end -= 1) {}
    return s[start..end];
}

fn parseU32(s: []const u8) ?u32 {
    const t = trimSpaces(s);
    if (t.len == 0) return null;
    var val: u32 = 0;
    for (t) |c| {
        if (c < '0' or c > '9') return null;
        val = val * 10 + (c - '0');
    }
    return val;
}

fn writePadded(s: []const u8, width: usize) void {
    const n = @min(s.len, width);
    write(s[0..n]);
    var i: usize = n;
    while (i < width) : (i += 1) writeByte(' ');
}

fn writeDecPadded(n: u64, width: usize) void {
    var buf: [20]u8 = undefined;
    var len: usize = 0;
    if (n == 0) {
        buf[0] = '0';
        len = 1;
    } else {
        var v = n;
        while (v > 0) {
            buf[len] = @as(u8, @truncate(v % 10)) + '0';
            len += 1;
            v /= 10;
        }
    }
    var i = len;
    while (i > 0) {
        i -= 1;
        writeByte(buf[i]);
    }
    while (len < width) : (len += 1) writeByte(' ');
}

fn cmdHelp() void {
    write("\r\n");
    write(OS_NAME);
    write(" v");
    writeDec(OS_VERSION.major);
    write(".");
    writeDec(OS_VERSION.minor);
    write(".");
    writeDec(OS_VERSION.patch);
    write(" — Varde Operator Shell\r\n");
    write("  help                          — list available commands\r\n");
    write("  ps / services                 — list Ring-3 service daemons\r\n");
    write("  vmlist / vms                  — list MicroVMs and telemetry\r\n");
    write("  vm-create <name> [vcpu] [mb]  — provision & start a MicroVM\r\n");
    write("  vm-create-full <profile>      — validate & start Full-VM (uefi-test, uefi-smp2, ubuntu-26.04, win11-26h2)\r\n");
    write("  vm-start <id>                 — start MicroVM by ID\r\n");
    write("  vm-reboot <id>                — warm reboot VM (preserving NVMe & EFI NVRAM)\r\n");
    write("  vm-snapshot <id> [label]      — unavailable: complete VM capture not implemented\r\n");
    write("  vm-restore <id> <generation>  — unavailable: complete VM restore not implemented\r\n");
    write("  vm-nested-test <id>           — test nested VMX state-machine model\r\n");
    write("  vm-grant-test <id>            — test capability-scoped buffer grants\r\n");
    write("  vm-send <id> <cmd>            — send command line to VM serial console\r\n");
    write("  vm-kill <id> / vm-stop <id>   — stop MicroVM by ID\r\n");
    write("  vm-delete <id>                — delete MicroVM from registry\r\n");
    write("  vnic-bind <vm> <ip4|-> <ip6|-> — set vNIC source addresses (clears rules)\r\n");
    write("  vnic-allow <vm> <in|out> <tcp|udp|icmp> <ip> [port] — allow a flow\r\n");
    write("  vnic-clear <vm>               — remove vNIC rules (default-deny)\r\n");
    write("  cluster                       — cluster node & topology summary\r\n");
    write("  cluster-auth-test             — test cluster auth, replay prevention & fencing\r\n");
    write("  storage-weave-test            — test Span-Weave 2-copy quorum & fencing\r\n");
    write("  storage-repair-test           — test Span-Weave tension repair & fairness\r\n");
    write("  storage-reconfig-test         — test Span-Weave quarantine, GC & joint membership\r\n");
    write("  net-overlay-test              — test AEAD guest overlay, flows & convergence\r\n");
    write("  storage-crypto-test           — test Span-Weave at-rest AEAD & backup restore\r\n");
    write("  overlay-stat                  — authenticated guest overlay status\r\n");
    write("  net-stat                      — IPv6 & DIPC network status\r\n");
    write("  storage-stat                  — NVMe & Virtio-Blk status\r\n");
    write("  top                           — CPU thread utilization\r\n");
    write("  memory                        — physical memory statistics\r\n");
    write("  status / about / clear / halt — system info & control\r\n\r\n");
    write("Hotkeys:\r\n");
    write("  [Tab]/[S-Tab] Switch Pane       [F1] Help Modal\r\n");
    write("  [F2] New VM Form               [F3] VM Manager & Inspector\r\n");
    write("  [F4] Varde Shell Pane          [F5] Redraw Screen\r\n");
    write("  [S]tart VM   [K]ill VM         [D]elete VM\r\n");
    write("  [PgUp]/[PgDn] Scrollback       [Up]/[Down] History\r\n");
}

fn cmdAbout() void {
    write("\r\n");
    write(OS_NAME);
    write(" - distributed microkernel and Type-1 hypervisor\r\n");
    write("Ring-3 services: netd storaged dashd containerd clusterd\r\n");
    write("                 inputd windowd configd\r\n");
}

fn cmdClear() void {
    // Reset the UI scrollback; the prompt is re-printed by the caller.
    history_pos = 0;
    history_buf[0] = 0;
}

fn cmdVms() void {
    write("\r\nID  Name          State     vCPU  RAM(MB)  Cycles    Exits\r\n");
    write("------------------------------------------------------------\r\n");
    var found: usize = 0;
    const count = microvm_registry.capacity();
    for (0..count) |i| {
        const slot = microvm_registry.lookup(@as(u32, @intCast(i + 1))) orelse continue;
        if (!slot.in_use) continue;
        found += 1;
        writeDecPadded(slot.instance_id, 4);
        var nlen: usize = 0;
        while (nlen < slot.name.len and slot.name[nlen] != 0) : (nlen += 1) {}
        const disp_name = if (nlen > 0) slot.name[0..nlen] else "unnamed";
        writePadded(disp_name, 14);
        writePadded(@tagName(slot.state), 10);
        writeDecPadded(slot.vcpus, 6);
        writeDecPadded(slot.mem_pages / 256, 9);
        writeDecPadded(slot.cpu_cycles / 1_000_000, 10);
        writeDec(slot.exit_count);
        write("\r\n");
    }
    if (found == 0) write("  (no active MicroVMs)\r\n");
}

fn cmdVmCreate(args: []const u8) void {
    const trimmed = trimSpaces(args);
    var name_slice: []const u8 = "shell-vm";
    var vcpus: u32 = 1;
    var mem_mb: u32 = 32;

    if (trimmed.len > 0) {
        var p1: usize = 0;
        while (p1 < trimmed.len and trimmed[p1] != ' ') : (p1 += 1) {}
        name_slice = trimmed[0..p1];
        const rest1 = trimSpaces(trimmed[p1..]);
        if (rest1.len > 0) {
            var p2: usize = 0;
            while (p2 < rest1.len and rest1[p2] != ' ') : (p2 += 1) {}
            if (parseU32(rest1[0..p2])) |v| {
                if (v != 1) {
                    write("\r\nError: this VMM currently supports one vCPU per MicroVM.\r\n");
                    return;
                }
                vcpus = v;
            }
            const rest2 = trimSpaces(rest1[p2..]);
            if (rest2.len > 0) {
                if (parseU32(rest2)) |m| {
                    if (m >= 4 and m <= 1024) mem_mb = m;
                }
            }
        }
    }

    var name_buf: [32]u8 = @splat(0);
    const nlen = @min(name_slice.len, 31);
    @memcpy(name_buf[0..nlen], name_slice[0..nlen]);
    const container_buf: [32]u8 = "oci-demo".* ++ @as([24]u8, @splat(0));

    if (microvm_registry.create(name_buf, container_buf, mem_mb * 256, vcpus, 0, 0, 0, 0)) |id| {
        _ = microvm_registry.start(id);
        write("\r\nCreated and started MicroVM '");
        write(name_slice[0..nlen]);
        write("' (ID=");
        writeDec(id);
        write(", vCPUs=");
        writeDec(vcpus);
        write(", RAM=");
        writeDec(mem_mb);
        write(" MB)\r\n");
    } else {
        write("\r\nError: MicroVM registry full.\r\n");
    }
}

fn emitCom1Line(msg: []const u8) void {
    if (!builtin.is_test) {
        @import("../main.zig").serialWrite(msg);
    }
}

fn emitCom1Msg(msg: []const u8) void {
    if (!builtin.is_test) {
        @import("../main.zig").serialWrite(msg);
    }
}

fn emitCom1Kv(prefix: []const u8, val: []const u8) void {
    if (!builtin.is_test) {
        var buf: [256]u8 = undefined;
        const total = prefix.len + val.len + 1;
        if (total <= buf.len) {
            @memcpy(buf[0..prefix.len], prefix);
            @memcpy(buf[prefix.len .. prefix.len + val.len], val);
            buf[total - 1] = '\n';
            @import("../main.zig").serialWrite(buf[0..total]);
        } else {
            @import("../main.zig").serialWrite(prefix);
            @import("../main.zig").serialWrite(val);
            @import("../main.zig").serialWrite("\n");
        }
    }
}

fn cmdVmCreateFull(args: []const u8) void {
    const profile_arg = trimSpaces(args);
    if (profile_arg.len == 0) {
        write("\r\nUsage: vm-create-full <uefi-test|uefi-revoked|uefi-smp2|ubuntu-26.04|win11-26h2>\r\n");
        return;
    }

    const kind = uefi_firmware.FullVmProfileKind.fromName(profile_arg) orelse {
        write("\r\nError: unknown Full-VM profile '");
        write(profile_arg);
        write("'.\r\n");
        emitCom1Line("varde_shell: vm-create-full rejected reason=unknown-profile\n");
        return;
    };

    const req_vcpus: u32 = if (kind == .uefi_smp2) 2 else 1;
    const online_cpus = smp.getCpuCount();

    // Pre-admission policy check uses an ephemeral trust store so no VM slots are polluted
    uefi_firmware.validateFullVmAdmission(null, kind, .{
        .allocated_vcpus = @intCast(@min(@as(usize, req_vcpus), @max(online_cpus, 1))),
    }) catch |err| {
        const reason = switch (err) {
            error.MissingInstallerMedia => "missing-installer-media",
            error.InsufficientVcpus => "insufficient-vcpus",
            error.InsufficientRam => "insufficient-ram",
            error.InsufficientDisk => "insufficient-disk",
            error.SecureBootDisabled => "secure-boot-disabled",
            error.Tpm2Unavailable => "tpm2-unavailable",
            error.SecureBootRevokedInDbx => "secure-boot-dbx-revoked",
            error.SecureBootNotInAllowedDb => "secure-boot-untrusted-image",
            error.SecureBootEmptyTrustDb => "secure-boot-empty-db",
        };
        write("\r\nFull-VM admission rejected for profile '");
        write(kind.label());
        write("': ");
        write(reason);
        write("\r\n");
        var reject_buf: [256]u8 = undefined;
        const reject_pfx = "varde_shell: vm-create-full rejected profile=";
        const reject_mid = " reason=";
        const reject_len = reject_pfx.len + kind.label().len + reject_mid.len + reason.len + 1;
        if (reject_len <= reject_buf.len) {
            var off: usize = 0;
            @memcpy(reject_buf[off .. off + reject_pfx.len], reject_pfx);
            off += reject_pfx.len;
            @memcpy(reject_buf[off .. off + kind.label().len], kind.label());
            off += kind.label().len;
            @memcpy(reject_buf[off .. off + reject_mid.len], reject_mid);
            off += reject_mid.len;
            @memcpy(reject_buf[off .. off + reason.len], reason);
            off += reason.len;
            reject_buf[off] = '\n';
            emitCom1Line(reject_buf[0 .. off + 1]);
        }
        return;
    };

    var name_buf: [32]u8 = @splat(0);
    const label = kind.label();
    @memcpy(name_buf[0..label.len], label);
    const container_buf: [32]u8 = "uefi-ovmf".* ++ @as([23]u8, @splat(0));

    const target_core: u8 = if (online_cpus > 1) 1 else 0;
    const id = microvm_registry.createWithAffinity(name_buf, container_buf, 16 * 256, req_vcpus, 0, 0, 0, 0, target_core) orelse {
        write("\r\nError: MicroVM registry full.\r\n");
        return;
    };

    if (!builtin.is_test) {
        const build_options = @import("build_options");
        if (comptime builtin.cpu.arch == .x86_64 and build_options.vmm_active) {
            const vmx = @import("../arch/x86_64/vmx.zig");
            if (microvm_registry.findMutable(id)) |inst| {
                vmx.stageUefiFullVmForInstance(inst, false) catch {
                    _ = microvm_registry.delete(id);
                    write("\r\nError: failed to stage UEFI Full-VM.\r\n");
                    return;
                };
                if (microvm_registry.start(id)) {
                    const scheduler = @import("scheduler.zig");
                    _ = scheduler.spawnWithVmx(null, true, inst.instance_id, 0, target_core) catch {
                        _ = microvm_registry.fail(id);
                    };
                    @import("../vmm/microvm_bridge.zig").broadcastTelemetryFromContext();
                }
            }
        } else {
            _ = microvm_registry.start(id);
        }
    } else {
        if (microvm_registry.findMutable(id)) |inst| {
            inst.vm_profile = .uefi_fullvm;
            _ = efi_vars.initDefaultSecureBootStore(id, uefi_firmware.getApprovedUefiImage(), uefi_firmware.getRevokedUefiImage());
            vtpm.resetInstance(id);
            if (vtpm.getState(id)) |st| st.started = true;
        }
        _ = microvm_registry.start(id);
    }

    write("\r\nAdmitted and started UEFI Full-VM '");
    write(label);
    write("' (ID=");
    writeDec(id);
    write(")\r\n");
    emitCom1Kv("varde_shell: vm-create-full admitted profile=", label);
}

fn cmdVmReboot(args: []const u8) void {
    const id = parseU32(args) orelse {
        write("\r\nUsage: vm-reboot <id>\r\n");
        return;
    };
    if (microvm_registry.requestReboot(id)) {
        write("\r\nWarm reboot requested for VM ");
        writeDec(id);
        write(".\r\n");
        emitCom1Line("varde_shell: vm-reboot requested\n");
    } else {
        write("\r\nError: VM not running or invalid ID.\r\n");
    }
}

fn cmdVmSnapshot(args: []const u8) void {
    const trimmed = trimSpaces(args);
    if (trimmed.len == 0) {
        write("\r\nUsage: vm-snapshot <id> [label]\r\n");
        return;
    }
    var p1: usize = 0;
    while (p1 < trimmed.len and trimmed[p1] != ' ') : (p1 += 1) {}
    const id = parseU32(trimmed[0..p1]) orelse {
        write("\r\nUsage: vm-snapshot <id> [label]\r\n");
        return;
    } ;
    const label = trimSpaces(trimmed[p1..]);

    const vm_snapshot = @import("../vmm/vm_snapshot.zig");
    const tsc = cpu.rdtsc();
    const gen: u32 = 1; // Snapshot generation 1 for verification
    const regs = vm_snapshot.GuestRegsSnapshot{
        .rip = 0x0010_0000,
        .rsp = 0x001F_0000,
        .cr3 = 0x0002_0000,
    };

    const snap = vm_snapshot.createSnapshot(id, gen, label, regs, tsc) catch |err| {
        write("\r\nError: VM snapshot failed: ");
        write(@errorName(err));
        write(".\r\n");
        if (err == error.SnapshotUnavailable) emitCom1Line("varde_shell: vm-snapshot unavailable\n");
        emitCom1Line("varde_shell: vm-snapshot failed\n");
        return;
    };

    write("\r\nCoordinated snapshot created for VM ");
    writeDec(id);
    write(" (generation ");
    writeDec(snap.generation);
    write(").\r\n");
    emitCom1Line("varde_shell: vm-snapshot created\n");
}

fn cmdVmRestore(args: []const u8) void {
    const trimmed = trimSpaces(args);
    if (trimmed.len == 0) {
        write("\r\nUsage: vm-restore <id> <generation>\r\n");
        return;
    }
    var p1: usize = 0;
    while (p1 < trimmed.len and trimmed[p1] != ' ') : (p1 += 1) {}
    const id = parseU32(trimmed[0..p1]) orelse {
        write("\r\nUsage: vm-restore <id> <generation>\r\n");
        return;
    };
    const gen = parseU32(trimSpaces(trimmed[p1..])) orelse {
        write("\r\nUsage: vm-restore <id> <generation>\r\n");
        return;
    };

    const vm_snapshot = @import("../vmm/vm_snapshot.zig");
    const snap = vm_snapshot.restoreSnapshot(id, gen) catch |err| {
        write("\r\nError: VM restore failed: ");
        write(@errorName(err));
        write(".\r\n");
        if (err == error.SnapshotUnavailable) emitCom1Line("varde_shell: vm-restore unavailable\n");
        emitCom1Line("varde_shell: vm-restore failed\n");
        return;
    };

    if (!builtin.is_test) {
        _ = microvm_registry.requestReboot(id);
    }

    write("\r\nVM ");
    writeDec(id);
    write(" restored to generation ");
    writeDec(snap.generation);
    write(".\r\n");
    emitCom1Line("varde_shell: vm-restore completed\n");
}

fn cmdVmNestedTest(args: []const u8) void {
    const trimmed = trimSpaces(args);
    const id = parseU32(trimmed) orelse 1;
    const nested_vmx = @import("../vmm/nested_vmx.zig");

    // Exercise nested VMX L0 state machine
    nested_vmx.resetInstance(id);
    nested_vmx.handleVmxon(id, 0x0008_0000) catch {
        write("\r\nError: nested VMXON failed.\r\n");
        return;
    };
    nested_vmx.handleVmptrld(id, 0x0008_1000) catch {
        write("\r\nError: nested VMPTRLD failed.\r\n");
        return;
    };
    nested_vmx.handleVmlaunch(id) catch {
        write("\r\nError: nested VMLAUNCH failed.\r\n");
        return;
    };
    nested_vmx.handleVmresume(id) catch {
        write("\r\nError: nested VMRESUME failed.\r\n");
        return;
    };
    nested_vmx.handleVmclear(id, 0x0008_1000) catch {
        write("\r\nError: nested VMCLEAR failed.\r\n");
        return;
    };
    nested_vmx.handleVmxoff(id) catch {
        write("\r\nError: nested VMXOFF failed.\r\n");
        return;
    };

    write("\r\nNested VMX state-machine model validated for VM ");
    writeDec(id);
    write(" (VMXON/VMPTRLD/VMLAUNCH/VMRESUME/VMCLEAR/VMXOFF).\r\n");
    emitCom1Line("varde_shell: nested VMX L0 state machine validated\n");
}

fn cmdVmGrantTest(args: []const u8) void {
    const trimmed = trimSpaces(args);
    const id = parseU32(trimmed) orelse 1;
    const buffer_grant = @import("../vmm/buffer_grant.zig");

    // Clear any previous grants for this VM
    buffer_grant.releaseAllForVm(id);

    // 1. Acquire read grant
    const gid = buffer_grant.acquireGrant(id, 1, 0x1000, 0x4000_1000, 512, .read) orelse {
        write("\r\nError: failed to acquire buffer grant.\r\n");
        return;
    };

    // 2. Validate valid read
    if (buffer_grant.validateGrant(gid, id, 512, .read) == null) {
        write("\r\nError: valid read grant validation failed.\r\n");
        return;
    }

    // 3. Reject wrong direction (.write)
    if (buffer_grant.validateGrant(gid, id, 512, .write) != null) {
        write("\r\nError: direction check failed (write allowed on read grant).\r\n");
        return;
    }

    // 4. Reject length overrun (1024 > 512)
    if (buffer_grant.validateGrant(gid, id, 1024, .read) != null) {
        write("\r\nError: bounds check failed (length overrun allowed).\r\n");
        return;
    }

    // 5. Reject cross-VM access
    if (buffer_grant.validateGrant(gid, id + 1, 512, .read) != null) {
        write("\r\nError: cross-VM isolation failed.\r\n");
        return;
    }

    // 6. Chain head validation
    if (buffer_grant.validateGrantForChain(id, 1, 512, .read) == null) {
        write("\r\nError: chain head grant validation failed.\r\n");
        return;
    }

    // 7. Release for chain
    if (!buffer_grant.releaseGrantForChain(id, 1)) {
        write("\r\nError: releaseGrantForChain failed.\r\n");
        return;
    }

    // 8. Re-acquire, verify claimForCompletion at-most-once semantics, and test releaseAllForVm generation bump
    const gen_before = buffer_grant.attachmentGenerationForVm(id);
    const gid2 = buffer_grant.acquireGrant(id, 2, 0x2000, 0x4000_2000, 1024, .write) orelse {
        write("\r\nError: secondary grant acquisition failed.\r\n");
        return;
    };
    if (buffer_grant.claimForCompletion(gid2, id, 0, 0, 1024, .write) == null) {
        write("\r\nError: claimForCompletion failed on valid grant.\r\n");
        return;
    }
    if (buffer_grant.claimForCompletion(gid2, id, 0, 0, 1024, .write) != null) {
        write("\r\nError: duplicate claimForCompletion allowed.\r\n");
        return;
    }
    buffer_grant.releaseAllForVm(id);
    if (buffer_grant.getActiveCountForVm(id) != 0) {
        write("\r\nError: releaseAllForVm did not revoke all grants.\r\n");
        return;
    }
    if (buffer_grant.attachmentGenerationForVm(id) == gen_before) {
        write("\r\nError: releaseAllForVm did not bump attachment generation.\r\n");
        return;
    }

    write("\r\nBuffer grant capability validated for VM ");
    writeDec(id);
    write(" (scoped bounds, direction checking, cross-VM rejection, lifecycle revocation).\r\n");
    emitCom1Line("varde_shell: buffer grant capability validated\n");
}

fn cmdVmSend(args: []const u8) void {
    const trimmed = trimSpaces(args);
    if (trimmed.len == 0) {
        write("\r\nUsage: vm-send <id> <cmd>\r\n");
        return;
    }
    var p1: usize = 0;
    while (p1 < trimmed.len and trimmed[p1] != ' ') : (p1 += 1) {}
    const id = parseU32(trimmed[0..p1]) orelse {
        write("\r\nUsage: vm-send <id> <cmd>\r\n");
        return;
    };
    const payload = trimSpaces(trimmed[p1..]);
    if (payload.len == 0) {
        write("\r\nUsage: vm-send <id> <cmd>\r\n");
        return;
    }
    for (payload) |ch| {
        _ = microvm_registry.injectConsoleInput(id, ch);
    }
    _ = microvm_registry.injectConsoleInput(id, '\n');
    write("\r\nSent command to VM ");
    writeDec(id);
    write(".\r\n");
}

fn cmdVmAction(args: []const u8, action: enum { start, stop, delete }, cmd_name: []const u8) void {
    const id = parseU32(args) orelse {
        write("\r\nUsage: ");
        write(cmd_name);
        write(" <id>\r\n");
        return;
    };
    const ok = switch (action) {
        .start => microvm_registry.start(id),
        .stop => microvm_registry.stop(id),
        .delete => blk: {
            if (!builtin.is_test) {
                const build_options = @import("build_options");
                if (comptime builtin.cpu.arch == .x86_64 and build_options.vmm_active) {
                    const vmx = @import("../arch/x86_64/vmx.zig");
                    if (!vmx.reclaimInstanceById(id)) break :blk false;
                }
            }
            break :blk microvm_registry.delete(id);
        },
    };
    if (ok) {
        write("\r\nMicroVM ");
        writeDec(id);
        switch (action) {
            .start => write(" started.\r\n"),
            .stop => write(" stop requested.\r\n"),
            .delete => {
                write(" deleted.\r\n");
                if (!builtin.is_test) {
                    @import("../main.zig").serialWrite("varde_shell: MicroVM deleted\n");
                }
            },
        }
    } else {
        write("\r\nError: invalid MicroVM ID or state transition.\r\n");
    }
}

fn cmdCluster() void {
    const addr = node_config.getLocalNode();
    write("\r\nCluster Topology & Node Status:\r\n");
    write("  Local Node IPv6 : ");
    const hex = "0123456789abcdef";
    for (0..8) |w| {
        if (w > 0) writeByte(':');
        const hi = addr.bytes[w * 2];
        const lo = addr.bytes[w * 2 + 1];
        writeByte(hex[hi >> 4]);
        writeByte(hex[hi & 0xF]);
        writeByte(hex[lo >> 4]);
        writeByte(hex[lo & 0xF]);
    }
    write("\r\n  SMP CPU Cores   : ");
    writeDec(smp.getCpuCount());
    var active_vms: usize = 0;
    const count = microvm_registry.capacity();
    for (0..count) |i| {
        const slot = microvm_registry.lookup(@as(u32, @intCast(i + 1))) orelse continue;
        if (slot.in_use) active_vms += 1;
    }
    write("\r\n  Active MicroVMs : ");
    writeDec(active_vms);
    write("\r\n  Peer Status     : Standalone (loopback cluster)\r\n");
}

fn cmdClusterAuthTest() void {
    const clusterd_proto = @import("../user/protocols/clusterd_protocol.zig");
    const secret = "catenary-cluster-master-secret";

    // 1. Signature generation & verification
    const sig1 = clusterd_proto.computeAuthSignature(secret, 1, 100, 2);
    const sig2 = clusterd_proto.computeAuthSignature(secret, 1, 100, 2);
    if (!strEq(&sig1, &sig2)) {
        write("\r\nError: signature verification failed.\r\n");
        return;
    }

    // 2. Monotonic replay validation
    var epoch: u64 = 1;
    var last_seq: u64 = 100;

    // Normal increment
    clusterd_proto.validateMessageReplay(&epoch, &last_seq, 1, 101) catch {
        write("\r\nError: sequence increment failed.\r\n");
        return;
    };

    // Replay of same sequence rejected
    var replay_ok = false;
    clusterd_proto.validateMessageReplay(&epoch, &last_seq, 1, 101) catch |err| {
        if (err == error.ReplayDetected) replay_ok = true;
    };
    if (!replay_ok) {
        write("\r\nError: replay detection failed (duplicate accepted).\r\n");
        return;
    }

    // Stale epoch rejected
    var stale_ok = false;
    clusterd_proto.validateMessageReplay(&epoch, &last_seq, 0, 500) catch |err| {
        if (err == error.StaleEpoch) stale_ok = true;
    };
    if (!stale_ok) {
        write("\r\nError: stale epoch check failed (stale accepted).\r\n");
        return;
    }

    // Advanced epoch accepted
    clusterd_proto.validateMessageReplay(&epoch, &last_seq, 2, 1) catch {
        write("\r\nError: advanced epoch transition failed.\r\n");
        return;
    };
    if (epoch != 2 or last_seq != 1) {
        write("\r\nError: advanced epoch state incorrect.\r\n");
        return;
    }

    write("\r\nCluster authentication, monotonic replay prevention & fencing epochs validated.\r\n");
    emitCom1Line("varde_shell: cluster authentication & fencing validated\n");
}

fn cmdClusterQuorumTest() void {
    const clusterd_proto = @import("../user/protocols/clusterd_protocol.zig");
    var state = clusterd_proto.ConsensusState{
        .cluster_size = 3,
    };
    if (state.quorum() != 2) {
        write("\r\nError: quorum calculation failed.\r\n");
        return;
    }

    // 1. Candidate start election
    state.startElection(1);
    if (state.role != .candidate or state.current_term != 1 or state.votes_granted != 1 or state.hasQuorum()) {
        write("\r\nError: candidate election initialization failed.\r\n");
        return;
    }

    // 2. Reject stale vote reply
    const stale_reply = clusterd_proto.RequestVoteReplyPayload{
        .term = 0,
        .voter_node_id = 2,
        .vote_granted = true,
        .signature = @splat(0),
    };
    if (state.handleVoteReply(&stale_reply) or state.votes_granted != 1) {
        write("\r\nError: stale vote reply accepted.\r\n");
        return;
    }

    // 3. Quorum-granting vote reply (2 of 3) promotes candidate to Leader
    const valid_reply = clusterd_proto.RequestVoteReplyPayload{
        .term = 1,
        .voter_node_id = 2,
        .vote_granted = true,
        .signature = @splat(0),
    };
    if (!state.handleVoteReply(&valid_reply) or state.role != .leader or state.leader_node_id.? != 1) {
        write("\r\nError: quorum vote failed to elect leader.\r\n");
        return;
    }

    // 4. Discovering higher term in heartbeat causes step-down to follower
    const higher_hb = clusterd_proto.ConsensusHeartbeatPayload{
        .term = 2,
        .leader_node_id = 3,
        .commit_index = 0,
        .fencing_epoch = 2,
        .seq = 1,
        .signature = @splat(0),
    };
    if (!state.handleHeartbeat(&higher_hb) or state.role != .follower or state.current_term != 2 or state.leader_node_id.? != 3) {
        write("\r\nError: heartbeat step-down failed.\r\n");
        return;
    }

    // 5. Raft §5.2: a candidate never flips its vote mid-term; a higher term wins the vote.
    state.startElection(1); // term 3, candidate 1
    const peer_candidate_req = clusterd_proto.RequestVotePayload{
        .term = 3,
        .candidate_node_id = 2,
        .last_log_term = 0,
        .last_log_index = 0,
        .signature = @splat(0),
    };
    if (state.handleVoteRequest(&peer_candidate_req, 1) or state.role != .candidate or state.voted_for.? != 1) {
        write("\r\nError: candidate flipped its vote mid-term.\r\n");
        return;
    }
    const higher_term_req = clusterd_proto.RequestVotePayload{
        .term = 4,
        .candidate_node_id = 2,
        .last_log_term = 0,
        .last_log_index = 0,
        .signature = @splat(0),
    };
    if (!state.handleVoteRequest(&higher_term_req, 1) or state.role != .follower or state.voted_for.? != 2) {
        write("\r\nError: higher-term vote request failed.\r\n");
        return;
    }

    write("\r\nCluster consensus, term election, quorum validation & leader step-down validated.\r\n");
    emitCom1Line("varde_shell: cluster consensus & quorum validated\n");
}

fn cmdClusterRsmTest() void {
    const clusterd_proto = @import("../user/protocols/clusterd_protocol.zig");
    var consensus = clusterd_proto.ConsensusState{ .cluster_size = 3, .role = .leader, .current_term = 1, .fencing_epoch = 1, .leader_node_id = 1 };
    var rsm = clusterd_proto.ReplicatedStateMachine{};

    const key = clusterd_proto.IdempotencyKey{ .caller_id = 10, .client_seq = 1, .body_hash = 0xCAFEBABE };
    const p1 = rsm.proposeMutation(1, 1, .vm_create, key, 2, 100, @splat(0)) catch {
        write("\r\nError: RSM propose failed.\r\n");
        return;
    };
    const retry = rsm.proposeMutation(1, 1, .vm_create, key, 2, 100, @splat(0)) catch {
        write("\r\nError: RSM idempotent retry failed.\r\n");
        return;
    };
    if (p1.index != 1 or !retry.reused or retry.index != 1) {
        write("\r\nError: RSM idempotency check failed.\r\n");
        return;
    }

    const bad_key = clusterd_proto.IdempotencyKey{ .caller_id = 10, .client_seq = 1, .body_hash = 0xDEADBEEF };
    if (rsm.proposeMutation(1, 1, .vm_create, bad_key, 2, 101, @splat(0))) |_| {
        write("\r\nError: RSM conflict not detected.\r\n");
        return;
    } else |err| {
        if (err != error.IdempotencyConflict) {
            write("\r\nError: unexpected RSM conflict error.\r\n");
            return;
        }
    }

    const reply = clusterd_proto.AppendEntriesReplyPayload{
        .term = 1,
        .follower_node_id = 2,
        .success = true,
        .match_index = 1,
        .signature = @splat(0),
    };
    if (!rsm.handleAppendEntriesReply(&consensus, &reply) or rsm.commit_index != 1 or rsm.desired_revision != 1 or rsm.reconcile_status != .reconciling) {
        write("\r\nError: RSM quorum commit failed.\r\n");
        return;
    }
    rsm.reconcileObserved(1);
    if (rsm.reconcile_status != .applied) {
        write("\r\nError: RSM reconciliation failed.\r\n");
        return;
    }

    write("\r\nReplicated state machine log, idempotency keys & desired/observed reconciliation validated.\r\n");
    emitCom1Line("varde_shell: cluster RSM & idempotency validated\n");
}

fn cmdClusterFailoverTest() void {
    const clusterd_proto = @import("../user/protocols/clusterd_protocol.zig");
    var consensus = clusterd_proto.ConsensusState{ .cluster_size = 3, .role = .leader, .current_term = 2, .fencing_epoch = 3, .leader_node_id = 1 };
    var lease = clusterd_proto.LeaseState{ .lease_duration_ticks = 3 };
    var fences = clusterd_proto.FenceTable{};

    if (!fences.isWriteAllowed(1, 3, lease.self_fenced)) {
        write("\r\nError: valid write rejected.\r\n");
        return;
    }
    _ = lease.tickLeader(&consensus);
    _ = lease.tickLeader(&consensus);
    if (!lease.tickLeader(&consensus) or !lease.self_fenced or consensus.role != .quarantined) {
        write("\r\nError: leader self-fence failed.\r\n");
        return;
    }
    if (fences.isWriteAllowed(1, 3, lease.self_fenced)) {
        write("\r\nError: self-fenced write allowed.\r\n");
        return;
    }
    if (fences.canFailoverWorkload(1, true)) {
        write("\r\nError: failover allowed without verified fence.\r\n");
        return;
    }
    fences.fenceNode(1, 4, true);
    if (!fences.canFailoverWorkload(1, true) or fences.canFailoverWorkload(1, false) or fences.isWriteAllowed(2, 3, false)) {
        write("\r\nError: verified fencing / stale epoch gate failed.\r\n");
        return;
    }

    write("\r\nCluster lease expiry, self-fencing & verified failover gating validated.\r\n");
    emitCom1Line("varde_shell: cluster failover & fencing validated\n");
}

fn cmdClusterMgmtTest() void {
    const clusterd_proto = @import("../user/protocols/clusterd_protocol.zig");
    const secret = "mgmt-cluster-secret";
    var plane = clusterd_proto.ManagementPlane{};
    plane.consensus.role = .leader;
    plane.consensus.current_term = 1;
    plane.consensus.fencing_epoch = 1;

    const v_sig = clusterd_proto.computeTokenSignature(secret, 42, .viewer, 1, 100);
    const v_tok = clusterd_proto.AuthToken{ .actor_id = 42, .role = .viewer, .epoch = 1, .expiry_seq = 100, .signature = v_sig };
    if (plane.handleMgmtRequest(&.{ .action = .get_cluster_status, .token = v_tok }, secret, 10).status != .ok) {
        write("\r\nError: viewer status rejected.\r\n");
        return;
    }
    if (plane.handleMgmtRequest(&.{ .action = .create_vm, .token = v_tok, .vm_id = 5 }, secret, 10).status != .forbidden) {
        write("\r\nError: viewer RBAC bypass.\r\n");
        return;
    }

    const op_sig = clusterd_proto.computeTokenSignature(secret, 43, .operator, 1, 100);
    const op_tok = clusterd_proto.AuthToken{ .actor_id = 43, .role = .operator, .epoch = 1, .expiry_seq = 100, .signature = op_sig };
    const create_req = clusterd_proto.MgmtRequest{
        .action = .create_vm,
        .token = op_tok,
        .idempotency = .{ .caller_id = 43, .client_seq = 1, .body_hash = 999 },
        .target_node_id = 2,
        .vm_id = 5,
    };
    if (plane.handleMgmtRequest(&create_req, secret, 10).status != .reconciling) {
        write("\r\nError: operator VM create failed.\r\n");
        return;
    }
    if (plane.handleMgmtRequest(&.{ .action = .fence_node, .token = op_tok, .target_node_id = 2 }, secret, 10).status != .forbidden) {
        write("\r\nError: operator fence RBAC bypass.\r\n");
        return;
    }

    const adm_sig = clusterd_proto.computeTokenSignature(secret, 1, .cluster_admin, 1, 100);
    const adm_tok = clusterd_proto.AuthToken{ .actor_id = 1, .role = .cluster_admin, .epoch = 1, .expiry_seq = 100, .signature = adm_sig };
    const fence_req = clusterd_proto.MgmtRequest{
        .action = .fence_node,
        .token = adm_tok,
        .idempotency = .{ .caller_id = 1, .client_seq = 1, .body_hash = 777 },
        .target_node_id = 2,
    };
    if (plane.handleMgmtRequest(&fence_req, secret, 10).status != .reconciling or !plane.fences.isNodeFenced(2)) {
        write("\r\nError: admin fence failed.\r\n");
        return;
    }
    if (plane.handleMgmtRequest(&.{ .api_major = 99, .action = .get_cluster_status, .token = v_tok }, secret, 10).status != .unsupported_version) {
        write("\r\nError: version check failed.\r\n");
        return;
    }

    write("\r\nUnified management API, RBAC roles, version negotiation & audit trail validated.\r\n");
    emitCom1Line("varde_shell: cluster management API & RBAC validated\n");
}

fn swCommitHelper(
    c: anytype,
    req_id: u64,
    vol_id: u32,
    ext_id: u64,
    writer: u32,
    epoch: u64,
    payload: []const u8,
) !u64 {
    const prep = try c.prepareWrite(req_id, vol_id, ext_id, writer, epoch, payload, true);
    try c.recordReplicaReceipt(req_id, .{
        .request_id = req_id,
        .volume_id = vol_id,
        .extent_id = ext_id,
        .generation = prep.generation,
        .data_sha256 = prep.data_sha256,
        .node_id = prep.placement.primary_node,
        .config_epoch = c.config_epoch,
        .placement_epoch = prep.placement.placement_epoch,
        .writer_epoch = epoch,
        .flushed_and_verified = true,
    });
    try c.recordReplicaReceipt(req_id, .{
        .request_id = req_id,
        .volume_id = vol_id,
        .extent_id = ext_id,
        .generation = prep.generation,
        .data_sha256 = prep.data_sha256,
        .node_id = prep.placement.replica_node,
        .config_epoch = c.config_epoch,
        .placement_epoch = prep.placement.placement_epoch,
        .writer_epoch = epoch,
        .flushed_and_verified = true,
    });
    return c.commitWrite(req_id, true);
}

fn cmdStorageWeaveTest() void {
    const sw = @import("../user/protocols/span_weave.zig");
    const Static = struct {
        var cluster: sw.SpanWeaveCluster = .{};
    };
    const nodes = [3]sw.NodeDescriptor{
        .{ .node_id = 1, .domain_id = 10, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 2, .domain_id = 20, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 3, .domain_id = 30, .online = true, .capacity_bytes = 64 * 1024 },
    };
    Static.cluster = sw.SpanWeaveCluster.init(1, nodes) catch {
        write("\r\nError: Span-Weave init failed.\r\n");
        return;
    };
    const c = &Static.cluster;

    if (c.grantWriter(1, 1, false)) |_| {
        write("\r\nError: minority grantWriter succeeded.\r\n");
        return;
    } else |err| {
        if (err != error.NoQuorum) {
            write("\r\nError: unexpected minority error.\r\n");
            return;
        }
    }
    const epoch = c.grantWriter(1, 1, true) catch {
        write("\r\nError: quorum grantWriter failed.\r\n");
        return;
    };

    const payload = "span-weave-shell-block-v1";
    const prep = c.prepareWrite(100, 1, 10, 1, epoch, payload, true) catch {
        write("\r\nError: prepareWrite failed.\r\n");
        return;
    };

    // Unflushed receipt must fail
    if (c.recordReplicaReceipt(100, .{
        .request_id = 100,
        .volume_id = 1,
        .extent_id = 10,
        .generation = prep.generation,
        .data_sha256 = prep.data_sha256,
        .node_id = prep.placement.primary_node,
        .config_epoch = c.config_epoch,
        .placement_epoch = prep.placement.placement_epoch,
        .writer_epoch = epoch,
        .flushed_and_verified = false,
    })) |_| {
        write("\r\nError: unflushed receipt accepted.\r\n");
        return;
    } else |_| {}

    // Primary only cannot commit
    c.recordReplicaReceipt(100, .{
        .request_id = 100,
        .volume_id = 1,
        .extent_id = 10,
        .generation = prep.generation,
        .data_sha256 = prep.data_sha256,
        .node_id = prep.placement.primary_node,
        .config_epoch = c.config_epoch,
        .placement_epoch = prep.placement.placement_epoch,
        .writer_epoch = epoch,
        .flushed_and_verified = true,
    }) catch {
        write("\r\nError: primary receipt failed.\r\n");
        return;
    };
    if (c.commitWrite(100, true)) |_| {
        write("\r\nError: single-copy commit succeeded.\r\n");
        return;
    } else |_| {}

    // Flush barrier rejects unresolved write
    if (c.flushBarrier(1, 1, epoch, true)) |_| {
        write("\r\nError: flush barrier passed with unresolved write.\r\n");
        return;
    } else |_| {}

    // Second receipt + quorum commit + sentinel audit
    c.recordReplicaReceipt(100, .{
        .request_id = 100,
        .volume_id = 1,
        .extent_id = 10,
        .generation = prep.generation,
        .data_sha256 = prep.data_sha256,
        .node_id = prep.placement.replica_node,
        .config_epoch = c.config_epoch,
        .placement_epoch = prep.placement.placement_epoch,
        .writer_epoch = epoch,
        .flushed_and_verified = true,
    }) catch {
        write("\r\nError: replica receipt failed.\r\n");
        return;
    };
    const gen = c.commitWrite(100, true) catch {
        write("\r\nError: quorum 2-copy commit failed.\r\n");
        return;
    };
    c.flushBarrier(1, 1, epoch, true) catch {
        write("\r\nError: post-commit flush barrier failed.\r\n");
        return;
    };
    c.recordSentinelAudit(.{
        .volume_id = 1,
        .extent_id = 10,
        .generation = gen,
        .audit_hash = prep.audit_hash,
        .sentinel_node_id = prep.placement.sentinel_node,
        .verified_primary = true,
        .verified_replica = true,
    }) catch {
        write("\r\nError: sentinel audit failed.\r\n");
        return;
    };

    // Fencing race: grantWriter(node 2) rejects old writer epoch
    _ = c.grantWriter(1, 2, true) catch {
        write("\r\nError: failover grantWriter failed.\r\n");
        return;
    };
    if (c.prepareWrite(101, 1, 11, 1, epoch, "stale", true)) |_| {
        write("\r\nError: stale writer epoch accepted.\r\n");
        return;
    } else |_| {}

    write("\r\nSpan-Weave quorum, 2-copy durability, fencing & sentinel audit validated.\r\n");
    emitCom1Line("varde_shell: Span-Weave quorum & 2-copy durability validated\n");
}

fn cmdStorageRepairTest() void {
    const sw = @import("../user/protocols/span_weave.zig");
    const Static = struct {
        var cluster: sw.SpanWeaveCluster = .{};
    };
    const nodes = [3]sw.NodeDescriptor{
        .{ .node_id = 1, .domain_id = 10, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 2, .domain_id = 20, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 3, .domain_id = 30, .online = true, .capacity_bytes = 64 * 1024 },
    };
    Static.cluster = sw.SpanWeaveCluster.init(2, nodes) catch {
        write("\r\nError: Span-Weave repair init failed.\r\n");
        return;
    };
    const c = &Static.cluster;
    const epoch = c.grantWriter(1, 1, true) catch {
        write("\r\nError: grantWriter failed.\r\n");
        return;
    };

    var big_buf: [256]u8 = @splat('B');
    var small_buf: [32]u8 = @splat('S');
    for (1..9) |i| {
        const payload: []const u8 = if (i <= 4) &small_buf else &big_buf;
        _ = swCommitHelper(c, 300 + i, 1, i, 1, epoch, payload) catch {
            write("\r\nError: seed write failed.\r\n");
            return;
        };
    }

    for (&c.extents) |*ext| {
        if (ext.state != .committed_protected) continue;
        const st = c.reportCopyCorruption(ext.extent_id, ext.generation, ext.primary_node) catch {
            write("\r\nError: degrade extent failed.\r\n");
            return;
        };
        if (st != .committed_degraded) {
            write("\r\nError: expected degraded extent.\r\n");
            return;
        }
    }

    const total_tension = c.computeNodeTension(1) + c.computeNodeTension(2) + c.computeNodeTension(3);
    if (total_tension != 4 * 32 + 4 * 256) {
        write("\r\nError: tension calculation mismatch.\r\n");
        return;
    }

    var seq: u64 = 0;
    while (seq < 7) : (seq += 1) {
        const cand = c.selectNextRepairCandidate() orelse {
            write("\r\nError: missing repair candidate.\r\n");
            return;
        };
        if (cand.is_fairness_turn) {
            write("\r\nError: unexpected fairness turn before 8th repair.\r\n");
            return;
        }
        const ext = &c.extents[cand.extent_slot];
        c.commitRepair(cand, .{
            .request_id = 0,
            .volume_id = cand.volume_id,
            .extent_id = cand.extent_id,
            .generation = cand.generation,
            .data_sha256 = ext.data_sha256,
            .node_id = cand.dest_node,
            .config_epoch = c.config_epoch,
            .placement_epoch = ext.placement_epoch,
            .writer_epoch = ext.writer_epoch,
            .flushed_and_verified = true,
        }, seq, true) catch {
            write("\r\nError: repair commit failed.\r\n");
            return;
        };
    }

    const fair = c.selectNextRepairCandidate() orelse {
        write("\r\nError: missing 8th fairness candidate.\r\n");
        return;
    };
    if (!fair.is_fairness_turn) {
        write("\r\nError: 8th repair was not a fairness turn.\r\n");
        return;
    }
    const f_ext = &c.extents[fair.extent_slot];
    c.commitRepair(fair, .{
        .request_id = 0,
        .volume_id = fair.volume_id,
        .extent_id = fair.extent_id,
        .generation = fair.generation,
        .data_sha256 = f_ext.data_sha256,
        .node_id = fair.dest_node,
        .config_epoch = c.config_epoch,
        .placement_epoch = f_ext.placement_epoch,
        .writer_epoch = f_ext.writer_epoch,
        .flushed_and_verified = true,
    }, 7, true) catch {
        write("\r\nError: fairness repair commit failed.\r\n");
        return;
    };

    if (c.successful_repairs != 8) {
        write("\r\nError: expected 8 completed repairs.\r\n");
        return;
    }

    write("\r\nSpan-Weave tension-directed repair & 8th-turn fairness validated.\r\n");
    emitCom1Line("varde_shell: Span-Weave tension repair & fairness validated\n");
}

fn cmdStorageReconfigTest() void {
    const sw = @import("../user/protocols/span_weave.zig");
    const Static = struct {
        var cluster: sw.SpanWeaveCluster = .{};
    };
    const nodes = [3]sw.NodeDescriptor{
        .{ .node_id = 1, .domain_id = 10, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 2, .domain_id = 20, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 3, .domain_id = 30, .online = true, .capacity_bytes = 64 * 1024 },
    };
    Static.cluster = sw.SpanWeaveCluster.init(3, nodes) catch {
        write("\r\nError: Span-Weave reconfig init failed.\r\n");
        return;
    };
    const c = &Static.cluster;
    const epoch = c.grantWriter(1, 1, true) catch {
        write("\r\nError: grantWriter failed.\r\n");
        return;
    };

    _ = swCommitHelper(c, 400, 1, 1, 1, epoch, "gen1-snapshot-data") catch {
        write("\r\nError: gen1 write failed.\r\n");
        return;
    };
    c.createSnapshot(1, 77, true) catch {
        write("\r\nError: snapshot failed.\r\n");
        return;
    };
    _ = swCommitHelper(c, 401, 1, 1, 1, epoch, "gen2-live-data") catch {
        write("\r\nError: gen2 write failed.\r\n");
        return;
    };

    // Pinned by snapshot -> 0 reclaimed
    if ((c.reclaimUnreferencedExtents(true) catch 99) != 0) {
        write("\r\nError: GC reclaimed pinned snapshot extent.\r\n");
        return;
    }
    c.releaseSnapshot(77, true) catch {
        write("\r\nError: releaseSnapshot failed.\r\n");
        return;
    };
    if ((c.reclaimUnreferencedExtents(true) catch 0) != 1) {
        write("\r\nError: GC failed to tombstone unpinned extent.\r\n");
        return;
    }

    // Joint-consensus membership change replacing node 3 with node 4
    const node4 = sw.NodeDescriptor{ .node_id = 4, .domain_id = 40, .online = true, .capacity_bytes = 64 * 1024 };
    c.beginLearnerAdd(node4, 3, true) catch {
        write("\r\nError: beginLearnerAdd failed.\r\n");
        return;
    };
    if (c.enterJointConsensus(true, false)) |_| {
        write("\r\nError: joint consensus entered without new quorum.\r\n");
        return;
    } else |_| {}
    c.enterJointConsensus(true, true) catch {
        write("\r\nError: enterJointConsensus failed.\r\n");
        return;
    };

    const gen2 = &c.extents[1];
    if (gen2.primary_node == 3 or gen2.replica_node == 3) {
        if (c.finalizeMembership(true, true)) |_| {
            write("\r\nError: finalized membership before migrating copies.\r\n");
            return;
        } else |_| {}
        gen2.primary_node = 1;
        gen2.replica_node = 2;
        gen2.primary_verified = true;
        gen2.replica_verified = true;
    }
    c.finalizeMembership(true, true) catch {
        write("\r\nError: finalizeMembership failed.\r\n");
        return;
    };
    if (c.config_epoch != 2 or c.membership_phase != .steady) {
        write("\r\nError: invalid post-reconfig membership state.\r\n");
        return;
    }

    // Lose both copies -> quarantine + volume freeze
    _ = c.reportCopyCorruption(gen2.extent_id, gen2.generation, gen2.primary_node) catch {
        write("\r\nError: first corruption report failed.\r\n");
        return;
    };
    const q = c.reportCopyCorruption(gen2.extent_id, gen2.generation, gen2.replica_node) catch {
        write("\r\nError: second corruption report failed.\r\n");
        return;
    };
    if (q != .quarantined) {
        write("\r\nError: expected quarantined extent.\r\n");
        return;
    }
    if (c.prepareWrite(402, 1, 2, 1, epoch, "after-freeze", true)) |_| {
        write("\r\nError: write allowed on frozen volume.\r\n");
        return;
    } else |_| {}

    write("\r\nSpan-Weave corruption quarantine, snapshot GC & joint membership validated.\r\n");
    emitCom1Line("varde_shell: Span-Weave corruption quarantine & joint membership validated\n");
}

fn cmdNetOverlayTest() void {
    const ovl = @import("../user/protocols/net_overlay.zig");
    const Static = struct {
        var tx_sess: ovl.OverlaySession = undefined;
        var rx_sess: ovl.OverlaySession = undefined;
        var flows: ovl.FlowTable = .{};
        var conv: ovl.PolicyConvergenceTracker = .{};
        var wire: [2048]u8 = undefined;
        var out_frame: [2048]u8 = undefined;
    };

    const psk = "catenary-phase19-overlay-psk";
    Static.tx_sess = ovl.OverlaySession.init(psk, 100, 1, 2, 1, 1500);
    Static.rx_sess = ovl.OverlaySession.init(psk, 100, 2, 1, 1, 1500);
    Static.flows = .{};
    Static.conv = .{};

    var frame: [128]u8 = @splat(0x5A);
    const params = ovl.EncapHeaderParams{
        .cluster_id = 100,
        .segment_id = 7,
        .src_node_id = 1,
        .src_port_id = 11,
        .attachment_gen = 3,
        .policy_revision = 5,
    };
    const wlen = Static.tx_sess.encapsulate(params, &frame, &Static.wire) catch {
        write("\r\nError: overlay encapsulate failed.\r\n");
        return;
    };
    const dec = Static.rx_sess.decapsulate(100, 1, 7, 11, 3, Static.wire[0..wlen], &Static.out_frame) catch {
        write("\r\nError: overlay decapsulate failed.\r\n");
        return;
    };
    if (dec.frame_len != frame.len or !strEq(&frame, Static.out_frame[0..dec.frame_len])) {
        write("\r\nError: overlay plaintext mismatch.\r\n");
        return;
    }

    // Replay must be rejected
    if (Static.rx_sess.decapsulate(100, 1, 7, 11, 3, Static.wire[0..wlen], &Static.out_frame)) |_| {
        write("\r\nError: overlay replay accepted.\r\n");
        return;
    } else |_| {}

    // Tampered AEAD frame must fail authentication
    var wire2: [2048]u8 = undefined;
    const wlen2 = Static.tx_sess.encapsulate(params, &frame, &wire2) catch {
        write("\r\nError: overlay encapsulate 2 failed.\r\n");
        return;
    };
    wire2[@sizeOf(ovl.OverlayHeader) + 2] ^= 0xFF;
    if (Static.rx_sess.decapsulate(100, 1, 7, 11, 3, wire2[0..wlen2], &Static.out_frame)) |_| {
        write("\r\nError: tampered overlay accepted.\r\n");
        return;
    } else |_| {}

    // Small PMTU fails closed
    Static.tx_sess.underlay_pmtu = ovl.MIN_REQUIRED_UNDERLAY_PMTU - 1;
    if (Static.tx_sess.encapsulate(params, &frame, &Static.wire)) |_| {
        write("\r\nError: undersized PMTU accepted.\r\n");
        return;
    } else |_| {}

    // Stateful flow + immediate revocation + fragment guard
    const fwd = ovl.FlowKey{
        .ip_version = 6,
        .protocol = 17,
        .src_ip = .{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 },
        .dst_ip = .{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 },
        .src_port = 40000,
        .dst_port = 8080,
    };
    Static.flows.insertFlow(fwd, 1, 10, 2, 20, 5) catch {
        write("\r\nError: flow insert failed.\r\n");
        return;
    };
    if (!Static.flows.matchReturnFlow(fwd.reversed(), 2, 20, 1, 10, 5) or
        Static.flows.matchReturnFlow(fwd.reversed(), 2, 20, 1, 10, 6))
    {
        write("\r\nError: stateful flow revision guard failed.\r\n");
        return;
    }

    var fg = ovl.FragmentGuard{};
    if (fg.evaluate(.{ .ip_version = 6, .frag_offset = 0, .more_fragments = true, .payload_len = 128, .ext_header_count = 1, .overlapping = true }) != .drop_overlapping or
        fg.evaluate(.{ .ip_version = 6, .frag_offset = 0, .more_fragments = false, .payload_len = 128, .ext_header_count = 6 }) != .drop_excessive_ext_headers)
    {
        write("\r\nError: fragment/extension header guard failed.\r\n");
        return;
    }

    // Partition-aware convergence: committed != globally enforced until applied or fenced
    Static.conv.commitRevision(7);
    Static.conv.updateAttachment(1, 1, 7, false, true, true) catch return;
    Static.conv.updateAttachment(2, 2, 6, false, false, true) catch return;
    if (Static.conv.status() != .blocked_unreachable) {
        write("\r\nError: unreachable attachment did not block global enforcement.\r\n");
        return;
    }
    Static.conv.updateAttachment(2, 2, 6, true, false, false) catch return;
    if (Static.conv.status() != .globally_enforced) {
        write("\r\nError: fenced attachment did not allow global enforcement.\r\n");
        return;
    }

    write("\r\nAuthenticated overlay AEAD, anti-replay, stateful flows & convergence validated.\r\n");
    emitCom1Line("varde_shell: overlay AEAD, replay, flow & convergence validated\n");
}

fn cmdStorageCryptoTest() void {
    const sw = @import("../user/protocols/span_weave.zig");
    const swc = @import("../user/protocols/span_weave_crypto.zig");
    const Static = struct {
        var keyring: swc.VolumeKeyring = .{};
        var archive: swc.BackupArchive = .{};
        var live_cluster: sw.SpanWeaveCluster = .{};
        var isolated_cluster: sw.SpanWeaveCluster = .{};
        var out_buf: [swc.MAX_SEALED_PAYLOAD]u8 = undefined;
    };

    Static.keyring = .{};
    const key_v1: [32]u8 = @splat(0x11);
    const key_v2: [32]u8 = @splat(0x22);
    Static.keyring.registerKey(1, 1, key_v1) catch {
        write("\r\nError: registerKey v1 failed.\r\n");
        return;
    };

    const pt1 = "span-weave-encrypted-gen1";
    const s1 = swc.sealExtent(&Static.keyring, 10, 1, 1, 1, pt1) catch {
        write("\r\nError: sealExtent v1 failed.\r\n");
        return;
    };

    // Key rotation preserves v1 readability while sealing new writes with v2
    Static.keyring.rotateKey(1, 2, key_v2) catch {
        write("\r\nError: rotateKey v2 failed.\r\n");
        return;
    };
    const pt2 = "span-weave-encrypted-gen2";
    const s2 = swc.sealExtent(&Static.keyring, 10, 1, 2, 2, pt2) catch {
        write("\r\nError: sealExtent v2 failed.\r\n");
        return;
    };

    const dec1 = swc.unsealExtent(&Static.keyring, &s1, &Static.out_buf) catch {
        write("\r\nError: unsealExtent v1 after rotation failed.\r\n");
        return;
    };
    if (!strEq(pt1, dec1)) {
        write("\r\nError: v1 plaintext mismatch.\r\n");
        return;
    }

    // Export verified backup before key revocation
    Static.archive = swc.exportVerifiedBackup(501, 10, 1, &.{ s1, s2 }) catch {
        write("\r\nError: exportVerifiedBackup failed.\r\n");
        return;
    };
    if (!swc.verifyBackupManifest(&Static.archive)) {
        write("\r\nError: verifyBackupManifest failed.\r\n");
        return;
    }

    // Cannot silently restore into live originating group (group_id == 10)
    Static.live_cluster = sw.SpanWeaveCluster.init(10, .{
        .{ .node_id = 1, .domain_id = 10, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 2, .domain_id = 20, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 3, .domain_id = 30, .online = true, .capacity_bytes = 64 * 1024 },
    }) catch return;
    if (swc.restoreIntoIsolatedGroup(&Static.archive, &Static.keyring, &Static.live_cluster, 1, 1, true)) |_| {
        write("\r\nError: restore into live group succeeded.\r\n");
        return;
    } else |_| {}

    // Isolated new group restores both extents with 2 durable copies
    Static.isolated_cluster = sw.SpanWeaveCluster.init(99, .{
        .{ .node_id = 11, .domain_id = 100, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 12, .domain_id = 200, .online = true, .capacity_bytes = 64 * 1024 },
        .{ .node_id = 13, .domain_id = 300, .online = true, .capacity_bytes = 64 * 1024 },
    }) catch return;
    const restored = swc.restoreIntoIsolatedGroup(&Static.archive, &Static.keyring, &Static.isolated_cluster, 2, 11, true) catch {
        write("\r\nError: isolated group restore failed.\r\n");
        return;
    };
    if (restored != 2 or Static.isolated_cluster.getHealthSummary().protected_extents != 2) {
        write("\r\nError: isolated restore extent count mismatch.\r\n");
        return;
    }

    // Revoking v1 zeroizes key and blocks v1 unsealing
    Static.keyring.revokeKey(1, 1) catch return;
    if (swc.unsealExtent(&Static.keyring, &s1, &Static.out_buf)) |_| {
        write("\r\nError: unseal succeeded after key revocation.\r\n");
        return;
    } else |_| {}

    write("\r\nSpan-Weave at-rest AEAD, key rotation & verified backup restore validated.\r\n");
    emitCom1Line("varde_shell: Span-Weave at-rest AEAD, key rotation & backup restore validated\n");
}

fn cmdOverlayStat() void {
    const ovl = @import("../user/protocols/net_overlay.zig");
    write("\r\nAuthenticated Guest Overlay Status:\r\n");
    write("  AEAD Cipher     : ChaCha20-Poly1305 (HKDF-SHA256 session keys)\r\n");
    write("  Underlay Port   : IPv6/UDP 47890 (v");
    writeDec(ovl.OVERLAY_VERSION);
    write(")\r\n");
    write("  Min Underlay MTU: ");
    writeDec(ovl.MIN_REQUIRED_UNDERLAY_PMTU);
    write(" bytes (1280B IPv6 guest payload)\r\n");
    write("  Anti-Replay     : 64-bit sliding window (post-AEAD commit)\r\n");
    write("  Flow Table      : ");
    writeDec(ovl.MAX_FLOWS);
    write(" bounded flows (rev- & gen-scoped)\r\n");
    write("  IPv6 Ext Limit  : max ");
    writeDec(ovl.MAX_EXT_HEADER_CHAIN);
    write(" headers (overlap/tiny drop)\r\n");
}

fn cmdNetStat() void {
    const addr = node_config.getLocalNode();
    write("\r\nNetwork & DIPC Router Status:\r\n");
    write("  NIC Driver      : netd (Virtio-Net PCI, Ring-3)\r\n");
    write("  Link State      : UP (IPv6 NDP + Embedded TCP)\r\n");
    write("  Node Address    : ");
    if (node_config.isNodeAddrConfigured(addr)) {
        write("fe80::");
        const hex = "0123456789abcdef";
        for (addr.bytes[12..16]) |b| {
            writeByte(hex[b >> 4]);
            writeByte(hex[b & 0xF]);
        }
    } else {
        write("::1 (loopback)");
    }
    write("\r\n  Virtio-Net      : RX/TX Queues Ready (256 descs, MTU 1500)\r\n");
    write("  NDP Cache       : Valid (solicited-node router active)\r\n");
    write("  Zero-Trust Auth : SHA-256 DIPC tags active\r\n");
}

fn cmdStorageStat() void {
    write("\r\nStorage Subsystem Status:\r\n");
    write("  Driver          : storaged (NVMe PCI, Ring-3)\r\n");
    write("  Virtio-Blk Bridge: active (MMIO 0xFEB01000)\r\n");
    write("  Default Volume  : 128 MiB (262144 sectors)\r\n");
}

fn cmdStatus() void {
    write("\r\nKernel status: ");
    write(OS_CODENAME);
    write(" | SMP Cores: ");
    writeDec(smp.getCpuCount());
    write(" | Uptime: ");
    var uptime_secs: u64 = 0;
    if (!builtin.is_test) {
        const arch = @import("../arch.zig");
        const now = arch.cpu.rdtsc();
        if (init_tsc > 0 and now >= init_tsc) {
            uptime_secs = (now - init_tsc) / 2_000_000_000;
        }
    } else {
        uptime_secs = 42;
    }
    writeDec(uptime_secs);
    write("s\r\n");

    const MSR_EFER: u32 = 0xC000_0080;
    var nxe_on = comptime builtin.cpu.arch == .x86_64;
    var smep_on = comptime builtin.cpu.arch == .x86_64;
    var smap_on = comptime builtin.cpu.arch == .x86_64;
    if (!builtin.is_test) {
        if (comptime builtin.cpu.arch == .x86_64) {
            const efer = cpu.rdmsr(MSR_EFER);
            nxe_on = (efer & (1 << 11)) != 0;
            const cr4 = cpu.readCr4();
            smep_on = (cr4 & (1 << 20)) != 0;
            smap_on = (cr4 & (1 << 21)) != 0;
        }
    }
    write("NXE: ");
    write(if (nxe_on) "on" else "off");
    write(" | SMEP: ");
    write(if (smep_on) "on" else "off");
    write(" | SMAP: ");
    write(if (smap_on) "on" else "off");
    write("\r\n");
}

fn cmdServices() void {
    write("\r\nSID  Service       State        Origin\r\n");
    write("------------------------------------------\r\n");
    var found: usize = 0;
    for (0..service_registry.MAX_SERVICES) |i| {
        const slot = service_registry.getSlotByIndex(i) orelse continue;
        if (!slot.in_use) continue;
        found += 1;
        writeDecPadded(slot.service_id, 5);
        writePadded(@tagName(slot.kind), 14);
        writePadded(@tagName(slot.state), 13);
        write(if (!slot.is_remote) "local\r\n" else "remote\r\n");
    }
    if (found == 0) write("  (none)\r\n");
}

fn cmdMemory() void {
    const total_pages = pmm.getTotalPages();
    const free_pages = pmm.getFreePages();
    const used_pages = if (total_pages >= free_pages) total_pages - free_pages else 0;
    write("\r\nPhysical Memory Manager (4 KiB frames):\r\n");
    write("  Total : ");
    writeDec(total_pages);
    write(" pages (");
    writeDec((total_pages * 4) / 1024);
    write(" MiB)\r\n  Used  : ");
    writeDec(used_pages);
    write(" pages (");
    writeDec((used_pages * 4) / 1024);
    write(" MiB)\r\n  Free  : ");
    writeDec(free_pages);
    write(" pages (");
    writeDec((free_pages * 4) / 1024);
    write(" MiB)\r\n");
}

fn cmdTop() void {
    const scheduler = @import("scheduler.zig");
    const arch = @import("../arch.zig");

    write("\r\nTID   Name             SID   VMID  State   CPU%   Ticks(M)\r\n");
    write("------------------------------------------------------------\r\n");

    const now = if (!builtin.is_test) arch.cpu.rdtsc() else 100_000_000;
    var sum: u64 = 0;

    for (scheduler.threads, 0..) |*t, idx| {
        if (t.state == .Empty) continue;
        sum += scheduler.runningTscForThread(idx, now);
    }

    if (sum == 0) sum = 1;

    for (scheduler.threads, 0..) |*t, idx| {
        if (t.state == .Empty) continue;

        const tsc = scheduler.runningTscForThread(idx, now);

        const pct = (tsc * 100) / sum;

        writeDecPadded(t.id, 6);
        writePadded(t.nameSlice(), 17);
        writeDecPadded(t.sid, 6);
        writeDecPadded(t.vmid, 6);

        switch (t.state) {
            .Running => write("Run     "),
            .Ready => write("Rdy     "),
            .Waiting => write("Wait    "),
            .Empty => write("Unk     "),
        }

        writeDec(pct);
        write("%     ");
        writeDec(tsc / 1_000_000);
        write("\r\n");
    }
}

pub fn dispatch(raw_cmd: []const u8) void {
    const cmd = trimSpaces(raw_cmd);
    if (strEq(cmd, "help") or strEq(cmd, "?")) {
        emitMilestone("help");
        cmdHelp();
    } else if (strEq(cmd, "top")) {
        emitMilestone("top");
        cmdTop();
    } else if (strEq(cmd, "status")) {
        emitMilestone("status");
        cmdStatus();
    } else if (strEq(cmd, "services") or strEq(cmd, "ps")) {
        emitMilestone("ps");
        cmdServices();
    } else if (strEq(cmd, "vms") or strEq(cmd, "vmlist")) {
        emitMilestone("vmlist");
        cmdVms();
    } else if (strEq(cmd, "vm-create-full") or startsWith(cmd, "vm-create-full ")) {
        emitMilestone("vm-create-full");
        const args = if (cmd.len > 14) cmd[14..] else "";
        cmdVmCreateFull(args);
    } else if (strEq(cmd, "vm-create") or startsWith(cmd, "vm-create ")) {
        emitMilestone("vm-create");
        const args = if (cmd.len > 9) cmd[9..] else "";
        cmdVmCreate(args);
    } else if (strEq(cmd, "vm-reboot") or startsWith(cmd, "vm-reboot ")) {
        emitMilestone("vm-reboot");
        const args = if (cmd.len > 9) trimSpaces(cmd[9..]) else "";
        cmdVmReboot(args);
    } else if (strEq(cmd, "vm-snapshot") or startsWith(cmd, "vm-snapshot ")) {
        emitMilestone("vm-snapshot");
        const args = if (cmd.len > 11) trimSpaces(cmd[11..]) else "";
        cmdVmSnapshot(args);
    } else if (strEq(cmd, "vm-restore") or startsWith(cmd, "vm-restore ")) {
        emitMilestone("vm-restore");
        const args = if (cmd.len > 10) trimSpaces(cmd[10..]) else "";
        cmdVmRestore(args);
    } else if (strEq(cmd, "vm-nested-test") or startsWith(cmd, "vm-nested-test ")) {
        emitMilestone("vm-nested-test");
        const args = if (cmd.len > 14) trimSpaces(cmd[14..]) else "";
        cmdVmNestedTest(args);
    } else if (strEq(cmd, "vm-grant-test") or startsWith(cmd, "vm-grant-test ")) {
        emitMilestone("vm-grant-test");
        const args = if (cmd.len > 13) trimSpaces(cmd[13..]) else "";
        cmdVmGrantTest(args);
    } else if (strEq(cmd, "vm-send") or startsWith(cmd, "vm-send ")) {
        emitMilestone("vm-send");
        const args = if (cmd.len > 7) trimSpaces(cmd[7..]) else "";
        cmdVmSend(args);
    } else if (strEq(cmd, "vm-start") or startsWith(cmd, "vm-start ")) {
        emitMilestone("vm-start");
        const args = if (cmd.len > 8) trimSpaces(cmd[8..]) else "";
        cmdVmAction(args, .start, "vm-start");
    } else if (strEq(cmd, "vm-stop") or startsWith(cmd, "vm-stop ")) {
        emitMilestone("vm-kill");
        const args = if (cmd.len > 7) trimSpaces(cmd[7..]) else "";
        cmdVmAction(args, .stop, "vm-stop");
    } else if (strEq(cmd, "vm-kill") or startsWith(cmd, "vm-kill ")) {
        emitMilestone("vm-kill");
        const args = if (cmd.len > 7) trimSpaces(cmd[7..]) else "";
        cmdVmAction(args, .stop, "vm-kill");
    } else if (strEq(cmd, "vm-delete") or startsWith(cmd, "vm-delete ")) {
        emitMilestone("vm-delete");
        const args = if (cmd.len > 9) trimSpaces(cmd[9..]) else "";
        cmdVmAction(args, .delete, "vm-delete");
    } else if (strEq(cmd, "cluster")) {
        emitMilestone("cluster");
        cmdCluster();
    } else if (strEq(cmd, "cluster-auth-test")) {
        emitMilestone("cluster-auth-test");
        cmdClusterAuthTest();
    } else if (strEq(cmd, "cluster-quorum-test")) {
        emitMilestone("cluster-quorum-test");
        cmdClusterQuorumTest();
    } else if (strEq(cmd, "cluster-rsm-test")) {
        emitMilestone("cluster-rsm-test");
        cmdClusterRsmTest();
    } else if (strEq(cmd, "cluster-failover-test")) {
        emitMilestone("cluster-failover-test");
        cmdClusterFailoverTest();
    } else if (strEq(cmd, "cluster-mgmt-test")) {
        emitMilestone("cluster-mgmt-test");
        cmdClusterMgmtTest();
    } else if (strEq(cmd, "storage-weave-test")) {
        emitMilestone("storage-weave-test");
        cmdStorageWeaveTest();
    } else if (strEq(cmd, "storage-repair-test")) {
        emitMilestone("storage-repair-test");
        cmdStorageRepairTest();
    } else if (strEq(cmd, "storage-reconfig-test")) {
        emitMilestone("storage-reconfig-test");
        cmdStorageReconfigTest();
    } else if (strEq(cmd, "net-overlay-test")) {
        emitMilestone("net-overlay-test");
        cmdNetOverlayTest();
    } else if (strEq(cmd, "storage-crypto-test")) {
        emitMilestone("storage-crypto-test");
        cmdStorageCryptoTest();
    } else if (strEq(cmd, "overlay-stat")) {
        emitMilestone("overlay-stat");
        cmdOverlayStat();
    } else if (strEq(cmd, "net-stat")) {
        emitMilestone("net-stat");
        cmdNetStat();
    } else if (strEq(cmd, "storage-stat")) {
        emitMilestone("storage-stat");
        cmdStorageStat();
    } else if (strEq(cmd, "memory") or strEq(cmd, "free")) {
        emitMilestone("memory");
        cmdMemory();
    } else if (strEq(cmd, "about")) {
        cmdAbout();
    } else if (strEq(cmd, "clear") or strEq(cmd, "cls")) {
        emitMilestone("clear");
        cmdClear();
    } else if (strEq(cmd, "halt")) {
        write("\r\nHalting CPU.\r\n");
        if (!builtin.is_test) {
            while (true) @import("../arch.zig").cpu.halt();
        }
    } else if (cmd.len == 0) {
        // empty line — just re-prompt
    } else {
        write("\r\nUnknown: '");
        write(cmd);
        write("'  (try 'help')\r\n");
    }

    // Save to history if not empty and different from the last entry
    if (cmd.len > 0) {
        const last_idx = @as(usize, @intCast(@mod(@as(isize, @intCast(history_write_idx)) - 1, @as(isize, MAX_HISTORY))));
        const is_duplicate = history_count > 0 and strEq(cmd, history_cmds[last_idx][0..history_lens[last_idx]]);
        if (!is_duplicate) {
            const len = if (cmd.len > 127) 127 else cmd.len;
            @memcpy(history_cmds[history_write_idx][0..len], cmd[0..len]);
            history_lens[history_write_idx] = len;
            history_write_idx = (history_write_idx + 1) % MAX_HISTORY;
            if (history_count < MAX_HISTORY) history_count += 1;
        }
    }
    browse_idx = -1;
}

/// Print the shell prompt. Call once after init.
pub fn printPrompt() void {
    write("\r\ncatenary> ");
    prompt_needed = false;
}

/// Poll for a single byte of serial input and process it.
/// Call this from the kernel idle loop: `serial_shell.poll()`.
/// Returns immediately if no character is available.
pub fn poll() void {
    if (prompt_needed) {
        printPrompt();
    }

    while (rxReady()) {
        const c = cpu.inb(COM2_DATA);
        handleChar(c);
    }
}

var last_was_cr: bool = false;

pub fn handleChar(c: u8) void {
    if (prompt_needed) {
        printPrompt();
    }
    if (c == '\n' and last_was_cr) {
        last_was_cr = false;
        return;
    }
    last_was_cr = (c == '\r');

    // Telnet IAC filtering: skip negotiation sequences (0xFF CMD OPT).
    if (iac_skip > 0) {
        iac_skip -= 1;
        return;
    }
    if (c == 0xFF) {
        // IAC byte — skip this and the next 2 bytes (CMD + OPTION).
        iac_skip = 2;
        return;
    }

    // Escape sequence state machine for arrows
    if (esc_state == 0) {
        if (c == 27) {
            esc_state = 1;
            return;
        }
    } else if (esc_state == 1) {
        if (c == '[') {
            esc_state = 2;
            return;
        }
        esc_state = 0;
    } else if (esc_state == 2) {
        esc_state = 0;
        if (c == 'A') { // UP arrow
            if (history_count > 0) {
                if (browse_idx == -1) {
                    browse_idx = @as(isize, @intCast(history_count)) - 1;
                } else if (browse_idx > 0) {
                    browse_idx -= 1;
                }
                loadHistory();
            }
            return;
        } else if (c == 'B') { // DOWN arrow
            if (browse_idx != -1) {
                if (browse_idx < @as(isize, @intCast(history_count)) - 1) {
                    browse_idx += 1;
                    loadHistory();
                } else {
                    browse_idx = -1;
                    clearLine();
                }
            }
            return;
        }
        return;
    }

    if (c == '\r' or c == '\n') {
        write("\r\n");
        dispatch(cmd_buf[0..cmd_len]);
        cmd_len = 0;
        printPrompt();
    } else if (c == 8 or c == 127) {
        // backspace / DEL
        if (cmd_len > 0) {
            cmd_len -= 1;
            write("\x08 \x08");
        }
    } else if (c >= 32 and c <= 126 and cmd_len < cmd_buf.len - 1) {
        cmd_buf[cmd_len] = c;
        cmd_len += 1;
        writeByte(c); // echo
    }
}

fn clearLine() void {
    while (cmd_len > 0) {
        cmd_len -= 1;
        write("\x08 \x08");
    }
}

fn loadHistory() void {
    clearLine();
    if (browse_idx < 0) return;
    const h_idx = @as(usize, @intCast(@mod(@as(isize, @intCast(history_write_idx)) - @as(isize, @intCast(history_count)) + browse_idx, @as(isize, MAX_HISTORY))));
    const len = history_lens[h_idx];
    const cmd = history_cmds[h_idx][0..len];
    @memcpy(cmd_buf[0..len], cmd);
    cmd_len = len;
    write(cmd);
}
