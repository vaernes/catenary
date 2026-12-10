<p align="center">
  <img src="assets/CatenaryOS.png" alt="Catenary OS Logo" width="320"/>
</p>

<h1 align="center">CATENARY OS</h1>

<p align="center">
  <em>A distributed microkernel & bare-metal Type-1 hypervisor, written in Zig.</em>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/language-Zig%200.17.1-F7A41D?style=flat-square" alt="Zig 0.17.1"/>
  <img src="https://img.shields.io/badge/arch-x86__64%20%7C%20aarch64%20(build)-36454F?style=flat-square" alt="x86_64 | aarch64"/>
  <img src="https://img.shields.io/badge/bootloader-Limine-CD7F32?style=flat-square" alt="Limine"/>
  <img src="https://img.shields.io/badge/status-experimental-orange?style=flat-square" alt="Experimental status"/>
</p>

---

## What is Catenary OS?

A **catenary** is the curve a cable forms under its own weight. **Catenary OS** is an experimental bare-metal operating system and Type-1 hypervisor built from scratch in freestanding Zig (`0.17.1`). It avoids a monolithic kernel and in-kernel POSIX compatibility, isolating device drivers, networking, storage, consensus, and the operator UI into Ring-3 services while running guest Linux MicroVMs directly on Intel VT-x/EPT.

> **Scope & Honesty Note:** Catenary OS is an experimental hobby/research OS validated in **QEMU with KVM/nested-VMX**. Physical-host acceptance, physical power-loss durability, full OVMF/Windows 11 installations, real OCI image unpacking, hardware VT-d IOMMU confinement, and L0 nested KVM remain future work. See [PROJECT.md](PROJECT.md) and [CONSTITUTION.md](CONSTITUTION.md) for full boundaries.

---

## Architecture

### Exokernel Core (Ring 0)

- **Host Platform & SMP:** Limine boot protocol, host ACPI table parser (`RSDP` → `XSDT`/`RSDT` → `MADT`, `HPET`, `MCFG`, `DMAR`/DRHD), real MADT APIC ID bring-up, host IOAPIC driver, PCIe ECAM config space (`MCFG`), PIT-calibrated TSC + per-AP 100 Hz LAPIC preemption timers (`0xEF`), and calibrated monotonic nanosecond time (`SYS_CLOCK_NS`).
- **Isolation & Memory:** IRQ-safe PMM, per-service PML4 address spaces with Ring-3 ELF W^X (`PF_W`/`PF_X` + `ENTRY_NX`), BSP + AP NXE/SMEP/SMAP/UMIP enforcement, per-thread `FXSAVE`/`FXRSTOR` preservation across cooperative and preemptive switches, thread-bound fail-closed syscall capabilities, per-service DMA/recv page ownership tracking, `SYS_MMAP`, dynamic MSI/IOAPIC IRQ broker (`SYS_IRQ_BIND`/`SYS_IRQ_WAIT`, vectors `0x40..0x4F`), and Ring-3 fault resource cleanup.
- **Type-1 Hypervisor (Intel VT-x / EPT):** Per-VM 4-level EPT radix trees, dedicated VMCS, default-deny MSR bitmap with VMCS guest MSR emulation, validated `XSETBV` (`#GP(0)`), trapped `CR0.CD`/`CR0.NW`, virtual 16550 UART console multiplexing, Virtio-Net (TOCTOU-safe TX descriptor snapshotting) & Virtio-Blk MMIO bridges, and direct Linux `bzImage` + initramfs boot.
- **Local IPC:** Page-backed Distributed IPC (DIPC) with constant-time tag verification.

### User-Space Services (Ring 3)

All 8 services are statically linked freestanding ELFs verified at boot against a build-time SHA-256 manifest (`tools/gen_service_manifest.zig`):

| Daemon | Endpoint | Responsibilities |
|--------|:--------:|------------------|
| **`netd`** | 1 | `virtio-net` & Intel `e1000` drivers, IPv6/NDP, IPv4/ARP, TCP stack, dual-stack default-deny vSwitch, directional ChaCha20-Poly1305 guest overlay & IPv6 `FragmentGuard` |
| **`storaged`** | 4 | NVMe PCIe driver (`CAP.DSTRD` doorbells, `CID` checks, `sfence`), per-VM LBA extents, FUA+flush, real sector-copy snapshots/restore, AEAD Span-Weave staging/repair/audit |
| **`dashd`** | 5 | Telemetry aggregation and command dispatch |
| **`containerd`** | 6 | Checksummed write-ahead partition metadata journal & NVMe recovery workflow (full OCI image unpack is future work) |
| **`clusterd`** | 7 | Mutual enrollment, HMAC-SHA256 authenticated Raft §5.4.1 consensus & RSM log replication, fencing epochs, Span-Weave coordination, HTTP/1.1 + ChaCha20-Poly1305 `/api/encrypted` management API (port 8080) |
| **`inputd`** | 8 | PS/2 keyboard decoding and modifier tracking |
| **`windowd`** | 9 | Framebuffer TUI compositor (`src/user/tui/`), live guest console switching, VM manager, Varde shell pane, cluster ops pane |
| **`configd`** | 10 | Node configuration daemon, host-assigned vNIC/firewall policy & per-VM disk extent lifecycle |

