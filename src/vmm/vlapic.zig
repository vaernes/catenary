const std = @import("std");
const microvm_registry = @import("microvm_registry.zig");

pub const MAX_VCPUS: usize = microvm_registry.MAX_VCPUS;
pub const TARGET_INSTANCES: usize = microvm_registry.TARGET_INSTANCES;

pub const APIC_ID_REG: u32 = 0x020;
pub const APIC_LVR_REG: u32 = 0x030;
pub const APIC_TPR_REG: u32 = 0x080;
pub const APIC_EOI_REG: u32 = 0x0B0;
pub const APIC_LDR_REG: u32 = 0x0D0;
pub const APIC_DFR_REG: u32 = 0x0E0;
pub const APIC_SVR_REG: u32 = 0x0F0;
pub const APIC_ISR_BASE: u32 = 0x100;
pub const APIC_ISR_END: u32 = 0x170;
pub const APIC_IRR_BASE: u32 = 0x200;
pub const APIC_IRR_END: u32 = 0x270;
pub const APIC_ESR_REG: u32 = 0x280;
pub const APIC_ICR_LOW_REG: u32 = 0x300;
pub const APIC_ICR_HIGH_REG: u32 = 0x310;
pub const APIC_LVT_TIMER_REG: u32 = 0x320;
pub const APIC_LVT_LINT0_REG: u32 = 0x350;
pub const APIC_LVT_LINT1_REG: u32 = 0x360;
pub const APIC_LVT_ERROR_REG: u32 = 0x370;
pub const APIC_TIMER_INIT_REG: u32 = 0x380;
pub const APIC_TIMER_CURR_REG: u32 = 0x390;
pub const APIC_TIMER_DIV_REG: u32 = 0x3E0;

pub const DELIVERY_FIXED: u32 = 0;
pub const DELIVERY_NMI: u32 = 4;
pub const DELIVERY_INIT: u32 = 5;
pub const DELIVERY_STARTUP: u32 = 6;

pub const SHORTHAND_NONE: u32 = 0;
pub const SHORTHAND_SELF: u32 = 1;
pub const SHORTHAND_ALL_INCL: u32 = 2;
pub const SHORTHAND_ALL_EXCL: u32 = 3;

pub const LVT_MASKED: u32 = 1 << 16;
pub const LVT_TIMER_PERIODIC: u32 = 1 << 17;

pub const IpiAction = union(enum) {
    none,
    start_ap: struct {
        target_vcpu: u32,
        vector: u8,
    },
    inject_fixed: struct {
        target_mask: u32,
        vector: u8,
    },
    inject_nmi: u32,
};

