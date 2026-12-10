<p align="center">
  <img src="assets/CatenaryOS.png" alt="Catenary OS Logo" width="320"/>
</p>

<h1 align="center">CATENARY OS</h1>

<p align="center">
  <em>A distributed microkernel & bare-metal Type-1 hypervisor, written in Zig.</em>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/language-Zig-F7A41D?style=flat-square" alt="Zig"/>
  <img src="https://img.shields.io/badge/arch-x86__64-36454F?style=flat-square" alt="x86_64"/>
  <img src="https://img.shields.io/badge/bootloader-Limine-CD7F32?style=flat-square" alt="Limine"/>
  <img src="https://img.shields.io/badge/status-experimental-orange?style=flat-square" alt="Experimental status"/>
</p>

---

## What is Catenary OS?

A **catenary** is the curve a cable forms under its own weight. **Catenary OS** is an experimental operating system and Type-1 hypervisor that aims to run isolated MicroVMs and full VMs on a standalone node or across an IPv6-first cluster.

Catenary avoids a monolithic kernel and in-kernel POSIX compatibility. Linux MicroVMs are the intended environment for OCI workloads; full Linux distribution and Windows VMs, secure guest networking, clustered storage, and a common cluster UI are planned. The project is not yet a production platform or a claim of full OCI or guest-OS compatibility.

**Current limits:** the repository contains experimental Linux direct-boot, VMX/EPT, virtio, DIPC, NVMe, cluster-discovery, native TUI paths, and direct Type-1 generic UEFI full-VM platform emulation. Operating system installer profiles requiring external media (Ubuntu Server 26.04 and Windows 11 26H2) fail closed if installation media or system requirements are missing. QEMU smoke results (`SMOKE_PROFILE=phase11`) verify UEFI guest firmware boot, ACPI 2.0+ platform tables, multi-device PCI bus 0, GOP framebuffer, virtual TPM 2.0 CRB extend/seal/unseal, Secure Boot dbx revocation, Virtio-Blk FUA writes, and NVRAM/disk persistence across warm reboots. Physical power-loss durability and proprietary OS installations without real media remain out of scope. See the [architecture overview](docs/architecture.md) and [test evidence](TEST_READY.md).

---

## Architecture

### The Exokernel (Ring 0)

The kernel is stripped to the absolute minimum. It handles only:

- **Physical Memory Allocation** — page frame management via Zig's explicit allocators
- **CPU Scheduling & Context Switching** — assembly-backed task management with TCBs
- **Hardware Virtualization (Intel VT-x)** — initializing and managing hypervisor VMX state
- **Local IPC** — asynchronous message-passing queues between processes

### User Space (Ring 3) Services

The target places drivers, complex device backends, networking, storage policy, orchestration, and user interfaces in isolated Ring-3 services communicating via DIPC. Existing guest-device handling still includes Ring-0-adjacent bring-up code. Current reserved service endpoints include:

| Daemon | Endpoint | Role & Responsibilities |
|--------|:--------:|-------------------------|
| **`netd`** | 1 | Physical Virtio-Net PCI driver, IPv6 NDP, embedded TCP stack, DIPC wire router |
| **`storaged`** | 4 | NVMe PCI controller and experimental block-I/O service |
| **`dashd`** | 5 | Telemetry aggregation and Varde shell command execution engine |
| **`containerd`** | 6 | Experimental OCI-oriented workflow and NVMe partition staging; full image unpack remains simulated |
| **`clusterd`** | 7 | Dynamic node discovery, presence multicast, remote MicroVM launch orchestration |
| **`inputd`** | 8 | PS/2 keyboard driver, keycode decoding, modifier tracking (Shift/Ctrl/Alt) |
| **`windowd`** | 9 | Display server & TUI window manager, framebuffer rendering, widget toolkit |
| **`configd`** | 10 | Node configuration daemon, registry synchronization across cluster nodes |

### Interactive TUI & The Varde Shell

Catenary OS includes an unprivileged Ring-3 display server and TUI manager (**`windowd`**) rendering directly to the Limine framebuffer. The operator interface is organized into distinct functional workspaces:

- **VM Manager & Cluster Telemetry**: Existing local VM-management and remote telemetry building blocks; a complete common cluster-management UI is planned.
- **MicroVM Lifecycle Forms**: Interactive controls for the existing MicroVM workflow; requested settings must not be interpreted as proof of full multi-vCPU or guest compatibility.
- **The Varde Shell**: Named after the Norwegian mountain trail cairns (*varder*), this interactive shell (`catenary> `) provides command history, scrollback logs, and cluster inspection tools (`ps`, `vmlist`, `cluster`, `net-stat`).
- **Brand Palette**: Styled strictly according to the [visual identity guidelines](docs/BRANDING.md) with Sea Gray (`#4A4E69`), Terracotta (`#E2725B`), Golden Yellow (`#FFC300`), and Highlight Cyan (`#5BC0EB`).

### Distributed IPC

Processes use page-backed messages addressed by node and endpoint. Local routing and experimental cross-node forwarding exist, but remote delivery, authorization, failure, and ownership remain explicit concerns. The current cluster-wide shared HMAC has a known replay gap and does not provide per-node identity or confidentiality.

### Virtual Networking — Local Dual-Stack vSwitch

The host and cluster control plane are IPv6-first. The local Ring-3 virtual switch (`netd`) enforces host-assigned vNIC MAC identities, anti-spoofing (`spoofed_mac`, `unauthorized_source_address`), and default-deny IPv4/IPv6 microsegmentation. The native Varde shell configures volatile host-side address bindings (`vnic-bind <vm-id> <ipv4-or-> <ipv6-or->`) and firewall rules (`vnic-allow <vm-id> <in|out> <tcp|udp|icmp> <peer-ip-or-*> [port]`, `vnic-clear <vm-id>`). Live guest-to-guest ARP, IPv4 UDP, and IPv6 ICMPv6 flows, default-deny drops, and rule revocation are verified in QEMU (`SMOKE_PROFILE=phase10`); guest DHCP/SLAAC bootstrap and an encrypted cross-node overlay remain future work. See the [virtual network plan](docs/VIRTUAL_NETWORK_PLAN.md).

### VM Hosting and Storage — Planned

Direct Type-1 execution is the primary path for both Linux MicroVMs and full VMs. The initial proposed full-VM acceptance targets are Ubuntu Server 26.04 LTS and Windows 11 Pro 26H2, with approved guest firmware and media. An optional support MicroVM using nested KVM is a separate later investigation, not a prerequisite. See the [virtualization plan](docs/VIRTUALIZATION_PLAN.md).

Standalone virtual disks and the experimental three-node **Span-Weave** distributed block-storage proposal are described in the [storage plan](docs/STORAGE_PLAN.md). Its safety target is two durable copies plus a metadata majority before acknowledging a write; the design is not implemented or independently proven.

---

## Technology Stack

| Component | Choice | Rationale |
|-----------|--------|-----------|
| Language | **Zig** (`x86_64-freestanding`) | Explicit allocators, no hidden control flow, `comptime` metaprogramming, seamless C-interop |
| Architecture | **x86_64** | Initial target; Intel VT-x for hardware virtualization |
| Bootloader | **Limine** | Skips legacy 16-bit BIOS; enters 64-bit Long Mode with a prepared memory map and framebuffer |
| Emulation | **QEMU** | `-serial stdio` for raw kernel serial output and hardware fault diagnosis |

---

## Development Roadmap