---

## Verified Capabilities (Milestones 0–4)

- **Hardened Core & CI:** 167/167 host unit tests (`zig build test-kernel`), `x86_64` + `aarch64` build parity, `-Dproduction=true` fail-closed guards, and GitHub Actions CI ([.github/workflows/ci.yml](.github/workflows/ci.yml)).
- **Single-Node QEMU/KVM:** SMP boot (`ACPI-MADT` + `IOAPIC`), concurrent Linux MicroVMs with live console switching (`phase9`), dual-stack default-deny vSwitch + anti-spoofing + per-VM NVMe extents + teardown (`phase10`), real NVMe disk snapshot/restore (`phase12`), IPv4 HTTP + encrypted `/api/encrypted` API (`phase28`), Intel `e1000` NIC (`phase31-e1000`), and zero-ISO OVMF UEFI NVMe boot (`phase31-nvme`).
- **Multi-Node Clusters:** Live 2-node cluster (`./test_qemu_cluster.sh`) and live 3-node failover cluster (`./test_qemu_cluster_3node.sh`) exercising mutual enrollment, HMAC-authenticated Raft elections & RSM commits, directional ChaCha20-Poly1305 overlay AEAD, leader-kill failover + stale-leader fencing + AEAD Span-Weave repair, and 1-of-3 minority self-fencing.

---

## Building & Running

### Prerequisites

- **Zig `0.17.1`** (matching `.zigversion`)
- **QEMU** (`qemu-system-x86_64`, KVM recommended for VMX profiles) and **`xorriso`**
- **Limine** binaries placed in `./limine/` (`limine`, `limine-bios.sys`, `limine-bios-cd.bin`, `limine-uefi-cd.bin`, `BOOTX64.EFI`)
- Optional Linux guest kernel at `assets/guest/linux-bzImage` (`./dev/download_linux.sh`)

### Build & Unit Tests

```sh
# Build x86_64 kernel and all 8 Ring-3 service ELFs
zig build --summary all

# Run all 167 kernel, VMM, ACPI/IOAPIC, and protocol unit tests
zig build test-kernel --summary all

# Verify AArch64 cross-architecture build parity
zig build -Dtarget=aarch64-freestanding-none --summary all

# Production hardened build (requires explicit non-default cluster secret)
zig build -Dproduction=true -Dcluster_secret=<your-secret> --summary all
```

### Interactive & Automated QEMU Runs

```sh
# Launch interactive graphical OS in QEMU (HTTP API forwarded on http://127.0.0.1:18080)
./run_qemu.sh

# Single-node SMP + services + NVMe FUA/journal smoke test
SMP=4 ./test_qemu.sh

# Live Linux MicroVM + Ring-3 services
SMOKE_PROFILE=vmx-linux-services ./test_qemu.sh

# Dual-MicroVM SMP, vSwitch firewall/anti-spoofing, per-VM NVMe extents & teardown
SMOKE_PROFILE=phase10 ./test_qemu.sh

# Real NVMe per-VM disk snapshot & restore
SMOKE_PROFILE=phase12 ./test_qemu.sh

# Host-accessible IPv4 HTTP & ChaCha20-Poly1305 /api/encrypted API (virtio-net / e1000)
SMOKE_PROFILE=phase28 ./test_qemu.sh
SMOKE_PROFILE=phase31-e1000 ./test_qemu.sh

# Live 2-node cluster (enrollment, Raft, Span-Weave, AEAD overlay, HTTP API)
./test_qemu_cluster.sh

# Live 3-node failover cluster (leader kill, fencing, AEAD repair, minority self-fence)
./test_qemu_cluster_3node.sh
```

---

## Documentation

- [CONSTITUTION.md](CONSTITUTION.md) — Architectural principles and independence policy
- [PROJECT.md](PROJECT.md) — Milestone status, verified scope, and interface contracts
- [CONTRIBUTING.md](CONTRIBUTING.md) — Contribution guidelines
- [docs/architecture.md](docs/architecture.md) — Exokernel and Ring-3 service boundaries
- [docs/SETUP.md](docs/SETUP.md) — Environment and guest asset setup
- [docs/DIPC_OWNERSHIP.md](docs/DIPC_OWNERSHIP.md) — DIPC page ownership and planned grant contracts
- [docs/VIRTUALIZATION_PLAN.md](docs/VIRTUALIZATION_PLAN.md) — Target direct MicroVM, UEFI Full-VM, and optional nested KVM design
- [docs/VIRTUAL_NETWORK_PLAN.md](docs/VIRTUAL_NETWORK_PLAN.md) — Virtual switching, microsegmentation, and overlay design
- [docs/STORAGE_PLAN.md](docs/STORAGE_PLAN.md) — Standalone CoW volumes and Span-Weave distributed storage design
- [docs/CLUSTER_ORCHESTRATION.md](docs/CLUSTER_ORCHESTRATION.md) — Enrollment, consensus, fencing, and management API design

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