pub const VlapicState = struct {
    id: u32 = 0,
    version: u32 = 0x0005_0014,
    tpr: u32 = 0,
    svr: u32 = 0x0000_01FF,
    ldr: u32 = 0,
    dfr: u32 = 0xFFFF_FFFF,
    esr: u32 = 0,
    icr_low: u32 = 0,
    icr_high: u32 = 0,
    lvt_timer: u32 = LVT_MASKED,
    lvt_lint0: u32 = LVT_MASKED,
    lvt_lint1: u32 = LVT_MASKED,
    lvt_error: u32 = LVT_MASKED,
    timer_initial: u32 = 0,
    timer_current: u32 = 0,
    timer_div: u32 = 0,
    irr: [8]u32 = @splat(0),
    isr: [8]u32 = @splat(0),
    nmi_pending: bool = false,
    active: bool = false,
    waiting_for_sipi: bool = false,
    sipi_vector: u8 = 0,

    pub fn initForCpu(vcpu_idx: u32) VlapicState {
        return .{
            .id = (vcpu_idx & 0xFF) << 24,
            .active = (vcpu_idx == 0),
        };
    }

    pub fn setIrr(self: *VlapicState, vector: u8) void {
        if (vector < 16) return;
        const word_idx: usize = @intCast(vector >> 5);
        const bit_idx: u5 = @intCast(vector & 31);
        self.irr[word_idx] |= @as(u32, 1) << bit_idx;
    }

    pub fn highestIrr(self: *const VlapicState) ?u8 {
        var i: usize = 8;
        while (i > 0) {
            i -= 1;
            const w = self.irr[i];
            if (w != 0) {
                const bit: u5 = @intCast(31 - @clz(w));
                return @intCast(i * 32 + @as(usize, bit));
            }
        }
        return null;
    }

    pub fn hasDeliverableIrr(self: *const VlapicState) bool {
        const vec = self.highestIrr() orelse return false;
        return vec >= 16 and (vec >> 4) > (self.tpr >> 4);
    }

    pub fn consumeHighestIrr(self: *VlapicState) ?u8 {
        const vec = self.highestIrr() orelse return null;
        if (vec < 16 or (vec >> 4) <= (self.tpr >> 4)) return null;
        const word_idx: usize = @intCast(vec >> 5);
        const bit_idx: u5 = @intCast(vec & 31);
        const bit: u32 = @as(u32, 1) << bit_idx;
        self.irr[word_idx] &= ~bit;
        self.isr[word_idx] |= bit;
        return vec;
    }

    pub fn ackHighestIsr(self: *VlapicState) void {
        var i: usize = 8;
        while (i > 0) {
            i -= 1;
            const w = self.isr[i];
            if (w != 0) {
                const bit: u5 = @intCast(31 - @clz(w));
                self.isr[i] &= ~(@as(u32, 1) << bit);
                return;
            }
        }
    }

    pub fn tickTimer(self: *VlapicState, ticks: u32) ?u8 {
        if (ticks == 0) return null;
        if (self.timer_current == 0) return null;
        if (self.timer_current > ticks) {
            self.timer_current -= ticks;
            return null;
        }

        const periodic = (self.lvt_timer & LVT_TIMER_PERIODIC) != 0;
        self.timer_current = if (periodic and self.timer_initial > 0) self.timer_initial else 0;

        if ((self.lvt_timer & LVT_MASKED) != 0 or (self.svr & 0x100) == 0) {
            return null;
        }
        const vec: u8 = @truncate(self.lvt_timer & 0xFF);
        if (vec < 16) return null;
        self.setIrr(vec);
        return vec;
    }
};

