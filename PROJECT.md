# Project: Catenary OS — Hardened Core (Milestones 0–4) & Phases 30–31

> **Scope and evidence:** QEMU with KVM/nested-VMX is the project's acceptance environment; physical-host acceptance and broader isolation testing remain out of scope, not release gates. External third-party guest OS installation ISOs (Ubuntu, Windows) are user-supplied and not bundled. Note that `src/vmm/uefi_firmware.zig` is a 12 KiB self-test guest image (not full OVMF firmware), `nested_vmx.zig` is an L0 state-machine model, and `containerd.zig` is currently a partition-journal boot smoke service rather than a full OCI image unpacker.

## Hardening & Bare-Metal Platform Milestones (0–4 — Verified)
1. **Milestone 0 — Kernel, VMX & Crypto Isolation Hardening (`9be4da3`)**:
   - Fail-closed syscall dispatch bound to `current_thread.sid`, per-service DMA & delivered-recv page ownership tracking (`SYS_MAP_RECV`/`SYS_FREE_PAGE`/`SYS_SEND_PAGE`/`SYS_FB_DRAW*`/`SYS_GET_VARDE_LOG`/`SYS_GET_VM_CONSOLE_LOG`), `SYS_SERIAL_WRITE` `accessOk` + kernel-stack copy, `SYS_MAP_MMIO` RAM-overlap rejection, and `fb.drawRect` bounds clamping.
   - Ring-3 ELF W^X (`PF_W`/`PF_X` + `ENTRY_NX`), AP core NXE/SMEP/SMAP/UMIP parity, IRQ-safe PMM locks, default-deny VMX MSR bitmap (`0xFF`) with VMCS guest MSR emulation, validated `XSETBV` (`#GP(0)`), trapped `CR0.CD`/`CR0.NW`, `decodeMmioWrite` page-boundary bounds, Virtio-Net TX descriptor snapshotting, directional `tx_key`/`rx_key` overlay AEAD, disjoint HTTP c2s/s2c nonce domains, constant-time MAC comparisons, and GitHub Actions CI (`.github/workflows/ci.yml`).
2. **Milestone 1 — Host x86_64 Platform & Context Switching (`9be4da3`)**:
   - Host ACPI table parser (`src/arch/x86_64/acpi.zig`: RSDP/XSDT/MADT/HPET/MCFG/DMAR), real MADT APIC ID bring-up, lower-half RWX `0x8000` trampoline unmap, PIT-calibrated TSC + per-AP 100 Hz LAPIC preemption timers (`0xEF`), calibrated `SYS_CLOCK_NS = 30`, host IOAPIC driver (`ioapic.zig`), dynamic MSI/IOAPIC IRQ broker (`irq_broker.zig`, vectors `0x40..0x4F`), PCIe ECAM `MCFG` config access, 64-op syscall mask (`SYS_MMAP = 31`, `SYS_IRQ_BIND = 32`, `SYS_IRQ_WAIT = 33`), Ring-3 fault resource cleanup, and per-thread `FXSAVE`/`FXRSTOR` preservation across cooperative switches.
3. **Milestone 2 — Raft Consensus Safety & NVMe Hardening (`0a68c2d`)**:
   - Raft §5.4.1 log up-to-date voting, `AppendEntries` §5.3 conflicting-suffix truncation, HMAC-SHA256 authenticated consensus RPCs (`signRpc`/`verifyRpc` via `@offsetOf`), loopback-only `storaged` disk admin, and NVMe `CAP.DSTRD` dynamic doorbells + `CID` verification + `sfence`.
4. **Milestone 3 — Real IPv6 `FragmentGuard`, NVMe Snapshots/Audit & VT-d `DMAR` (`e4c9f21`)**:
   - Bounded IPv6 extension-header/Fragment (`44`) walker in `net_overlay.zig`, ICMPv6 1-byte OOB fix in `netd.zig`, real 4 KiB chunked NVMe sector copy in `BLK_SNAPSHOT_VM_DISK`/`BLK_RESTORE_VM_DISK`, real NVMe AEAD readback verification in `BLK_SW_AUDIT_EXTENT`, ACPI `DMAR`/DRHD parser, and 3-node failover cluster convergence (`./test_qemu_cluster_3node.sh` PASS).
