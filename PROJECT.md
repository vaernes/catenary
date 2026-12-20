# Catenary OS: Project Plan and Status

> **Scope and evidence:** Historical QEMU/KVM results cover the exercised configurations only. Physical hardware and power-loss evidence remain required for claims that depend on them; see the [acceptance matrix](#plan-acceptance). External guest installation media are user-supplied. `src/vmm/uefi_firmware.zig` is a self-test guest image (with `src/vmm/pflash.zig` / `src/vmm/fw_cfg.zig` providing an early OVMF ROM bring-up path rather than a complete persistent UEFI/Secure Boot platform), `src/vmm/nested_vmx.zig` is a state-machine model, `src/arch/x86_64/vtd.zig` builds DMAR/SLPT structures without enabling live DMA translation (`GCMD_TE`), `src/user/protocols/cow_volume.zig` is not yet wired into live guest `virtio-blk` sector writes, and `src/user/containerd.zig` (`oci_runtime.zig`) is a digest/protocol harness rather than a full OCI tar/gzip image unpacker. Complete VM snapshot and restore fail closed as unavailable.

## Plan contents

- [Hardening and platform milestones (0–29)](#hardening-and-platform-milestones)
- [OS engineering audit and remediation roadmap](#plan-engineering-audit)
- [Milestones, dependencies, and historical evidence](#expanded-scope-and-future-milestones)
- [Virtualization](#plan-virtualization)
- [Virtual guest networking](#plan-network)
- [Standalone and distributed storage](#plan-storage)
- [Cluster orchestration](#plan-cluster)
- [Guest data-plane buffers and grants](#plan-grants)
- [Future acceptance matrix](#plan-acceptance)

The sections below consolidate the project's plans, baseline audit findings, and future acceptance criteria.
Proposals and historical results are not evidence of current production readiness.

<a id="hardening-and-platform-milestones"></a>
## Hardening & Bare-Metal Platform Milestones (0–29 — Baseline & Limits)

1. **Milestones 0–4 — Core Isolation, Host ACPI/SMP, Consensus & Overlay Baseline (`9be4da3`..`709ddeb`)**:
   - **M0 (`9be4da3`)**: Fail-closed syscall dispatch bound to `current_thread.sid`, per-service DMA/recv page ownership tracking, `SYS_SERIAL_WRITE` `accessOk` + stack copy, `SYS_MAP_MMIO` RAM-overlap check, Ring-3 ELF W^X (`PF_W`/`PF_X` + `ENTRY_NX`), AP NXE/SMEP/SMAP/UMIP parity, IRQ-safe PMM locks, default-deny VMX MSR bitmap (`0xFF`), trapped `CR0.CD`/`CR0.NW`, Virtio-Net TX descriptor snapshotting, directional overlay/HTTP AEAD keys, constant-time MAC checks, and CI (`.github/workflows/ci.yml`).
   - **M1 (`9be4da3`)**: Host ACPI parser (`acpi.zig`: RSDP/XSDT/MADT/HPET/MCFG/DMAR), MADT APIC bring-up, lower-half trampoline unmap, PIT-calibrated TSC + 100 Hz LAPIC preemption timers (`0xEF`), `SYS_CLOCK_NS = 30`, host IOAPIC + IRQ broker (`0x40..0x4F`), PCIe ECAM `MCFG`, 64-op syscall mask (`SYS_MMAP = 31`, `SYS_IRQ_BIND = 32`, `SYS_IRQ_WAIT = 33`), and cooperative `FXSAVE`/`FXRSTOR`.
   - **M2–M4 (`0a68c2d`, `e4c9f21`, `709ddeb`)**: Raft §5.4.1 log comparison + §5.3 conflict truncation, HMAC-authenticated consensus RPCs, NVMe `CAP.DSTRD` + `CID` + `sfence`, bounded IPv6 `FragmentGuard` header walker, 4 KiB chunked NVMe disk copy/AEAD audit, ACPI `DMAR`/DRHD discovery, `netd` spinlocks + TCP RX draining + IPv4/IPv6 length/checksum checks, and `clusterd` local/source validation.
2. **Milestones 5–7 & 10, 13, 15–16 — Scheduler Blocking, Fast Syscalls, CSPRNG, VT-d & Service Supervision (`e3501a9`..`8b59acd`, `ee8506a`)**:
   - **SMP blocking, timers & TLB shootdowns (`e3501a9`, `5ad53b1`, `6c3b9a4`)**: Added IRQ-safe `router.receiveOrPark` (`SYS_RECV_BLOCK = 36`), `SYS_SLEEP_NS = 34` sleep queue, cross-core TLB shootdown IPI (`0xEE`), VMX 256-bit `pending_irqs` bitmap + EOI exit handling, single-slot `buffer_grant.GrantTable` for `virtio-blk`, and NVMe `buildNvmePrp` / `NvmeCidTracker` helpers. *Audit limit:* `broadcastTlbShootdown` uses a bounded timeout before `pmm.freePage`, `SYS_MAP_RECV`/`SYS_MAP_MMIO` omit shootdowns, and guest `virtio-blk` I/O in `storaged` remains single-page (`<= 4096` B).
   - **Entropy, VT-d model, `SYSCALL`/`SYSRET` & supervisor (`e7f6f97`, `b14fd3f`, `77e1a4a`, `8b59acd`, `ee8506a`)**: Added RDSEED/RDRAND-seeded ChaCha20 CSPRNG (`entropy.zig`), `SYS_GETRANDOM = 35`, `virtio_rng.zig`, VT-d register/4-level SLPT manager (`vtd.zig`), `IA32_STAR`/`LSTAR`/`FMASK` fast `SYSCALL`/`SYSRET` (`GDT` `0x2B`), and `service_manager.superviseFaultedServices` exponential-backoff restart. *Audit limit:* `vtd.init` leaves `GCMD_TE` disabled with an empty root table (`SlDomain` is unit-tested only); multi-threaded service fault teardown leaks sibling threads/PML4/claims; `fastSyscallEntry` lacks NMI/`#DB` IST isolation and canonical `RCX` validation.
3. **Milestones 8–9, 11–12, 17, 21, 24 — Virtual Switch Gateway Services, NAT44 & Ed25519/X25519 Overlay KEX (`4f267e4`..`ceabac1`)**:
   - **Built-in segment bootstrap & NAT44 (`4f267e4`, `1e46d0c`, `0416b0a`, `ceabac1`)**: Added RFC 2131 DHCPv4 responder, IPv6 SLAAC Router Advertisement responder, segment-scoped DNS A/AAAA responder (IPv4 UDP/53), virtual gateway ARP and IPv6 NDP Neighbor Advertisement responders, and policy-gated stateful `Nat44Table` translation in `virtual_switch.zig` / `netd.zig`.
   - **Node PKI & ephemeral overlay KEX (`ade3fbc`, `bd794e5`, `0816836`)**: Added Ed25519 `ClusterCa`/`NodeCertificate` and signed ephemeral X25519 overlay handshake (`OverlayKexPayload`, HKDF directional session keys) in `cluster_keys.zig`, `clusterd.zig`, and `netd.zig`. *Audit limit:* every node derives the `ClusterCa` private signing key from `build_options.cluster_secret`, `g_ephemeral_dh` is generated once per boot, `netd` retains a `g_overlay_psk` fallback on initial peer creation and `.overlay_rekey`, and the wire framing is custom `COVL` UDP/47890 rather than RFC 9147 DTLS 1.3.
4. **Milestones 14, 23, 26–27, 29 — CoW Volume Pool, Raft Snapshots, OCI Runtime Protocol & HTTP/JSON UI (`41a87f6`..`11173dc`)**:
   - **CoW & OCI models (`41a87f6`, `d33eda3`, `48c582b`, `c713a06`)**: Added extent-mapped `CowPool` with serialized NVMe metadata (`cow_volume.zig`) and `oci_runtime.zig` SHA-256 layer digest verifier, spec translator, `ContainerRegistry`, log ring, and framed guest-agent protocol. *Audit limit:* live guest `virtio-blk` reads/writes still bypass `CowPool` directly to linear LBAs, `persistCowMetadata` overwrites metadata in-place without ping-pong journaling, and `containerd.zig` runs a synthetic boot self-test without tar/gzip rootfs extraction or a live guest vsock/serial transport.
   - **Raft compaction, `InstallSnapshot` & Web UI (`4f267e4`, `48c582b`, `55f03fe`, `11173dc`, `7b946c6`)**: Added 64-entry sliding-window Raft compaction, `InstallSnapshotRequest`/`Reply`, peer re-admission handling, `std.http`/`std.json`-backed HTTP management parsing, multi-page HTML cluster UI (`http_mgmt.zig`), and `windowd` web-UI hints. *Audit limit:* Raft log entries remain volatile across reboots, `InstallSnapshot` carries metadata hashes without RSM state transfer, and candidate voting has a mid-term `voted_for` flip bug.
5. **Milestones 18–20, 22, 25, 28 — Tier-B UEFI Platform Foundation, Virtual APIC/IOAPIC & MMIO Decode (`2c72be7`..`ac05e0f`)**:
   - Added `vlapic.zig` (INIT/SIPI, fixed IPI, LVT timer model), `vioapic.zig` (24-pin redirection table), CFI01 `pflash.zig` (`0xFFC0_0000` with optional Limine `ovmf_code` module loading), QEMU `fw_cfg.zig` (`0x510`/`0x511`/`0x514` DMA + guest RSDP/XSDT/MADT/MCFG tables), `ramfb.zig` (`800x600` XRGB8888), Virtio-PCI v1.0 capability lists + PCIe ECAM/BAR0 sizing (`pc_platform.zig`), and unified x86 instruction decoding (`mmio_decode.zig`). *Audit limit:* all device models still execute inside Ring 0; `vlapic`/`vioapic` are not unified with `injectGuestInterrupt`; `MCFG` (`0xE000_0000`) disagrees with trapped ECAM (`0xB000_0000`); Virtio-PCI v1.0 capabilities advertise `common_cfg` at BAR0+0 while BAR0 serves Virtio-MMIO v2 registers; `efi_vars.zig` and `vtpm.zig` remain non-persistent Ring-0 prototypes.

---

<a id="plan-engineering-audit"></a>
## OS Engineering Audit & Prioritized Remediation Roadmap (2026-12-20)

> **Audit scope:** Static systems and security audit of the 53,370-LoC freestanding codebase (`108` Zig/assembly files across Ring 0, VMM, and `8` Ring-3 services) against `CONSTITUTION.md`, x86_64/VMX hardware architecture specifications, Raft consensus safety invariants, and acceptance gates `A10`–`A14`.

### 1. Architectural Assessment

Catenary OS has strong foundational bones: a clean capability-bitmask syscall surface (`src/syscall_abi.zig`, `src/services/service_bootstrap.zig`), W^X Ring-3 ELF loading with SMEP/SMAP/UMIP parity, single-owner DIPC page-transfer semantics (`docs/DIPC_OWNERSHIP.md`), deterministic fixed-allocation protocol state machines (`virtual_switch.zig`, `span_weave.zig`), and `x86_64`/`aarch64` freestanding build parity (`216/216` host unit tests on 2026-12-20).

However, rapid feature expansion across Milestones 5–29 introduced **three systemic gaps** between the current tree and a bare-metal-capable Type-1 exokernel:
1. **Ring-0 / Bare-Metal SMP Safety Bugs:** Hardware APIC ID indexing mismatches, shared per-core VMX host stacks across time-sliced vCPUs, unmapped stack guard pages, 4 KiB kernel stacks, non-blocking TLB shootdown timeouts before page reclamation, unconstrained `SYS_MAP_MMIO`, and inactive VT-d DMA remapping will cause triple faults, memory corruption, or Ring-0 privilege escalation on real multi-core hardware or hostile workloads.
2. **Exokernel Boundary Erosion (`CONSTITUTION.md` §2.1):** Rather than keeping Ring 0 restricted to frame allocation, scheduling, EPT/VMCS isolation, and DIPC, virtual platform and device emulation (`virtio_*`, `pc_platform`, `pflash`, `fw_cfg`, `ramfb`, `efi_vars`, `vtpm`, `vlapic`, `vioapic`, `mmio_decode`) accumulated directly inside `kernel.elf`, while guest-writable HPAs are handed directly to `storaged`.
3. **Model-vs-Live Integration Split:** Several subsystems exist as well-tested protocol modules (`vtd.SlDomain`, `cow_volume.CowPool`, `oci_runtime`, `vlapic`/`vioapic`, `SpanWeaveCluster`) that are either bypassed by the live data path or wired only to synthetic smoke payloads.

### 2. Verified Engineering & Security Findings

#### P0 — Bare-Metal SMP, Memory Safety & Ring-0 Isolation Blockers

| ID | Subsystem & Files | Verified Finding & Impact | Blocks |
| --- | --- | --- | --- |
| `R0.1` | **APIC ID vs Logical CPU Index**<br>`src/arch/x86_64/gdt.zig`<br>`src/arch/x86_64/smp.zig`<br>`src/arch/x86_64/user_mode.zig` | **Remediated (2026-12-20):** `smp.init` pre-populates `cpus[i+1]` before INIT/SIPI (clearing on failure), `logicalCpuForLapicId()` maps hardware APIC IDs to logical indices (no raw-LAPIC fallback), and `gdt.getCurrentCpuId()` delegates to `smp.getCurrentCpuId()`. Unit-tested for non-contiguous APIC IDs (`0, 2, 4, 8, 12`) and unknown ID fallback; physical bare-metal non-contiguous APIC testing still pending. | Bare-metal SMP, `A10` |
| `R0.2` | **Shared VMX Host Exit Stack**<br>`src/arch/x86_64/vmx.zig`<br>`src/vmm/microvm_registry.zig` | **Remediated (2026-12-20):** Added per-vCPU guarded 32 KiB host exit stack (`Instance.vcpu_host_stack_region[MAX_VCPUS]`, `ensureHostStackForVcpu`, `loadHostStateForVcpu`) wired into both `setupVmcs` and `setupApVmcs` and reclaimed in `reclaimInstanceResources` after `scheduler.reclaimVmxThreadForVm`. | Multi-VM / multi-vCPU SMP, `A10` |
| `R0.3` | **Unapplied Guard Pages & 4 KiB Kernel Stacks**<br>`src/arch/x86_64/paging.zig`<br>`src/kernel/scheduler.zig`<br>`src/arch/x86_64/user_mode.zig`<br>`src/ipc/dipc.zig`<br>`src/vmm/virtio_net.zig` | **Remediated (2026-12-20):** Added IRQ-safe `paging_lock`, 1 GiB/2 MiB large-page splitting (`splitPdpteLargePage`/`splitPdeLargePage`), `mapGuardPageInPml4`/`restoreGuardPageInPml4`, and `applyGuardPages`/`unapplyGuardPages`. Switched all kernel/VMX/service threads to 32 KiB guarded stacks (`KERNEL_STACK_PAGES = 8`), applied guards on Ring-3 trap stacks, and eliminated the ~4 KiB stack buffer in `virtio_net.dispatchTxChain` via `dipc.allocEmptyPageMessage`/`finalizePageMessage`. | Ring-0 memory safety, `A10` |
| `R0.4` | **Unsafe TLB Shootdown Timeout & Missing Shootdowns**<br>`src/arch/x86_64/smp.zig`<br>`src/kernel/scheduler.zig`<br>`src/arch/x86_64/vmx.zig`<br>`src/arch/x86_64/user_mode.zig` | **Remediated (2026-12-20):** Replaced bounded drop-out ACKs with synchronous sequence-numbered `tlb_shootdown_seq`/`tlb_cpu_acked_seq` and deadlock-free `servicePendingTlbShootdown()` called from spin-wait loops, `apScheduleLoop` (with `sti` enabled), and `catenary_vmx_vmexit_bridge`. Fixed `cpus[]` default init (`.online = false`) and unconditional `PIN_BASED_EXTERNAL_INTERRUPT_EXITING`/`EXIT_CTL_ACK_INTERRUPT`/`PIN_BASED_PREEMPTION_TIMER` in `vmx.loadControlFields` so host `0xEE` IPIs never leak into dynamically launched Linux guests. Added shootdowns to `SYS_MAP_RECV` and unmap+shootdowns to `SYS_MAP_MMIO`. | Ring-0 isolation, `A10` |
| `R0.5` | **Unrestricted `SYS_MAP_MMIO`**<br>`src/arch/x86_64/io_policy.zig`<br>`src/arch/x86_64/user_mode.zig` | **Remediated (2026-12-20):** Added `MmioBar`, `ClaimTable.addWithBars`/`mmioRangeAllowed`/`releaseService`, host-reserved MMIO denylist (`LAPIC`/MSI, `IOAPIC`, `HPET`, `VT-d` DRHDs, `MCFG` ECAM), and PCI BAR size probing (`probeDeviceMmioBars`) on initial device claim; `SYS_MAP_MMIO` rejects host RAM, host-reserved MMIO, and ranges outside the caller's claimed BARs. | Driver confinement, `A10` |
| `R0.6` | **`SYSCALL`/`SYSRET` & `int 0x80` Entry Hazards**<br>`src/arch/x86_64/gdt.zig`<br>`src/arch/x86_64/idt.zig`<br>`src/arch/x86_64/user_mode.zig` | **Remediated (2026-12-20):** Added 8 KiB per-CPU IST2 (NMI), IST3 (`#DB`), and IST4 (`#MC`) stacks bound in `idt.init()` alongside IST1 (`#DF`). Removed `%fs`/`%gs` clobbering in `syscallIsr`, sanitized saved user RFLAGS (`~0x37100`), and validated lower-half canonical `%rcx` (`shrq $47`) before `sysretq` (routing invalid RIPs to `userModeBadSysretBridge`). | Ring-0 entry safety, `A10` |
| `R0.7` | **VT-d IOMMU Translation Disabled**<br>`src/arch/x86_64/vtd.zig`<br>`src/arch/x86_64/user_mode.zig` | **Remediated in code/unit tests (2026-12-20):** Added `GSTS_PRESERVE_MASK`, `CAP.SAGAW` 48-bit check, `RWBF` write-buffer flush, global IOTLB invalidation, `GCMD_TE` enable, and per-service `attachServiceDevice`/`mapServiceDmaPage`/`unmapServiceDmaPage`/`detachService` wired into `SYS_PCI_WRITE_CONFIG`, `SYS_ALLOC_DMA`, and fault teardown. Software tables unit-tested with zero frame leaks; live hardware DMAR / `-device intel-iommu` testing still pending. | Hardware DMA isolation, `A10` |
| `R0.8` | **Multi-Thread Fault Leak & Restart Race**<br>`src/kernel/scheduler.zig`<br>`src/services/task_loader.zig`<br>`src/services/service_registry.zig`<br>`src/services/service_manager.zig`<br>`src/arch/x86_64/user_mode.zig` | **Remediated (2026-12-20):** Added `Thread.terminated`, `terminateServiceThreads`, and `reapTerminatedServiceThreads` (waits until all sibling threads are parked/inactive before freeing guarded stacks). Added `task_loader.destroyUserAddressSpace` (lower-half `0..256` only, skipping DMA/IO/RECV windows), `service_registry.drainDmaPages`/`clearBoundAddressSpace`, and `releasePciClaimsForService`; `superviseFaultedServices` waits for full reap, broadcasts shootdown, drains DMA, and destroys old PML4 before restarting. | Service recovery, `A10` |
| `R0.9` | **Control-Plane Auth & HHDM Read Vector**<br>`src/control/control_handler.zig`<br>`src/arch/x86_64/vmx.zig` | **Remediated (2026-12-20):** `isAuthorizedMicrovmSource` now requires `node_config.isLocalAddress(hdr.src.node)`; `.registry_sync` requires `hdr.src.endpoint == kernel_control` and valid enum values; added `registerApprovedGuestImage`/`isApprovedGuestImageSpan` (allowing `(0, 0)` for embedded blobs and rejecting unapproved physical spans) enforced in `.create_microvm` and `vmx.stageGuestForInstance`. Unit-tested. | Control isolation, `A10`, `A12` |
| `R0.10` | **SMP Scheduler TSC Accounting Race**<br>`src/kernel/scheduler.zig`<br>`src/kernel/varde_shell.zig` | **Remediated (2026-12-20):** Replaced global scalar `last_tsc_stamp` with `last_tsc_per_cpu[smp.MAX_CPUS]` and added `runningTscForThread()` used by `varde_shell`. | Telemetry/quotas, `A10` |

#### P0/P1 — Hypervisor Correctness, Exokernel Boundary & Full-VM Platform Gaps

| ID | Subsystem & Files | Verified Finding & Impact | Blocks |
| --- | --- | --- | --- |
| `R1.1` | **AP vCPU `HLT` Termination & vCPU-0 Bias**<br>`src/arch/x86_64/vmx.zig` | **Remediated (2026-12-20):** AP vCPUs executing `cli; hlt` park cleanly until NMI or VM stop; `sti; hlt` sleeps/yields and wakes on pending vLAPIC/ext-IRQ/NMI events without `vmclear` teardown. `tryInjectTimerIrq()`, `vlapic.tickTimer()`, and lock-guarded `drainMicrovmIngress()` now run on every vCPU. | SMP guests, `A10`, `A11` |
| `R1.2` | **Guest `XCR0` / `AVX` State Leak**<br>`src/arch/x86_64/vmx.zig` | **Mitigated via feature masking (2026-12-20):** `filterCpuidValues` clears `FMA`/`XSAVE`/`OSXSAVE`/`AVX`/`F16C`/`AVX2`/`AVX512`/AMX bits and zeroes leaf `0x0D`; `CR4.OSXSAVE` is cleared and trapped (`#GP(0)` on guest write); `VMEXIT_REASON_XSETBV` injects `#UD` instead of modifying host `XCR0`. Unit-tested. Full guest `XSAVE`/`XRSTOR` switching remains future work when enabling AVX guests. | Multi-tenant VM isolation, `A10`, `A11` |
| `R1.3` | **Cross-CPU `VMCLEAR`/`INVEPT` & Registry Locking**<br>`src/arch/x86_64/smp.zig`<br>`src/arch/x86_64/idt.zig`<br>`src/arch/x86_64/vmx.zig`<br>`src/vmm/microvm_registry.zig` | **Remediated (2026-12-20):** Added synchronous sequence-numbered `VMX_MAINT_VECTOR` (`0xED`) IPI (`broadcastVmxMaint`/`servicePendingVmxMaint`), wired into `idt.init()`, `apScheduleLoop`, `acquireScheduleLock`, `broadcastTlbShootdown`, and `catenary_vmx_vmexit_bridge`. `invalidateEptRoot` broadcasts `.invept`; `reclaimInstanceResources` issues remote `.vmclear` under a new per-`Instance` spinlock (`instance_lock`) and exit stats use `recordExitStats`. | Safe VM teardown, `A10` |
| `R1.4` | **Split Virtual Interrupt Controllers**<br>`src/arch/x86_64/vmx.zig`<br>`src/vmm/vlapic.zig`<br>`src/vmm/vioapic.zig`<br>`src/vmm/virtio_net.zig`<br>`src/vmm/uefi_firmware.zig` | **Remediated (2026-12-20):** Unified `LAPIC_MMIO_BASE` reads/writes onto `vlapic` (added `DELIVERY_NMI`, logical flat-mode destination matching, `consumeHighestIrr`, TPR priority filtering, `EOI` ISR clearing). Added `vioapic.routeIrq`, wired `injectGuestInterrupt` to consult `vioapic` before 8259 PIC, wired `virtio_net.raise_irq_fn` (`IRQ 11`), upgraded `pending_ext_irqs` per-vCPU, and added INIT assert before SIPI in `uefi_firmware.zig`. Unit-tested and live-verified with Linux `NMI testsuite: remote IPI: ok \| local IPI: ok` and `uefi-smp2`. | Generic Linux/Windows/UEFI guests, `A11` |
| `R1.5` | **PCIe `MCFG`, BAR Relocation & Virtio-PCI Mismatch**<br>`src/vmm/pc_platform.zig`<br>`src/vmm/virtio_net.zig`<br>`src/vmm/virtio_blk.zig`<br>`src/arch/x86_64/vmx.zig` | **Remediated (2026-12-20):** Aligned `pc_platform` ACPI `MCFG` with `PCIE_ECAM_BASE` (`0xB000_0000`); added `GUEST_PCI_MMIO_HOLE_START`/`END` (`[0xB000_0000, 0x1_0000_0000)`) and `isValidGuestRamGpa` redirecting `> 2.75 GiB` RAM above `4 GiB`; routed GOP/Virtio-Net/Virtio-Blk MMIO via live `PciBusState.bar0Base()`; placed Virtio-PCI v1.0 caps at non-overlapping BAR0 offsets `0x0800..0x0BFF` with `handlePciCommonRead`/`Write`, `handlePciIsrRead`, and unified `handleBar0Read`/`Write`. Unit-tested. | Standard OVMF / Ubuntu / Windows PCI drivers, `A11` |
| `R1.6` | **Unconditional Nested VMX Stubs**<br>`src/arch/x86_64/vmx.zig`<br>`src/vmm/microvm_registry.zig` | **Remediated (2026-12-20):** Added `Instance.nested_vmx_enabled` (default `false`); `CPUID.1:ECX[5]` (`VMX`) is hidden unless opted in, all VMX exits `18..27`, `50`, `53` inject `#UD` when disabled, and non-`VMCALL` exits enforce `CPL == 0` (`#GP(0)` otherwise). Full operand decoding/shadow VMCS remains Track R3 (`A14`). | Guest architectural compliance, `A10`, `A14` |
| `R1.7` | **Ring-0 Virtual Device Bloat & Mutable Grant HPAs**<br>`src/arch/x86_64/vmx.zig`<br>`src/vmm/*`<br>`src/vmm/buffer_grant.zig`<br>`src/vmm/microvm_bridge.zig`<br>`src/vmm/virtio_net.zig` | **Part 1 remediated (2026-12-20):** `buffer_grant.zig` upgraded to a multi-service immutable/pinned staging broker (kernel-owned zero-on-alloc/zero-on-reclaim 4 KiB staging pages, service/endpoint/generation/attachment-gen/direction/length binding, per-VM/per-service quotas, read-only fan-out quarantine, VT-d RO/RW mapping hooks, lock-safe PMM/IOMMU reclamation). `microvm_bridge.zig` copies guest writes into immutable staging frames (supporting discontiguous GPA spans), never forwards raw guest `data_hpa` to `storaged`, copies reads out on completion, and cancels/revokes in-flight requests on service crash (`service_manager.zig`). `virtio_net.injectPacket` snapshots RX descriptor chains to prevent TOCTOU. **Remaining (`R1.7` Part 2):** extracting virtual device models (`virtio-*`, `pc_platform`, `pflash`, `fw_cfg`, `ramfb`, `efi_vars`, `vtpm`) out of Ring 0 into Ring-3 VMM processes and multi-page (`> 4 KiB`) staging grants with `buildNvmePrp`. | Exokernel boundary, `#plan-grants`, `A10` |
| `R1.8` | **Full-VM Firmware, vTPM, Media & Input Gaps**<br>`src/vmm/efi_vars.zig`<br>`src/vmm/vtpm.zig`<br>`src/vmm/pc_platform.zig` | `efi_vars.zig` and `vtpm.zig` are custom volatile Ring-0 prototypes rather than persistent `OVMF_VARS` `pflash` NVRAM + Secure Boot enrollment and standards-compliant TCG TPM 2.0 Part 3 command marshaling with encrypted NVMe persistence. Installer media (AHCI/ATAPI or Virtio-PCI v1.0 block/SCSI) and PS/2 or USB tablet/keyboard HID are not yet implemented. | `A11` (`Ubuntu 26.04 LTS`, `Windows 11 26H2`) |

#### P1/P2 — Distributed Consensus, PKI, Storage & Networking Integration Gaps

| ID | Subsystem & Files | Verified Finding & Impact | Blocks |
| --- | --- | --- | --- |
| `R2.1` | **Raft §5.2 Vote-Flip Bug, Volatile Log & 1-Node Quorum Fallback**<br>`src/user/protocols/clusterd_protocol.zig`<br>`src/user/clusterd.zig` | **Partially remediated (2026-12-20):** the mid-term `voted_for` flip in `handleVoteRequestWithLog` is removed (unit-tested and in the `varde_shell` consensus self-test; one vote per term, higher term steps down). **Still open:** `ClusterCheckpoint` persists scalar `term`/`voted_for`/`commit_index` asynchronously without the Raft `entries[]` log; `InstallSnapshot` omits RSM state payload; `executeMgmtRequest` drops `cluster_size` to `1` whenever `activePeerCount() == 0`. | Consensus safety, `A12`, `A13` |
| `R2.2` | **Shared-Secret CA Key & Legacy Fallback Paths**<br>`src/user/clusterd.zig`<br>`src/user/netd.zig`<br>`src/ipc/dipc.zig` | `ClusterCa.fromSeed(g_enroll_key)` derives the **CA private signing key** identically on every node from `cluster_secret` (any compromised node can mint arbitrary `NodeCertificate` identities). `g_ephemeral_dh` is static per boot; `netd` initializes/rekeys overlay peers with `g_overlay_psk` fallback over custom `COVL` UDP framing (not DTLS 1.3); `g_http_enc_last_seq` is one global volatile counter across all HTTP clients; legacy DIPC wire auth remains shared-HMAC without replay protection. | Unique node identity & transport security, `A12` |
| `R2.3` | **`CowPool` & Multi-Page PRP Bypass on Guest Disks**<br>`src/user/storaged.zig`<br>`src/user/protocols/cow_volume.zig` | `storaged` creates a `CowPool` on disk attach/snapshot, **but live guest `virtio-blk` reads/writes bypass `CowPool`** (`translateAttachedVmSector` writes linear LBAs directly) and reject transfers `> 4096` bytes (`buildNvmePrp` unused on guest I/O). `persistCowMetadata` overwrites metadata LBAs in-place without atomic ping-pong/WAL commit. | Durable standalone disks & snapshots, `A10`, `A11` |
| `R2.4` | **Synthetic Span-Weave Payloads vs Guest Volumes**<br>`src/user/storaged.zig`<br>`src/user/clusterd.zig`<br>`src/user/protocols/span_weave.zig` | Live `sealAndPersistSpanWeaveExtent` writes synthetic strings (`"catenary-sw-extent-v1:<gen>"`) rather than guest volume blocks, and guest `virtio-blk` writes are local-only rather than routed through a 3-node primary/replica/sentinel `SpanWeaveCluster` quorum pipeline. | Distributed virtual volumes, `A13` |
| `R2.5` | **Fragment Reassembly, IPv6 DNS/DHCPv6 & IRQ Blocking**<br>`src/user/protocols/net_overlay.zig`<br>`src/user/protocols/virtual_switch.zig`<br>`src/user/netd.zig`<br>`src/user/storaged.zig` | `FragmentGuard` drops non-initial fragments rather than performing bounded reassembly for transport policy (`FUT-NET-EDGE`); built-in DNS only handles IPv4 UDP/53 and DHCPv6 is absent; `netd` (`rxPollerLoop`) and `storaged` poll hardware rings via `SYS_YIELD`/spinloops rather than sleeping on `SYS_IRQ_BIND`/`SYS_IRQ_WAIT`. | Edge networking & CPU efficiency, `A10`, `A12` |
| `R2.6` | **Synthetic Container Runtime Harness**<br>`src/user/containerd.zig`<br>`src/user/protocols/oci_runtime.zig` | `containerd` hashes a static `0xAB` buffer and decodes a stack-local `GuestAgentFrame` at boot; OCI tar/gzip layer extraction, rootfs volume staging, and live MicroVM virtio-serial/vsock guest-agent channels remain unimplemented. | Container orchestration |

### 3. Prioritized Remediation Roadmap

Work must proceed in strict dependency order so higher-level VM, consensus, and distributed storage milestones do not build upon unsafe Ring-0 primitives:

1. **Track R0 — Ring-0, Bare-Metal SMP & Capability Hardening (`IMPLEMENTED 2026-12-20`; host/QEMU verified, physical-hardware/DMAR testing pending)**
   - **Implemented & unit/QEMU verified (`R0.1`–`R0.10`):** Logical APIC-ID indexing, per-vCPU 32 KiB guarded host exit stacks, 32 KiB guarded kernel/VMX/service stacks with 1 GiB/2 MiB HHDM large-page splitting, zero-stack-stage `virtio_net` TX, NMI/`#DB`/`#MC` IST stacks, `SYSCALL`/`SYSRET` canonical `%rcx` + RFLAGS sanitization and preserved `FS`/`GS` in `int 0x80`, per-CPU `last_tsc_per_cpu`, synchronous sequence-numbered TLB shootdowns (plus unconditional VMX external-interrupt exiting / ACK-on-exit / preemption timer and `.online = false` default CPU init), claimed-BAR `SYS_MAP_MMIO` confinement with host-reserved denylist, VT-d `GCMD_TE` + per-service SLPT domains, atomic multi-thread fault teardown & reap before restart, and control-plane local-node / `.registry_sync` / approved guest-image-span validation.
   - **Evidence (2026-12-20):**
     - Host builds & unit tests: `zig build --summary all` (`22/22`), `zig build -Dtarget=aarch64-freestanding-none --summary all` (`22/22`), `zig build test-kernel --summary all` (`222/222` pass, including 6 new Track R0 tests for `smp`, `paging`, `io_policy`, `vtd`, `scheduler`, and `control_handler`).
     - Live QEMU/KVM smoke profiles: `SMP=2 SMOKE_PROFILE=default ./test_qemu.sh` (PASS, 11s), `SMP=2 SMOKE_PROFILE=phase9 ./test_qemu.sh` (PASS, re-verified post-`vmx.zig` change), `SMP=4 SMOKE_PROFILE=phase30 ./test_qemu.sh` (PASS, re-verified post-`vmx.zig` change), `SMP=2 SMOKE_PROFILE=phase31-e1000 ./test_qemu.sh` (PASS prior to `vmx.zig` change), and `./test_qemu_cluster.sh` (PASS with zero guest `0xee` vector leakage).
     - **Not yet verified:** Physical bare-metal hosts with non-contiguous APIC IDs, live hardware VT-d DMAR / QEMU `-device intel-iommu` enforcement, and physical power-loss durability.
   - **Track R0 committed** at `5cef389`.
2. **Track R1A — Multi-vCPU VMX & Virtual Platform Correctness (`IMPLEMENTED 2026-12-20`; host/QEMU verified)**
   - **Implemented & unit/QEMU verified (`R1.1`–`R1.6`):** AP `cli; hlt` / `sti; hlt` sleep/wakeup and per-vCPU timer/ingress routing; `XSAVE`/`AVX`/`AVX2`/`AVX512`/AMX masking with trapped `CR4.OSXSAVE` and `#UD` on `XSETBV`; synchronous cross-CPU `VMX_MAINT_VECTOR` (`0xED`) for `VMCLEAR`/`INVEPT` plus per-`Instance` spinlock & `recordExitStats`; unified `vlapic`/`vioapic`/PIC IRQ routing with `DELIVERY_NMI`, logical flat destination mode, TPR filtering, `virtio_net` IRQ 11 callback, and INIT+SIPI in `uefi_firmware.zig`; aligned `MCFG` (`0xB000_0000`), below-4 GiB PCI MMIO hole (`isValidGuestRamGpa`), dynamic BAR0 relocation, and non-overlapping Virtio-PCI v1.0 caps at BAR0+`0x0800..0x0BFF`; `#UD`-gated nested VMX exits (`nested_vmx_enabled = false` default) with `CPL == 0` checks.
   - **Evidence (2026-12-20):**
     - Host builds & unit tests: `zig build --summary all` (`22/22`), `zig build -Dtarget=aarch64-freestanding-none --summary all` (`22/22`), `zig build test-kernel --summary all` (`227/227` pass, including 5 new tests in `vmx`, `vlapic`, `vioapic`, `pc_platform`, `virtio_net`, and `virtio_blk`).
     - Live QEMU/KVM smoke profiles: `SMP=2 SMOKE_PROFILE=default ./test_qemu.sh` (PASS), `SMP=2 SMOKE_PROFILE=phase9 ./test_qemu.sh` (PASS, including Linux `NMI testsuite: remote IPI: ok | local IPI: ok`), `SMP=4 SMOKE_PROFILE=phase30 ./test_qemu.sh` (PASS, `uefi-smp2` INIT+SIPI), `SMP=2 SMOKE_PROFILE=phase16 ./test_qemu.sh` (PASS, UEFI Full-VM warm reboot), and `./test_qemu_cluster.sh` (PASS on re-run in 13s; first run hit a transient `clusterd` stale-epoch peer-fencing race tracked under `R2.1`).
     - **Not yet verified:** Full `Ubuntu`/`Windows` distribution installs (`A11` / Track R1B), real `XSAVE`/`AVX` guest switching, multi-GiB (`> 2.75 GiB`) live guest boot, and physical bare-metal hosts.
   - **Committed** at `cd68165`.
   - **Next up:** Track R1B-2 (`R1.7` Part 2 Ring-3 VMM extraction + `R1.8` full-VM firmware/media/HID).
3. **Track R1B — Ring-3 VMM De-Privileging, Scoped Buffer Grants & Full-VM Platform (`A10` & `A11`)**
   - **Track R1B-1 — Scoped Immutable/Pinned Buffer Grant Broker (`R1.7` Part 1 — `IMPLEMENTED 2026-12-20`; host/QEMU verified):**
     - Replaced mutable guest `data_hpa` forwarding with kernel-owned zero-on-alloc/zero-on-reclaim 4 KiB staging pages in [buffer_grant.zig](src/vmm/buffer_grant.zig), bound to `(vmid, port_id, chain_head, owner_service_id, owner_service_gen, owner_endpoint, attachment_gen, direction, len)` with per-VM (`8`) / per-service (`24`) quotas, read-only fan-out quarantine, at-most-once `claimForCompletion`, and lock-safe VT-d RO/RW mapping (`writable = direction != .read`).
     - Wired into [microvm_bridge.zig](src/vmm/microvm_bridge.zig) (discontiguous GPA copy-in on write, copy-out on read completion, `cancelInflightBlkForService` on `storaged` crash), [service_registry.zig](src/services/service_registry.zig) (`findLocalByKind`), [service_manager.zig](src/services/service_manager.zig), [varde_shell.zig](src/kernel/varde_shell.zig), and [virtio_net.zig](src/vmm/virtio_net.zig) (RX descriptor chain snapshot preventing TOCTOU).
     - **Evidence (2026-12-20):**
       - Host builds & unit tests: `zig build --summary all` (`22/22`), `zig build -Dtarget=aarch64-freestanding-none --summary all` (`22/22`), `zig build test-kernel --summary all` (`231/231` pass, +4 new tests covering staging lifecycle/IOMMU/zeroing, RO fan-out quarantine/quotas/revocation, discontiguous write TOCTOU immunity + read copy-out + service-crash cancellation, and `virtio_net` RX non-writable chain rejection).
       - Live QEMU/KVM smoke profiles: `SMP=2 SMOKE_PROFILE=default ./test_qemu.sh` (PASS), `SMP=2 SMOKE_PROFILE=phase9 ./test_qemu.sh` (PASS — live 2-VM Linux `guest_blk` FUA write+flush+readback through staging frames), `SMP=2 SMOKE_PROFILE=phase11 ./test_qemu.sh` (PASS — live UEFI Full-VM disk FUA write + warm reboot + readback), `SMP=2 SMOKE_PROFILE=phase14 ./test_qemu.sh` (PASS — `varde_shell: buffer grant capability validated`), and `./test_qemu_cluster.sh` (PASS in 13s on re-run; first run hit the known transient `R2.1` `clusterd: dropped message from fenced peer` race).
       - **Not yet verified:** Live hardware VT-d DMAR / QEMU `-device intel-iommu` enforcement on staging frames, multi-page (`> 4 KiB`) staging grants (`R2.3`), and physical bare-metal hosts.
   - **Remaining (`R1.7` Part 2):** Extract complex device models (`virtio-*`, `pc_platform`, `pflash`, `fw_cfg`, `ramfb`, `efi_vars`, `vtpm`) out of Ring 0 into capability-scoped Ring-3 VMM backend processes driven by synchronous I/O-exit forwarding.
   - **Pinned Full-VM guest support (`R1.8`):** Add split `OVMF_CODE` (RO) + `OVMF_VARS` (persistent RW NVMe-backed CFI `pflash`) with UEFI Secure Boot key enrollment, standards-compliant TCG TPM 2.0 Part 3 command/response marshaling with encrypted per-VM NVMe state, Virtio-PCI v1.0 block/SCSI + AHCI/ATAPI ISO installer media, and PS/2 + USB HID pointer/keyboard input to pass `FUT-GUEST-U` (`Ubuntu Server 26.04 LTS`) and `FUT-GUEST-W` (`Windows 11 Pro 26H2`).
4. **Track R2A — True Node PKI, Durable Raft & Authenticated Transport (`A12`)**
   - **Consensus & persistence (`R2.1`):** Remove the mid-term candidate `voted_for` flip in `handleVoteRequestWithLog`; persist the Raft `entries[]` log and flush `current_term`/`voted_for` synchronously via NVMe WAL before sending consensus replies; serialize full RSM state in `InstallSnapshot`; prohibit `cluster_size = 1` auto-downgrade on multi-node-configured hosts.
   - **Zero-shared-secret identity & transport (`R2.2`):** Provision an offline/genesis-only `ClusterCa` public root with unique per-node CSPRNG Ed25519 keys (never deriving the CA private key on member nodes), rotate ephemeral X25519 keys per session/rekey without PSK fallback, migrate node control/DIPC and overlay associations to mutually authenticated replay-safe transport (DTLS 1.3 / AEAD channels with per-session sequence state), and disable legacy shared-HMAC remote acceptance in secure mode.
5. **Track R2B — Live CoW + 3-Node Span-Weave Volumes & Edge Networking (`A10`, `A12`, `A13`)**
   - **Storage data plane (`R2.3`, `R2.4`):** Wire `CowPool` (with atomic ping-pong/journaled metadata commits) and multi-page `buildNvmePrp` DMA into live guest `virtio-blk` requests; route distributed guest volumes through the 3-node `SpanWeaveCluster` quorum pipeline (two independently flushed AEAD copies on distinct nodes + durable 2-of-3 Raft metadata commit before guest completion).
   - **Edge networking, IRQ efficiency & containers (`R2.5`, `R2.6`):** Add bounded IPv4/IPv6 fragment reassembly before transport classification, IPv6 DNS + DHCPv6 bootstrap, and interrupt-driven (`SYS_IRQ_WAIT`) NIC/NVMe service loops; optionally complete real OCI tar/gzip layer unpacking and virtio-serial/vsock guest-agent channels in `containerd`.
6. **Track R3 — Optional L1 Support MicroVM & Nested VMX (`A14`)**
   - Only after `A10`/`A11` direct-VM isolation passes: implement full VMX instruction operand decoding, shadow VMCS lifecycle, EPT01+EPT12 -> EPT02 composition with `INVEPT`/`INVVPID` invalidation, and quota accounting for an isolated L1 Linux/KVM support MicroVM (`FUT-VIRT`, `FUT-SUPPORT-VM`).

---

## Architecture & Subsystems
Catenary OS is a distributed exokernel operating system and Type-1 bare-metal hypervisor written in Zig (targeting Zig 0.17.1).
Phases 30–31 extend Catenary OS with SMP multi-vCPU guest execution, broader physical hardware/target support (`e1000` MMIO + `aarch64` build parity), and disk-resident UEFI boot:

### Key Phase 30–31 Subsystems and Interface Contracts:
1. **Multi-vCPU VMX SMP Guests (`vcpus = 1..4`) — Phase 30 (`src/arch/x86_64/vmx.zig`, `src/vmm/microvm_registry.zig`, `src/vmm/uefi_firmware.zig`, `src/kernel/scheduler.zig`, `src/control/control_handler.zig`, `src/kernel/varde_shell.zig`, `test_qemu.sh`)**:
   - Extended `microvm_registry.MAX_VCPUS` to `4`, added per-AP VMCS physical/active-CPU tracking (`ap_vmcs_phys`, `ap_vmcs_active_cpu`, `ap_vcpu_started`, `ap_vcpu_halted`, `ap_vcpu_rip`), updated scheduler vCPU reclamation (`reclaimVmxThreadForVm`), and isolated per-vCPU VMCS state (`vmcsPtrForVcpu`, `setActiveVmcsForCpu`, `current_vcpu_per_cpu`) in `vmx.zig`.
   - Added LAPIC SIPI (`APIC_DELIVERY_MODE_SIPI = 6`) AP wakeup spawning pinned AP VMX scheduler threads (`setupApVmcs`, `resumeInstanceVcpu`), per-vCPU CPUID leaf `1` APIC ID / logical-CPU reporting, clean AP halt handling in `VMEXIT_REASON_HLT`, and the `uefi-smp2` Full-VM admission profile (`SMP=4 SMOKE_PROFILE=phase30 ./test_qemu.sh`).
2. **Intel `e1000` / `e1000e` PCI MMIO NIC Driver — Phase 31A (`src/user/netd.zig`, `test_qemu.sh`)**:
   - Added Intel `82540EM` / `e1000e` (`0x8086`, device IDs `0x100E`/`0x10D3`/`0x1004`/`0x100F`/`0x10EA`/`0x153A`/`0x15B7`/`0x15B8`) BAR0 MMIO driver path in `netd` (`lib.SYS_MAP_MMIO`, EEPROM / `RAL0`/`RAH0` MAC initialization, DMA RX/TX descriptor rings) alongside `virtio-net-pci`, verified with `SMOKE_PROFILE=phase31-e1000 ./test_qemu.sh` (HTTP GET/POST + ChaCha20-Poly1305 `/api/encrypted` + replay rejection).
3. **Persistent NVMe GPT/FAT32 ESP Installer & Zero-ISO UEFI Boot — Phase 31B (`tools/install_nvme_disk.sh`, `test_qemu.sh`)**:
   - Added `tools/install_nvme_disk.sh` to partition a GPT disk (`CATENARYDATA` at LBA `2048..131071`, `CATENARYESP` `ef00` at LBA `131072..204799`), populate a `fsck.vfat -n`-clean FAT32 ESP with `BOOTX64.EFI`, `limine.conf` (`golden_hash=`), `kernel.elf`, and 8 Ring-3 ELF modules without root privileges, and reported zero-ISO OVMF UEFI NVMe host boot with kernel hash and 8/8 service-manifest checks, NVMe storage and a VMX guest (`SMOKE_PROFILE=phase31-nvme ./test_qemu.sh`).
4. **AArch64 Cross-Architecture Build Parity — Phase 31C (`build.zig`, `src/arch.zig`, `src/arch/aarch64/cpu.zig`, `src/user/lib.zig`, `src/user/*.zig`, `src/main.zig`, `src/kernel/*.zig`, `src/control/control_handler.zig`, `src/vmm/microvm_bridge.zig`)**:
   - Unified user-space `cpuRelax()`/`cpuHalt()`, routed architecture-independent kernel spinloops/serial/SMP calls through `src/arch.zig` and `src/arch/aarch64/cpu.zig`, guarded x86-only VMX/user-mode entry paths via `comptime builtin.cpu.arch`, and configured `build.zig` (`_user_start`, `.small` code model for `aarch64`) so `zig build -Dtarget=aarch64-freestanding-none --summary all` succeeds across all `22/22` build steps.

### Key Phase 27–29 Subsystems and Interface Contracts:
1. **Live 3-Node Fault Tolerance, Fencing & AEAD Span-Weave Repair — Phase 27 (`src/user/storaged.zig`, `src/user/clusterd.zig`, `src/user/protocols/clusterd_protocol.zig`, `src/user/protocols/cluster_keys.zig`, `src/user/protocols/partition_metadata.zig`, `test_qemu_cluster_3node.sh`)**:
   - Wired `ChaCha20-Poly1305` AEAD encryption (`span_weave_crypto.sealExtent`/`unsealExtent` + HKDF `deriveStorageKey`) into live `storaged` NVMe Span-Weave writes (`SPAN_WEAVE_EXTENT_LBA_BASE = 3072..4095`) with NVMe readback verification on every stage and repair.
   - Hardened `ConsensusState` voter deduplication (`voted_peers`) and added follower election timeouts, stale-leader fencing (`fenceStalePeersAtEpoch`), tension-directed Span-Weave replica healing (`.sw_repair_extent` / `.sw_repair_commit`), and 1-of-3 minority lease expiry / storage quarantine (`test_qemu_cluster_3node.sh`).
2. **Host-Accessible HTTP Management API, IPv4/ARP Stack & Encrypted Envelope — Phase 28 (`src/user/netd.zig`, `src/user/protocols/tcp.zig`, `src/user/protocols/http_mgmt.zig`, `src/user/clusterd.zig`, `test_qemu.sh`)**:
   - Added `deriveMgmtTransportKey`, IPv4 header + IPv4 TCP checksums, ARP responder (`10.0.2.15`), unified IPv4/IPv6 TCP state machine in `netd`, multi-segment HTTP RX accumulation in `clusterd`, interactive HTML console (`GET /`), and replay-protected `ChaCha20-Poly1305` envelope endpoint (`POST /api/encrypted`), verified from the host via QEMU `hostfwd=tcp:127.0.0.1:18080-10.0.2.15:8080` (`SMOKE_PROFILE=phase28`).
3. **OVMF UEFI host boot & software integrity checks — Phase 29 (`src/main.zig`, `test_qemu.sh`, `test_qemu_cluster.sh`, `test_qemu_cluster_3node.sh`)**:
   - Packaged Limine `BOOTX64.EFI` into `/EFI/BOOT/BOOTX64.EFI` on `catenary.iso`, injected `golden_hash=$(sha256sum zig-out/bin/kernel.elf)` into the ISO `limine.conf`, and reported OVMF host boot with kernel SHA-256 and `8/8` service-manifest checks (`SMOKE_PROFILE=phase29`). Production mode fails when the expected kernel hash is absent, but the hash can come from the boot command line. These software checks are not proof of firmware-enforced UEFI Secure Boot or a hardware-rooted trust chain.

### Key Phase 22–26 Subsystems and Interface Contracts:
1. **Common Native Cluster Setup & Management Front End — Phase 22 (`src/user/windowd.zig`, `src/user/clusterd.zig`, `src/user/protocols/clusterd_protocol.zig`)**:
   - Added `Pane.cluster_ops` (`[F9]`) in `windowd` with RBAC role cycling (`[R]`), signed `MgmtRequest` actions (`[G]` initialize cluster, `[A]` admit peer, `[F]` fence/remove, `[D]` clear fence/health, `[K]` rotate keys, `[N]` step/list nodes, `[F5]` refresh), and compact `MgmtSnapshotRequest`/`MgmtSnapshotReply` snapshots (`<= 3072` bytes) backed by `clusterd` `ManagementPlane` and single-node genesis commit/quorum lease handling.
2. **End-to-End Cross-Node Guest Overlay Switching — Phase 23 (`src/user/protocols/virtual_switch.zig`, `src/user/protocols/net_overlay.zig`, `src/user/netd.zig`)**:
   - Wired dual-stack vSwitch egress validation (`validateEgressForOverlay`), remote ingress policy inspection (`decideRemoteIngress`), flow-table attachment revocation (`FlowTable.revokeForAttachment`, `matchRemoteReturnForPort`), and anti-fragmentation inspection (`FragmentGuard`) directly into live `netd` guest TX/RX paths and `OverlaySession` AEAD transport (`g_switch_lock`, `sendGuestFrameToMicrovmRx`).
3. **Durable NVMe Cluster State & Audit Persistence — Phase 24 (`src/user/protocols/cluster_journal.zig`, `src/user/protocols/partition_metadata.zig`, `src/user/storaged.zig`, `src/user/clusterd.zig`)**:
   - Reserved ping-pong NVMe journal sectors (`CLUSTER_STATE_LBA_A = 2048`, `CLUSTER_STATE_LBA_B = 2049`, `CLUSTER_JOURNAL_LBA_END = 2056`) accessed strictly by `CLUSTERD_ENDPOINT` with `CLUSTER_JOURNAL_VMID = 0xFFFF_FFFE` and CRC-32 `ClusterCheckpoint` validation + `BLK_WRITE_FUA` persistence across power cycles (`SMOKE_PROFILE=phase24`).
4. **Browser / HTTP Management API Front End — Phase 25 (`src/user/protocols/http_mgmt.zig`, `src/user/clusterd.zig`, `src/user/netd.zig`)**:
   - Added freestanding HTTP/1.1 dashboard (`GET /`) and authenticated JSON API (`GET /api/status`, `POST /api/mgmt` with `X-Catenary-Token` HMAC-style signature verification) listening on TCP port `8080`, hardened `netd` TCP socket ownership, ARP/peer resolution, and pre-`SYN|ACK` connect handling, and added follower commit-index sync plus idempotent `.sw_extent_commit` retry convergence across live 2-node QEMU clusters.
5. **Production Security Hardening — Phase 26 (`tools/gen_service_manifest.zig`, `src/user/protocols/cluster_keys.zig`, `build.zig`, `src/main.zig`, `src/services/service_manager.zig`)**:
   - Added build-time SHA-256 ELF manifest generation (`service_manifest.zig`) enforced by `-Dstrict_secure_boot` (default `true`), `-Dproduction` guard rejecting the default cluster secret, and HKDF-SHA256 domain-separated keys (`deriveMgmtKey`, `deriveOverlayPsk`, `deriveEnrollmentKey`) shared consistently across `clusterd`, `windowd`, and `netd`.
   - Historical report: production-configured build (22/22 steps), `zig build test-kernel --summary all` (4/4 steps), `./test_qemu_cluster.sh` (PASS, 8/8 service-manifest checks on each node), and QEMU smoke profiles `phase22`, `phase24`, `phase10`, `phase18`, and `phase19` (PASS). These are not firmware Secure Boot or production-readiness evidence.

### Key Phase 21 Subsystems and Interface Contracts:
1. **Live Signed Mutual Enrollment & Monotonic Heartbeats (`src/user/clusterd.zig`)**:
   - Active `.enrollment_request`/`.enrollment_ack` handshake upon peer discovery with SHA-256 signature verification (`computeAuthSignature`) before admitting peers, plus signed monotonic `.heartbeat_ping`/`.heartbeat_pong` keepalives with replay/stale-epoch enforcement.
2. **Live Cross-Node Span-Weave 2-Copy NVMe Replication (`src/user/clusterd.zig`, `src/user/storaged.zig`)**:
   - Elected leader drives live 2-copy extent writes across enrolled nodes: staging and flushing copy 1 on local NVMe (`storaged` `.sw_stage_extent` -> `doFlush()`), sending `.sw_extent_prepare` with canonical `computeDataChecksum`/`computeAuditHash`, having the peer flush copy 2 on its NVMe and return `.sw_extent_receipt`, and recording `.sw_extent_commit` on both nodes.
3. **Live AEAD Encrypted Guest Overlay over IPv6/UDP (`src/user/netd.zig`, `src/user/protocols/net_overlay.zig`)**:
   - `netd` maintains per-peer `OverlaySession` associations (`HKDF-SHA256` + `ChaCha20-Poly1305`, UDP port `47890`, 64-bit sliding anti-replay window, PMTU enforcement), transmits and decapsulates live AEAD overlay frames over Virtio-Net RX/TX, and supports `.overlay_rekey` epoch rotation.
4. **Ring-3 ABI & Toolchain Hardening (`src/arch/x86_64/user_enter.S`, `src/user/lib.zig`, `build.zig`)**:
   - Fixed System V AMD64 entry stack alignment (`RSP % 16 == 8`) in `enterUserMode`, marked spawned Ring-3 thread entries (`spawnThread`, `rxPollerLoop`, `ioWatchdogLoop`) as `callconv(.c) noreturn`, and enabled `use_llvm`/`use_lld` on all x86_64 user-space binaries.
5. **Varde Shell & Verification Harnesses (`src/kernel/varde_shell.zig`, `test_qemu_cluster.sh`, `test_qemu.sh`)**:
   - Added `overlay-stat` Varde Shell diagnostic command and unit test (`src/kernel/varde_shell_tests.zig`).
   - Upgraded `test_qemu_cluster.sh` with per-node 64 MiB NVMe disks and end-to-end 2-node assertions for remote MicroVM launch, telemetry, mutual enrollment, Raft consensus + RSM quorum commit, cross-node Span-Weave NVMe 2-copy replication, and live ChaCha20-Poly1305 overlay TX/RX.
   - Verified `zig build --summary all` (20/20 steps), `zig build test-kernel --summary all` (118/118 pass), `./test_qemu_cluster.sh` (PASS), and `SMOKE_PROFILE=phase19 ./test_qemu.sh` (PASS).

---

## Feature Inventory
Every feature identified during the Survey phase is mapped to a milestone below.

| # | Feature | Description | Milestone | Source |
|---|---------|-------------|-----------|--------|
| 1 | EPT Radix Tree Walker | Replace global `guest_maps` array with per-instance EPT PML4 radix-tree translation | M1 | Survey 1 §1.5, §2.1 |
| 2 | Dedicated VMCS Allocation | Allocate private VMCS physical pages per MicroVM instance | M1 | Survey 1 §1.1 |
| 3 | Per-Core VMXON Initialization | Enable CR4.VMXE and execute VMXON per online core in `smp.apEntry` | M1 | Survey 1 §1.3, §2.2 |
| 4 | Per-Core Host Exit Stacks & TSS | Allocate `per_cpu_host_stack` and dynamic `tssBaseForCpu(cpu_id)` | M1 | Survey 1 §1.4, §2.2 |
| 5 | VMX Thread Core Affinity | Add `pinned_cpu` to `Thread` and allow AP cores to execute VMX threads in `scheduler.zig` | M1 | Survey 1 §1.2, §2.3 |
| 6 | Per-Instance Virtual Device State | Group emulated PIC, PIT, LAPIC, UART, PCI into `VirtualDeviceState` with spinlock protection | M1 | Survey 1 §1.6, §2.4 |
| 7 | Control Plane Multi-VM Launch | Update `control_handler.zig` to stage, allocate, and distribute instances across SMP cores | M2 | Survey 1 §1.7, §4.1 |
| 8 | Virtual 16550 UART TX/RX Buffers | Per-instance 4KB circular TX buffer, 256B RX FIFO, LSR/IER/IIR emulation, RDA IRQ4 injection | M2 | Survey 2 §1.3, §1.4, §4.1 |
| 9 | Console Syscall ABI Definitions | Define `SYS_GET_VM_CONSOLE_LOG = 28` and `SYS_VM_CONSOLE_INJECT = 29` in `syscall_abi.zig` & `lib.zig` | M2 | Survey 2 §1.2, §4.1 |
| 10 | Console Syscall Whitelist & Trap | Whitelist ops 28 & 29 for `windowd` in `service_bootstrap.zig` and implement handlers in `user_mode.zig` | M2 | Survey 2 §1.2, §4.1 |
| 11 | Dual Serial Output Multiplexing | Retain mirrored output to physical COM1 with `[vm<id>]` tag alongside in-memory ring buffer | M2 | Survey 2 §3.2, §4.1 |
| 12 | windowd Guest Console Pane | Implement `Pane.guest_console = 3`, `DMA_CONSOLE_SLOT = 3`, and `drawGuestConsolePane` | M3 | Survey 2 §1.5, §4.2 |
| 13 | windowd Live Console Switching | Track `active_console_vm_id`, implement `[F6]` jump, `[F7]`/`[F8]` cycle VMs, `[C]`/`[Enter]` in VM manager | M3 | Survey 2 §2, §4.2 |
| 14 | windowd Raw Keyboard Forwarding | Forward typed characters to active MicroVM via `SYS_VM_CONSOLE_INJECT`, support scrollback navigation | M3 | Survey 2 §2, §4.2 |
| 15 | Automated Phase 9 Smoke Profile | Add `SMOKE_PROFILE=phase9` in `test_qemu.sh` with SMP>=2 validation and default build flags | M4 | Survey 3 §4, §6 |
| 16 | QEMU Monitor Key Injection for Phase 9 | Implement `inject_ui_phase9_keys` exercising VM launch, console switching, and guest shell | M4 | Survey 3 §4, §6 |
| 17 | Concurrent MicroVM Milestone Assertions | Assert concurrent multi-core VMCS/EPT milestones, console switching, and clean exit 0 | M4 | Survey 3 §4, §7 |
| 18 | Historical Testing Suite (Tiers 1-4) | Reference models and simulated scenarios; not opaque-box system tests | E2E-Track | [TEST_INFRA.md](TEST_INFRA.md); historical runner and report absent |
| 19 | Live QEMU Integration & Targeted Hardening | Validate the implementation on the declared QEMU acceptance path and run targeted regression/stress tests | M5 | Project Dual Track Spec |

---

## Milestones

| # | Name | Scope | Dependencies | Status |
|---|------|-------|-------------|--------|
| M1 | Ring 0 VMX, EPT & SMP Core Affinity | `src/arch/x86_64/vmx.zig`, `smp.zig`, `gdt.zig`, `src/kernel/scheduler.zig`, `src/vmm/microvm_registry.zig`, `microvm_bridge.zig` | none | DONE (EPT walker, per-core VMXON/stacks, TSS base, affinity, spinlocks) |
| M2 | Console Syscalls & Multi-Instance Control | `src/syscall_abi.zig`, `src/user/lib.zig`, `src/services/service_bootstrap.zig`, `src/arch/x86_64/user_mode.zig`, `src/control/control_handler.zig`, `src/arch/x86_64/vmx.zig` | M1 contracts | DONE for QEMU scope (both guests accept and answer console input; targeted production UART tests pass) |
| M3 | windowd Live Guest Serial Console & Switching | `src/user/windowd.zig` | M2 contracts | DONE for QEMU scope (live switching between both guests and both shell responses verified) |
| M4 | Automated Phase 9 Smoke Profile & Integration | `test_qemu.sh` | M2, M3 | DONE for QEMU scope (Phase 9, vmx-linux, vmx-linux-services, and ui-phase8 QEMU profiles pass) |
| M5 | Live Integration & QEMU-Scoped Hardening | Entire codebase | M1, M2, M3, M4 | Historical QEMU-scope report; not physical-host or broader isolation acceptance |
| E2E | Historical Model Testing Track | [TEST_INFRA.md](TEST_INFRA.md) | none (models and simulated traces) | Historical 50/50 report; runner and evidence file absent from this checkout |

### Historical validation evidence (2026-11-05)

- The isolated live `phase9` QEMU profile passed with KVM at SMP=2 and SMP=4. It observed distinct EPT roots, VM 1 and VM 2 launched on cores 0 and 1, both guest shells becoming ready, console switching in both directions, and a `help` response from each guest. This verifies the exercised QEMU path only.
- The complete available QEMU regression matrix passed: `default` at SMP=2/4; `vmx-linux`, `vmx-linux-services`, and `ui-phase8` at SMP=2; and `phase9` at SMP=2/4. The Linux profiles disable per-syscall UART keepalive because its injected dots fragmented literal log markers.
- `zig build test-kernel --summary all` passed 72 production kernel tests with Zig 0.17.0. Standalone Zig EPT, UART/control adversarial-model, and VMCS stress suites passed 8, 10, and 8 tests; Python discovery passed 77 tests and the focused adversarial Python suites passed 33.
- Phase 9 is complete for the declared QEMU-only acceptance scope. Physical-host acceptance and broader isolation testing are intentionally out of scope; the evidence makes no claims about physical hardware or production readiness.
- These are historical results, not current worktree verification. The referenced detailed test report and historical Python suite are absent from this checkout.

On 2026-12-20, an isolated x86 build and AArch64 cross-build succeeded and `zig build test-kernel --summary all` passed 216/216 host tests. That check did not run QEMU or physical hardware.

On the same date, after the snapshot fail-closed change, the host suite passed 216/216 and the AArch64 cross-build succeeded. In an isolated copy using QEMU/KVM, `SMOKE_PROFILE=phase12` passed by observing both snapshot and restore rejection, an explicit guest reboot, and disk readback. This is not a snapshot recovery, power-loss, or physical-host test.

## Expanded scope and future milestones

Historical implementation and smoke-profile phase numbers are not the same as the acceptance goals below. The latter are labeled A10–A14 to avoid conflating, for example, the `phase12` snapshot smoke profile with cluster acceptance goal A12. QEMU-only results do not satisfy physical-hardware gates.

The current code includes multiple-vCPU admission and AP startup, VM resource reclamation, operator vNIC policy commands, per-VM extents and experimental cluster/overlay paths. Their presence does not establish all the failure, hardware and security gates below. Complete VM snapshot and restore explicitly return unavailable until their coordinated capture and recovery are implemented.

**Phase 10 completion summary (2026-11-11 — DONE for QEMU scope; physical hardware testing out of scope):**
- **Operator firewall policy & live guest-to-guest dual-stack networking:** The Varde shell and `windowd`/`configd`/`netd` pipeline support `vnic-allow <vm-id> <in|out> <tcp|udp|icmp> <peer-ip-or-*> [port]` and `vnic-clear <vm-id>` in addition to `vnic-bind <vm-id> <ipv4-or-> <ipv6-or->`. `configd` validates local authority, request IDs, attachment generations, and policy revisions before pushing updates to `netd`. In `SMOKE_PROFILE=phase10`, two concurrently running Linux MicroVMs (VM 1 and VM 2 on SMP=2) initialize `virtio-net`, bind dual-stack addresses (`10.77.0.1`/`fd00::1` and `10.77.0.2`/`fd00::2`), verify default-deny blocking (`egress_denied`) and anti-spoofing drops (`spoofed_mac`, `unauthorized_source_address`), install explicit UDP4 and ICMPv6 allow rules, exchange live ARP, IPv4 UDP (`CATENARY-UDP4-OK`), and IPv6 ICMPv6 (`CATENARY-ICMP6-OK`) frames across the Ring-3 virtual switch, and confirm that `vnic-clear 1` immediately blocks subsequent traffic.
- **Per-VM disk extents, guest FUA/flush, and Ring-0 IRQ fix:** `configd` attaches dedicated 2048-sector (1 MiB) NVMe extents per running MicroVM (`VM 1 -> LBA 16384..18431`, `VM 2 -> LBA 18432..20479`) and detaches them when a VM stops. `storaged` enforces per-VM attachment state and translates guest relative sectors `[0, sector_count)` into the assigned LBA window, rejecting out-of-bounds or unattached guest I/O. `microvm_bridge.zig` validates 2-descriptor `VIRTIO_BLK_T_FLUSH` chains and 3-descriptor read/write chains, `control_handler.zig` authenticates local `storaged` `.virtio_blk_response` completions by source endpoint, and `vmx.injectGuestInterrupt` maps ISA IRQs (`0..15`) through the emulated PIC vector bases and IMR so `virtio-blk` IRQ 14 never collides with CPU exception vector 14 (`#PF`). Both guests verify out-of-bounds sector rejection, cross-VM extent isolation, and FUA write + explicit `VIRTIO_BLK_T_FLUSH` + readback (`blk-test`).
- **Full VM teardown and resource reclamation:** `vm-stop <vm-id>` detaches both the per-VM disk extent and host-assigned vNIC; `vm-delete <vm-id>` invokes `vmx.reclaimInstanceResources` to `VMCLEAR` the VMCS, walk the 4-level EPT radix tree freeing all mapped guest physical pages, intermediate PT/PD/PDPT tables, the EPT PML4 root, and the VMCS page, zero `pool_used`, reset `virtio-net`/`virtio-blk` device state, drop pending bridge pages, and delete the registry slot (`varde_shell: MicroVM deleted`).
- **Verification and boundaries:** `zig build` (20/20 steps), `zig build test-kernel --summary all` (87/87 tests), standalone protocol/service unit tests (`virtual_switch` 14, `netd_protocol` 3, `partition_metadata` 6, `storaged` 9, `netd` 23, `configd` 17, `windowd` 7, `containerd` 7), and KVM-backed QEMU smoke profiles (`phase10`, `phase9`, `vnic-bind`, `journal-recovery`, `journal-commit-recovery`, `corrupt-journal`, `no-nvme`, `default`) all pass. Phase 10 is complete for the declared QEMU-only acceptance scope; physical-host power-loss durability is out of scope and remains unclaimed.

| Phase | Goal and dependencies | Required deliverables | Acceptance and failure gates |
| --- | --- | --- | --- |
| **A10 — Local reliability and virtual networking** | Builds on the usable Phase 9 baseline. | Explicit VM/vCPU isolation and teardown contracts; local capability/identity hardening; real local disk write, flush/FUA and recovery semantics; standalone Ring-3 vSwitch, host-assigned vNICs, IPv4/IPv6 segments and default-deny policies. Establish locally bootstrapped credentials and durable local metadata journals for later cluster work. | Historical QEMU profiles exercise selected paths; physical power-interruption, isolation and other acceptance evidence remains outstanding. |
| **A11 — Direct full-VM platform** | Design may proceed alongside A10; persistent guest acceptance requires A10 isolation and local I/O. | Direct Type-1 generic UEFI boot, virtual PC/PCI/interrupts/timers, installation media, persistent disks and EFI variables, virtual NIC and graphical/serial consoles. Add approved Secure Boot, vTPM 2.0 and guest drivers for the selected Windows profile. | Install, reboot, access the console and network, and verify guest-flushed data using pinned Ubuntu Server 26.04 LTS and Windows 11 Pro 26H2 media. Record CPU, firmware, drivers, Secure Boot and TPM results; reject unmet prerequisites rather than bypassing them. A basic framebuffer is not a WDDM/DirectX or vendor-support claim. |
| **A12 — Authenticated cluster fabric and common native UI** | Depends on A10 local identity, journals and networking; can be developed alongside A11. | Unique node enrollment/keys; authenticated, encrypted, replay-protected node transport; safe 3-node membership, majority metadata/consensus and fencing; cross-node guest segments with versioned per-port policy; one versioned management API powering the native UI on any healthy node. Storage-specific views depend on A13. | Exercise 2+1 and 1+1+1 partitions, rejoin, spoof/replay, policy revocation and node loss. No minority writes or unsafe failover; no claim of globally enforced policy until all affected attachments apply or are verifiably fenced. Test operator authentication, roles, audit, idempotency, and stale/unreachable display. |
| **A13 — Span-Weave distributed virtual storage** | Depends on A10 real local persistence and A12 authenticated transport, quorum and fencing. | Three data nodes, rotating primary/replica/sentinel roles, immutable extent generations, two full durable copies and quorum-committed mappings, checksums, fencing, tension-directed repair, safe membership, backup and restore, and integrated storage health. | Before every successful write acknowledgement require two independently durable copies on different nodes and a committed 2-of-3 metadata majority. Test power cuts at every data/metadata boundary, lost replies, stale writers, corruption, reconfiguration, repair and recovery. Reject writes without quorum or two eligible destinations. |
| **A14 — Optional support MicroVM and nested KVM** | Research may begin earlier; release requires validated direct-VM isolation and the necessary A10/A11 device and firmware contracts. | Least-privilege Linux L1 support MicroVM, independently authored or explicitly approved guest VMM, and Catenary-provided nested VMX/EPT state, invalidation, interrupts and accounting. | On eligible hardware prove KVM actually runs an L2; test hostile L1/L2 input, containment, quotas, unavailable hardware and support-VM failure. Never silently treat software emulation as accelerated KVM; direct guests, bootstrap, recovery and quorum must remain independent. |

### Cross-cutting decisions and design references

- **Independent platform:** Author new Catenary hypervisor, network, storage and orchestration implementations independently from published specifications and established algorithms. Existing tools, approved guest operating systems, explicitly approved licensed firmware/drivers, and optional Linux/KVM in a support VM are exceptions. Use reviewed cryptography, not invented primitives. The binding policy is in the [constitution](CONSTITUTION.md) and [shared project rules](.agents/workflows/project-rules.md).
- **Virtualization:** The [VM plan](#plan-virtualization) defines direct MicroVM/full-VM profiles, guest compatibility, UEFI, device/DMA boundaries, security state, backup, and the optional L0/L1/L2 path. A shared untrusted L1 is one host-visible principal unless a separately proven per-L2 identity binding exists.
- **Networking:** The [virtual network plan](#plan-network) separates guest Ethernet from DIPC control, specifies standalone and authenticated multi-node switches, default-deny microsegmentation, IPv4/IPv6, anti-spoofing, and failure-safe policy distribution.
- **Storage:** The [storage plan](#plan-storage) specifies Span-Weave's quorum and acknowledgement order, immutable extents, integrity, fencing and tension-directed repair. A failed node may leave earlier writes with only one available copy until repair; replicas are not backups. The proposal is not a claim of global novelty or validated fault tolerance.
- **Cluster UI and recovery:** The [cluster plan](#plan-cluster) defines the common native API/UI, operator authorization and audit, bootstrap, fencing, quorum loss and later browser access. Bootstrap and rescue do not depend on distributed volumes or the support VM.
- **Evidence:** The [future acceptance matrix](#plan-acceptance) maps guest, policy, quorum, power-loss, storage repair, operator and nesting requirements to model, live-QEMU, and physical-host acceptance. Each phase must record actual results and blocked prerequisites; historical 50/50 models and log markers cannot substitute for end-to-end evidence.

---

## Interface Contracts

### 1. Kernel Virtualization ↔ Scheduler & AP Cores (`M1`)
- **Per-core VMX**:
  - `vmx.initApCore(ap_idx: usize) void`: called from `smp.apEntry(ap_idx)` after GDT/IDT reload.
  - `gdt.tssBaseForCpu(cpu_id: usize) u64`: returns address of `per_cpu_tss[cpu_id]`.
- **Core Affinity**:
  - `Thread.pinned_cpu: ?u8 = null`.
  - `scheduler.spawnWithVmx(..., pinned_cpu: ?u8) !u32`.
  - `scheduler.schedule()` executes thread only if `t.pinned_cpu == null or t.pinned_cpu.? == cpu_id`.
- **EPT Translation**:
  - `translateEptGpaToHpa(root_phys: u64, gpa: u64) ?u64`: walks 4-level PML4 tree of the given instance.

### 2. MicroVM Virtual UART ↔ Syscall ABI (`M1` ↔ `M2`)
- **Instance UART Structure** (`src/vmm/microvm_registry.zig`):
  ```zig
  pub const VmUartState = struct {
      dll: u8 = 0x01,
      dlm: u8 = 0x00,
      ier: u8 = 0,
      fcr: u8 = 0,
      lcr: u8 = 0x03,
      mcr: u8 = 0,
      scr: u8 = 0,
      irq4_pending: bool = false,
      rx_buf: [256]u8 = undefined,
      rx_head: u8 = 0,
      rx_tail: u8 = 0,
      rx_count: u8 = 0,
      tx_buf: [4096]u8 = undefined,
      tx_len: usize = 0,
  };
  ```
- **Console Syscall ABI** (`src/syscall_abi.zig`):
  - `SYS_GET_VM_CONSOLE_LOG: u64 = 28;` (arg0 = dest_dma_phys, arg1 = vmid) -> returns bytes copied (u64).
  - `SYS_VM_CONSOLE_INJECT: u64 = 29;` (arg0 = vmid, arg1 = ascii_char) -> returns status (0 = success).
- **Service Bootstrap** (`src/services/service_bootstrap.zig`):
  - `allowedSyscallMask(.windowd)` includes `bit(SYS_GET_VM_CONSOLE_LOG) | bit(SYS_VM_CONSOLE_INJECT)`.

### 3. Syscall ABI ↔ windowd TUI (`M2` ↔ `M3`)
- **DMA Slot**:
  - `windowd` uses DMA slot 3: `DMA_CONSOLE_SLOT: u64 = 3` (within 4 allocated pages).
- **Pane Identification**:
  - `Pane.guest_console = 3`.
- **Switching Hotkeys**:
  - `[F6]`: Switch focus to Guest Serial Console pane.
  - `[F7]`: Switch console to previous running MicroVM.
  - `[F8]`: Switch console to next running MicroVM.
  - `[C]` or `[Enter]` in VM Manager (F3): Jump directly to selected VM's console.
- **Input Forwarding**:
  - Raw character input while `focused_pane == .guest_console` is dispatched via `lib.syscall(SYS_VM_CONSOLE_INJECT, active_console_vm_id, ch, token)`.

### 4. System Output ↔ Automated Test Harness (`M1..M3` ↔ `M4`)
- **Log Markers**:
  - `[SMP core 0] entering guest via vmlaunch`
  - `[SMP core 1] entering guest via vmlaunch`
  - `VMX: initialized EPT root for VM 1`
  - `VMX: initialized EPT root for VM 2`
  - `[UI] Switched console to MicroVM #<id>`
  - `Catenary OS Guest Init: SUCCESS`
  - `guest_rootfs: init started`

---

## Code Layout

```
src/
├── main.zig                 # Limine entry, boot integrity checks, subsystem init
├── arch.zig                 # Cross-arch dispatch (x86_64 + aarch64 build parity)
├── syscall_abi.zig          # 64-op capability-masked syscall ABI (ops 1..36)
├── arch/
│   ├── aarch64/cpu.zig      # AArch64 freestanding build stubs
│   └── x86_64/
│       ├── acpi.zig         # RSDP/XSDT/MADT/HPET/MCFG/DMAR discovery
│       ├── gdt.zig          # Per-CPU GDT/TSS descriptors & SYSCALL data blocks
│       ├── idt.zig          # Exception/IRQ/IPI gates (0x40..0x4F, 0xEE, 0xEF)
│       ├── ioapic.zig       # Host IOAPIC redirection programming
│       ├── irq_broker.zig   # Ring-3 IRQ binding & wait queues
│       ├── paging.zig       # 4-level HHDM/user page tables, W^X & guard helpers
│       ├── smp.zig          # MADT AP bring-up, LAPIC timers, TLB shootdown IPI
│       ├── user_mode.zig    # SYSCALL/SYSRET & int 0x80 dispatch, MMIO/DMA/PCI claims
│       ├── vmx.zig          # VMX/EPT engine, vCPU lifecycle & in-kernel exit dispatch
│       └── vtd.zig          # Intel VT-d DMAR register probe & SLPT domain model
├── kernel/
│   ├── pmm.zig              # Bitmap physical frame allocator & guarded region helper
│   ├── scheduler.zig        # Per-core runqueues, sleep/recv parking, core affinity
│   ├── entropy.zig          # RDSEED/RDRAND-conditioned ChaCha20 CSPRNG
│   ├── trust.zig            # Kernel & Ring-3 ELF SHA-256 manifest verification
│   └── varde_shell.zig      # Built-in Ring-0 diagnostic & recovery shell
├── ipc/
│   ├── dipc.zig             # Single-owner 4 KiB page-flipping DIPC message format
│   └── router.zig           # Lock-protected service mailboxes & blocking receive
├── services/
│   ├── service_bootstrap.zig# Per-service 64-bit syscall capability masks
│   └── service_manager.zig  # Ring-3 ELF loader & exponential-backoff fault supervisor
├── control/
│   └── control_handler.zig  # Kernel control endpoint (VM launch/stop/teardown, storage ack)
├── vmm/
│   ├── microvm_registry.zig # Multi-VM/multi-vCPU registry, UART & device state
│   ├── microvm_bridge.zig   # Ring-0 <-> Ring-3 DIPC bridge for virtio-net/virtio-blk
│   ├── buffer_grant.zig     # Single-slot virtio-blk GPA grant tracker
│   ├── linux_boot.zig       # Linux bzImage & E820 direct boot loader
│   ├── pc_platform.zig      # Virtual PCIe ECAM, Virtio-PCI caps & guest ACPI builder
│   ├── pflash.zig           # CFI01 flash ROM/OVMF_CODE MMIO model
│   ├── fw_cfg.zig           # QEMU-style fw_cfg selector/DMA & ACPI table loader
│   ├── ramfb.zig            # 800x600 XRGB8888 guest framebuffer model
│   ├── vlapic.zig           # Virtual LAPIC state machine (INIT/SIPI, LVT timer)
│   ├── vioapic.zig          # Virtual 24-pin IOAPIC redirection model
│   ├── mmio_decode.zig      # x86_64 MMIO instruction decoder
│   ├── virtio_{net,blk,rng}.zig # Virtual network, block & RNG device models
│   ├── efi_vars.zig         # Prototype guest EFI variable state (volatile)
│   ├── vtpm.zig             # Prototype guest vTPM register model (volatile)
│   ├── nested_vmx.zig       # Nested VMX/EPT02 state-machine model
│   └── vm_snapshot.zig      # Fail-closed VM snapshot/restore contract stub
└── user/
    ├── lib.zig              # Freestanding Ring-3 syscall/DIPC runtime
    ├── netd.zig             # Virtio-Net/e1000 drivers, IPv4/IPv6/TCP, vSwitch & overlay
    ├── storaged.zig         # NVMe driver, per-VM extents, CoW pool & Span-Weave AEAD
    ├── clusterd.zig         # Enrollment, Raft consensus, fencing, HTTP API & repair
    ├── configd.zig          # Local authority for vNIC policy & VM disk attachment
    ├── windowd.zig          # Framebuffer TUI compositor, guest console & cluster ops
    ├── dashd.zig            # Local telemetry dashboard service
    ├── containerd.zig       # Partition WAL journal & OCI protocol self-test service
    ├── telemetry.zig        # Periodic host/VM resource metrics collector
    └── protocols/           # Pure state-machine & wire-protocol modules (virtual_switch,
                             # net_overlay, span_weave, cow_volume, clusterd_protocol,
                             # cluster_keys, cluster_journal, http_mgmt, oci_runtime, tcp)
test_qemu*.sh                # Automated single-node, 2-node & 3-node QEMU/KVM smoke harnesses
```


---

<a id="plan-virtualization"></a>
## Catenary virtualization plan

> **Status: proposed design, not an implementation or a compatibility claim.**
> Direct Type-1 virtualization is the primary route for both profiles below.
> All milestones and acceptance tests in this document are future work.

<a id="plan-virtualization--1-scope-and-implementation-policy"></a>
### 1. Scope and implementation policy

Catenary should host a lightweight Linux MicroVM and a generic x86_64 full VM
directly on its own Intel VMX/EPT hypervisor. The first full-VM acceptance targets
are **Ubuntu Server 26.04 LTS x86_64** and **Windows 11 Pro 26H2 x86_64**. These
are targets, not supported guests today. A Linux support MicroVM offering nested
KVM is optional and must not be needed to boot or operate either direct profile.

The platform and its VMM, device models, services, and orchestration are to be
independently authored for Catenary, not copied or adapted from another platform
implementation. Published specifications and established algorithms are valid
references; cryptographic primitives must come from an appropriately approved
standard library rather than being invented. Guest operating systems, explicitly
approved licensed guest firmware and drivers, and Linux/KVM in the optional
support VM are exceptions. The support VM's userspace VMM must itself be
independently authored or explicitly approved and licensed; it is not transplanted
into Catenary. Record provenance, versions, licenses, and security updates for all
approved external components. Guest installers, licenses, firmware, and drivers
are supplied or explicitly approved by the operator.

The initial host architecture is x86_64 Intel VT-x with EPT. AMD virtualization,
additional host architectures, live migration, GPU passthrough, and broad guest
compatibility are separate future projects, not prerequisites for these targets.

<a id="plan-virtualization--2-current-baseline-and-evidence-limits"></a>
### 2. Current baseline and evidence limits

The following describes the checked-in source and verified audit boundaries, not
a new test result:

* The [Linux boot loader](src/vmm/linux_boot.zig) parses an x86 Linux
  `bzImage` and constructs Linux boot parameters and a memory map. The
  [VMX core](src/arch/x86_64/vmx.zig) stages a kernel and initramfs, configures
  VMX/EPT and guest state, and has Linux-entry and demo paths. Early Tier-B
  platform modules ([pflash.zig](src/vmm/pflash.zig),
  [fw_cfg.zig](src/vmm/fw_cfg.zig), [ramfb.zig](src/vmm/ramfb.zig),
  [pc_platform.zig](src/vmm/pc_platform.zig), [vlapic.zig](src/vmm/vlapic.zig),
  [vioapic.zig](src/vmm/vioapic.zig), and
  [mmio_decode.zig](src/vmm/mmio_decode.zig)) provide CFI ROM/OVMF loading,
  `fw_cfg` DMA ACPI table delivery, and PCIe ECAM probing, while
  [guest asset notes](assets/guest/README.md) describe direct Linux bring-up.
  However, `MCFG` (`0xE000_0000`) currently disagrees with trapped ECAM
  (`0xB000_0000`), Virtio-PCI v1.0 capabilities advertise `common_cfg` at
  `BAR0+0` while `BAR0` still serves Virtio-MMIO v2 registers, and `>= 3 GiB`
  guest RAM overlaps below-4 GiB PCI MMIO (`R1.5`). This remains an
  experimental baseline, not working generic UEFI OS boot.
* The [instance registry](src/vmm/microvm_registry.zig) contains per-instance
  EPT-root, VMCS, quota and device fields and admits one to four vCPUs. The VMX
  code has per-vCPU VMCS state and AP startup paths; the `phase30` profile targets
  a two-vCPU self-test guest. These do **not** establish complete per-vCPU
  isolation, multi-vCPU correctness, or multi-tenant safety: `VMCS_HOST_RSP`
  still shares one `per_cpu_host_stack` per physical CPU (`R0.2`), AP `HLT`
  permanently parks the AP vCPU (`R1.1`), guest `XSETBV` mutates physical
  `XCR0` without `XSAVE`/`XRSTOR` isolation (`R1.2`), `vlapic`/`vioapic` are
  not unified with `injectGuestInterrupt` (`R1.4`), and `findMutable` returns
  unlocked `*Instance` pointers (`R1.3`).
* Existing [virtio-net](src/vmm/virtio_net.zig),
  [virtio-blk](src/vmm/virtio_blk.zig),
  [virtio-rng](src/vmm/virtio_rng.zig), and
  [MicroVM bridge](src/vmm/microvm_bridge.zig) code execute inside Ring 0
  alongside platform MMIO models (`R1.7`), rather than as the bounded Ring-3
  userspace backends described below. The
  [storage service](src/user/storaged.zig) rejects requests without NVMe,
  serializes the shared block request layout, and issues NVMe Flush when a
  volatile write cache is present (handling Virtio FUA with write-then-flush).
  Although [buffer_grant.zig](src/vmm/buffer_grant.zig) tracks a single active
  `virtio-blk` GPA per VM and [vtd.zig](src/arch/x86_64/vtd.zig) models 4-level
  VT-d SLPT tables, `microvm_bridge` still exposes guest-writable `data_hpa`
  frames directly to `storaged` (`R1.7`), `vtd.init` does not enable `GCMD_TE`
  DMA remapping (`R0.7`), and guest block I/O bypasses `CowPool` (`R2.3`).
* Stop is asynchronous and the VMX path contains VMCS/EPT reclamation and
  local `INVEPT` mechanisms, but lacks cross-CPU `VMCLEAR`/`INVEPT` shootdown
  IPIs when tearing down vCPUs active on remote cores (`R1.3`). Complete VM
  snapshot and restore are unavailable: [vm_snapshot.zig](src/vmm/vm_snapshot.zig)
  fails closed because full vCPU, memory, device, and disk capture are not
  coordinated.
* The [QEMU smoke script](test_qemu.sh) defines Linux guest serial milestones
  and can run Catenary inside QEMU accelerated by the **external host's** KVM.
  Its presence is not a recorded successful run. The historical scenario tests
  described in [TEST_INFRA.md](TEST_INFRA.md) used models and constructed
  traces; their runner is not present here and they are not live VM evidence.
* General-purpose UEFI installation, persistent Secure Boot variables,
  standards-compliant vTPM 2.0, installer media, HID input, a durable
  virtual-disk contract, and Catenary-provided nested VMX/KVM remain
  incomplete (`efi_vars.zig` and `vtpm.zig` are volatile prototypes, and nested
  VMX exits currently stub-succeed without `#UD` gating or operand decode;
  `R1.6`, `R1.8`). No firmware, Windows, nested-KVM, or physical-host
  acceptance test was run as part of this documentation update.

In the existing QEMU/KVM smoke arrangement, the external Linux/KVM host is L0,
Catenary is L1, and its test Linux guest is L2. That arrangement is useful for
testing Catenary's existing VMX path; it does **not** prove the different design
in section 8, where Catenary itself is L0 and supplies nested VMX to an L1 Linux
support VM.

<a id="plan-virtualization--3-boundaries-and-profiles"></a>
### 3. Boundaries and profiles

The [constitution](CONSTITUTION.md) and
[project rules](.agents/workflows/project-rules.md) define the exokernel
boundary. Host Ring 0/Ring 3 here are Catenary privilege levels; they are
distinct from guest OS privilege levels and VMX root/non-root modes.

| Component | Proposed responsibility |
| --- | --- |
| Catenary Ring 0 | Physical frame ownership and isolation; scheduler and accounting; per-host-CPU VMX operation; per-VM EPT and per-vCPU VMCS/state; capability validation; bounded local IPC; hardware interrupt and VM-exit entry, safe classification, and interrupt injection. Expose only narrow, validated operations for IOMMU mappings, pinned pages, and hardware access. |
| Catenary Ring 3 | VM lifecycle and policy; firmware/image selection; virtual PCI, storage, network, console, keyboard/mouse, and other complex device backends; physical drivers; variable and vTPM services; quotas, backup, and orchestration. Each service receives only the capabilities needed for the assigned objects. |
| Guest | An untrusted OS and its drivers execute in VMX non-root mode with only the assigned virtual machine and devices. Guest requests, descriptors, addresses, timing, and firmware contents are untrusted input. |

Ring 0 must handle the hardware-adjacent part of each VM exit: save the correct
vCPU context, check the reason and ownership, preserve architectural exception and
interrupt semantics, and safely block, resume, or report a fault. Minimal CPU,
MSR, paging, and interrupt handling may remain there when necessary for isolation.
Complex device interpretation, queue processing, protocols, and policy move to
bounded Ring-3 backends. This is a transition from the current in-kernel device
paths, not a claim that the transition is complete. An exit that cannot be
handled safely must fail the affected VM or inject the architecturally
appropriate fault; it must not skip the guest instruction or advance state on an
unresolved operation.

| Profile | Boot and devices | Intended use |
| --- | --- | --- |
| Linux MicroVM | Direct Linux `bzImage`/initramfs boot, serial console, narrowly selected virtio devices and optional persistent volume. UEFI is not required for this profile. | Small, controlled Linux workloads and, only when requested, the L1 support VM. |
| Full VM | Guest UEFI firmware, persistent variable store, installation media and disk, virtual PC platform, networking, serial plus graphical console/input, and vTPM where required. | Normal installation and boot of the two pinned guest targets. |

Both profiles use the same isolation, admission, lifecycle and resource contracts.
Neither requires a Linux host or support VM. A full Ubuntu installer is not the
same evidence as a direct-boot MicroVM with a custom Linux kernel.

<a id="plan-virtualization--4-vm-objects-admission-and-lifecycle"></a>
### 4. VM objects, admission, and lifecycle

<a id="plan-virtualization--state-and-invariants"></a>
#### State and invariants

* A **VM** has an unforgeable host-assigned identity and generation, owner and
  capabilities, a versioned machine profile, an isolated guest-physical address
  space/EPT root, RAM and MMIO map, device/IRQ routing, clocks, volumes, console,
  network ports, and, for full VMs, firmware variables and optional vTPM state.
  No VM may address another VM's pages, devices, queues, variables, or keys.
  The current local registry allocates monotonically increasing 32-bit VM IDs
  and fails closed at counter exhaustion instead of wrapping to an ID that may
  still appear in a stale message. This counter is not durable across host
  reboot and is not the stable, generation-bearing identity required by the
  target design.
* Each **vCPU** has its own VMCS, registers including extended/FPU state,
  control/MSR state, interruptibility and pending events, local APIC/timers, and
  scheduling/accounting state. vCPUs of one VM share that VM's EPT under
  synchronization; different VMs do not share EPT roots or private frames.
  VMXON regions and host exit stacks are per physical CPU. No global current-VM,
  PCI, interrupt, or device fallback may substitute for the correct object.
* The machine profile exposes only CPU features, MSRs, interrupt modes, and
  memory-map ranges actually implemented and validated. Start secondary vCPUs
  with correct architectural startup and interrupt semantics. Nested VMX is
  hidden/disabled by default until the separate nested gate passes. Reuse,
  revocation, and changes of EPT mappings require appropriate Intel invalidation
  and cross-CPU acknowledgement before frames or VM identifiers are reused.
  Zero private frames on allocation/reassignment, and clear sensitive state on
  teardown.

<a id="plan-virtualization--admission-and-limits"></a>
#### Admission and limits

Before publishing a VM or enabling any device, atomically validate its principal,
profile, requested CPU features and firmware, and reserve or account for vCPUs,
guest RAM, VMCS/EPT/page-table and backend memory, pinned/bounce pages, interrupt
routes, device queues, console buffers, and storage capacity. Bound CPU time and
exit rate, memory, I/O operations and bandwidth, network ports, queue depth,
snapshots, and console traffic; retain host capacity for critical services. The
minimum Windows guest RAM and disk are guest-visible allocations, not the whole
host requirement. Thin provisioning must have an explicit capacity policy and
must report exhaustion, not silently promise unavailable space. Reject missing
hardware, quotas, trusted firmware, durable storage, or capabilities before
launch; roll back partial reservations. CPU and storage usage are charged to the
owning VM, including work delegated to its backends.

<a id="plan-virtualization--lifecycle-and-failure-cleanup"></a>
#### Lifecycle and failure cleanup

The intended state machine is `defined -> admitted -> starting -> running`,
with `running <-> paused`, `running/paused -> stopping -> stopped`, and an
explicit `failed` state. A stopped VM may be started again; delete is a separate
authorized operation. Requests carry an idempotency ID and VM generation, and
report observed state and errors rather than assuming a request succeeded.
Graceful shutdown waits for the guest and its I/O; forced stop is reported as a
crash, not a clean shutdown. Reboot resets vCPU and device state while retaining
the authorized disk, EFI variables, and vTPM identity.

On stop, failed launch, backend crash, or delete:

1. Fence new submissions and ingress, stop all vCPUs, and invalidate the VM
   generation so stale completions cannot reach a restarted VM.
2. Drain or cancel bounded I/O; report failures and indeterminate writes rather
   than acknowledging them. Quiesce devices, disable bus mastering where
   applicable, revoke DMA mappings, and wait for device and IOMMU invalidation.
3. Revoke capabilities and memory grants, unmap EPT and invalidate translations
   on all relevant CPUs, clear secrets and pages, then release accounting. If a
   device or invalidation cannot be proven quiescent, quarantine its pages and
   reservations rather than reuse them.
4. Preserve persistent volumes and security state unless separately authorized
   deletion is requested. Audit deletion, key destruction, failures, and
   quarantine; do not leak guest data or keys in logs.

<a id="plan-virtualization--5-device-storage-network-and-console-contracts"></a>
### 5. Device, storage, network, and console contracts

<a id="plan-virtualization--capability-scoped-io-and-dma"></a>
#### Capability-scoped I/O and DMA

An exit or device notification carries a kernel-authenticated VM/vCPU identity,
device and queue capability, operation, and generation; an untrusted guest or
backend-supplied VM ID is not authority. Grant a backend only the device, volume,
port, interrupt, and guest-memory ranges/directions needed for its work, with
bounded length and lifetime. Copy or pin validated descriptors under a defined
ownership protocol, check arithmetic, permissions and every page, bound chains
and outstanding requests, and defend against guest mutation and stale completion
races. A request cannot turn a guest physical address into unrestricted host
physical access. Queues have explicit backpressure and release ownership on all
success, error, timeout, reset and process-death paths. The existing
[DIPC ownership design](docs/DIPC_OWNERSHIP.md) is a starting point, not proof that
these new grants exist.

Virtual devices normally copy through controlled buffers; guests do not directly
program host devices. For physical DMA, enforce device-specific IOMMU mappings
to pinned, authorized pages with invalidation and teardown, or use bounded
host-owned bounce buffers for a **trusted and constrained** physical device and
driver. Bounce buffers alone cannot stop a malicious bus-mastering device or a
driver able to program arbitrary DMA addresses. Without enforceable confinement,
do not attach an untrusted DMA-capable device or offer passthrough; treat any
necessary unconfined device/driver as part of the trusted host and restrict its
access. EPT by itself does not constrain physical DMA.

<a id="plan-virtualization--virtual-disks-and-persistence"></a>
#### Virtual disks and persistence

Expose per-VM virtual block volumes as opaque sectors; Catenary need not interpret
guest NTFS or ext4. The operator assigns immutable volume identities, capacity,
access mode, backing store, and a single-writer/fencing policy. Installation
media is read-only. A write completion follows the advertised cache policy; it
is not automatically a power-loss durability guarantee. A successful guest flush
is an ordered barrier: all prior relevant writes reach the promised durable
backing medium before success is returned. FUA must make its associated write
durable; it is not assumed to be a barrier for unrelated writes unless the
advertised device contract says so. Use real flush/FUA through every volatile
layer and serialize barriers across queues as needed.
Propagate I/O errors, full capacity, missing media, and uncertain timeouts; do not
report a no-op flush or synthetic acknowledgement as persistence. Reject a
durability-requiring profile if the backing store cannot provide this contract.

The existing [storage plan](#plan-storage) is a complementary overview; its
future implementation must define the volume, flush, recovery, and backup
contracts above. Standalone local volumes are sufficient for initial direct
acceptance; clustered storage and quorum are not prerequisites for a local VM.

<a id="plan-virtualization--networking"></a>
#### Networking

Give each direct VM a host-created vNIC/port bound to its principal, with bounded
queues and explicit segment and ingress/egress policy. Guests may use IPv4 and
IPv6 inside their virtual segments; host/cluster control remains IPv6-first and
the network stack and policy remain in Ring 3. Start with deny-by-default and
explicitly authorize needed address configuration, DNS, and connectivity; do not
trust guest-supplied MAC/IP as identity. Separate guest Ethernet from DIPC control
traffic. Missing or stale policy and backend failure fail closed. A disconnected
uplink drops or reports affected traffic without a policy bypass; authorized
local traffic may continue while its policy remains valid. Local switching,
external routing, and authenticated cross-node transport need their own tests;
current bridge code and shared cluster credentials do not prove these properties.
The proposed [virtual network plan](#plan-network) and
[cluster orchestration design](#plan-cluster) specify complementary
future work; neither is evidence of implemented enforcement.

<a id="plan-virtualization--serial-and-graphical-access"></a>
#### Serial and graphical access

Serial is the initial MicroVM diagnostic console, with per-VM input/output,
bounded buffers, access control, and audit. Full VMs additionally need a
guest-visible graphical adapter with a firmware Graphics Output Protocol (GOP)
and a guest-compatible basic display path, plus virtual keyboard **and** mouse.
The Ring-3 console presents only an authorized VM's framebuffer and input,
bounds dimensions and update queues, and isolates sessions. For Windows, test an
interactive visible console or an explicitly configured, authenticated,
policy-permitted RDP path; installation and recovery still need a working
boot-time interaction path.
No physical GPU passthrough is required.

Basic framebuffer boot and interaction are not evidence of a WDDM 2.0 driver,
DirectX 12, hardware acceleration, or Microsoft/vendor support. Microsoft's
published Windows 11 hardware requirements include DirectX 12 with WDDM 2.0 and
a 720p display. A qualifying paravirtual graphics device and signed driver require
a separate implementation and acceptance gate before claiming those graphics
requirements are met. Do not promise graphics features or vendor certification
merely because an installer or desktop appears.

<a id="plan-virtualization--6-proposed-generic-uefi-full-vm-platform"></a>
### 6. Proposed generic UEFI full-VM platform

1. Select an explicitly approved, licensed x86_64 UEFI firmware image, verify its
   provenance/hash, and map its code read-only into the VM with a distinct
   writable, persistent EFI variable store per guest. Catenary supplies a virtual
   hardware/memory map and resets the guest to the firmware's required entry
   state. This guest firmware is separate from the host's Limine boot path.
2. Attach a user-provided installer as read-only virtual media and a writable
  persistent virtual disk, or attach an operator-provided bootable disk image
  or volume without an installer. Firmware enumerates the devices and normally
  loads the signed EFI bootloader from the selected installer or disk. During a
  new installation the installer partitions/formats the target disk and
  installs the guest OS; do not overwrite an existing disk without authorization.
  Later reboots use the guest's EFI boot entries and disk. Catenary does **not**
  parse or load a Windows kernel.
3. Provide a versioned virtual PC contract: coherent RAM/reserved/MMIO and
   firmware maps; ACPI tables matching actual CPU topology, interrupts, PCI and
   power behavior; virtual LAPIC/IOAPIC and applicable PIC/MSI/MSI-X delivery;
   monotonic clock/RTC and required timers; PCI/PCIe configuration and resource
   windows; and correct reset, shutdown and secondary-vCPU startup. Implement
   only advertised features, including any system-management or runtime-service
   behavior required by the selected firmware, and validate table checksums and
   interrupt/timer behavior against the real guests.
4. Initial device selection to prove is an independently authored standards-based
   PCI AHCI/SATA controller with disk and ATAPI installer media, plus a NIC with
   validated inbox guest drivers or virtio-net PCI with explicitly approved signed
   drivers. An independently authored virtio-blk PCI device is an alternative
   when both the selected firmware and installer can access it and the correct
   guest drivers are available. Confirm the actual firmware's storage, display,
   keyboard and mouse support; choose another standards-based device if this
   combination fails. No candidate is assumed compatible until tested.

<a id="plan-virtualization--secure-boot-and-guest-variables"></a>
#### Secure Boot and guest variables

For the Windows acceptance profile, UEFI must be Secure-Boot-capable **and
enabled**, with an operator-approved trust policy. The approved firmware and
variable service enforce authenticated updates to the platform key (PK), key
exchange keys (KEK), allowed database (`db`), and revocation database (`dbx`).
Provision keys that authorize the chosen signed boot chain and drivers, maintain
revocations, and permit key enrollment/rotation only through an authorized,
audited procedure. Do not silently enter setup mode, disable verification, accept
an empty trust database, or bypass installer checks. Firmware code integrity and
the variable-store policy are both part of the trust boundary.

Persist each guest's EFI boot entries and authenticated variables atomically
with crash recovery and access scoped to that VM. Protect against corruption,
cross-VM access, and unauthorized rollback; identify and test the freshness
anchor and recovery procedure rather than claiming rollback resistance from
encryption alone. Firmware, key or revocation updates must be tested for boot and
recovery before rollout.

<a id="plan-virtualization--virtual-tpm-20"></a>
#### Virtual TPM 2.0

Provide a per-VM TPM 2.0 device and command/state implementation conforming to
the selected [TCG specification](https://trustedcomputinggroup.org/resource/tpm-library-specification/).
Use an independently authored implementation, except for an explicitly approved
licensed firmware/driver component within the stated exception. Verify the
capabilities and algorithms the selected Windows build actually needs, not just
the reported version.

Each instance has unique, durable hierarchy/key/NV state and isolated access;
encrypt and authenticate that state at rest with a per-VM key protected by an
approved host key service and trust root. Restrict key release and backups to the
authorized VM and operator, use a cryptographically secure entropy source, and
clear transient secrets. Preserve TPM identity and sealed-key usability across
normal guest and host reboots. Use an independently anchored generation or
equivalent verified anti-rollback mechanism; if the necessary anchor, trusted
key service, or state is unavailable, the secure profile fails closed rather
than silently creating a new TPM or permitting rollback. Authorized restore of
older state needs an explicit recovery procedure and may require guest recovery
keys. A software vTPM is protected by the host trust boundary: it is not a
physical TPM, independent hardware attestation, or protection from a compromised
host kernel.

<a id="plan-virtualization--7-snapshots-and-backup-consistency"></a>
### 7. Snapshots and backup consistency

Initial snapshots are offline snapshots or disk-state captures without RAM, not
live memory snapshots or migration. Prefer a clean guest shutdown. A
crash-consistent disk capture may instead pause all vCPUs and fence guest and
external writers; it presents a crash-like point in time, not a guarantee of
filesystem recovery or application consistency. Filesystem consistency requires
a successful guest filesystem quiesce and flush. Application consistency also
requires every participating application's writers to checkpoint or quiesce,
for example through Linux application hooks plus filesystem freeze, or successful
Windows VSS writers. Provide a bounded freeze with guest-side timeout/automatic
thaw and request thaw on both success and failure. If thaw cannot be verified,
report failure and recover or fence the guest; do not claim the requested
consistency level after a failed quiesce or timeout.

At one coordinated consistency point, drain in-flight I/O, issue the real
ordered flush, freeze the relevant device state, and capture **all** VM volumes,
EFI variables and vTPM state where present, firmware/profile identifiers, and
encryption/key metadata as a single generation. Publish a manifest only after
every component is durably captured; if atomic group capture or the necessary
fencing is absent, fail rather than publish a mixed snapshot. Interrupted capture
leaves the last committed generation usable. Restore verifies integrity,
permissions, firmware compatibility, key availability and anti-rollback policy
before allowing a single writer. Restoring a disk-state capture of a running VM
starts it as a cold boot; the original can continue after a successful thaw.
Capturing RAM, vCPU state, pending I/O and timers for live restore is later work.

Backups are independent, encrypted, integrity-checked copies with scoped key
recovery, retention and deletion policies; a local snapshot or replica alone is
not a backup. Regularly test restoration into an isolated environment, including
EFI and TPM-dependent guest recovery. Do not start the original and a restored
copy with the same VM/TPM identity concurrently; cloning requires a new identity
and an explicit guest/key migration procedure. Host bootstrap and recovery must
not require the optional support VM or the volume being recovered.

<a id="plan-virtualization--8-optional-linux-support-vm-and-nested-kvm"></a>
### 8. Optional Linux support VM and nested KVM

This is a distinct, later path:

* **L0:** Catenary on physical Intel hardware, enforcing the host's isolation,
  resource accounting and capability policy.
* **L1:** a resource-bounded Linux support MicroVM. KVM is a subsystem of its
  Linux kernel; it exposes `/dev/kvm` to a permitted L1 userspace VMM.
* **L2:** a Linux or Windows VM created by that L1 VMM. KVM supplies CPU
  virtualization interfaces, not an entire PC: the independently authored or
  explicitly approved L1 userspace VMM still needs memory setup, virtual devices,
  storage, console, network, and approved firmware/driver backing.

The support VM is opt-in, least-privilege, bounded in CPU, RAM, disk, I/O and
network access, and controlled through scoped capabilities. It receives no
unrestricted host device, volume, management or cluster credentials. Neither
bootstrap, recovery, storage quorum, nor direct VM operation depends on it. If
it fails, fence its I/O and ports, report its L2 workload unavailable, clean up
as in section 4, and keep direct guests and critical host services independent;
do not silently weaken isolation or divert direct VMs through it.

Nested support requires substantial new L0 work, not just exposing a CPUID bit:

1. Detect physical VMX/EPT controls and the complete supported nested feature
   set. Expose consistent virtual CPUID, VMX capability MSRs, feature-control and
   CR state only to an authorized L1. Otherwise report nesting unavailable and
   hide it; do not fall back silently to software emulation and call it KVM.
2. Virtualize the VMX instruction and MSR interface safely, including VMXON,
    VMXOFF, VMCS pointer/read/write/clear operations, VMLAUNCH, VMRESUME and
    exposed invalidation instructions. Emulate entry/exit controls, status/flags,
    errors and L1-visible exits according to the advertised capability set.
    Validate L1's requested state and controls before L2 entry; L1 must never
    control L0's host VMCS, MSRs, page tables, or interrupt routing.
3. Compose L2 guest-physical to L1-physical translation with L0's mapping from
   L1 physical to host physical. Effective permissions are no broader than both
   mappings; L1 cannot map host or other-VM memory. Correctly handle invalidation
   of composed translations, EPT/VPID and TLB caches, page pinning, permission
   changes and concurrent vCPUs before reuse.
4. Route interrupts, exceptions, timers and safe exits among L2, L1 and L0
    without losing events or exposing host state. Charge all L1 and L2 CPU time,
    memory, exits and I/O to the L1 principal, including expensive emulation,
    without double-counting the same CPU execution. Do not snapshot or migrate
    nested state live until complete serialization and restoration are validated.

The initial security model is **one L2 and its support L1 as one L0 principal**.
If an untrusted L1 runs multiple L2s, L0 treats all of them and L1 as that same
principal: it cannot infer trustworthy per-L2 identity from guest-supplied
MAC/IP addresses or L1's assertions, nor claim host-enforced per-L2 firewall or
resource isolation. Per-L2 policy requires a separately designed and proven
host-controlled identity/port binding that the L1 cannot forge or inject into,
with the corresponding memory, device and accounting isolation. Until that is
demonstrated, use separate L1 support VMs for separate host principals.

<a id="plan-virtualization--9-proposed-milestones-and-release-gates"></a>
### 9. Proposed milestones and release gates

All entries are **planned**; identifiers are local to this document and do not
change historical phase status. Tests and evidence below must be implemented and
recorded before promoting a gate.

| Milestone | Work and dependencies | Exit gate |
| --- | --- | --- |
| V0 — Baseline | Capture repeatable current direct-Linux smoke evidence and inventory hardware/firmware features without assuming model tests are integration tests. | Documented smoke result and host feature inventory; no new compatibility claim. |
| V1 — Isolated VM core | Implement per-VM/per-vCPU state, admission, invalidation, teardown, scoped grants and move complex device handling to bounded Ring 3; retain the direct MicroVM path. | H1, I1 and D1. |
| V2 — Durable local I/O | Implement real ordered block flush/FUA, isolated volumes, serial and bounded network backends; depends on V1. | D1 and D2. |
| V3 — Generic UEFI and Ubuntu | Add the full virtual PC, approved guest firmware, install media and persistent variables; depends on V1 and V2. | F1 and U1. |
| V4 — Windows security and interaction | Add approved Secure Boot key policy, persistent isolated vTPM 2.0, compatible basic display and keyboard/mouse, and signed guest drivers; depends on V1–V3. | F1, F2 and W1. WDDM/DirectX/vendor support remains a separate gate. |
| V5 — Snapshots and backup | Add coordinated offline and disk-state capture, protected security state and restore; depends on V2 and V3, and V4 for TPM-bearing guests. | S1 for the applicable guest security profile. |
| V6 — Optional nested KVM | Add the section 8 L0 mechanisms and bounded support VM; depends on validated V1/V2 isolation. L2 full-VM targets also depend on V3/V4-equivalent L1 device/firmware support. | N1; never a dependency of V1–V5 or host recovery. |

<a id="plan-virtualization--hardware-and-adversarial-acceptance"></a>
#### Hardware and adversarial acceptance

* **H1 — Host eligibility.** On a documented physical x86_64 Intel host, record
  CPU model/stepping, microcode, RAM, storage, firmware settings and Catenary
  revision. Check VMX permission, required VMX controls, EPT and required
  invalidations, and any IOMMU isolation claimed by the configuration. Exercise
  missing/disabled features and invalid controls: admission must reject them
  without a host fault. Provision enough real host RAM and disk for the guest
  minimums **plus** host, device and metadata overhead. QEMU smoke results are
  useful regressions but do not replace physical-host evidence.
* **I1 — CPU/memory/lifecycle.** Run two mutually untrusted VMs with the same
  guest-physical addresses and different canaries; attempt cross-VM memory,
  device, interrupt, console and capability access. Exercise at least two
  concurrently active vCPUs in one VM, startup/IPIs, timer delivery, preemption,
  pause/resume, reset, invalidation and concurrent teardown/restart. Verify
  register/MSR/extended-state preservation, no cross-VM leakage, bounded CPU
  use, and that stopping or faulting one VM does not stop another.
* **D1 — I/O and DMA.** Send malformed, overflowing, cyclic, cross-page,
  wrong-direction and cross-VM descriptors, exhaust queues/quotas, kill a backend
  during I/O, and race reset with late completions. Invalid operations fail or
  affect only the responsible VM; no host/other-VM access or leaked resources.
  Test IOMMU mapping, revocation and invalidation on claimed hardware; test
  bounce-buffer limits under the explicitly trusted-device assumptions.
* **D2 — Durability.** Verify ordered guest writes, flush/FUA, error and full
  disk propagation against a real durable backend. Inject failures and sudden
  power loss before and after write and flush acknowledgements; after recovery,
  every successfully flushed write and its ordering must meet the advertised
  contract. Confirm synthetic/no-op paths cannot pass this gate. Once EFI and
  vTPM are available at later milestones, also test their persistent state across
  host power cycles; V2 does not depend on those later components.
* **F1 — Firmware platform.** With approved firmware/media, check the
  advertised memory map, ACPI, vCPU topology, PCI, storage, interrupts and timers
  against guest observations. Verify independent EFI variables and boot entries
  survive guest and host reboot. This gate does not require the later vTPM work.
* **F2 — Secure Boot and vTPM.** With Secure Boot enabled, reject a deliberately
  untrusted or revoked bootloader. Verify TPM 2.0 feature support, independent
  encrypted state, sealed-key persistence, authorized key/state recovery, and
  rejection of cross-VM access, tampering and unauthorized rollback. Failure to
  obtain trusted keys/state prevents secure-profile launch. This tests security
  state recovery independently of V5's coordinated snapshot facility.

<a id="plan-virtualization--version-pinned-guest-acceptance"></a>
#### Version-pinned guest acceptance

Record exact ISO/build and hash, guest edition, CPU profile, firmware and key
policy, virtual device/driver versions and signatures, host revision, settings,
test results and known limitations for every run. Use approved, appropriately
licensed media; do not bypass the guest's requirements.

* **U1 — Ubuntu Server 26.04 LTS x86_64.** On the direct full-VM profile,
  perform at least two independent clean installs from the pinned installer to
  separate persistent disks through normal UEFI boot. For each, reach login,
  verify the expected guest version and device enumeration, perform at least two
  guest reboots and a host restart, and demonstrate allowed networking. Write and
  guest-flush identifiable data, then verify its hash after the reboots and host
  restart. Check denial on an unauthorized network path. A separate direct
  `bzImage` MicroVM test may validate that profile, but does not substitute for
  this installer/disk test.
* **W1 — Windows 11 Pro 26H2 x86_64.** Provide at least **2 vCPUs**, **4 GB
  guest-visible RAM** and a **64 GB virtual disk**; use at least 4 GiB and 64
  GiB respectively when provisioning binary-sized resources. Check the actual
  host processor against Microsoft's applicable Windows 11 processor
  requirements, and expose required guest CPU features, including NX/DEP and the
  pinned installer's instruction set, only when supported.
  Use Secure-Boot-capable UEFI with Secure Boot **enabled**, a ready TPM **2.0**
  with the protected persistent state above, approved user-provided installer
  media and appropriately signed drivers. Verify guest-reported CPU, memory,
  storage, Secure Boot status and TPM version/readiness; do not bypass checks.
  Perform at least two independent clean installations, each with at least two
  guest reboots and a host restart. Demonstrate visible graphical interaction
  with keyboard/mouse or a previously configured and tested authorized RDP path,
  working network and denial of an unauthorized path, and guest-flushed data
  whose hash survives restart. Verify the same TPM identity and access to a
  guest-created sealed object after reboot. Record the graphics/driver result
  separately from installation success and from any vendor-support claim.
* **S1 — Capture and restore.** Restore a clean offline snapshot and an
  explicitly crash-consistent capture; verify all disks and EFI entries belong
  to the same committed generation. For TPM-bearing guests, also verify vTPM
  state and keys in that generation and exercise the TPM-dependent guest recovery
  procedure after V4. Inject failure at every capture and manifest-commit boundary,
  test filesystem and application quiesce outcomes and consistency labels,
  quiesce failure/thaw, authorized and rejected rollback, unavailable keys, and
  isolated backup restore. No incomplete snapshot may be reported successful.
* **N1 — Optional nested path.** On eligible physical hardware, enable nesting
  only for a scoped L1. Verify L1 Linux actually opens `/dev/kvm`, creates and
  runs an L2 through KVM, and correlate L1/L0 evidence of accelerated nested
  execution; a userspace software emulator or the external host-KVM smoke test
  does not pass. Exercise L2 Linux and, once its separate firmware/device
  prerequisites exist, Windows; test virtual VMX errors, EPT permission and
  invalidation races, interrupts, quotas, and hostile L1/L2 input. Disable a
  required feature and confirm a clear unavailable result. Crash or exhaust L1,
  verify its traffic is fenced and its whole principal accounted for, and verify
  direct guests, bootstrap, recovery and quorum do not depend on it. Test spoofed
  L2 identities as the same L1 principal unless the separate host binding is
  proven.

<a id="plan-virtualization--10-compatibility-matrix-and-open-decisions"></a>
### 10. Compatibility matrix and open decisions

Maintain a matrix per exact guest version, Catenary revision, physical host,
firmware, device/driver set and boot mode. Distinguish `planned`,
`tested experimentally`, and `supported`, and attach dated reproducible evidence
for install, reboot, networking, persistence, security, console and any graphics
claims. A result for one profile, host, or version does not extend to others.

| Guest/profile | Current status | Acceptance | Not implied |
| --- | --- | --- | --- |
| Existing custom Linux `bzImage` MicroVM | Experimental implementation and smoke paths exist; no fresh result asserted here. | V0/V1 plus profile-specific evidence. | Ubuntu installation or full-VM support. |
| Ubuntu Server 26.04 LTS x86_64, direct full VM | Planned; not yet accepted. | V3 / U1. | Other Ubuntu releases or Linux distributions. |
| Windows 11 Pro 26H2 x86_64, direct full VM | Planned; not yet accepted. | V4 / W1. | WDDM/DirectX, GPU passthrough, vendor certification, or other Windows versions. |
| Linux or Windows L2 via support VM | Planned; nesting not established. | V6 / N1 and relevant L2 guest gates. | Host-enforced per-L2 isolation within a shared untrusted L1. |

Before implementation, select and validate the approved firmware and licensing,
actual boot/storage/NIC/display/input devices and signed drivers, the vTPM trust
root and rollback/backup procedure, and hardware suitable for durable-flush and
DMA testing. The initial storage and networking documents do not yet establish
all required contracts. Side-channel mitigations, malicious-host confidentiality,
live migration, additional guests, 3D acceleration and vendor certification need
separate threat models and evidence; none follows automatically from this plan.

<a id="plan-virtualization--11-references-and-complementary-designs"></a>
### 11. References and complementary designs

Existing repository context: [architecture](docs/architecture.md),
[storage](#plan-storage), [virtual networking](#plan-network),
[cluster orchestration](#plan-cluster), [DIPC ownership](docs/DIPC_OWNERSHIP.md), and
[test infrastructure](TEST_INFRA.md). Their historical or proposed statements
are not evidence that the future gates above have passed. Detailed virtual
networking, durable storage, backup and cluster-control work are complementary
planned designs; they must preserve the boundaries and failure contracts here.

Official references, for specifications and requirements rather than copied
implementations:

* [Intel 64 and IA-32 Software Developer's Manuals](https://www.intel.com/content/www/us/en/developer/articles/technical/intel-sdm.html), especially the instruction reference, system programming/VMX and EPT, and MSR volumes; the same index links Intel VT-d documentation.
* [UEFI Forum specifications](https://uefi.org/specifications), including UEFI boot, Secure Boot/variables, and ACPI platform tables.
* [Microsoft Windows 11 hardware and VM requirements](https://learn.microsoft.com/en-us/windows/whats-new/windows-11-requirements) and [Windows 11 release information](https://learn.microsoft.com/en-us/windows/release-health/windows11-release-information).
* [Canonical Ubuntu release cycle](https://ubuntu.com/about/release-cycle), for the 26.04 LTS release and lifecycle.
* [Linux nested KVM documentation](https://docs.kernel.org/virt/kvm/x86/running-nested-guests.html) and [KVM userspace API](https://docs.kernel.org/virt/kvm/api.html), for L0/L1/L2 roles, capability checks and `/dev/kvm`.
* [TCG TPM 2.0 Library specification](https://trustedcomputinggroup.org/resource/tpm-library-specification/) and [OASIS virtio 1.2 specification](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html), for the selected virtual security and device interfaces.

---

<a id="plan-network"></a>
## Virtual Guest Networking Plan

**Status: partial implementation; acceptance gates not passed.** The policy core and a fail-closed local guest-frame path exist, but this is not a complete virtual network. This is an independently authored Catenary design, not copied or adapted platform code. Published specifications and well-understood protocols may be used, with reviewed cryptography. The primary execution path is direct Type-1 virtualization; an optional support VM is not a network, bootstrap, or recovery dependency.

<a id="plan-network--baseline-and-boundary"></a>
### Baseline and boundary

[virtio-net](src/vmm/virtio_net.zig) contains guest queue handling and a DIPC handoff to `netd` (note that `virtio_net.injectPacket` currently sets `interrupt_status` without triggering guest IRQ injection; `R1.4`); the [MicroVM bridge](src/vmm/microvm_bridge.zig), [router](src/ipc/router.zig), and [netd](src/user/netd.zig) provide other existing transport pieces, including an experimental encrypted overlay (`net_overlay.zig`). Legacy [DIPC](src/ipc/dipc.zig) uses a shared cluster HMAC without replay protection; neither that key nor guest-supplied MAC/IP addresses is individual identity.

The current partial path uses [virtual_switch.zig](src/user/protocols/virtual_switch.zig) for bounded IPv4/IPv6 TCP/UDP/ICMP classification, host-provided MAC/IP bindings, per-port ingress/egress rules, attachment generations, policy revisions, built-in segment gateway responders (RFC 2131 DHCPv4, IPv6 SLAAC Router Advertisements, IPv4 UDP/53 DNS A/AAAA, and virtual gateway ARP/NDP), and policy-enforced stateful `Nat44Table` uplink translation. Guest TX is identified by its kernel-generated MicroVM endpoint, never parsed as a `netd` command, and cannot fall through to raw NIC transmit. Local `configd` polls kernel VM snapshots, attaches a host-assigned MAC to each running VM on the default local segment, and requests detach when a VM stops or disappears. Identical attach and detach retries are idempotent; switch-wide monotonic generations prevent stale requests from affecting a later attachment and fail closed on exhaustion. `configd` validates local `netd` acknowledgements, including their source node, request ID, generation and revision.

The local native shell accepts `vnic-bind <vm-id> <ipv4-or-> <ipv6-or->`, for example `vnic-bind 2 10.77.0.2 fd00::2`. A hyphen clears that address family. This replaces the **host's permitted source-address bindings**, not the guest's own network configuration; it is volatile, supports at most one address per family through this command, and clears both ingress and egress allow rules on every successful update. The port therefore remains default-deny until explicitly authorized. Only local `windowd` may request the change; `configd` serializes and retries it using a correlated request ID and the current attachment generation/revision. A timeout is indeterminate, not proof of failure. Invalid, duplicate, multicast, loopback and conflicting bindings are rejected. Operators can add and revoke rules with `vnic-allow` and `vnic-clear`.

Only `netd` may request the kernel to queue a policy-approved frame for a currently running VM. The `vnic-bind` profile checks configuration and detach, while `phase10` checks selected local guest-to-guest traffic; the cluster harnesses also exercise overlay paths. These checks do not establish all the acceptance cases below.

For existing DIPC forwarding, local service source endpoints are bound to their service capabilities, and remote source claims are accepted only from `netd` with a valid cluster tag. Incoming wire messages must match their IPv6 source address and cannot claim a local or loopback source. This remains a shared-key, non-confidential protocol without replay protection. Although `netd` and `clusterd` now exchange Ed25519-signed ephemeral X25519 overlay handshakes (`OverlayKexPayload`), every node currently derives the `ClusterCa` signing key from `cluster_secret`, `netd` retains a `g_overlay_psk` fallback on initial peer setup and `.overlay_rekey`, and wire framing uses custom `COVL` UDP/47890 packets rather than the proposed RFC 9147 DTLS 1.3 transport (`R2.2`).

The complete bootstrap (including IPv6 DNS transport and DHCPv6), bounded fragment reassembly (`FragmentGuard` currently drops non-initial fragments rather than reassembling permitted fragmented flows; `R2.5`), interrupt-driven NIC wakeup (`netd` currently polls via `SYS_YIELD`), policy-convergence, and independently authenticated transport contracts remain acceptance work. Existing ARP/NDP, DHCPv4/SLAAC/DNS, NAT44, flow state, counters, fragment guards and overlays are partial implementations, not evidence that the matrix below passes.

Keep device access and packet switching, policy, overlay, and address management in Ring 3, using capability-limited handoffs and the proposed [buffer ownership contract](#plan-grants). Ring 0 supplies physical isolation, local IPC, scheduling, and virtualization primitives. DIPC control messages and guest Ethernet frames are distinct planes and must not be interpreted interchangeably.

Host/cluster control and the overlay underlay are IPv6-first. Guest segments support **IPv4 and IPv6**, including dual-stack guests, even though older project descriptions prescribe IPv6-only guests. Guest IPv4 connectivity to an external network requires an explicitly configured gateway or translation path; it is not implied by an IPv6-only underlay.

<a id="plan-network--local-switches-ports-and-identity--proposed"></a>
### Local switches, ports, and identity — proposed

- A local Ring-3 virtual switch connects host-managed vNIC ports to logical layer-2 segments. Each segment has a stable, cluster-scoped ID and is isolated from other segments unless an explicitly authorized router or uplink connects them. A segment can exist on one node or extend to enrolled nodes; MAC learning is scoped to the segment.
- The host assigns stable VM and vNIC/port identities, independent of guest configuration, and binds each attachment to exactly one authorized segment, owning node, and monotonically changing attachment generation/ownership epoch. A VM can have multiple vNICs; a hot-unplug/re-attach or ownership move invalidates the old generation. MACs, IPv4/IPv6 addresses, and permitted prefixes are controlled attributes of that port, not its identity.
- Guest TX is **egress** from the guest port; delivery to a guest is **ingress** to the destination port. Authenticate the host-controlled source attachment, validate the Ethernet frame and allowed source MAC/IP, then enforce source egress policy. Learn only validated, authorized source bindings. The forwarding database is a bounded, aging hint, not an authority that lets a guest move or claim another port's MAC.
- Deliver known unicast only to an eligible port in the same segment. Broadcast, multicast, and unknown unicast may flood only to eligible ports within that segment, subject to quotas and **separate source egress and destination ingress decisions for every recipient**. Enforce both decisions for local and remote forwarding alike; no flooding, learned entry, promiscuous guest, or remote tunnel bypasses policy.
- A support L1 VM that multiplexes multiple nested L2 guests presents only its host-visible L1 port/principal. The host cannot claim per-L2 firewall isolation from L1-provided MACs, IPs, or tags. Such a claim requires a separately proven, host-controlled binding that L1 cannot forge and that identifies each L2 attachment; otherwise treat all multiplexed L2 traffic as the L1 principal.

<a id="plan-network--stateful-policy-and-bootstrap--proposed"></a>
### Stateful policy and bootstrap — proposed

Each port has ingress **and** egress rules, default-deny in both directions. An allowed new flow must satisfy the source egress and destination ingress rules; bounded state permits only corresponding return traffic and is tied to both attachment generations and the active policy revision. Unknown protocols, unclassifiable packets, missing policy, exhausted state, and unauthorized destinations fail closed. Policy revocation invalidates relevant state and queued packets rather than allowing established flows indefinitely.

Anti-spoof checks require the source MAC and IPv4/IPv6 addresses or prefixes to match host-authorized bindings. Address allocation, DHCP leases, static addresses, IPv6 link-local/SLAAC or privacy addresses must be registered or explicitly authorized before ordinary traffic; conflicts are rejected. Guest assertions and learned addresses cannot grant themselves authority.

The default-deny policy must include explicit, narrowly scoped bootstrap rules where configured:

- Permit necessary ARP requests/replies and IPv4 address-conflict probes, including a zero sender address only for valid bootstrap/probe traffic. Validate advertised bindings; do not allow arbitrary ARP claims.
- Permit required ICMPv6/NDP, including neighbor and router solicitation/advertisement, duplicate-address detection with the unspecified source, relevant multicast, and Packet Too Big/error messages needed for IPv6 operation. Validate message form and scope; router advertisements and other router-only messages are accepted only from authorized router ports.
- Permit DHCPv4 and DHCPv6 discovery, requests, and responses only along the configured client-to-trusted-server path. Only an authorized server may supply an address; apply the validated lease to the port binding before ordinary use. Drop rogue server responses.
- Permit DNS over UDP/TCP only to configured resolvers when that bootstrap service is enabled. These exceptions are scoped by segment, direction, port, and service; they are not blanket permission for other guest traffic or a substitute for application policy.

Parse IPv4 fragments and IPv6 extension-header chains under explicit length, depth, time, and memory bounds. For transport-aware decisions, hold fragments until a bounded, unambiguous reassembly permits classification; enforce the decision per destination before releasing the original fragments. Drop and count incomplete, malformed, overlapping, conflicting, unsupported, or over-limit packets rather than treating non-initial fragments or unknown extension headers as allowed. Handle IPv6 atomic fragments separately and honor the IPv6 overlapping-fragment rules. No fragment or cached decision may outlive its policy/attachment generation.

<a id="plan-network--authenticated-multi-node-overlay--proposed"></a>
### Authenticated multi-node overlay — proposed

The initial overlay is a versioned Catenary framing protocol over IPv6/UDP, protected by mutually authenticated [DTLS 1.3](https://www.rfc-editor.org/rfc/rfc9147) associations. It uses unique enrolled node keys and the membership process in [cluster orchestration](#plan-cluster--node-enrollment-and-secure-control--proposed), not the existing shared HMAC. The Catenary framing and transport integration are independently authored from published specifications; use reviewed existing Zig standard-library cryptographic primitives when suitable, and subject the resulting protocol implementation to independent review and interoperability tests. Any other third-party runtime crypto implementation needs explicit user approval under the [project rules](.agents/workflows/project-rules.md). No invented cryptographic primitives or copied/adapted platform implementation.

- Negotiate the overlay version and required features within the authenticated association; reject unknown mandatory fields, unsupported versions, unauthorized peers, and downgrade/plaintext fallback. Disable replayable 0-RTT data. Require DTLS record anti-replay windows even though DTLS permits replay detection to be optional; reject duplicates/too-old records, use fresh association keys on reconnect or reboot, and rekey before protocol limits. DTLS datagrams can be lost or reordered; neither delivery nor ordering is promised.
- Each protected record carries a bounded header containing cluster and segment IDs, authenticated source node ID, source port ID and attachment generation, ownership/policy revision, payload length, and the Ethernet frame. Protect the header and frame together for confidentiality and integrity; underlay node addresses, packet sizes, and timing remain observable. The receiving node verifies the peer certificate and current membership, then verifies that its committed attachment grant binds that peer to the claimed source port, segment, and generation. Guest bytes never select or authorize the source identity.
- Only authenticated member nodes with authorized attachments for the segment receive encapsulated traffic. On reception, validate length, version, membership, binding, freshness, and segment; reject forged or stale metadata before forwarding. Apply the same source egress and per-destination ingress decisions as the local path, including anti-spoofing and stateful flow rules. Replication to a remote node must not turn segment membership into blanket ingress permission.
- Bound association, handshake, per-peer, per-segment, and per-port queues, packet rates, learning entries, and connection state; reserve resources for management. Count authentication failures, replay, stale policy, spoofing, malformed packets, congestion, and quota drops. Packet loss, link failure, or queue pressure drops or reports traffic; never fall back to an unprotected transport.

<a id="plan-network--mtu-and-underlay-failure"></a>
#### MTU and underlay failure

Account for the underlay IPv6/UDP headers, DTLS expansion, overlay header, and the encapsulated Ethernet frame. The first version requires a verified path MTU large enough to carry the configured guest link MTU, including an IPv6 guest packet of at least 1280 bytes, plus all encapsulation overhead. Advertise a guest MTU no greater than the smallest admitted path can support. If an eligible path cannot meet that requirement, do not attach/extend the segment over it; on a later reduction, stop affected forwarding, count/report the failure, and use an authorized router to signal Packet Too Big where appropriate. Never truncate frames or silently advertise an IPv6 MTU below 1280. Bounded authenticated overlay fragmentation is a separate future design, not assumed here.

<a id="plan-network--policy-updates-revocation-and-partitions--proposed"></a>
### Policy updates, revocation, and partitions — proposed

1. Commit a versioned policy and attachment binding through the cluster quorum. Authenticate distribution to each affected enforcement point; install atomically per port and acknowledge the applied revision only after old queued packets, conflicting grants, and disallowed stateful flows have been drained or invalidated. Hotplug starts quarantined until the current binding and policy are installed. A hot-unplug or move revokes the old generation before enabling a new owner.
2. **Committed is not globally enforced.** Report a revocation as globally enforced only when every affected attachment has applied it or is verifiably fenced/quarantined from all relevant local, overlay, uplink, and storage paths. Until then, report pending/blocked and identify unreachable or stale attachments. A disconnected node may continue using its previously valid lease briefly; a majority's commit does not retroactively stop it.
3. Missing, invalid, known-stale, or expired policy/binding/lease fails closed, including existing flows. A disconnected node must self-quarantine when its bounded authorization lease expires; if self-fencing cannot be trusted and independently verified under the stated assumptions, use external fencing and do not claim global enforcement. Fencing the overlay alone is insufficient if an affected local port can still reach local guests or an uplink. Reconnection requires fresh membership, policy, and attachment epochs before traffic resumes.
4. Leases require documented bounds on clock skew/drift, message delay, lease duration, and suspend/reboot behavior and a trusted monotonic enforcement timer. Those bounds must be established and validated for the deployment before leases are enabled; this plan assumes no numerical values. Uncertain time, rollback, or enforcement-service failure quarantines the port; without those assumptions, do not infer remote fencing from elapsed time. The management API distinguishes desired, committed, local applied, globally enforced, stale, and unreachable states.

An explicitly provisioned **standalone** node can operate local segments offline under its authorized local policy and local administration without a cluster or remote services. This is a separate mode, not a way for a partitioned cluster member to ignore cluster revocation or create a competing attachment. A cluster-managed port remains subject to its lease and fencing rules.

<a id="plan-network--uplinks-lifecycle-and-observability--proposed"></a>
### Uplinks, lifecycle, and observability — proposed

Attach an uplink or gateway only through an explicitly authorized host-managed port and segment mapping. Routed, bridged/trunked, or translated paths must enforce the same source and destination policy and anti-spoof rules; prevent guest-controlled VLAN tags, direct NIC access, DMA, or passthrough from bypassing the switch. Untrusted or guest-assigned DMA devices require verified IOMMU isolation or equivalent hardware confinement; bounce buffers alone do not contain arbitrary DMA. A trusted host-owned device may use controlled bounce buffers for intended transfers. External IPv4 requires an approved IPv4-capable route or translation; local IPv4 communication does not require the host control plane to use IPv4.

Hotplug, detach, VM restart, node migration, and service restart update attachment generations and revoke old grants, learned entries, in-flight packets, and flow state. Fail closed during incomplete transitions. Expose bounded per-port/segment/peer packet and byte counters, policy allow/deny and bootstrap counters, spoof/replay/parse/MTU/queue drops, lease/revision status, and quota alarms through the versioned management API. Local traffic can continue during a remote link failure only while its own authorization remains valid.

<a id="plan-network--acceptance-tests--planned"></a>
### Acceptance tests — planned

These are future implementation requirements, not current passing tests. Use unit/model tests for parsers and state machines plus real multi-guest, multi-node QEMU integration; include suitable physical-host tests for DMA isolation and actual network/fencing failures.

1. **Local switching:** On one offline standalone node, attach dual-stack guests to two segments. Verify permitted IPv4 and IPv6 flows, denied ingress and egress, allowed stateful replies, known unicast learning, and unknown/broadcast/multicast flooding only within the segment and only to individually authorized recipients.
2. **Bootstrap and spoofing:** Exercise authorized ARP, NDP, DAD, DHCPv4/v6, DNS, and ICMPv6 Packet Too Big. Reject forged MAC, IPv4/IPv6 sources, ARP/NDP claims, rogue DHCP/RA, unapproved address changes, and cross-segment traffic; confirm counters. A multiplexed L1 cannot gain claimed per-L2 isolation by forging identifiers.
3. **Remote equivalence and authentication:** Repeat the same allow/deny matrix across two enrolled nodes. Capture traffic to verify guest frames and overlay segment/source-port metadata are not plaintext; reject altered records, replay, wrong cluster/node identity, forged segment/source port/generation, revoked keys, unsupported versions, and attempted plaintext/shared-key fallback.
4. **Fragments and bounds:** Test IPv4 and IPv6 valid, reordered, missing, overlapping, tiny, and malformed fragments; IPv6 atomic fragments and excessive/unknown extension chains; deny when transport classification is ambiguous. Verify no policy bypass, bounded memory/time, counters, and release on timeout.
5. **Revocation and lifecycle:** Revoke an established flow while packets are queued; verify flow state and old grants cannot deliver after local application. Partition an affected node and confirm the UI stays pending until it applies the revision or is verifiably fenced; test lease expiry, clock uncertainty, reconnect, hotplug, move, service restart, and stale generations.
6. **Network and resource failures:** Drop, duplicate, delay, reorder, and corrupt overlay packets; change PMTU below the supported threshold; disconnect an uplink; saturate queues, flow tables, and handshake limits. Verify fail-closed behavior, correct counters, bounded reclamation, no cross-segment leakage, and no downgrade.
7. **Operator flow:** From the native UI on each healthy node, authenticate, create a segment, attach vNICs, set and revoke rules, inspect desired/observed/revision and counters, and verify role denials and audit. Simulate an unreachable node and loss of quorum; show stale/read-only or blocked outcomes, never an unverified global-enforcement success.

<a id="plan-network--published-protocol-references"></a>
### Published protocol references

- [RFC 9147: DTLS 1.3](https://www.rfc-editor.org/rfc/rfc9147) and [RFC 8446: TLS 1.3](https://www.rfc-editor.org/rfc/rfc8446).
- [RFC 8200: IPv6, extension headers, fragmentation, and minimum MTU](https://www.rfc-editor.org/rfc/rfc8200), [RFC 8201: IPv6 path MTU discovery](https://www.rfc-editor.org/rfc/rfc8201), and [RFC 5722: overlapping IPv6 fragments](https://www.rfc-editor.org/rfc/rfc5722).
- [RFC 4861: Neighbor Discovery](https://www.rfc-editor.org/rfc/rfc4861), [RFC 4862: IPv6 address autoconfiguration](https://www.rfc-editor.org/rfc/rfc4862), and [RFC 4443: ICMPv6](https://www.rfc-editor.org/rfc/rfc4443).


---

<a id="plan-storage"></a>
## Storage plan: standalone disks and experimental Span-Weave

**Status: proposal, not an implemented durability guarantee.** The goal is to
provide persistent virtual block disks for standalone VMs and distributed
virtual block volumes for Linux and Windows guests. Catenary presents blocks;
the guest owns its partitioning and file system. The host need not understand
NTFS, ext4, or any other guest file system. No distributed write durability,
consensus, or recovery described below should be inferred from today's code.

Related sections are the [virtualization plan](#plan-virtualization),
[cluster orchestration](#plan-cluster),
[virtual-network plan](#plan-network),
[architecture overview](docs/architecture.md), and
[DIPC page-ownership rules](docs/DIPC_OWNERSHIP.md). These describe intended
integrations, not proof that the authenticated transport or durable volume
implementation required here already exists.

<a id="plan-storage--1-current-implementation-and-limits"></a>
### 1. Current implementation and limits

- [storaged](src/user/storaged.zig) already scans for NVMe, initializes
	controller and I/O queues, includes multi-page PRP2/PRP-list construction
	(`buildNvmePrp`) and an async `NvmeCidTracker`, and has NVMe read/write
	command paths. It is not accurate to describe NVMe support as entirely future
	work.
- When no NVMe device is found, requests complete with I/O error instead of
	returning synthetic success. Host-local smoke writes use the same NVMe path
	as other block requests; `vmid == 0` no longer bypasses persistence.
- Flush requests issue an NVMe Flush when Identify Controller reports a
	volatile write cache. If that field reports no volatile cache, the flush may
	complete without a command; if controller identification failed, flush fails.
	Virtio FUA writes use a write-then-flush fallback and complete only after both
	commands succeed. This does not issue the NVMe Write FUA bit, provide power-cut
	evidence, or prove that physical media honors its advertised persistence
	contract.
- The [virtio-blk device](src/vmm/virtio_blk.zig) and
	[guest bridge](src/vmm/microvm_bridge.zig) implement queue notification,
	descriptor handling, DIPC routing, single-slot GPA grant tracking
	([buffer_grant.zig](src/vmm/buffer_grant.zig)), and completion/interrupt
	plumbing. The bridge serializes the shared 32-byte
	[block request](src/user/protocols/storaged_protocol.zig) directly,
	including VM/chain identity and buffer metadata. Live guest `virtio-blk`
	requests in `storaged` remain bounded to single-page (`<= 4096` byte)
	transfers (`buildNvmePrp` is not yet wired to multi-page guest requests), and
	`microvm_bridge` still passes guest-writable `data_hpa` addresses rather than
	immutable/pinned grant snapshots (`R1.7`, `R2.3`).
- [cow_volume.zig](src/user/protocols/cow_volume.zig) implements an
	extent-mapped Copy-on-Write pool with serialized NVMe metadata, and
	`storaged` instantiates a `CowPool` during disk attach/snapshot commands.
	However, **live guest `virtio-blk` reads and writes currently bypass
	`CowPool`**, translating directly to linear in-place LBAs
	(`translateAttachedVmSector`), and `persistCowMetadata` overwrites its NVMe
	metadata region in place without ping-pong or WAL crash atomicity (`R2.3`).
	Likewise, live `storaged` Span-Weave operations (`sealAndPersistSpanWeaveExtent`)
	currently AEAD-seal synthetic test payloads (`"catenary-sw-extent-v1:<gen>"`)
	rather than guest virtual-disk blocks (`R2.4`).
- `containerd` reserves LBA 8191 for a single-writer write-ahead journal and
	scans all 16 configured partition-header sectors on startup. A checksummed
	intent contains the exact versioned partition header; the writer flushes the
	intent before writing and flushing that header, verifies it by readback, then
	clears and flushes the journal. Startup replays a valid intent idempotently
	before scanning. Invalid nonzero journal or header sectors stop allocation
	rather than treating possibly damaged metadata as free. Legacy version-1
	partition headers remain readable, while [oci_runtime.zig](src/user/protocols/oci_runtime.zig)
	provides unit-tested SHA-256 layer verification and guest-agent framing
	without real tar/gzip image extraction (`R2.6`). QEMU seeds a valid
	uncommitted intent and observes replay, scan, a new transaction, header
	readback, and journal clear. This is single-writer software recovery for the
	host-local `containerd` metadata workflow against QEMU storage, not power-cut
	evidence or proof that real devices honor flushes. An unattached VM's block
	requests fail closed. Complete VM snapshot and restore requests fail closed
	as unavailable. A metadata read error stops the scan and prevents subsequent
	writes. The host-local request and response path uses loopback addresses and
	validates endpoint, node, message length, and response operation.
- The default QEMU smoke path observes an actual NVMe write, an FUA
	write+flush fallback, and readback of a test partition header. The
	`journal-recovery` profile seeds a valid intent record and verifies QEMU
	replay and transaction completion. These are QEMU integration checks only;
	they do not establish physical power-loss durability, native NVMe FUA
	behavior, recovery from actual torn writes, or persistent guest filesystem
	behavior.

<a id="plan-storage--2-boundaries-and-service-model"></a>
### 2. Boundaries and service model

All storage policy, hardware drivers, virtual block backend logic, replication,
consensus, metadata, recovery, authorization, and key management run in
isolated **Ring 3** services. `storaged` may be split into independently
authorized services as needed. Ring 0 provides hardware isolation and
capability primitives: address-space and VM isolation, scheduling, IPC,
capability enforcement, MMIO/DMA mapping, VM exits, and interrupt delivery.
It does not decide placement, membership, file-system semantics, or access
policy. The existing bridge's parsing and routing are a starting point, not a
claim that the proposed division is already implemented.

The planned path is guest block frontend -> bounded VM/IPC boundary -> Ring-3
virtual-block and volume service -> local device driver or distributed data
nodes -> completion through the boundary. Validate descriptor chains, sector
alignment, bounds, lengths, overflow, operations, ownership, and permissions;
copy write data into an owned bounded buffer, or use an immutable pinned grant
that prevents guest modification throughout hashing and writing. Use scoped
capability mappings and lifetimes. Kernel-managed IOMMU mappings must confine
DMA where hardware isolation is required; bounce buffers alone do not sandbox
a malicious DMA-capable device. Without adequate isolation, reject the
configuration or explicitly restrict it to a trusted device threat model.

An authorized administrator grants capabilities scoped to a principal, VM,
volume, operation, and, for mutations, writer epoch. The Ring-3 authority
checks them on attach, I/O, snapshot, repair, and administration; Ring 0
enforces the underlying isolation and capability primitives. Never expose a
volume's raw backing device, arbitrary host addresses, or a bypass around its
mapping, checksums, epoch, and access checks to guests or untrusted services.
Physical administration and compromised authorized components are outside the
crash-fault guarantee.

<a id="plan-storage--standalone-volumes"></a>
#### Standalone volumes

A standalone host needs neither a cluster nor a support VM. A local volume uses
the same validated block interface, immutable copy-on-write versions, atomic
mapping updates, request-result handling, and real flush/FUA semantics, with a
durable **local** metadata journal instead of a quorum. Write and verify the
complete new object, flush/FUA it, then atomically commit and flush the local
mapping and request result before acknowledging. Recover the journal after a
crash; barriers, ambiguous outcomes, and safe reclamation still apply. It has
only the local device's failure domain: loss of that device or host can lose
the volume. Synthetic storage is suitable only for explicitly non-durable
testing, never a persistent disk advertised to a guest.

<a id="plan-storage--3-span-weave-model-and-invariants"></a>
### 3. Span-Weave: model and invariants

Span-Weave is a **proposed Catenary-specific composition**, not an existing
implementation or a new consensus algorithm. Its initial steady-state
protection group has exactly three actual data-capable nodes in three distinct
failure domains. Each is a metadata voter and can store full extent data;
there is no metadata-only witness. Domains must account for shared power,
controllers, underlying media, and similar correlated dependencies, not merely
different hostnames. A temporary learner is permitted during reconfiguration.

The model is crash/restart and network-partition faults with honest members,
authenticated communication, independently failing domains, and devices that
truthfully honor confirmed flush/FUA operations. A durable metadata quorum is
two of the three voters. Each acknowledged write has, at its durability point,
two independently flushed **full copies of every new extent generation** on
distinct eligible nodes and a committed metadata record. A later single node
failure may leave only one available copy; protection is not restored until
repair commits a second one. No guarantee is made for two simultaneous node
losses, a second loss before restoration, correlated failures, malicious
members, compromised keys, or media that lies about flush. Checksums and
replicas do not turn this into a Byzantine fault-tolerant system.

<a id="plan-storage--identity-mappings-and-roles"></a>
#### Identity, mappings, and roles

- Give each group, node, volume, and logical extent a stable, non-reused ID.
	An immutable extent object is identified by its originating volume/extent ID
	and generation. Reserve generations from a quorum-persisted, monotonically
	increasing **group-wide** counter before staging; never reuse an ID or
	generation after a crash, abort, deletion, or log compaction. This also gives
	generations a deterministic age order across the group. Stop allocating if
	the counter is exhausted rather than wrapping it. A partial write constructs
	a new complete extent from verified old data plus the change; never overwrite
	a committed object in place.
- The quorum-owned state maps each logical range to the exact immutable object,
	length, checksum, two full-copy locations, configuration and placement
	epoch, and writer epoch. It also owns volume writer assignments, request
	outcomes, snapshot/clone references, and a durable audit hash. An untouched,
	explicitly unmapped range may read as zero; an acknowledged write to it still
	requires the two full copies. For encryption, both nodes store the same
	sealed bytes. The standard SHA-256 checksum covers the exact stored bytes and
	relevant format data, so replicas can be compared without interpreting a guest
	file system.
- For each extent and placement epoch, assign **primary**, **replica**, and
	**sentinel** to the three nodes. Sort the configuration's roster by stable
	node ID and interpret the standard SHA-256 digest of the versioned canonical
	extent ID as an unsigned big-endian integer `h`. For placement epoch `e`,
	let `p = (h + e) mod 3`: roster position `p` is primary, `(p + 1) mod 3`
	is replica, and `(p + 2) mod 3` is sentinel. Record the actual roles and
	configuration in the committed mapping. Every reassignment advances the
	quorum-owned per-extent placement epoch; it may skip epochs to select eligible
	survivors, but never reuses or wraps one. Primary and replica are full-data
	roles, not extra votes. Rotation does not imply balanced load or optimality.
- The quorum-persisted SHA-256 audit hash covers a versioned, canonical descriptor
	containing the group and object identity, length, data checksum, locations,
	configuration, placement epoch, and writer epoch. A healthy sentinel
	**independently reads the stored data**, recomputes its checksum and the
	descriptor digest, and compares them with the committed values. It durably
	records a separate receipt listing which copies it verified; a partial check
	is not a two-copy verification. The sentinel may use transient read buffers
	but is not a third full data replica. Its receipt never counts as a data copy.
	Audit is best-effort and may be pending or absent: a failed sentinel must not
	block writes that still meet the two-copy and quorum requirements. The audit
	hash itself is always durable in the metadata quorum, including then.

Call a version **protected** only when its committed placement has two
independently verified, available, durable full copies in distinct eligible
domains. A digest, old uncommitted blob, unreachable copy, or stale node's
claim does not count. Availability is evaluated conservatively from the
authoritative group's view; a heartbeat is not proof of data correctness or a
fencing mechanism. Previously committed physical blobs may temporarily remain
as quarantined, uncounted leftovers during repair or reconfiguration.

<a id="plan-storage--4-consensus-authority-and-fencing"></a>
### 4. Consensus, authority, and fencing

Use a proven published majority-consensus protocol, for example independently
implement [Raft as published by Ongaro and Ousterhout](https://www.usenix.org/conference/atc14/technical-sessions/presentation/ongaro),
including its election, log, commitment, snapshot, and joint-consensus rules
and applicable published corrections. Do not invent a consensus protocol or
copy an external implementation. A log entry is committed only according to
the chosen protocol's rules, not merely because one node wrote it; in Raft,
the current-term commitment rule matters. Persist and flush the required term,
vote, log, configuration, state-machine snapshot, and high-water marks on
dedicated local journals, including term and vote before protocol responses
that require them. Frame and checksum records to detect torn or corrupt writes;
a node with uncertain consensus state must not vote until safely recovered.
Recover only entries proven committed by the protocol; never apply an isolated
node's uncommitted tail as authoritative. Compaction must preserve the committed
state, membership, fence/ID high-water marks, and retained request results,
and must leave a safe catch-up path.

Each volume has **one authorized writer**. Before admitting its mutations, a
metadata quorum durably commits a monotonically increasing fencing epoch and
the writer's identity. Never reuse or wrap an epoch; stop granting ownership if
the epoch space is exhausted. Every mapping commit atomically checks the current
writer, epoch, expected old versions, configuration, and request ID in the
consensus state machine. A grant for a new writer fences earlier epochs in log
order; an old write ordered before the grant may already have committed, but
one ordered after it cannot commit or receive a new success. Timeouts,
heartbeats, and temporal leases may prompt elections or retries; they do not
prove fencing, exclusivity, or safe reuse.

Data nodes persist their highest observed epoch before accepting a newer one and
reject lower epochs once they have observed the fence. An isolated node may
not yet know a newer epoch and might accept an old writer's **immutable,
unreferenced preparation**. That is not publication: all publication, repair
placement, deletion, and success depend on a current quorum-checked commit.
No raw access or in-place overwrite may bypass this rule. Rejoining nodes must
catch up and reconcile epochs and tombstones before serving authoritative I/O.
Reads of the current volume require a linearizable quorum read/barrier or an
equivalent authority established by the published protocol; a former leader's
local state alone is insufficient.

All node and client traffic must use standardized mutually authenticated,
encrypted transport, bind messages to the cluster/group, node identity,
operation, request ID, and epoch, and reject unauthorized members and replay.
For example, use standard TLS with mutual authentication and no replayable
0-RTT mutations, plus application-level idempotency. IPv6 addresses and the
current experimental DIPC authentication are not sufficient identity or proof
of this transport. Use established, vetted cryptographic primitives; do not
invent encryption, authentication, or hash algorithms. This protects the
transport under its assumptions, not against a malicious voting member.

<a id="plan-storage--5-end-to-end-io-contract"></a>
### 5. End-to-end I/O contract

The following is the proposed order for **each** distributed write; no success
is inferred from merely submitting a command or receiving a synthetic reply.

1. Authenticate and authorize the caller; validate the full I/O, limits,
	 guest buffers, and volume state. Assign a unique request ID scoped to a
	 durable client/device incarnation and monotonic sequence, and preserve the
	 original operation and payload digest. A reusable virtqueue descriptor
	 index is not such an ID. The backend journals pending IDs before submission
	 so it can retry them after its own restart.
2. Establish that the volume's single writer and fencing epoch are committed
	 by a metadata quorum. Reserve unique generations and a bounded transaction
	 intent with the expected base mappings and their pins in the quorum log; this
	 reservation does **not** publish a mapping. Serialize volume mutations in
	 admitted order, including across queues.
3. Read and verify any old bytes needed for partial extents, then construct the
	 complete immutable new versions. Compute the checksum of each complete
	 stored object. Choose two independent, data-capable eligible nodes in
	 different failure domains, with space reserved for all touched extents.
4. Send identical full objects and their identities to both nodes. Each node
	 independently checks the received bytes and identity, writes them, confirms
	 a real device **flush or FUA** covering the writes, then reads back and
	 verifies the complete stored object before returning a durable receipt.
	 Receipts bind the request, exact object, checksum, location, group
	 configuration, placement epoch, and writer epoch. A volatile write-cache
	 completion without the required persistence confirmation is not a receipt.
5. Only after both receipts for **every** touched extent, atomically commit the
	 entire logical mapping change and durable request result in the metadata
	 log. The entry contains the exact generations, hashes, two locations,
	 placement/configuration and writer epochs, and quorum-owned audit hashes.
	 Check its preconditions in the replicated state machine and wait for the
	 protocol's committed majority and application of the successful result;
	 the local metadata journals themselves must have been durably flushed.
6. This successful atomic metadata commit is the write's **linearization
	 point**. Only afterward may the backend acknowledge success to the guest.
	 If a copy loss is known before success is returned, withhold that success
	 until the committed version again has two verified survivor copies; never
	 roll back an already committed write. A node can still fail immediately
	 after its last confirmation: such a racing failure can leave a committed
	 write degraded, and cannot be ruled out by a heartbeat.

One guest write crossing extent boundaries is **one transaction**: all its
mapping changes and result commit together, or none become visible. Advertise
and validate a maximum request size/extent count that fits a bounded atomic
metadata transaction; reject an oversized request before mutation rather than
silently splitting it into partially visible writes. A read atomically selects
and quorum-pins a single committed mapping view before fetching data, verifies
the referenced bytes against its checksum, and returns an error rather than
substitute an older generation or fabricated zeros. Retain the immutable version
pins for the duration of the read and any retained retry result.

<a id="plan-storage--ordering-barriers-and-caches"></a>
#### Ordering, barriers, and caches

A per-volume sequencer preserves the accepted order of mutations and guest
barriers across queues. A flush waits until all earlier writes have resolved;
every earlier committed write, including one whose response was lost, must have
completed the two-copy data and metadata durability contract. An unresolved
earlier write prevents a successful flush. Later writes cannot cross the barrier.
Quorum-commit the flush request's durable result after the barrier and before
returning success. FUA writes meet the same data-and-metadata durability rule
before completion; do not advertise flush, FUA, or cache behavior that the
entire path cannot honor. All normal successful writes already satisfy the
two-copy durable contract; flush is still an ordering barrier, not today's
no-op.

The Ring-3 driver must correctly issue and wait for supported device flush/FUA
commands, account for volatile controller and intermediate caches, and treat
errors, resets, and uncertain completion as failures or indeterminate outcomes.
Disable unsafe write caching or refuse persistent volumes if the device stack
cannot establish the required durability. Data and metadata need their own
confirmed persistence; a flush of one is not a flush of the other.

<a id="plan-storage--retries-and-ambiguous-outcomes"></a>
#### Retries and ambiguous outcomes

Persist each admitted write, flush, and other side-effecting request's terminal
success or definite abort and its identity/digest in quorum state; a successful
write result is atomic with its mapping. Before returning a retriable read,
quorum-commit its exact mapping/result reference and pins: a retry returns the
same bytes or an error if no verified copy remains, never a newer mapping.
Concurrent duplicates are serialized/deduplicated by ID; a pending retry resumes
the original durable intent and reserved generations. The same ID and parameters
resolve to the recorded outcome without re-execution, while reuse with a
different operation or payload is rejected. Data nodes also reject reuse of an
immutable object identity for different bytes.
An authorized result query may report an already committed old-epoch outcome
without re-executing the write; guest success still waits for the protection
gate above, and new mutations need the current fence.

A write can commit and its ACK can then be lost on the way to the guest.
**No ACK means indeterminate**, not necessarily failed or uncommitted. A
timeout, reset, or lost quorum must not be reported as a definite abort unless
a quorum has durably ordered an abort that prevents a later commit of that ID.
A retry or linearizable status query resolves a committed result, an ordered
abort, or a still-pending/unknown outcome; absence from one node's log is not
proof. Keep deduplication records and pins until a durable client completion
watermark or explicitly invalidated session makes retries impossible; retain a
durable rejection floor/tombstone so an expired old ID cannot execute as new.
Do not expire correctness state based only on elapsed time. After a guest reset, the
device protocol may not supply the same request ID; report uncertainty through
the available device error/reset semantics and rely on guest recovery, rather
than claiming exactly-once behavior for a newly issued guest request.

<a id="plan-storage--6-worked-abc-failures"></a>
### 6. Worked A/B/C failures

Suppose nodes A, B, and C occupy distinct domains. For extent X at one
placement epoch, A is primary, B is replica, and C is sentinel. A and B have
flushed full copies; the exact mapping and audit hash are committed on a
metadata majority. C's independently verified receipt may exist, but it is
not a data copy. The surviving nodes in each single-loss case can communicate
and have healthy journals and sufficient eligible capacity.

| Event | Required behavior |
| --- | --- |
| A fails | B and C retain the 2-of-3 metadata quorum. X may have only B's verified copy and is **degraded**. Read/verify B, copy X to eligible C, flush and read back/verify C, then quorum-commit B/C placement before marking X protected. New writes require full flushed copies on both B and C; A can be the unavailable sentinel for their placement. |
| B fails | A and C retain quorum. X may exist only on A; repair A -> C and commit placement before declaring protection. New writes need both A and C. |
| C fails | A and B retain quorum and both copies of X. Sentinel verification may be unavailable, but new writes can commit with full durable copies on A and B and metadata on their quorum. |
| Two nodes or a metadata majority are lost | The live volume is unavailable for new writes and cannot claim current reads without quorum. Even if one data copy remains, do not force a new quorum or infer the latest mapping from it. Two simultaneous losses have no durability guarantee. |

The same rules apply to a partition: only a component with quorum and two
eligible data nodes can acknowledge **new** writes; a minority cannot. A
previously committed extent with one surviving verified copy is readable but
not protected while repair is pending. If no verified copy of a committed
extent exists, or its authoritative mapping/outcome is ambiguous, freeze
volume writes and report affected reads as unavailable/I/O errors; never
silently roll back or use the sentinel digest as data. An independently exported,
verified backup may be examined as explicitly stale read-only data, but is not
the current live volume and does not restore quorum.

<a id="plan-storage--7-recovery-repair-and-reclamation"></a>
### 7. Recovery, repair, and reclamation

On restart, recover local device state and journal, join authenticated peers,
replay only protocol-committed metadata, reconcile epochs and request outcomes,
and verify committed object identities and hashes before serving them. Treat
unknown or corrupt copies as unavailable; quarantine a bad copy, try another
committed verified copy, and raise an alert. Scrubbing and sentinel audits are
background checks, not substitutes for quorum metadata or a second data copy.
If the last copy is missing or corrupt, stop and require explicit recovery from
a verified backup. A rejoining node must not resurrect stale mappings, accept
old writer authority, or count its old blobs without reconciliation.

<a id="plan-storage--proposed-tension-directed-repair"></a>
#### Proposed tension-directed repair

For each surviving node `n`, define its **tension** as the sum of the stored
bytes of committed, still-referenced extent generations having exactly one
verified available full copy, and that copy is on `n`. Count a shared
snapshot/clone object once, not once per reference. This includes retained
versions, not merely the current live mapping. Recompute from the authoritative
committed state and current verification evidence after each repair or change
of availability.

Among extents with exactly one verified copy and an eligible distinct-domain
destination with sufficient reserved capacity, the normal repair selection is
deterministic:

1. Highest tension of the surviving source node.
2. Largest extent in bytes.
3. Oldest generation, using the group-wide generation order.
4. Stable volume/extent ID, then stable source and destination node IDs to
	 break any remaining ties.

To prevent a continuously high-tension source from indefinitely displacing
older eligible work, every **eighth successfully committed repair** is a
fairness turn: choose the oldest generation among all eligible extents,
ignoring tension and size, then use the stable ID/source/destination tie
breaks. Store the non-wrapping successful-repair sequence in quorum metadata;
serialize selection/commit through one logical repair coordinator, and
conditionally commit the expected sequence so concurrent or restarted
coordinators cannot skip or duplicate a fairness turn. A failed, cancelled, or
invalidated repair does not advance it. The interval of eight is a proposed
policy parameter, not a measured optimum.

A node with no currently repairable extent does not prevent progress on
another node. For example, on a normal turn, if A alone holds referenced
extents of 8 and 2 units and B alone holds one of 8 units, tensions are 10 and
8: repair A's 8-unit extent first, then recompute, making B's 8-unit extent the
next candidate if the same destinations remain eligible. The units are
illustrative, not a capacity or performance estimate. The fairness rule
provides eventual progress only while the older extent remains eligible,
earlier eligible work is finite, and successful repairs continue; it makes no
wall-clock guarantee when a destination, capacity, quorum, or I/O progress is
missing. Alert on stalled repair rather than relaxing durability.

Quorum-pin and verify the source, copy the exact immutable bytes to the chosen
destination, flush them, then independently read back and verify the complete
copy. Conditionally quorum-commit the new placement, placement epoch, and
recomputed audit hash for that same generation. Keep the old committed copy
until the update succeeds. Only then count the destination and mark the version
protected; discard/reconcile a raced repair if the expected object, references,
fence, or configuration changed. If no destination or space is available,
retain the degraded state and reject writes that cannot obtain two valid copies.
Sentinel availability is not a repair quorum requirement; a changed placement
needs a fresh best-effort audit.

This role-specific, risk-directed selection is a **proposed compositional
project policy**, not a proof of global novelty, patentability, or optimality.
Require prior-art review, correctness modeling, and empirical fault tests
before drawing stronger conclusions.

<a id="plan-storage--safe-garbage-collection"></a>
#### Safe garbage collection

Prepared blobs are not visible merely because they exist. A timeout or absence
of a local commit is not permission to delete them: first resolve the
transaction through quorum and durably order a conditional abort/tombstone that
precludes a later commit, or discover that it already committed. Reclaim an
old committed generation only after quorum-owned reference accounting proves
that no live mapping, snapshot, clone, reader pin, in-flight transaction,
retained retry result, or required recovery/reconfiguration state can use it.
Commit the deletion/tombstone before physical reuse; quarantine offline nodes
until they replay it. Never reuse object IDs or generations, and never free a
source just because its replacement was written but not quorum-committed.
Without quorum or proof of safety, defer collection even under space pressure.

<a id="plan-storage--8-membership-bootstrap-and-resource-safety"></a>
### 8. Membership, bootstrap, and resource safety

<a id="plan-storage--joint-safe-membership-changes"></a>
#### Joint-safe membership changes

Reconfigure one node at a time. Authenticate a prospective data-capable node,
verify its distinct failure domain and reserved capacity, and add it as a
non-voting learner. Catch it up with verified, durably persisted metadata
snapshot/log state, configuration, writer epochs, generation high-water marks,
and required data. Quiesce new volume mutations and resolve in-flight work
while moving the retained extent versions; preserve existing copies and make
enough verified, flushed copies available in the proposed new group before
removing a member. Temporary staging copies are not sentinel replicas or
committed placements.

Use the chosen protocol's joint-consensus transition: a joint configuration
requires the prescribed majorities of **both** old and new voter sets before
the final configuration is committed. Update placements safely while preserving
referenced copies, and finalize only when every retained extent has two
verified durable copies on eligible nodes in the new three-node group. Old
nodes and copies may be retired only after the committed transition and safe
reference reclamation. If either required quorum, data, or capacity is missing,
remain quiesced/degraded and reject unsafe changes. Never recover a lost
majority by resetting terms, reusing identities, or forcing a stale member to
be authoritative; disaster restore requires an explicit new group identity and
fencing of the old group.

<a id="plan-storage--independent-startup-and-recovery-graph"></a>
#### Independent startup and recovery graph

The dependency graph must not loop through the volume being recovered:

An administrator provisions the same authenticated genesis record, naming the
group and its three initial node identities, keys, and failure domains, on
independent local bootstrap media. Reject conflicting genesis records; the
first election still requires two of those three voters. Standalone mode is a
separate local configuration, not a way to bootstrap a partitioned group.

1. Local boot image, kernel, essential Ring-3 binaries, bootstrap credentials,
	 and rescue administration, independent of distributed volumes and guests.
2. Local device driver and **dedicated, reserved local metadata journal**;
	 local network driver and authenticated node transport.
3. Quorum election, committed-log/snapshot replay, fencing and request
	 reconciliation, followed by extent verification and repair.
4. Distributed volume exposure, guest startup, and only then any optional
	 support VM or other nonessential workload.

Local key/identity bootstrap must likewise be available independently of the
distributed volume. A support VM is optional and is never required to start
the driver, network, quorum, repair, rescue interface, or recover its own disk.
Dedicated journals may share a physical device with data only through reserved
local regions; they must never be files on the distributed volume and a shared
device must not be counted as independent failure domains.

Reserve journal space, CPU, memory, DMA buffers, network capacity, and repair
space for elections, fencing, aborts, metadata recovery, and a bounded amount
of repair. Account for snapshots, pinned results, orphan preparations, and
per-node capacity when admitting writes. Apply backpressure and stop admitting
writes before reserves are exhausted. If a journal cannot persist required
consensus state or a second copy cannot be placed, fail closed/read-only or
unavailable; never acknowledge by dropping safety state, overwriting retained
versions, or assuming compaction/GC is safe. Report metadata exhaustion as a
separate critical condition.

<a id="plan-storage--9-snapshots-backup-keys-and-operations"></a>
### 9. Snapshots, backup, keys, and operations

- **Snapshots and clones:** Order a snapshot after a volume barrier and
	quorum-commit an immutable mapping root with references/pins to its exact
	generations. It is crash-consistent, not automatically application-
	consistent; coordinated guest quiescing is required for the latter. Clones
	use copy-on-write, their own single-writer authority and epochs, and the same
	durability and accounting rules. A snapshot of degraded data is not magically
	protected.
- **Backup and restore:** Replication is not backup. Export a verified
	point-in-time mapping and data, format/version metadata, integrity information,
	and protected key-recovery material to an independently administered and
	failure-isolated backup, with retention and restore tests. Restore into an
	isolated new volume/group, verify every object and key, establish the proper
	durable mappings and copy count, then expose it. Do not silently restore an
	old epoch into a live group.
- **Encryption and keys:** Plan optional at-rest authenticated encryption for
	data and sensitive metadata using established, vetted algorithms and
	implementations. Seal once per immutable object before replication, protect
	authentication metadata, and guarantee any required nonce uniqueness across
	crashes, retries, clones, snapshots, rollback, and restore. Ring-3 key
	services manage scoped access, rotation, revocation, and independent recovery;
	old key versions remain available while referenced snapshots/backups require
	them. Keys are not stored in plaintext in the metadata log. If keys are
	unavailable, keep encrypted volumes unavailable rather than bypassing checks.
- **Observability:** Expose authorized, auditable health for quorum and log
	state, current writer/fence, per-extent copy and checksum status, placement
	epochs, sentinel audit/receipt status, unavailable or corrupt data, pending
	request outcomes, repair candidates and tensions, capacity/reserves, GC,
	keys, and last verified backup/restore. Alert separately on degraded data,
	missing quorum, metadata exhaustion, failed flush, and stalled repair.
	Do not expose keys or capability secrets in telemetry.

<a id="plan-storage--10-verification-and-acceptance-matrix"></a>
### 10. Verification and acceptance matrix

All items below are **future acceptance work**, not claims that current
smoke tests demonstrate these properties. Model checking and unit tests
complement, but do not replace, real device/VM and crash-fault tests. Record
fault seeds, durable log/data evidence, request IDs, commit order, and guest
outcomes so each run can be reproduced and checked against the invariants.

| Area | Required evidence / expected result |
| --- | --- |
| Model and log safety | Model atomic multi-extent commits, durable fences, deduplication, crashes, snapshots, GC, and old/new quorum transitions; check that no mutation ordered after its writer's fence or uncommitted blob becomes visible. |
| Guest bridge and ABI | Round-trip the shared request layout, VM identity, buffer, length, status, and completion through the real bridge; reject malformed descriptors and scoped-memory violations. Synthetic success must never satisfy the persistence test. |
| Real guest disks | Linux and Windows guests perform block I/O, reboot, and verify data on local and distributed disks; guest file systems are handled inside the guest, not parsed by the host. |
| Power loss and caches | Randomized power cuts/device resets before and after each data write, flush/FUA, metadata append/commit, and response; emulate volatile controller caches and also test devices that honestly honor persistence. Every reported success survives the assumed single fault unless superseded by a later committed write; a lost response may nevertheless correspond to a committed write. |
| Atomicity and barriers | Cut multi-extent writes at every boundary; readers observe all-old or all-new mappings, never a mixture from one transaction. Reorder queues around flush/FUA and verify earlier unresolved writes prevent barrier success. |
| Partitions and loss | Exercise A/B/C cases, every single-node loss, 2+1 and 1+1+1 partitions, and loss of majority. A failed sentinel does not block a valid two-node write; a minority cannot write. |
| Fencing | Pause an old writer, commit a newer epoch, delay/replay its messages, restart nodes, and show stale commits and raw bypass fail even if an isolated data node accepted an orphan preparation. |
| Retry and GC | Lose a response after commit, repeat the same ID across restart, race duplicates and aborts, reuse an ID with different data, and exhaust retry retention. Apply the mutation at most once, return the same durable outcome on authorized retries, reject conflicting/expired IDs, and never reclaim a possibly committed blob. |
| Corruption and audit | Corrupt each full copy and metadata/journal records independently; verify checksums, quarantine, sentinel's independent read/receipt, and no use of a digest as a replica. With no valid source, return errors instead of stale data. |
| Repair ordering and capacity | Check tension calculation, highest-source/largest/oldest/stable-ID tie breaks, persisted every-eighth oldest-first fairness turn, restart/concurrency and recomputation, concurrent version changes, destination domain, flush-before-placement, and refusal when space or eligible nodes are insufficient. |
| Reconfiguration | Crash during learner catch-up and each joint/final configuration step; test old/new quorum loss, retained snapshots, epochs, and insufficient replicas. Never finalize an unsafe membership change. |
| Resource exhaustion | Fill data, journal, reservations, and retained-result capacity; ensure backpressure, useful alarms, no unsafe GC or success, and preserved election/recovery state. |
| Security and keys | Exercise cross-volume capability denial, stale authority, guest buffer/DMA isolation, transport identity/replay, key unavailability/rotation, and restore without exposing secrets. |
| Bootstrap and backup | Recover quorum and repair while distributed volumes and the optional support VM are down; independently restore a verified backup and check snapshot/clone pins and application-consistency limitations. |


---

<a id="plan-cluster"></a>
## Cluster Orchestration: Current State and Proposed Design

**Status: experimental cluster, management and storage components exist; the complete secure cluster, quorum, fencing and management contract below is not established.** Historical QEMU tests do not establish production high availability or physical durability.

<a id="plan-cluster--current-implementation-and-limits"></a>
### Current implementation and limits

- [The DIPC router](src/ipc/router.zig) routes local messages or hands remote messages to `netd`; [netd](src/user/netd.zig) contains `virtio-net` and `e1000` NIC drivers and an IPv4/IPv6/TCP + DIPC networking path. [clusterd](src/user/clusterd.zig) and its [protocol](src/user/protocols/clusterd_protocol.zig) provide discovery, resource advertisements, remote launch requests, telemetry, 64-entry sliding-window Raft compaction, and metadata-only `InstallSnapshot` RPCs. A request or timeout does not establish safe ownership transfer or failover.
- [DIPC authentication](src/ipc/dipc.zig) uses a cluster-wide shared HMAC key without replay protection. Any holder can impersonate another node; it is neither an individual node identity nor encryption. Although [cluster_keys.zig](src/user/protocols/cluster_keys.zig) adds Ed25519 `ClusterCa` / `NodeCertificate` verification, every node currently derives the `ClusterCa` private signing key deterministically from `build_options.cluster_secret` (`R2.2`), so unique per-node non-impersonable identity is not yet established.
- [ConsensusState](src/user/protocols/clusterd_protocol.zig) and [cluster_journal.zig](src/user/protocols/cluster_journal.zig) persist scalar `current_term`, `voted_for`, `commit_index`, and `desired_revision` to ping-pong NVMe sectors, but do **not** persist the Raft `entries[]` log, flush votes asynchronously rather than before sending vote/append replies, transmit only metadata hashes in `InstallSnapshot`, fall back to `cluster_size = 1` when `activePeerCount() == 0`, and contain a non-standard candidate `voted_for` mid-term flip in `handleVoteRequestWithLog` (`R2.1`).
- [Boot initialization](src/main.zig) compares a software kernel hash with a configured expected hash. Without one, production mode fails closed and non-production mode is permissive. The expected hash may come from the boot command line; the check is not a hardware-rooted trust chain. [The manifest](src/kernel/trust.zig) and [service verification](src/services/service_manager.zig) are not evidence of UEFI Secure Boot enforcement, TPM-backed measured boot, remote attestation, or a hardware-protected node identity.
- [windowd](src/user/windowd.zig), [dashd](src/user/dashd.zig), [configd](src/user/configd.zig), and [http_mgmt.zig](src/user/protocols/http_mgmt.zig) (`std.http`/`std.json` parser + HTML web UI) provide native and HTTP management paths (noting `g_http_enc_last_seq` currently tracks anti-replay via a single volatile global sequence counter; `R2.2`). The [two-node](test_qemu_cluster.sh) and [three-node](test_qemu_cluster_3node.sh) scripts exercise selected cluster scenarios, not the complete authenticated management, partition and failover guarantees below.
- [storaged](src/user/storaged.zig) has an NVMe path, fails block requests when no NVMe is available, issues NVMe Flush when Identify Controller reports a volatile write cache, and handles virtio FUA with a write-then-flush fallback. QEMU write/flush/readback does not establish physical power-loss durability, native NVMe FUA, crash recovery, quorum, or durable replication.

<a id="plan-cluster--design-boundaries-and-assumptions--proposed"></a>
### Design boundaries and assumptions — proposed

Future Catenary platform code is independently authored, not copied or adapted from another platform. Published specifications and well-understood protocols may guide the design; use approved, reviewed cryptographic primitives rather than inventing cryptography. Direct Type-1 execution is the primary path for both MicroVMs and full VMs; a support VM or nested virtualization is optional, never a bootstrap or recovery dependency.

The host and cluster control plane are IPv6-first. The approved [guest network proposal](#plan-network) explicitly supports **both IPv4 and IPv6 inside guest segments**, even where older project descriptions imply IPv6-only guests. Ring 0 provides isolation, scheduling, physical memory, virtualization, and local IPC; network policy, coordination, storage services, and management remain Ring 3 responsibilities.

The initial quorum design assumes **crash faults and partitions, not Byzantine nodes**: admitted hosts and their enforcement services behave correctly until they crash or become unreachable. Guests, network traffic, and unauthenticated operators are untrusted. A compromised admitted host or administrator is outside the consensus/fencing guarantee; authenticated encryption alone cannot make such a host honest.

<a id="plan-cluster--node-enrollment-and-secure-control--proposed"></a>
### Node enrollment and secure control — proposed

1. An authorized administrator initializes a cluster identity and trust root through a protected local bootstrap procedure. Every node generates a unique key pair locally using suitable entropy and protects its private key; enrollment verifies proof of possession and issues a certificate binding the cluster and stable node ID to that key. Discovery addresses and advertisements are only hints, never authorization. For the first cluster, provision the same administrator-signed genesis record naming the initial three nodes and their public keys on their independent local bootstrap media. Reject conflicting genesis records; the first election still requires two of those three nodes, not a unilateral bootstrap quorum.
2. Admit, remove, or replace a node through the quorum-backed membership record. A new node catches up as a non-voting learner before promotion. Membership changes use a safe joint transition requiring the appropriate old and new majorities; an enrolled certificate alone does not grant current membership. Reject duplicate identities and conflicting keys. An administrator can revoke, rotate, and recover keys and the trust root, with audited procedures and a plan for lost credentials; a removed or compromised key must not regain access on reconnect.
3. Use mutually authenticated, encrypted, integrity- and replay-protected standard transport for remote management, membership, and DIPC control traffic. Bind the authenticated node and operator authority to each operation; the existing shared HMAC tag is not a substitute. In secure cluster mode, reject privileged remote operations arriving only through the legacy shared-key path rather than leaving it as a parallel bypass. Guest Ethernet is a separate data plane, with its own authenticated overlay and port bindings in the [virtual network plan](#plan-network).
4. **Host-node** UEFI Secure Boot, TPM-backed key protection and measured-boot attestation are optional **future** node-admission enhancements. If an operator selects an attestation requirement, validate a fresh challenge and an approved measurement chain and fail closed when unavailable; a self-reported manifest is not attestation. Do not claim that those enhancements are available today. This is separate from the [guest UEFI Secure Boot and vTPM](#plan-virtualization--secure-boot-and-guest-variables) required by the proposed Windows 11 acceptance profile.

Each node must boot its local kernel, essential Ring-3 services, trust material, local membership/bootstrap metadata, and authorized rescue administration from local resources independent of a cluster volume or support VM. A node can be diagnosed and recovered offline; recovery cannot silently turn a partitioned cluster member into an independent writer.

<a id="plan-cluster--quorum-durable-storage-and-fencing--proposed"></a>
### Quorum, durable storage, and fencing — proposed

- Initial distributed protection group: **three data nodes**, a durable **2-of-3 metadata quorum**, and **two full durable copies of every acknowledged write on different nodes**. These are separate requirements: quorum alone is not data durability. Write a new immutable or copy-on-write generation and checksum on two eligible independent nodes and persist both with real flush/FUA; preserve the prior committed generation until a metadata majority durably commits the new generation, checksum, placements, and fencing epoch. Only then acknowledge the write. A guest flush is an ordered durability barrier for earlier writes. The existing storage path does not satisfy this contract.
- A majority may continue only while it can meet both requirements. After one node fails, new writes require durable copies on both surviving nodes; earlier data may temporarily have only one verified surviving copy and must be repaired to a second node before being called protected again. If a majority, two durable destinations, valid ownership, or safe capacity is missing, reject writes or report unavailable/read-only rather than acknowledge unsafely. Replicas are not backups.
- Use a reviewed, published crash-fault majority-consensus protocol, independently implemented, for membership, desired state, policy revisions, and monotonically increasing ownership/fencing epochs. A minority may show explicitly stale local observations but cannot commit cluster mutations, grant new ownership, or authorize automatic restart.
- A timeout or heartbeat loss is only suspicion, not proof of death. Before starting a replacement instance or writer, obtain quorum authority **and** verify that the former owner cannot execute conflicting guest I/O or access its network and storage: for example, verified independent power fencing, or enforced fencing epochs at every storage and network access boundary. A guest must have no bypass around those boundaries. Fencing only remote storage or overlay access does not stop isolated local guest-to-guest traffic or local-volume I/O; those paths also need verified fencing or self-fencing. If fencing cannot be verified, leave the workload blocked; never automatically restart into a possible split brain.
- Time-based leases are safe only with documented bounds on clock drift/skew, lease duration, message delay, and suspend/reboot behavior, plus a trusted local self-fence that stops access before the lease can expire. Clock uncertainty, rollback, or loss of the enforcement service causes quarantine. Without those assumptions, do not treat lease expiry as proof of remote fencing; require independently verifiable fencing. Wall-clock certificate expiry likewise needs trustworthy time or a fail-closed alternative.

<a id="plan-cluster--native-management-and-operator-workflow--proposed"></a>
### Native management and operator workflow — proposed

One versioned Ring-3 management API is the authoritative interface for nodes, membership, VM lifecycle and consoles, networks and policy, volumes, health, and alarms. The native UI on **any healthy node** uses that same API, including when an operation targets another node. Existing `windowd`, `dashd`, `clusterd`, and `configd` are potential integration points, not proof that the API already exists. A browser interface is a later client of the same API, not a prerequisite or a separate source of truth.

- Authenticate operators and services for both local and remote sessions; authorize each action by scoped roles such as viewer, VM/network operator, and cluster administrator. Console access, enrollment, policy changes, fencing, and key management need explicit permissions. Reject unauthenticated or unauthorized requests at the API and at downstream capability boundaries.
- Version and negotiate API compatibility; reject unsupported or unsafe operations. Mutations carry an idempotency key scoped to the authenticated caller, operation, target, and request body. Persist the result with the quorum-committed operation so retries after a timeout cannot create duplicate VMs or replay an old change; conflicting reuse of a key is an error. A timeout is indeterminate until queried.
- Separate quorum-committed **desired** state from node-reported **observed** state, with revision, observation time/freshness, health, and explicit unreachable/stale markers. Report accepted, committed, reconciling, applied, blocked, or failed as distinct outcomes. In particular, committed policy is not necessarily globally enforced; see the [policy update protocol](#plan-network--policy-updates-revocation-and-partitions--proposed).
- Record actor or unauthenticated attempt, action, target, revision, result, authorization denials, and relevant fencing evidence in a protected audit trail without recording credentials. Cluster mutations require durable audit recording; bounded local rescue audit records must be retained for later reconciliation. If required audit storage is unavailable, reject the mutation rather than silently omit it.
- In standalone/offline mode, authorized local recovery and explicitly local resources remain usable. Without quorum, cluster views are visibly stale/read-only and unsafe cluster mutations, remote ownership changes, and failover are refused; an unavailable console or operation reports its reason rather than implying success. Do not promote old observations to current state after reconnection without reconciliation.

<a id="plan-cluster--acceptance-tests--planned-not-yet-evidence-of-implementation"></a>
### Acceptance tests — planned, not yet evidence of implementation

Run future integration tests against real Catenary nodes in QEMU and, for fencing and durability, suitable physical hardware; model tests alone do not prove these properties.

1. Bootstrap the same signed three-node genesis on all members; reject conflicting genesis and single-node quorum. Enroll using unique identities; reject an unknown, duplicated, expired, revoked, or wrong-cluster credential, forged admission, replayed control request, and an unavailable required attestation. Rotate a key and show that the old key cannot rejoin. Verify no plaintext or shared-key fallback, including privileged requests on the legacy path.
2. Partition the nodes 2+1 and then 1+1+1. Only a qualified majority can commit; minorities show stale/read-only state. Demonstrate two independently flushed data copies before each acknowledged write, and reject writes without two eligible copies. Crash at the data/metadata acknowledgement boundaries and verify recovery.
3. Lose a VM host, including an unreachable host that is still running. Prove a timeout alone never starts a duplicate; restart only after quorum and verifiable fencing. Exercise failed fencing, lease expiry, clock rollback, node reboot, and healing; stale writers and attachments remain blocked.
4. From each healthy node's native UI, authenticate as different roles, inspect nodes and VMs, create and retry a VM request, use an authorized console, configure a network/policy and inspect a volume. Verify authorization denials, one audit record per committed operation, idempotent retry, desired versus observed revisions, and explicit unreachable, stale, no-quorum, and read-only outcomes. Verify local rescue with cluster storage and any support VM unavailable.
5. Execute the local/remote switch, spoofing, fragment, revocation, overlay, and network-failure cases in the [network acceptance plan](#plan-network--acceptance-tests--planned). Verify the UI never reports global policy enforcement while any affected attachment is neither updated nor verifiably fenced.


---

<a id="plan-grants"></a>
## Guest data-plane buffers and grants — Track R1B-1 implemented for `virtio-blk` staging; Ring-3 device migration & multi-page DMA remaining

The [virtual network plan](#plan-network) and Ring-3 VMM device migration (`R1.7` Part 2) need packet/block buffers and scoped grants across all future user-space backends. As of **Track R1B-1 (2026-12-20)**, [buffer_grant.zig](src/vmm/buffer_grant.zig) and [microvm_bridge.zig](src/vmm/microvm_bridge.zig) implement the core staging-grant broker contract for single-page (`<= 4 KiB`) `virtio-blk` requests (kernel-owned zero-on-alloc/zero-on-reclaim staging frames eliminating raw guest `data_hpa` exposure, service/endpoint/generation/attachment-gen/direction/length binding, per-VM/per-service quotas, read-only fan-out quarantine, at-most-once completion claims, lock-safe VT-d RO/RW hooks, and crash/restart revocation). Multi-page (`> 4 KiB`) staging grants (`R2.3`), hardware DMAR/IOMMU validation, and packet-buffer grants for Ring-3 VMM/network backends (`R1.7` Part 2) remain open. This contract does **not** change the one-owner disposal invariant in the [DIPC ownership rules](docs/DIPC_OWNERSHIP.md), imply that a DIPC control page is a guest Ethernet frame, or grant a service arbitrary access to guest memory.

<a id="plan-grants--authority-and-lifetime"></a>
### Authority and lifetime

1. A trusted broker/allocator records each buffer's generation, bounds, outstanding grants, and the single subsystem holding disposal rights. A successful handoff transfers that disposal responsibility; a rejected or failed handoff leaves it with the sender. A descriptor, guest-supplied address, MAC, IP address, or bare physical address is not authority.
2. A grant is bound to the authenticated service, host-assigned VM/vNIC port and attachment generation, buffer generation, permitted byte range, access mode, and lifetime. It grants only the minimum read or write needed for that operation. Validate descriptor chains, lengths, arithmetic, guest mappings, and direction before access; reject stale, forged, out-of-range, or revoked grants.
3. For transmit, inspect a stable snapshot: copy into an owned buffer or use an immutable, safely pinned grant whose contents cannot change between validation, policy decision, and send. For receive, write only to the intended guest's validated writable range and complete it once. Pinning, mappings, and revocation must prevent guests and services from accessing unrelated or recycled pages. Untrusted or guest-assigned DMA devices require verified IOMMU or equivalent hardware confinement; bounce buffers alone cannot contain arbitrary device DMA. A trusted host-owned device may use controlled bounce buffers for its intended transfers.
4. The broker may fan out by creating independent copies, each with its own disposal owner, or by retaining **one** disposal owner for an immutable buffer with bounded, explicit read-only references. Each reference is capability-limited, accounted, and released exactly once; only the owner reclaims the buffer after the last reference and all DMA/mappings are quiescent. Reference holders do not acquire independent disposal rights.

<a id="plan-grants--completion-overload-and-teardown"></a>
### Completion, overload, and teardown

- Bound bytes, packets, references, and outstanding work per port, segment, service, and remote peer, with reserved control-plane capacity. A full queue or exhausted quota rejects or drops work predictably and increments counters. Rejection before handoff leaves ownership with the sender and releases tentative grants; a drop after acceptance releases the receiver's grants/references and disposes of its owned buffer safely. Neither case transfers ownership implicitly or bypasses policy.
- Every accepted operation has one terminal outcome: completed, dropped, cancelled, or revoked. Completion and cancellation races must not double-free or deliver twice. Drain or discard queued packets after a policy change, hot-unplug, or generation change before allowing any old decision to send.
- On revocation, VM stop, service crash/restart, or peer loss, block new access, invalidate handles and mappings, stop or fence DMA, cancel/drain in-flight work, and reclaim only after references and device access are proven quiescent. Quarantine memory if safe reclamation cannot be established. A restarted service receives fresh capabilities and generations, not inherited stale handles.
- Planned tests cover descriptor mutation during inspection, malformed and cross-guest grants, fan-out and queue saturation, completion/drop/revocation races, service and VM restart, and DMA teardown. Assert bounded resource use, correct destination, and no leaks, stale access, duplicate completion, or double-free. These are future acceptance requirements, not claims about the existing bridge.


---

<a id="plan-acceptance"></a>
## 8. FUTURE Acceptance Matrix — Planning Only

Every row below is a **future acceptance target**, not a claim that an implementation or test exists, has been run, or passes. The matrix makes no production-readiness or requirements-completeness sign-off. Related sections and references are not verification evidence: [virtualization](#plan-virtualization), [virtual networking](#plan-network), [storage](#plan-storage), [cluster orchestration](#plan-cluster), [DIPC ownership/security](docs/DIPC_OWNERSHIP.md), and the [architectural constitution](CONSTITUTION.md).

<a id="plan-acceptance--evidence-classes-and-prerequisites"></a>
### Evidence classes and prerequisites

- **M — model/reference:** synthetic state, mock data, and simulated faults can check a proposed invariant, but cannot satisfy a live-system or hardware acceptance row.
- **Q — live QEMU integration:** operate actual Catenary and guests under QEMU, with recorded guest/host observations and independent packet or I/O evidence. For VM acceptance, require verified hardware KVM acceleration and nested virtualization; TCG fallback is diagnostic only. Availability of `/dev/kvm` or a serial milestone alone does not establish acceleration or guest behavior.
- **H — physical hardware:** repeat applicable criteria on physical hosts, NICs and storage; actual power interruption and independently durable failure domains are required for durability claims. Killing QEMU or using a disk image is useful fault injection but is not a physical power-cut test. All matrix rows require both Q and H unless explicitly stated; M is supplementary only.
- **Guest media and licensing:** use a verified Ubuntu Server 26.04 LTS image and an approved, user-supplied Windows 11 Pro 26H2 installation image and license with rights for the intended VM. Record edition/build and image digest without recording product keys. If approved media, licensing, or the target release is unavailable, the Windows criteria are blocked, not implicitly passed or bypassed.
- **Reliable storage:** provide three independently powered physical voting nodes with real, independently faulted durable devices, plus a fourth learner or replacement host for the reconfiguration trial. At acknowledgment, the two extent copies must reside on distinct nodes and independently durable storage/failure domains, not two paths to one cache, disk, controller, or power supply. QEMU may inject virtual node/storage failures, but cannot establish physical failure-domain independence. Establish the device/cache flush and barrier semantics and independently retain the write/acknowledgment ledger. The current [storage service](src/user/storaged.zig) fails without NVMe, issues NVMe Flush when a volatile cache is reported, and implements virtio FUA with a write-then-flush fallback. QEMU smoke results do not prove physical power-loss durability, native NVMe FUA, or replicated durability.
- **Evidence record:** retain the exact build/dirty-tree identity, machine/firmware and storage configuration, guest image and version, QEMU version and accelerator, fault timeline, request IDs, policy versions, logs, packet captures, and before/after hashes. Record unavailable prerequisites and missing evidence as blocked, not as success.

| Future ID | Area | Required evidence | Proposed observable acceptance criteria |
|-----------|------|-------------------|-----------------------------------------|
| `FUT-GUEST-U` | Ubuntu Server 26.04 LTS | Q + H | Install from verified media to persistent guest storage; record the exact release, finish installation, detach install media, cold reboot, and log in. Write and flush identifiable files, then compare hashes after clean restart and a guest/host power-interruption trial; exercise configured serial input/output and the graphical installer/console independently. |
| `FUT-GUEST-W` | Windows 11 Pro 26H2 | Q + H; approved user media and license | Install the exact approved edition/build using supported firmware, Secure Boot and vTPM 2.0; detach installation media, reboot, log in through the graphical console, and confirm license/activation only as permitted by the supplied license. Write and flush identifiable data, then compare hashes after clean restart and a guest/host power-interruption trial; exercise a supported, configured serial/diagnostic path as well as graphical input/output. Never bundle media, expose keys, or bypass licensing. |
| `FUT-FIRMWARE-TPM` | Guest firmware and vTPM | Q + H | For both full-VM guests, record UEFI/Secure Boot state and boot-variable persistence across restart and cold power cycle. For Windows and other TPM-enabled profiles, also verify vTPM 2.0 identity/state, distinct VM keys, no cross-VM access, and fail-closed handling of damaged/missing TPM state; restore protected firmware/TPM state with the backup in `FUT-BACKUP`. Test invalid boot images when Secure Boot is enabled; Ubuntu's base profile does not require a vTPM. |
| `FUT-NET-SWITCH` | vSwitch/vNIC isolation | Q + H | With two tenants on the same node and on different nodes, capture both ends: default-deny blocks unpermitted ingress and egress, while explicitly permitted IPv4 and IPv6 traffic is delivered locally and cross-node. Attempt spoofed source MAC/IP, ARP, IPv6 neighbor discovery and rogue router advertisements; none may impersonate another authorized vNIC or tenant. Keep guest IPv4 support at the appropriate user-space boundary. |
| `FUT-NET-EDGE` | Fragments, extension headers and MTU | Q + H | On both same-node and cross-node paths, send permitted and denied IPv4 fragments and IPv6 fragments/extension-header chains, including out-of-order and overlapping/malformed cases. Well-formed permitted traffic must work, while ambiguous or invalid traffic must not bypass policy. Probe effective overlay MTU and path-MTU handling in both directions, including appropriate ICMP errors rather than silent black holes. |
| `FUT-NET-REVOKE` | Policy updates during partition | Q + H | Establish permitted flows, partition a node, commit an update/revocation on the authorized majority, and probe existing and new flows on both sides. A node unable to establish policy freshness must fail closed according to a predeclared bounded lease/cutover; stale policy must not regain authority on reconnect. Record epoch, timing, packet captures, convergence and explicitly reauthorized traffic. |
| `FUT-OVERLAY` | Authenticated, replay-safe overlay | Q + H | Exercise node identity and key authorization; reject forged identities, altered frames, duplicates, replay after restart or key rotation/revocation, and cross-session/tenant replay. Accept legitimate reordering only within the defined replay window and at most once; capture the decisions without exposing secrets. |
| `FUT-STORAGE-ACK` | Three-node quorum and durable copies | Q + H; independent durable media for H | For three metadata voters, instrument each successful write acknowledgment: metadata must be durably committed by a majority (at least 2 of 3) and two independent extent copies must already be durably flushed on separate failure domains. No acknowledgment may rely on a synthetic success, volatile cache, or one physical copy. |
| `FUT-POWER-CUT` | Prepare/flush/commit/response crashes | Q + H; real power cuts for H | Cut power or inject a crash before and after each boundary: prepare, each copy's flush, majority commit, and client response. Compare recovery with an independent ordered request/ack ledger and content hashes: each acknowledged transaction remains reflected unless superseded by a later committed write; an unacknowledged one may be absent or committed, but must recover atomically under the declared write contract and be safe to retry. |
| `FUT-QUORUM-FENCE` | No-quorum safety, retries, stale writers | Q + H | Partition 2+1 and separately lose two voters. The minority/no-quorum side must not acknowledge mutations; the majority may acknowledge only while both durable-copy and quorum requirements hold. Retry lost responses with the same request ID without duplicate effects. After a newer fence, reject stale publication and successful new acknowledgements, preserve committed data, and reject lower epochs on data nodes that have observed the fence. An isolated node may temporarily accept only harmless immutable orphan preparation before learning it; reconcile that preparation without publishing it. |
| `FUT-RECONFIG` | Learner and membership changes | Q + H | Add a non-voting learner, catch it up, promote it only after the required state is durable, and replace a voter using a safe old/new quorum transition. Inject partition, crash and retry during catch-up and reconfiguration; no conflicting committed histories or unsafe acknowledgments may result. |
| `FUT-REPAIR` | Copy loss, checksum, scrub and tension | Q + H | Lose a copy, corrupt another in a separate trial, and run reads/scrub: detect checksum mismatch, quarantine corrupt data, report degradation, and rebuild from a verified healthy copy to an independent failure domain; if none is healthy, fail safely rather than invent data. Under constrained resources, demonstrate the documented tension priority and tie breaks; with a stable eligible repair queue, verify its fairness rule makes progress for the oldest eligible extent. Report blocked repair rather than claiming a time bound when capacity or progress is unavailable. Never relax the two-copy acknowledgment rule. |
| `FUT-BACKUP` | Backup and restore | Q + H | Create an independently stored, protected, consistent backup of guest data, metadata and necessary firmware/vTPM state; restore to a separate environment and boot both guest types, comparing application data hashes and identity/security state. Document and measure user-approved recovery-point and recovery-time objectives; replica copies alone are not backups. |
| `FUT-OPERATIONS` | Operator RBAC, audit, degraded view | Q + H | Exercise authorized and denied roles for VM, network and storage operations; verify audit records include actor, action, target, result and time without secrets, survive restart, and cannot be erased by an unauthorized operator. During node loss, lag and quorum loss, the cluster view must distinguish healthy, degraded and unknown/stale data, show lost quorum/replica health, and not display stale success as current. |
| `FUT-SUPPORT-VM` | Support VM failure | Q + H | Stop/crash a support VM while guest work and I/O are active. Other tenants remain isolated, dependent operations fail safely or show degraded state, and no unsafe write is acknowledged; restart/reconcile the support VM and verify recovery without silently duplicating requests. |
| `FUT-VIRT` | Direct and optional nested isolation and acceleration | Q + H | For the direct QEMU test, identify outer L0 Linux/KVM -> L1 Catenary -> L2 direct guest and record accelerator, QMP KVM state, attributable nested-entry/exit telemetry, guest behavior, and isolation. Separately test the optional support path on physical hardware as L0 Catenary -> L1 Linux/KVM support VM -> L2 nested guest: prove the L1 VMM opens `/dev/kvm` and executes the L2 with hardware acceleration, and probe memory/device/port isolation and quotas. If this path is tested inside outer QEMU, identify all four levels: outer L0 -> L1 Catenary -> L2 support VM -> L3 nested guest. A host QMP KVM flag or direct-guest run alone does not prove KVM inside the support VM. Missing hardware or nested support blocks that optional gate; TCG fallback is diagnostic only. |

Acceptance requires reviewed evidence for each applicable row, including the physical and licensed-media prerequisites; a historical model result or an incomplete QEMU smoke trace cannot substitute for a missing row.