pub const VmApicGroup = struct {
    vcpus: [MAX_VCPUS]VlapicState = initDefaultGroup(),

    fn initDefaultGroup() [MAX_VCPUS]VlapicState {
        var arr: [MAX_VCPUS]VlapicState = undefined;
        for (0..MAX_VCPUS) |i| {
            arr[i] = VlapicState.initForCpu(@intCast(i));
        }
        return arr;
    }

    pub fn reset(self: *VmApicGroup) void {
        for (0..MAX_VCPUS) |i| {
            self.vcpus[i] = VlapicState.initForCpu(@intCast(i));
        }
    }

    pub fn readMmio(self: *const VmApicGroup, vcpu_idx: u32, offset: u32) u32 {
        if (vcpu_idx >= MAX_VCPUS) return 0;
        const apic = &self.vcpus[vcpu_idx];
        return switch (offset) {
            APIC_ID_REG => apic.id,
            APIC_LVR_REG => apic.version,
            APIC_TPR_REG => apic.tpr,
            APIC_EOI_REG => 0,
            APIC_LDR_REG => apic.ldr,
            APIC_DFR_REG => apic.dfr,
            APIC_SVR_REG => apic.svr,
            APIC_ESR_REG => apic.esr,
            APIC_ICR_LOW_REG => apic.icr_low,
            APIC_ICR_HIGH_REG => apic.icr_high,
            APIC_LVT_TIMER_REG => apic.lvt_timer,
            APIC_LVT_LINT0_REG => apic.lvt_lint0,
            APIC_LVT_LINT1_REG => apic.lvt_lint1,
            APIC_LVT_ERROR_REG => apic.lvt_error,
            APIC_TIMER_INIT_REG => apic.timer_initial,
            APIC_TIMER_CURR_REG => apic.timer_current,
            APIC_TIMER_DIV_REG => apic.timer_div,
            else => blk: {
                if (offset >= APIC_ISR_BASE and offset <= APIC_ISR_END and (offset & 0xF) == 0) {
                    const idx = (offset - APIC_ISR_BASE) >> 4;
                    break :blk apic.isr[idx];
                }
                if (offset >= APIC_IRR_BASE and offset <= APIC_IRR_END and (offset & 0xF) == 0) {
                    const idx = (offset - APIC_IRR_BASE) >> 4;
                    break :blk apic.irr[idx];
                }
                break :blk 0;
            },
        };
    }

    pub fn writeMmio(self: *VmApicGroup, vcpu_idx: u32, offset: u32, val: u32) IpiAction {
        if (vcpu_idx >= MAX_VCPUS) return .none;
        const apic = &self.vcpus[vcpu_idx];
        switch (offset) {
            APIC_ID_REG => apic.id = val & 0xFF00_0000,
            APIC_TPR_REG => apic.tpr = val & 0xFF,
            APIC_EOI_REG => apic.ackHighestIsr(),
            APIC_LDR_REG => apic.ldr = val & 0xFF00_0000,
            APIC_DFR_REG => apic.dfr = val | 0x0FFF_FFFF,
            APIC_SVR_REG => apic.svr = val & 0x0000_03FF,
            APIC_ESR_REG => apic.esr = 0,
            APIC_ICR_HIGH_REG => apic.icr_high = val,
            APIC_LVT_TIMER_REG => apic.lvt_timer = val,
            APIC_LVT_LINT0_REG => apic.lvt_lint0 = val,
            APIC_LVT_LINT1_REG => apic.lvt_lint1 = val,
            APIC_LVT_ERROR_REG => apic.lvt_error = val,
            APIC_TIMER_INIT_REG => {
                apic.timer_initial = val;
                apic.timer_current = val;
            },
            APIC_TIMER_DIV_REG => apic.timer_div = val & 0x0B,
            APIC_ICR_LOW_REG => {
                apic.icr_low = val & ~@as(u32, 1 << 12);
                return self.handleIcrWrite(vcpu_idx, apic.icr_low, apic.icr_high);
            },
            else => {},
        }
        return .none;
    }

    fn computeTargetMask(self: *const VmApicGroup, src_vcpu: u32, icr_low: u32, icr_high: u32) u32 {
        const shorthand = (icr_low >> 18) & 0x3;
        const all_mask: u32 = (@as(u32, 1) << MAX_VCPUS) - 1;
        const self_bit: u32 = @as(u32, 1) << @intCast(src_vcpu);
        return switch (shorthand) {
            SHORTHAND_SELF => self_bit,
            SHORTHAND_ALL_INCL => all_mask,
            SHORTHAND_ALL_EXCL => all_mask & ~self_bit,
            else => blk: {
                const dest: u32 = (icr_high >> 24) & 0xFF;
                const logical = (icr_low & (1 << 11)) != 0;
                var mask: u32 = 0;
                for (0..MAX_VCPUS) |i| {
                    if (logical) {
                        const local_ldr: u32 = (self.vcpus[i].ldr >> 24) & 0xFF;
                        if (local_ldr != 0) {
                            if ((dest & local_ldr) != 0) {
                                mask |= @as(u32, 1) << @intCast(i);
                            }
                        } else if (i == 0 and dest == 0x01) {
                            mask |= 1;
                        }
                    } else if (((self.vcpus[i].id >> 24) & 0xFF) == dest) {
                        mask |= @as(u32, 1) << @intCast(i);
                    }
                }
                break :blk mask;
            },
        };
    }

    fn handleIcrWrite(self: *VmApicGroup, src_vcpu: u32, icr_low: u32, icr_high: u32) IpiAction {
        const delivery_mode = (icr_low >> 8) & 0x7;
        const vector: u8 = @truncate(icr_low & 0xFF);
        const mask = self.computeTargetMask(src_vcpu, icr_low, icr_high);
        if (mask == 0) return .none;

        switch (delivery_mode) {
            DELIVERY_INIT => {
                const is_level = (icr_low & (1 << 15)) != 0;
                const is_assert = (icr_low & (1 << 14)) != 0;
                if (is_level and !is_assert) return .none;
                for (1..MAX_VCPUS) |i| {
                    if ((mask & (@as(u32, 1) << @intCast(i))) != 0) {
                        self.vcpus[i].active = false;
                        self.vcpus[i].waiting_for_sipi = true;
                        self.vcpus[i].sipi_vector = 0;
                    }
                }
                return .none;
            },
            DELIVERY_STARTUP => {
                for (1..MAX_VCPUS) |i| {
                    if ((mask & (@as(u32, 1) << @intCast(i))) != 0 and self.vcpus[i].waiting_for_sipi) {
                        self.vcpus[i].waiting_for_sipi = false;
                        self.vcpus[i].active = true;
                        self.vcpus[i].sipi_vector = vector;
                        return .{ .start_ap = .{
                            .target_vcpu = @intCast(i),
                            .vector = vector,
                        } };
                    }
                }
                return .none;
            },
            DELIVERY_NMI => {
                var delivered_mask: u32 = 0;
                for (0..MAX_VCPUS) |i| {
                    const bit = @as(u32, 1) << @intCast(i);
                    if ((mask & bit) != 0 and self.vcpus[i].active) {
                        self.vcpus[i].nmi_pending = true;
                        delivered_mask |= bit;
                    }
                }
                if (delivered_mask == 0) return .none;
                return .{ .inject_nmi = delivered_mask };
            },
            DELIVERY_FIXED => {
                var delivered_mask: u32 = 0;
                for (0..MAX_VCPUS) |i| {
                    const bit = @as(u32, 1) << @intCast(i);
                    if ((mask & bit) != 0 and self.vcpus[i].active) {
                        self.vcpus[i].setIrr(vector);
                        delivered_mask |= bit;
                    }
                }
                if (delivered_mask == 0) return .none;
                return .{ .inject_fixed = .{
                    .target_mask = delivered_mask,
                    .vector = vector,
                } };
            },
            else => return .none,
        }
    }

    pub fn tickTimer(self: *VmApicGroup, vcpu_idx: u32, ticks: u32) ?u8 {
        if (vcpu_idx >= MAX_VCPUS) return null;
        return self.vcpus[vcpu_idx].tickTimer(ticks);
    }
};