5. **Milestone 4 — `netd` TCP/SMP Hardening, `clusterd` Source Validation & Hygiene**:
   - Spinlock protection for `netd` neighbor/peer tables, TCP RX draining (>2 KiB connections), IPv4 header checksum & fragment rejection, IPv6 `payload_len` enforcement, calibrated-clock TCP ISN seeding, `clusterd` DIPC header bounds & loopback/local `netd` source enforcement, and repo hygiene (`guest_init` untracked).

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
   - Added `tools/install_nvme_disk.sh` to partition a GPT disk (`CATENARYDATA` at LBA `2048..131071`, `CATENARYESP` `ef00` at LBA `131072..204799`), populate a `fsck.vfat -n`-clean FAT32 ESP with `BOOTX64.EFI`, `limine.conf` (`golden_hash=`), `kernel.elf`, and 8 Ring-3 ELF modules without root privileges, and validated zero-ISO OVMF UEFI NVMe boot + 8/8 Secure Boot + NVMe storage + VMX guest (`SMOKE_PROFILE=phase31-nvme ./test_qemu.sh`).
4. **AArch64 Cross-Architecture Build Parity — Phase 31C (`build.zig`, `src/arch.zig`, `src/arch/aarch64/cpu.zig`, `src/user/lib.zig`, `src/user/*.zig`, `src/main.zig`, `src/kernel/*.zig`, `src/control/control_handler.zig`, `src/vmm/microvm_bridge.zig`)**:
   - Unified user-space `cpuRelax()`/`cpuHalt()`, routed architecture-independent kernel spinloops/serial/SMP calls through `src/arch.zig` and `src/arch/aarch64/cpu.zig`, guarded x86-only VMX/user-mode entry paths via `comptime builtin.cpu.arch`, and configured `build.zig` (`_user_start`, `.small` code model for `aarch64`) so `zig build -Dtarget=aarch64-freestanding-none --summary all` succeeds across all `22/22` build steps.

### Key Phase 27–29 Subsystems and Interface Contracts:
1. **Live 3-Node Fault Tolerance, Fencing & AEAD Span-Weave Repair — Phase 27 (`src/user/storaged.zig`, `src/user/clusterd.zig`, `src/user/protocols/clusterd_protocol.zig`, `src/user/protocols/cluster_keys.zig`, `src/user/protocols/partition_metadata.zig`, `test_qemu_cluster_3node.sh`)**:
   - Wired `ChaCha20-Poly1305` AEAD encryption (`span_weave_crypto.sealExtent`/`unsealExtent` + HKDF `deriveStorageKey`) into live `storaged` NVMe Span-Weave writes (`SPAN_WEAVE_EXTENT_LBA_BASE = 3072..4095`) with NVMe readback verification on every stage and repair.
   - Hardened `ConsensusState` voter deduplication (`voted_peers`) and added follower election timeouts, stale-leader fencing (`fenceStalePeersAtEpoch`), tension-directed Span-Weave replica healing (`.sw_repair_extent` / `.sw_repair_commit`), and 1-of-3 minority lease expiry / storage quarantine (`test_qemu_cluster_3node.sh`).
2. **Host-Accessible HTTP Management API, IPv4/ARP Stack & Encrypted Envelope — Phase 28 (`src/user/netd.zig`, `src/user/protocols/tcp.zig`, `src/user/protocols/http_mgmt.zig`, `src/user/clusterd.zig`, `test_qemu.sh`)**:
   - Added `deriveMgmtTransportKey`, IPv4 header + IPv4 TCP checksums, ARP responder (`10.0.2.15`), unified IPv4/IPv6 TCP state machine in `netd`, multi-segment HTTP RX accumulation in `clusterd`, interactive HTML console (`GET /`), and replay-protected `ChaCha20-Poly1305` envelope endpoint (`POST /api/encrypted`), verified from the host via QEMU `hostfwd=tcp:127.0.0.1:18080-10.0.2.15:8080` (`SMOKE_PROFILE=phase28`).