- [x] **Phase 1: Bare-Metal Foundation** — Bootloading, build system, and basic output.
- [x] **Phase 2: Core Abstractions** — CPU descriptors and physical memory management.
- [x] **Phase 3: Scheduling & IPC** — Task switching and local message passing.
- [x] **Phase 4: Hypervisor & MicroVMs** — Intel VT-x integration and booting isolated Linux guest kernels.
- [x] **Phase 5: Networking & IPC** — IPv6 networking, distributed IPC, and multi-node cluster orchestration basics.
- [x] **Phase 6: Storage Bring-Up** — Historical NVMe and Virtio-Blk paths; durable guest flush and persistent-volume guarantees remain open.
- [x] **Phase 7: Cluster Orchestration** — Dynamic workload placement, remote launching, user-space TCP/IPv6, and SMP scaling.
- [x] **Phase 8: User Interface & OS Interaction** — Modular Ring-3 TUI widget toolkit (`src/user/tui/`), dirty-rect window manager (`windowd`), interactive MicroVM lifecycle forms, Varde shell line editor with history/scrollback, and automated keyboard smoke testing (`SMOKE_PROFILE=ui-phase8`).
- [x] **Phase 9: Multi-MicroVM SMP & Live Guest Serial Console (QEMU scope)** — Per-instance 4-level EPT radix trees and dedicated VMCS, per-core VMXON/host stacks/TSS bases, thread core affinity, virtual 16550 UART TX/RX buffers, and live guest console switching (`SMOKE_PROFILE=phase9`).
- [x] **Phase 10: Local Reliability & Virtual Networking (QEMU scope)** — Checksummed write-ahead metadata journaling, per-VM NVMe disk extent isolation with guest FUA+flush verification, Ring-3 dual-stack virtual switch with anti-spoofing and default-deny firewall rules (`vnic-bind`, `vnic-allow`, `vnic-clear`), live guest-to-guest ARP/UDP4/ICMPv6 flows, and full VM stop/delete resource reclamation (`SMOKE_PROFILE=phase10`).
- [x] **Milestones 0–4 (Hardened Core, Host ACPI/APIC/ECAM, Authenticated Raft, Live 2/3-Node Clusters)** — Thread-bound syscall capabilities & Ring-3 W^X, default-deny VMX MSR bitmap & `XSETBV` validation, directional ChaCha20-Poly1305 overlay AEAD, host ACPI (`MADT`/`HPET`/`MCFG`/`DMAR`) + IOAPIC + per-AP LAPIC timers + `SYS_CLOCK_NS`/`SYS_MMAP`/`SYS_IRQ_*` + `FXSAVE`/`FXRSTOR`, HMAC-authenticated Raft §5.4.1 consensus, real NVMe sector-copy snapshots & AEAD sentinel audit, Intel `e1000` + `virtio-net` drivers, HTTP/AEAD management API, AArch64 build parity, and GitHub Actions CI. See [PROJECT.md](PROJECT.md) for current verification boundaries and open Tier-B/C work (full OVMF/Windows VMs, real OCI image unpack, hardware VT-d IOMMU, and L0 nested KVM).

See [docs/PHASE_8_ROADMAP.md](docs/PHASE_8_ROADMAP.md) for detailed Phase 8 architecture and milestones.  
See [docs/PHASE_7_ROADMAP.md](docs/PHASE_7_ROADMAP.md) for completed Phase 7 verification.

The checkboxes above are historical phase labels, not current production-readiness or full-subsystem guarantees. [PROJECT.md](PROJECT.md) preserves the Phase 9 milestones and defines the proposed follow-on phases for local reliability, full VMs, cluster networking/UI, distributed storage, and optional nested KVM.

---

## Building & Running

**Prerequisites:** Zig, QEMU with x86_64 support, `xorriso`, and the checked-in Limine bootloader files under `limine/`. Rebuilding the embedded guest initramfs also requires `cc`, `fakeroot`, `cpio`, and `gzip`.