var vm_apics: [TARGET_INSTANCES]VmApicGroup = @splat(.{});

fn groupForVm(vm_id: u32) ?*VmApicGroup {
    if (vm_id == 0 or vm_id > TARGET_INSTANCES) return null;
    return &vm_apics[vm_id - 1];
}

pub fn resetVm(vm_id: u32) void {
    const grp = groupForVm(vm_id) orelse return;
    grp.reset();
}

pub fn readMmio(vm_id: u32, vcpu_idx: u32, offset: u32) u32 {
    const grp = groupForVm(vm_id) orelse return 0;
    return grp.readMmio(vcpu_idx, offset);
}

pub fn writeMmio(vm_id: u32, vcpu_idx: u32, offset: u32, val: u32) IpiAction {
    const grp = groupForVm(vm_id) orelse return .none;
    return grp.writeMmio(vcpu_idx, offset, val);
}

pub fn tickTimer(vm_id: u32, vcpu_idx: u32, ticks: u32) ?u8 {
    const grp = groupForVm(vm_id) orelse return null;
    return grp.tickTimer(vcpu_idx, ticks);
}

pub fn setIrqForVcpu(vm_id: u32, vcpu_idx: u32, vector: u8) void {
    if (vcpu_idx >= MAX_VCPUS) return;
    const grp = groupForVm(vm_id) orelse return;
    grp.vcpus[vcpu_idx].setIrr(vector);
}

pub fn hasPendingVector(vm_id: u32, vcpu_idx: u32) bool {
    if (vcpu_idx >= MAX_VCPUS) return false;
    const grp = groupForVm(vm_id) orelse return false;
    return grp.vcpus[vcpu_idx].hasDeliverableIrr();
}

pub fn consumeNextVector(vm_id: u32, vcpu_idx: u32) ?u8 {
    if (vcpu_idx >= MAX_VCPUS) return null;
    const grp = groupForVm(vm_id) orelse return null;
    return grp.vcpus[vcpu_idx].consumeHighestIrr();
}

pub fn hasPendingNmi(vm_id: u32, vcpu_idx: u32) bool {
    if (vcpu_idx >= MAX_VCPUS) return false;
    const grp = groupForVm(vm_id) orelse return false;
    return grp.vcpus[vcpu_idx].nmi_pending;
}

pub fn consumePendingNmi(vm_id: u32, vcpu_idx: u32) bool {
    if (vcpu_idx >= MAX_VCPUS) return false;
    const grp = groupForVm(vm_id) orelse return false;
    if (!grp.vcpus[vcpu_idx].nmi_pending) return false;
    grp.vcpus[vcpu_idx].nmi_pending = false;
    return true;
}

pub fn getState(vm_id: u32, vcpu_idx: u32) ?*const VlapicState {
    if (vcpu_idx >= MAX_VCPUS) return null;
    const grp = groupForVm(vm_id) orelse return null;
    return &grp.vcpus[vcpu_idx];
}