3. **Real OVMF UEFI ISO Boot & Full Kernel-to-Service Secure Boot — Phase 29 (`src/main.zig`, `test_qemu.sh`, `test_qemu_cluster.sh`, `test_qemu_cluster_3node.sh`)**:
   - Packaged Limine `BOOTX64.EFI` into `/EFI/BOOT/BOOTX64.EFI` on `catenary.iso`, injected `golden_hash=$(sha256sum zig-out/bin/kernel.elf)` into the ISO `limine.conf`, verified raw ELF kernel SHA-256 measurement (`measureKernelFile` + `golden_hash=` / `-Dproduction` fail-closed gate) in `src/main.zig`, and validated full OVMF UEFI boot (`OVMF_CODE_4M.fd` + `OVMF_VARS_4M.fd`) with `8/8` verified Ring-3 services and guest boot (`SMOKE_PROFILE=phase29`).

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
   - Verified `zig build -Dproduction=true -Dcluster_secret=catenary-prod-acceptance-key-2026 --summary all` (22/22 steps), `zig build test-kernel --summary all` (4/4 steps), `./test_qemu_cluster.sh` (PASS, 8/8 Secure Boot services verified on Node A & Node B), and QEMU smoke profiles `phase22`, `phase24`, `phase10`, `phase18`, and `phase19` (all PASS).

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
| 18 | Historical Testing Suite (Tiers 1-4) | Reference models and simulated scenarios; not opaque-box system tests | E2E-Track | Survey 3 §4; [TEST_READY.md](TEST_READY.md) |
| 19 | Live QEMU Integration & Targeted Hardening | Validate the implementation on the declared QEMU acceptance path and run targeted regression/stress tests | M5 | Project Dual Track Spec |

---

## Milestones

| # | Name | Scope | Dependencies | Status |
|---|------|-------|-------------|--------|
| M1 | Ring 0 VMX, EPT & SMP Core Affinity | `src/arch/x86_64/vmx.zig`, `smp.zig`, `gdt.zig`, `src/kernel/scheduler.zig`, `src/vmm/microvm_registry.zig`, `microvm_bridge.zig` | none | DONE (EPT walker, per-core VMXON/stacks, TSS base, affinity, spinlocks) |
| M2 | Console Syscalls & Multi-Instance Control | `src/syscall_abi.zig`, `src/user/lib.zig`, `src/services/service_bootstrap.zig`, `src/arch/x86_64/user_mode.zig`, `src/control/control_handler.zig`, `src/arch/x86_64/vmx.zig` | M1 contracts | DONE for QEMU scope (both guests accept and answer console input; targeted production UART tests pass) |
| M3 | windowd Live Guest Serial Console & Switching | `src/user/windowd.zig`, `src/user/protocols/windowd_protocol.zig` | M2 contracts | DONE for QEMU scope (live switching between both guests and both shell responses verified) |
| M4 | Automated Phase 9 Smoke Profile & Integration | `test_qemu.sh` | M2, M3 | DONE for QEMU scope (Phase 9, vmx-linux, vmx-linux-services, and ui-phase8 QEMU profiles pass) |
| M5 | Live Integration & QEMU-Scoped Hardening | Entire codebase | M1, M2, M3, M4, TEST_READY.md | DONE for QEMU scope (kernel regressions, targeted adversarial suites, and QEMU matrix pass; physical-host and broader isolation tests are out of scope) |
| E2E | Historical Model Testing Track | `tests/`, test harness, `TEST_INFRA.md`, `TEST_READY.md` | none (models and simulated traces) | DONE (historical report: 50/50 model cases; not live integration) |

### Current validation evidence (2026-11-05)