```sh
# Build the kernel and all Ring-3 service ELFs
zig build

# Run interactive graphical OS in QEMU (launches graphical display window + serial output)
./run_qemu.sh

# Default automated smoke test (single-node SMP, services, and MicroVM milestones)
./test_qemu.sh

# Automated 2-node cluster orchestration test (multicast discovery & remote launch)
./test_qemu_cluster.sh

# Direct VMX/Linux validation
SMOKE_PROFILE=vmx-linux ./test_qemu.sh

# Integrated services-owned Linux MicroVM validation
SMOKE_PROFILE=vmx-linux-services ./test_qemu.sh

# Verify storage fails closed when NVMe is absent
SMOKE_PROFILE=no-nvme ./test_qemu.sh

# Verify corrupted partition metadata blocks allocation and writes
SMOKE_PROFILE=corrupt-metadata ./test_qemu.sh

# Verify a corrupted journal blocks metadata recovery and writes
SMOKE_PROFILE=corrupt-journal ./test_qemu.sh

# Verify write-ahead journal recovery and transaction completion
SMOKE_PROFILE=journal-recovery ./test_qemu.sh

# Verify idempotent recovery when the header was already written
SMOKE_PROFILE=journal-commit-recovery ./test_qemu.sh

# Automated Phase 8 UI, MicroVM form provisioning, and Varde shell verification
SMOKE_PROFILE=ui-phase8 ./test_qemu.sh

# Automated Phase 9 concurrent dual-MicroVM SMP and live guest serial console switching
SMOKE_PROFILE=phase9 ./test_qemu.sh

# Automated Phase 10 per-VM disk extents, FUA+flush, dual-stack vSwitch policy/traffic, and VM delete reclamation
SMOKE_PROFILE=phase10 ./test_qemu.sh
```

Additional build/run notes and bring-up options are documented in [docs/SETUP.md](docs/SETUP.md).

By default, the smoke test checks core boot and service milestones.
For VMX/Linux bring-up, use the named `SMOKE_PROFILE`s shown above, or override `ZIG_BUILD_ARGS`, `CORE_PATTERNS`, and `VMX_LINUX_PATTERNS` directly when you need a custom milestone set.
When Catenary runs as a QEMU guest, the VMX/Linux smoke test requires the outer environment to expose suitable VMX capabilities; consult the selected profile and its acceleration settings. This is distinct from the proposed KVM inside a Catenary-hosted support VM.

## Guest Assets

VMX/Linux validation expects a guest kernel image at `assets/guest/linux-bzImage`.

```sh
# Fetch a known-good Alpine bzImage
./dev/download_linux.sh

# Rebuild the embedded initramfs after guest init or rootfs changes
./dev/rebuild_guest_initramfs.sh
```

The embedded initramfs carries the current guest handoff path and a small OCI-style demo rootfs under `/mnt/container`.
Rebuild it after editing `guest_init.c` or `assets/guest/rootfs_init.c`.
See [assets/guest/README.md](assets/guest/README.md) for the guest-kernel and rootfs details.

---

## Design Philosophy

Catenary OS is built under these constraints:

1. **Independent platform implementation** — Author new Catenary components independently, without copying or adapting known hypervisor, network, storage, or orchestration implementations. Use published specifications and established algorithms, and do not invent cryptography.
2. **Exokernel and interface first** — Keep policy and complex backends in Ring 3, with explicit ownership, capabilities, and testable contracts.
3. **Evidence before claims** — Diagnose low-level faults from serial output and machine state; distinguish model tests, live integration, and physical-host validation.

---

## 🧠 About This Project: A Hobby OS Built with AI

Welcome to my hobby project! Catenary OS is an operating system built from scratch from the ground up, heavily utilizing AI assistants like GitHub Copilot. The primary goal is not just to build an OS for fun and learning, but also to stress-test an AI's capacity for logical reasoning, architectural design, and bare-metal coding when dealing with complex, novel constraints.

The freestanding Catenary core has no host libc or host-OS dependency. The existing Zig standard library, Limine, and development tools remain; guest operating systems, explicitly approved licensed firmware and drivers, and optional Linux/KVM in a support VM are documented exceptions. Other new third-party runtime implementations require explicit approval. See the [shared project rules](.agents/workflows/project-rules.md) for provenance and security requirements.

This repository is both a hobby OS and a record of AI-assisted systems programming; it does not assert worldwide novelty or production safety without independent review.

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE).

See [CONSTITUTION.md](CONSTITUTION.md) for the full architectural blueprint.  
See [CONTRIBUTING.md](CONTRIBUTING.md) to contribute.