test "vlapic: INIT followed by SIPI transitions AP vCPU to active with vector" {
    const t = std.testing;
    resetVm(1);

    const ap1_init = getState(1, 1).?;
    try t.expect(!ap1_init.active);
    try t.expect(!ap1_init.waiting_for_sipi);

    // SIPI before INIT must be ignored.
    _ = writeMmio(1, 0, APIC_ICR_HIGH_REG, 1 << 24);
    const early_sipi = writeMmio(1, 0, APIC_ICR_LOW_REG, (DELIVERY_STARTUP << 8) | 0x08);
    try t.expectEqual(IpiAction.none, early_sipi);
    try t.expect(!getState(1, 1).?.active);

    // Send INIT assert to AP #1.
    _ = writeMmio(1, 0, APIC_ICR_HIGH_REG, 1 << 24);
    const init_act = writeMmio(1, 0, APIC_ICR_LOW_REG, (DELIVERY_INIT << 8) | (1 << 14));
    try t.expectEqual(IpiAction.none, init_act);
    try t.expect(getState(1, 1).?.waiting_for_sipi);

    // Send SIPI with startup vector 0x08 (0x8000 real-mode CS:IP).
    _ = writeMmio(1, 0, APIC_ICR_HIGH_REG, 1 << 24);
    const sipi_act = writeMmio(1, 0, APIC_ICR_LOW_REG, (DELIVERY_STARTUP << 8) | 0x08);
    try t.expectEqual(IpiAction{ .start_ap = .{ .target_vcpu = 1, .vector = 0x08 } }, sipi_act);
    try t.expect(getState(1, 1).?.active);
    try t.expect(!getState(1, 1).?.waiting_for_sipi);
    try t.expectEqual(@as(u8, 0x08), getState(1, 1).?.sipi_vector);
}

test "vlapic: Fixed IPI routing and destination shorthands set IRR bits on active vCPUs" {
    const t = std.testing;
    resetVm(1);

    // Bring up AP #1 so both vCPU 0 and vCPU 1 are active; keep vCPU 2 and 3 inactive.
    _ = writeMmio(1, 0, APIC_ICR_HIGH_REG, 1 << 24);
    _ = writeMmio(1, 0, APIC_ICR_LOW_REG, (DELIVERY_INIT << 8) | (1 << 14));
    _ = writeMmio(1, 0, APIC_ICR_HIGH_REG, 1 << 24);
    _ = writeMmio(1, 0, APIC_ICR_LOW_REG, (DELIVERY_STARTUP << 8) | 0x10);

    // Targeted Fixed IPI to AP #1, vector 0x41.
    _ = writeMmio(1, 0, APIC_ICR_HIGH_REG, 1 << 24);
    const targeted = writeMmio(1, 0, APIC_ICR_LOW_REG, (DELIVERY_FIXED << 8) | 0x41);
    try t.expectEqual(IpiAction{ .inject_fixed = .{ .target_mask = 0b0010, .vector = 0x41 } }, targeted);
    try t.expectEqual(@as(u32, 1 << 1), readMmio(1, 1, APIC_IRR_BASE + 0x20));

    // Self shorthand from AP #1, vector 0x52.
    const self_ipi = writeMmio(1, 1, APIC_ICR_LOW_REG, (SHORTHAND_SELF << 18) | (DELIVERY_FIXED << 8) | 0x52);
    try t.expectEqual(IpiAction{ .inject_fixed = .{ .target_mask = 0b0010, .vector = 0x52 } }, self_ipi);

    // All-excluding-self from BSP (vCPU 0) reaches only active AP #1, vector 0x63.
    const all_excl = writeMmio(1, 0, APIC_ICR_LOW_REG, (SHORTHAND_ALL_EXCL << 18) | (DELIVERY_FIXED << 8) | 0x63);
    try t.expectEqual(IpiAction{ .inject_fixed = .{ .target_mask = 0b0010, .vector = 0x63 } }, all_excl);

    // All-including-self from AP #1 reaches vCPU 0 and vCPU 1, vector 0x70.
    const all_incl = writeMmio(1, 1, APIC_ICR_LOW_REG, (SHORTHAND_ALL_INCL << 18) | (DELIVERY_FIXED << 8) | 0x70);
    try t.expectEqual(IpiAction{ .inject_fixed = .{ .target_mask = 0b0011, .vector = 0x70 } }, all_incl);
}