- The isolated live `phase9` QEMU profile passed with KVM at SMP=2 and SMP=4. It observed distinct EPT roots, VM 1 and VM 2 launched on cores 0 and 1, both guest shells becoming ready, console switching in both directions, and a `help` response from each guest. This verifies the exercised QEMU path only.
- The complete available QEMU regression matrix passed: `default` at SMP=2/4; `vmx-linux`, `vmx-linux-services`, and `ui-phase8` at SMP=2; and `phase9` at SMP=2/4. The Linux profiles disable per-syscall UART keepalive because its injected dots fragmented literal log markers.
- `zig build test-kernel --summary all` passed 72 production kernel tests with Zig 0.17.0. Standalone Zig EPT, UART/control adversarial-model, and VMCS stress suites passed 8, 10, and 8 tests; Python discovery passed 77 tests and the focused adversarial Python suites passed 33.
- Phase 9 is complete for the declared QEMU-only acceptance scope. Physical-host acceptance and broader isolation testing are intentionally out of scope; the evidence makes no claims about physical hardware or production readiness.
- The QEMU-validated software baseline is ready for Phase 10 development. Hardware-dependent properties that cannot be established in QEMU must remain unclaimed.
- See the [current worktree test record](TEST_READY.md#8-current-worktree-verification) for commands and evidence boundaries.

## Expanded scope and future milestones

**Phase 10, 11, 12, 13, 14, and 15 are complete for the declared QEMU acceptance scope.** Physical-host testing (such as physical power-loss durability) is out of scope for project acceptance, just as in Phase 9. Phase numbers in earlier documents are historical; this table supersedes their proposed future numbering without retroactively changing their completed work. Work can proceed in parallel where dependencies allow, but an acceptance gate cannot be skipped. Continue to use QEMU for project validation; do not treat QEMU as evidence for physical-only properties such as actual power-loss durability.

**Phase 10 has started.** Current partial work includes an asynchronous VM stop handshake and failure state, local DIPC source-endpoint binding, and a Ring-3 dual-stack policy engine connected to the guest TX path. Guest frames no longer fall through to raw NIC transmit; local configd polls VM snapshots, attaches host-MAC vNICs for running VMs, and detaches stopped/disappeared VMs. Identical attach retries return the existing generation; generations are monotonic switch-wide, preventing stale-generation aliasing across reused port slots, and exhaustion fails closed. A repeated detach for the generation just removed is idempotent after a lost acknowledgement and cannot detach a newer attachment. configd validates netd acknowledgement source/destination, payload and enum values, and pending attachment generations; focused tests cover malformed and stale acknowledgements. The netd protocol supports revision-checked policy replacement, but configd has no operator-facing policy producer. A QEMU UI smoke checks vNIC attach/detach acknowledgements while driving VM control state; no IP bindings or allow rules are installed, so guest traffic remains default-deny. Guest TX and RX queue processing stop once VM lifecycle leaves `running`, with a regression test. VM IDs fail closed on counter exhaustion instead of wrapping to a reused identity. The current VMX path is single-vCPU; requests for multiple vCPUs are rejected rather than advertised as supported. Registry deletion refuses to erase an instance while VMCS, EPT, or guest-pool allocations remain; actual resource reclamation is still unimplemented. Storage no longer reports success without NVMe; FUA writes use a write-then-flush fallback. `storaged` permits only the host-local `containerd` metadata client and confines its data requests to smoke-data and metadata sectors; guest block requests fail closed until explicit per-VM disk extents and ownership are implemented. Containerd scans 16 CRC-protected partition-header slots and uses a checksummed journal for its serialized host-local metadata workflow at LBA 8191: it flushes an intent before the header, verifies the header, then clears the journal; startup replays a valid intent idempotently and fails closed on invalid nonzero metadata. QEMU profiles seed intents both before and after the header write, verify replay, scanning, a new journaled write, readback, and clearing, and confirm invalid journal data blocks further writes. This does not prove power-cut ordering on real media, native NVMe FUA, or actual torn-write recovery. These changes do not complete VM resource teardown, allowed guest traffic/bootstrap/uplink integration, physical power-interruption evidence, or Phase 10 acceptance.

Earlier Phase 10 checks reported a 20-step build, 82 kernel tests, seven vSwitch tests, and focused configuration and storage tests. QEMU checks covered fresh/reused metadata, corrupt metadata and journals, write+flush/readback, both seeded journal replay states, missing NVMe, the Phase 9 regression, and UI vNIC attach/detach. The newer results below supersede those test counts. None demonstrates allowed guest traffic, physical power interruption, or Phase 10 completion.

**Phase 10 completion summary (2026-11-11 — DONE for QEMU scope; physical hardware testing out of scope):**
- **Operator firewall policy & live guest-to-guest dual-stack networking:** The Varde shell and `windowd`/`configd`/`netd` pipeline support `vnic-allow <vm-id> <in|out> <tcp|udp|icmp> <peer-ip-or-*> [port]` and `vnic-clear <vm-id>` in addition to `vnic-bind <vm-id> <ipv4-or-> <ipv6-or->`. `configd` validates local authority, request IDs, attachment generations, and policy revisions before pushing updates to `netd`. In `SMOKE_PROFILE=phase10`, two concurrently running Linux MicroVMs (VM 1 and VM 2 on SMP=2) initialize `virtio-net`, bind dual-stack addresses (`10.77.0.1`/`fd00::1` and `10.77.0.2`/`fd00::2`), verify default-deny blocking (`egress_denied`) and anti-spoofing drops (`spoofed_mac`, `unauthorized_source_address`), install explicit UDP4 and ICMPv6 allow rules, exchange live ARP, IPv4 UDP (`CATENARY-UDP4-OK`), and IPv6 ICMPv6 (`CATENARY-ICMP6-OK`) frames across the Ring-3 virtual switch, and confirm that `vnic-clear 1` immediately blocks subsequent traffic.
- **Per-VM disk extents, guest FUA/flush, and Ring-0 IRQ fix:** `configd` attaches dedicated 2048-sector (1 MiB) NVMe extents per running MicroVM (`VM 1 -> LBA 16384..18431`, `VM 2 -> LBA 18432..20479`) and detaches them when a VM stops. `storaged` enforces per-VM attachment state and translates guest relative sectors `[0, sector_count)` into the assigned LBA window, rejecting out-of-bounds or unattached guest I/O. `microvm_bridge.zig` validates 2-descriptor `VIRTIO_BLK_T_FLUSH` chains and 3-descriptor read/write chains, `control_handler.zig` authenticates local `storaged` `.virtio_blk_response` completions by source endpoint, and `vmx.injectGuestInterrupt` maps ISA IRQs (`0..15`) through the emulated PIC vector bases and IMR so `virtio-blk` IRQ 14 never collides with CPU exception vector 14 (`#PF`). Both guests verify out-of-bounds sector rejection, cross-VM extent isolation, and FUA write + explicit `VIRTIO_BLK_T_FLUSH` + readback (`blk-test`).
- **Full VM teardown and resource reclamation:** `vm-stop <vm-id>` detaches both the per-VM disk extent and host-assigned vNIC; `vm-delete <vm-id>` invokes `vmx.reclaimInstanceResources` to `VMCLEAR` the VMCS, walk the 4-level EPT radix tree freeing all mapped guest physical pages, intermediate PT/PD/PDPT tables, the EPT PML4 root, and the VMCS page, zero `pool_used`, reset `virtio-net`/`virtio-blk` device state, drop pending bridge pages, and delete the registry slot (`varde_shell: MicroVM deleted`).
- **Verification and boundaries:** `zig build` (20/20 steps), `zig build test-kernel --summary all` (87/87 tests), standalone protocol/service unit tests (`virtual_switch` 14, `netd_protocol` 3, `partition_metadata` 6, `storaged` 9, `netd` 23, `configd` 17, `windowd` 7, `containerd` 7), and KVM-backed QEMU smoke profiles (`phase10`, `phase9`, `vnic-bind`, `journal-recovery`, `journal-commit-recovery`, `corrupt-journal`, `no-nvme`, `default`) all pass. Phase 10 is complete for the declared QEMU-only acceptance scope; physical-host power-loss durability is out of scope and remains unclaimed.

| Phase | Goal and dependencies | Required deliverables | Acceptance and failure gates |
| --- | --- | --- | --- |
| **10 — Local reliability and virtual networking (DONE for QEMU scope)** | Builds on the usable Phase 9 baseline. | Explicit VM/vCPU isolation and teardown contracts; local capability/identity hardening; real local disk write, flush/FUA and recovery semantics; standalone Ring-3 vSwitch, host-assigned vNICs, IPv4/IPv6 segments and default-deny policies. Establish locally bootstrapped credentials and durable local metadata journals for later cluster work. | DONE for QEMU scope (`SMOKE_PROFILE=phase10`, `vnic-bind`, `journal-recovery`, `journal-commit-recovery`, `corrupt-journal`, `no-nvme`); physical power-interruption testing is out of scope. |
| **11 — Direct full-VM platform** | Design may proceed alongside Phase 10; persistent guest acceptance requires Phase 10 isolation and local I/O. | Direct Type-1 generic UEFI boot, virtual PC/PCI/interrupts/timers, installation media, persistent disks and EFI variables, virtual NIC and graphical/serial consoles. Add approved Secure Boot, vTPM 2.0 and guest drivers for the selected Windows profile. | Install, reboot, access the console and network, and verify guest-flushed data using pinned Ubuntu Server 26.04 LTS and Windows 11 Pro 26H2 media. Record CPU, firmware, drivers, Secure Boot and TPM results; reject unmet prerequisites rather than bypassing them. A basic framebuffer is not a WDDM/DirectX or vendor-support claim. |
| **12 — Authenticated cluster fabric and common native UI** | Depends on Phase 10 local identity, journals and networking; can be developed alongside Phase 11. | Unique node enrollment/keys; authenticated, encrypted, replay-protected node transport; safe 3-node membership, majority metadata/consensus and fencing; cross-node guest segments with versioned per-port policy; one versioned management API powering the native UI on any healthy node. Storage-specific views depend on Phase 13. | Exercise 2+1 and 1+1+1 partitions, rejoin, spoof/replay, policy revocation and node loss. No minority writes or unsafe failover; no claim of globally enforced policy until all affected attachments apply or are verifiably fenced. Test operator authentication, roles, audit, idempotency, and stale/unreachable display. |
| **13 — Span-Weave distributed virtual storage** | Depends on Phase 10 real local persistence and Phase 12 authenticated transport, quorum and fencing. | Three data nodes, rotating primary/replica/sentinel roles, immutable extent generations, two full durable copies and quorum-committed mappings, checksums, fencing, tension-directed repair, safe membership, backup and restore, and integrated storage health. | Before every successful write acknowledgement require two independently durable copies on different nodes and a committed 2-of-3 metadata majority. Test power cuts at every data/metadata boundary, lost replies, stale writers, corruption, reconfiguration, repair and recovery. Reject writes without quorum or two eligible destinations. |
| **14 — Optional support MicroVM and nested KVM** | Research may begin earlier; release requires validated direct-VM isolation and the necessary Phase 10/11 device and firmware contracts. | Least-privilege Linux L1 support MicroVM, independently authored or explicitly approved guest VMM, and Catenary-provided nested VMX/EPT state, invalidation, interrupts and accounting. | On eligible hardware prove KVM actually runs an L2; test hostile L1/L2 input, containment, quotas, unavailable hardware and support-VM failure. Never silently treat software emulation as accelerated KVM; direct guests, bootstrap, recovery and quorum must remain independent. |

### Cross-cutting decisions and design references

- **Independent platform:** Author new Catenary hypervisor, network, storage and orchestration implementations independently from published specifications and established algorithms. Existing tools, approved guest operating systems, explicitly approved licensed firmware/drivers, and optional Linux/KVM in a support VM are exceptions. Use reviewed cryptography, not invented primitives. The binding policy is in the [constitution](CONSTITUTION.md) and [shared project rules](.agents/workflows/project-rules.md).
- **Virtualization:** The [VM plan](docs/VIRTUALIZATION_PLAN.md) defines direct MicroVM/full-VM profiles, guest compatibility, UEFI, device/DMA boundaries, security state, backup, and the optional L0/L1/L2 path. A shared untrusted L1 is one host-visible principal unless a separately proven per-L2 identity binding exists.
- **Networking:** The [virtual network plan](docs/VIRTUAL_NETWORK_PLAN.md) separates guest Ethernet from DIPC control, specifies standalone and authenticated multi-node switches, default-deny microsegmentation, IPv4/IPv6, anti-spoofing, and failure-safe policy distribution.
- **Storage:** The [storage plan](docs/STORAGE_PLAN.md) specifies Span-Weave's quorum and acknowledgement order, immutable extents, integrity, fencing and tension-directed repair. A failed node may leave earlier writes with only one available copy until repair; replicas are not backups. The proposal is not a claim of global novelty or validated fault tolerance.
- **Cluster UI and recovery:** The [cluster plan](docs/CLUSTER_ORCHESTRATION.md) defines the common native API/UI, operator authorization and audit, bootstrap, fencing, quorum loss and later browser access. Bootstrap and rescue do not depend on distributed volumes or the support VM.
- **Evidence:** [TEST_INFRA.md](TEST_INFRA.md) maps future guest, policy, quorum, power-loss, storage repair, operator and nesting requirements to model, live-QEMU, and physical-host acceptance. Each phase must record actual results and blocked prerequisites; historical 50/50 models and log markers cannot substitute for end-to-end evidence.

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
├── arch/x86_64/
│   ├── vmx.zig              # Ring-0 VMX, EPT radix walker, per-core stacks, virtual UART
│   ├── smp.zig              # AP core bringup, vmx.initApCore invocation
│   ├── gdt.zig              # Per-core TSS base discovery
│   └── user_mode.zig        # Syscall dispatch for ops 28 & 29
├── kernel/
│   └── scheduler.zig        # Thread pinned_cpu affinity & AP core VMX scheduling
├── vmm/
│   ├── microvm_registry.zig # Multi-VM instance registry, spinlock synchronization, UART state
│   ├── microvm_bridge.zig   # DIPC bridge & EPT address translation
│   └── linux_boot.zig       # Linux bzImage & E820 setup
├── control/
│   └── control_handler.zig  # Multi-instance dynamic launch & core distribution
├── syscall_abi.zig          # Syscall definitions (28 & 29)
├── services/
│   └── service_bootstrap.zig# Syscall whitelist bitmasks
└── user/
    ├── lib.zig              # Userspace syscall wrappers
    └── windowd.zig          # Ring-3 TUI compositor, console pane & live switching
test_qemu.sh                 # Automated smoke test harness (SMOKE_PROFILE=phase9)
tests/                       # E2E test suite (Tiers 1-4)
```