test "vlapic: LVT timer countdown handles one-shot, periodic, and masked modes" {
    const t = std.testing;
    resetVm(1);

    // Masked mode suppresses IRQ while still counting down.
    _ = writeMmio(1, 0, APIC_LVT_TIMER_REG, LVT_MASKED | 0xEC);
    _ = writeMmio(1, 0, APIC_TIMER_INIT_REG, 100);
    try t.expectEqual(@as(?u8, null), tickTimer(1, 0, 40));
    try t.expectEqual(@as(u32, 60), readMmio(1, 0, APIC_TIMER_CURR_REG));
    try t.expectEqual(@as(?u8, null), tickTimer(1, 0, 60));
    try t.expectEqual(@as(u32, 0), readMmio(1, 0, APIC_TIMER_CURR_REG));

    // One-shot unmasked mode fires vector 0xEC once and stops.
    _ = writeMmio(1, 0, APIC_LVT_TIMER_REG, 0xEC);
    _ = writeMmio(1, 0, APIC_TIMER_INIT_REG, 50);
    try t.expectEqual(@as(?u8, null), tickTimer(1, 0, 20));
    try t.expectEqual(@as(?u8, 0xEC), tickTimer(1, 0, 30));
    try t.expectEqual(@as(u32, 0), readMmio(1, 0, APIC_TIMER_CURR_REG));
    try t.expectEqual(@as(?u8, null), tickTimer(1, 0, 10));

    // Periodic unmasked mode fires and reloads timer_initial.
    _ = writeMmio(1, 0, APIC_LVT_TIMER_REG, LVT_TIMER_PERIODIC | 0xED);
    _ = writeMmio(1, 0, APIC_TIMER_INIT_REG, 25);
    try t.expectEqual(@as(?u8, 0xED), tickTimer(1, 0, 25));
    try t.expectEqual(@as(u32, 25), readMmio(1, 0, APIC_TIMER_CURR_REG));
    try t.expectEqual(@as(?u8, 0xED), tickTimer(1, 0, 25));
    try t.expectEqual(@as(u32, 25), readMmio(1, 0, APIC_TIMER_CURR_REG));
}

test "vlapic: NMI delivery (physical & logical), TPR filtering, consumeHighestIrr, and EOI" {
    const t = std.testing;
    resetVm(1);

    // Self NMI in physical mode.
    const self_nmi = writeMmio(1, 0, APIC_ICR_LOW_REG, (SHORTHAND_SELF << 18) | (DELIVERY_NMI << 8));
    try t.expectEqual(IpiAction{ .inject_nmi = 0b0001 }, self_nmi);
    try t.expect(hasPendingNmi(1, 0));
    try t.expect(consumePendingNmi(1, 0));
    try t.expect(!hasPendingNmi(1, 0));

    // Logical destination NMI targeting LDR=0x01 fallback on vCPU 0.
    _ = writeMmio(1, 0, APIC_ICR_HIGH_REG, 0x0100_0000);
    const log_nmi = writeMmio(1, 0, APIC_ICR_LOW_REG, (1 << 11) | (DELIVERY_NMI << 8));
    try t.expectEqual(IpiAction{ .inject_nmi = 0b0001 }, log_nmi);
    try t.expect(consumePendingNmi(1, 0));

    // Priority filtering via TPR: vector 0x35 masked when TPR=0x40, vector 0x51 delivered.
    setIrqForVcpu(1, 0, 0x35);
    setIrqForVcpu(1, 0, 0x51);
    _ = writeMmio(1, 0, APIC_TPR_REG, 0x40);
    try t.expect(hasPendingVector(1, 0));
    try t.expectEqual(@as(?u8, 0x51), consumeNextVector(1, 0));
    try t.expectEqual(@as(u32, 1 << (0x51 & 31)), readMmio(1, 0, APIC_ISR_BASE + 0x20));
    try t.expect(!hasPendingVector(1, 0));
    try t.expectEqual(@as(?u8, null), consumeNextVector(1, 0));

    // EOI clears ISR bit; lowering TPR allows 0x35 to be delivered.
    _ = writeMmio(1, 0, APIC_EOI_REG, 0);
    try t.expectEqual(@as(u32, 0), readMmio(1, 0, APIC_ISR_BASE + 0x20));
    _ = writeMmio(1, 0, APIC_TPR_REG, 0x00);
    try t.expectEqual(@as(?u8, 0x35), consumeNextVector(1, 0));
}
