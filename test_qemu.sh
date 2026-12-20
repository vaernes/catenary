#!/bin/bash
set -euo pipefail

if ! command -v zig >/dev/null 2>&1; then
    for version in 0.17.1 0.17.0; do
        zig_dir="${HOME}/.config/Code/User/globalStorage/ziglang.vscode-zig/zig/x86_64-linux-${version}"
        if [ -x "${zig_dir}/zig" ]; then
            export PATH="${zig_dir}:$PATH"
            break
        fi
    done
fi

# Catenary OS smoke test; the selected profile defines the required milestones.

DEFAULT_TIMEOUT_SECS=120
REQUIRE_KVM=${REQUIRE_KVM:-1}
SMOKE_PROFILE=${SMOKE_PROFILE:-default}
NVME_DISK_IMAGE=${NVME_DISK_IMAGE:-}
NVME_DISK_TEMP=0
CORRUPT_METADATA=0
CORRUPT_JOURNAL=0
JOURNAL_RECOVERY=0
JOURNAL_HEADER_PRESENT=0
USE_UEFI=0
BOOT_FROM_NVME=0
OVMF_VARS_TMP=""
QEMU_UEFI_ARGS=()

DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false"
DEFAULT_CORE_PATTERNS=""
DEFAULT_VMX_EPT_PATTERNS=""
DEFAULT_VMX_LINUX_PATTERNS=""
NVME_DEVICE_ARGS=()
QEMU_NETDEV_ARGS="-netdev user,id=net0"
QEMU_NET_DEVICE_ARGS="-device virtio-net-pci,netdev=net0,romfile="

case "${SMOKE_PROFILE}" in
    default)
        if [ "${SMP:-2}" -eq 1 ]; then
            DEFAULT_CORE_PATTERNS="booting...;selftest: PASS paging.canonical;Timer initialized.;netd: published kernel node address;netd: NIC ready, entering DIPC/NIC event loop;dashd: starting;containerd: starting;containerd: partition metadata scan complete;storaged: FUA write+flush completed;containerd: smoke block WRITE SUCCESS!;containerd: partition header verified after flush;inputd: registered at endpoint 8;windowd: registered at endpoint 9;clusterd: requesting local MicroVM launch;configd: MicroVM created via DIPC"
        else
            DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;netd: published kernel node address;netd: NIC ready, entering DIPC/NIC event loop;dashd: starting;containerd: starting;containerd: partition metadata scan complete;storaged: FUA write+flush completed;containerd: smoke block WRITE SUCCESS!;containerd: partition header verified after flush;inputd: registered at endpoint 8;windowd: registered at endpoint 9;clusterd: requesting local MicroVM launch;configd: MicroVM created via DIPC"
        fi
        ;;
    vmx-linux)
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true -Dservices_active=false"
        DEFAULT_CORE_PATTERNS="booting...;selftest: done;Timer initialized."
        DEFAULT_VMX_LINUX_PATTERNS="Linux version;Catenary OS Guest Init: SUCCESS"
        ;;
    vmx-linux-services)
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;selftest: PASS paging.canonical;Timer initialized.;netd: published kernel node address;netd: NIC ready, entering DIPC/NIC event loop;dashd: starting;containerd: starting;containerd: partition metadata scan complete;storaged: FUA write+flush completed;containerd: smoke block WRITE SUCCESS!;containerd: partition header verified after flush;inputd: registered at endpoint 8;windowd: registered at endpoint 9;clusterd: requesting local MicroVM launch"
        DEFAULT_VMX_LINUX_PATTERNS="kernel_control: staged MicroVM launched via DIPC;VMX: entering guest via vmlaunch;Linux version;Catenary OS Guest Init: SUCCESS;guest_rootfs: init started"
        ;;
    ui-phase8)
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false"
        DEFAULT_CORE_PATTERNS="booting...;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;windowd: input event received;[UI] MicroVM provisioned: alpine-node-01;configd: host-assigned vNIC attached (default-deny);configd: vNIC detached;varde_shell: executed 'ps';varde_shell: executed 'vmlist';varde_shell: executed 'cluster';varde_shell: executed 'net-stat';varde_shell: executed 'storage-stat'"
        ;;
    vnic-bind)
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false"
        DEFAULT_CORE_PATTERNS="booting...;inputd: registered at endpoint 8;windowd: registered at endpoint 9;[UI] MicroVM provisioned: alpine-node-01;configd: host-assigned vNIC attached (default-deny);[UI] vNIC binding rejected;configd: vNIC address bindings updated (default-deny);[UI] vNIC bindings updated (default-deny);[UI] vNIC rule added;[UI] vNIC rule rejected;[UI] vNIC rules cleared (default-deny);configd: vNIC firewall rule applied (default-deny);netd: vswitch rule updated;configd: vNIC detached"
        ;;
    phase9)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;[UI] MicroVM provisioned: alpine-node-01;[UI] Switched console to MicroVM #2"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1;VMX: initialized EPT root for VM 2"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0;VMX: launching VM 2 on core 1;[vm1] Catenary OS Guest Init: SUCCESS;[vm1] guest_rootfs: init started;[vm1] guest_rootfs: shell ready;[vm2] Catenary OS Guest Init: SUCCESS;[vm2] guest_rootfs: init started;[vm2] guest_rootfs: shell ready;[UI] Switched console to MicroVM #1;[vm1] help env os-release exit;[UI] Switched console to MicroVM #2;[vm2] help env os-release exit"
        ;;
    phase10)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;[UI] MicroVM provisioned: alpine-node-01;configd: per-VM disk attached;storaged: per-VM disk attached;configd: host-assigned vNIC attached (default-deny);configd: vNIC address bindings updated (default-deny);[UI] vNIC bindings updated (default-deny);netd: vswitch drop vm1 egress_denied total=1;netd: vswitch drop vm1 spoofed_mac total=1;netd: vswitch drop vm1 unauthorized_source_address total=1;[UI] vNIC rule added;configd: vNIC firewall rule applied (default-deny);netd: vswitch rule updated;netd: vswitch forward vm1 -> vm2 len=58;netd: vswitch forward vm1 -> vm2 len=79;[UI] vNIC rules cleared (default-deny);netd: vswitch drop vm1 egress_denied total=2;configd: per-VM disk detached;storaged: per-VM disk detached;configd: vNIC detached;varde_shell: MicroVM deleted"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1;VMX: initialized EPT root for VM 2"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0;VMX: launching VM 2 on core 1;[vm1] Catenary OS Guest Init: SUCCESS;[vm1] guest_rootfs: shell ready;[vm2] Catenary OS Guest Init: SUCCESS;[vm2] guest_rootfs: shell ready;[vm2] guest_blk: out-of-bounds sector rejected;[vm2] guest_blk: extent isolated;[vm2] guest_blk: FUA write+flush+readback OK tag=CATENARY-VM2-DISK;[vm1] guest_blk: out-of-bounds sector rejected;[vm1] guest_blk: extent isolated;[vm1] guest_blk: FUA write+flush+readback OK tag=CATENARY-VM1-DISK;[vm1] guest_net: ready mac=02:ca:00:00:00:01 vmid=1;[vm2] guest_net: ready mac=02:ca:00:00:00:02 vmid=2;[vm1] guest_net: spoof probes sent;[vm2] guest_net: rx arp from 10.77.0.1;[vm2] guest_net: rx udp4 payload=CATENARY-UDP4-OK;[vm2] guest_net: rx icmp6 payload=CATENARY-ICMP6-OK;[vm2] guest_net: rx total=0"
        ;;
    phase11)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;varde_shell: vm-create-full rejected profile=win11-26h2 reason=missing-installer-media;varde_shell: vm-create-full rejected profile=uefi-revoked reason=secure-boot-dbx-revoked;varde_shell: vm-create-full admitted profile=uefi-test;VMX: staged UEFI Full-VM for VM 2 warm_reboot=0;uefi_vm: ACPI RSDP+XSDT+FACP+APIC+MCFG+TPM2 verified;uefi_vm: PCI bus enumerated devs=4 (host,gop,net,blk);uefi_vm: GOP framebuffer 1024x768x32 active;uefi_vm: TPM 2.0 startup+selftest+PCR0+seal+unseal OK;uefi_vm: TPM 2.0 PCR mismatch unseal rejected;uefi_vm: EFI vars persisted boot_count=1;uefi_vm: ready;uefi_vm: disk FUA write+flush OK tag=CATENARY-UEFI-PERSIST;varde_shell: vm-reboot requested;VMX: staged UEFI Full-VM for VM 2 warm_reboot=1;VMX: warm reboot completed for VM 2;uefi_vm: EFI vars recovered boot_count=2;uefi_vm: disk readback after reboot OK tag=CATENARY-UEFI-PERSIST"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1;VMX: initialized EPT root for VM 2"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0;VMX: launching VM 2 on core 1"
        ;;
    phase12)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;varde_shell: vm-create-full admitted profile=uefi-test;VMX: staged UEFI Full-VM for VM 2 warm_reboot=0;uefi_vm: ready;uefi_vm: disk FUA write+flush OK tag=CATENARY-UEFI-PERSIST;varde_shell: vm-snapshot unavailable;varde_shell: vm-restore unavailable;uefi_vm: disk readback after reboot OK tag=CATENARY-UEFI-PERSIST"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1;VMX: initialized EPT root for VM 2"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0;VMX: launching VM 2 on core 1"
        ;;
    phase13)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;varde_shell: vm-create-full admitted profile=uefi-test;VMX: staged UEFI Full-VM for VM 2 warm_reboot=0;uefi_vm: ready;varde_shell: nested VMX L0 state machine validated"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1;VMX: initialized EPT root for VM 2"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0;VMX: launching VM 2 on core 1"
        ;;
    phase14)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;varde_shell: vm-create-full admitted profile=uefi-test;VMX: staged UEFI Full-VM for VM 2 warm_reboot=0;uefi_vm: ready;varde_shell: buffer grant capability validated"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1;VMX: initialized EPT root for VM 2"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0;VMX: launching VM 2 on core 1"
        ;;
    phase15)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;varde_shell: cluster authentication & fencing validated"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0"
        ;;
    phase16)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;varde_shell: cluster consensus & quorum validated"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0"
        ;;
    phase17)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;varde_shell: cluster RSM & idempotency validated;varde_shell: cluster failover & fencing validated;varde_shell: cluster management API & RBAC validated"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0"
        ;;
    phase18)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;varde_shell: Span-Weave quorum & 2-copy durability validated;varde_shell: Span-Weave tension repair & fairness validated;varde_shell: Span-Weave corruption quarantine & joint membership validated"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0"
        ;;
    phase19)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;varde_shell: overlay AEAD, replay, flow & convergence validated;varde_shell: Span-Weave at-rest AEAD, key rotation & backup restore validated"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0"
        ;;
    phase22)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=false"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;[UI] Cluster pane opened;[UI] Cluster mgmt status=forbidden;[UI] Cluster role=cluster_admin;clusterd: cluster genesis initialized via ManagementPlane;[UI] Cluster mgmt status=ok;clusterd: cluster key rotated via ManagementPlane;netd: overlay_rekey epoch rotated"
        DEFAULT_VMX_EPT_PATTERNS=""
        DEFAULT_VMX_LINUX_PATTERNS=""
        ;;
    phase24)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=false"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;clusterd: no prior NVMe cluster journal; starting fresh;clusterd: cluster genesis initialized via ManagementPlane;clusterd: cluster key rotated via ManagementPlane;clusterd: durable NVMe cluster checkpoint flushed"
        DEFAULT_VMX_EPT_PATTERNS=""
        DEFAULT_VMX_LINUX_PATTERNS=""
        ;;
    phase28)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=150
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=false -Dcluster_secret=catenary-prod-acceptance-key-2026"
        QEMU_NETDEV_ARGS="-netdev user,id=net0,hostfwd=tcp:127.0.0.1:18080-10.0.2.15:8080"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;clusterd: HTTP management API listening on TCP 8080;clusterd: HTTP management request served;clusterd: cluster genesis initialized via ManagementPlane;clusterd: encrypted HTTP management request verified;clusterd: encrypted HTTP management replay/auth rejected"
        DEFAULT_VMX_EPT_PATTERNS=""
        DEFAULT_VMX_LINUX_PATTERNS=""
        ;;
    phase29)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        USE_UEFI=1
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true -Dproduction=true -Dcluster_secret=catenary-prod-acceptance-key-2026"
        DEFAULT_CORE_PATTERNS="booting...;SECURE BOOT: Integrity verified. Kernel trusted.;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;clusterd: requesting local MicroVM launch"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0;Linux version;Catenary OS Guest Init: SUCCESS"
        ;;
    phase30)
        if [ "${SMP:-4}" -lt 4 ]; then
            SMP=4
        fi
        DEFAULT_TIMEOUT_SECS=180
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;inputd: registered at endpoint 8;windowd: registered at endpoint 9;varde_shell: vm-create-full admitted profile=uefi-smp2;VMX: staged UEFI Full-VM for VM 2 warm_reboot=0;VMX: LAPIC SIPI waking AP vCPU;VMX: AP vCPU halted cleanly;uefi_vm: SMP 2-vCPU verified via LAPIC SIPI (vcpu1_apic_id=1);uefi_vm: ready"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1;VMX: initialized EPT root for VM 2"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0"
        ;;
    phase31-e1000)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_TIMEOUT_SECS=150
        DEFAULT_ZIG_BUILD_ARGS="-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=false -Dcluster_secret=catenary-prod-acceptance-key-2026"
        QEMU_NETDEV_ARGS="-netdev user,id=net0,hostfwd=tcp:127.0.0.1:18080-10.0.2.15:8080"
        QEMU_NET_DEVICE_ARGS="-device e1000,netdev=net0,romfile="
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;netd: Intel e1000 NIC ready;clusterd: HTTP management API listening on TCP 8080;clusterd: HTTP management request served;clusterd: cluster genesis initialized via ManagementPlane;clusterd: encrypted HTTP management request verified;clusterd: encrypted HTTP management replay/auth rejected"
        DEFAULT_VMX_EPT_PATTERNS=""
        DEFAULT_VMX_LINUX_PATTERNS=""
        ;;
    phase31-nvme)
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        USE_UEFI=1
        BOOT_FROM_NVME=1
        DEFAULT_TIMEOUT_SECS=150
        DEFAULT_ZIG_BUILD_ARGS="-Dproduction=true -Dcluster_secret=catenary-prod-acceptance-key-2026 -Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=true"
        DEFAULT_CORE_PATTERNS="booting...;SECURE BOOT: Integrity verified. Kernel trusted.;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;containerd: smoke block WRITE SUCCESS!;inputd: registered at endpoint 8;windowd: registered at endpoint 9;clusterd: requesting local MicroVM launch"
        DEFAULT_VMX_EPT_PATTERNS="VMX: initialized EPT root for VM 1"
        DEFAULT_VMX_LINUX_PATTERNS="VMX: launching VM 1 on core 0;Linux version;Catenary OS Guest Init: SUCCESS"
        ;;
    no-nvme)
        NVME_DEVICE_ARGS=()
        DEFAULT_CORE_PATTERNS="booting...;selftest: PASS paging.canonical;Timer initialized.;storaged: no NVMe found; block requests will fail;containerd: block I/O FAILED"
        ;;
    corrupt-metadata)
        CORRUPT_METADATA=1
        DEFAULT_CORE_PATTERNS="booting...;containerd: invalid partition metadata; refusing slot reuse"
        ;;
    corrupt-journal)
        CORRUPT_JOURNAL=1
        DEFAULT_CORE_PATTERNS="booting...;containerd: invalid partition journal; refusing metadata recovery"
        ;;
    journal-recovery)
        JOURNAL_RECOVERY=1
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;netd: published kernel node address;netd: NIC ready, entering DIPC/NIC event loop;dashd: starting;containerd: starting;containerd: journal recovery replayed slot 0;containerd: journal recovery complete;containerd: partition metadata scan complete;storaged: FUA write+flush completed;containerd: smoke block WRITE SUCCESS!;containerd: partition header verified after flush;containerd: partition journal cleared;inputd: registered at endpoint 8;windowd: registered at endpoint 9"
        ;;
    journal-commit-recovery)
        JOURNAL_RECOVERY=1
        JOURNAL_HEADER_PRESENT=1
        if [ "${SMP:-2}" -lt 2 ]; then
            SMP=2
        fi
        DEFAULT_CORE_PATTERNS="booting...;smp: AP core;selftest: PASS paging.canonical;Timer initialized.;netd: published kernel node address;netd: NIC ready, entering DIPC/NIC event loop;dashd: starting;containerd: starting;containerd: journal recovery replayed slot 0;containerd: journal recovery complete;containerd: recovered partition metadata;containerd: partition metadata scan complete;storaged: FUA write+flush completed;containerd: smoke block WRITE SUCCESS!;containerd: partition header verified after flush;containerd: partition journal cleared;inputd: registered at endpoint 8;windowd: registered at endpoint 9"
        ;;
    *)
        echo "[!] Unknown SMOKE_PROFILE: ${SMOKE_PROFILE}" >&2
        echo "[!] Expected one of: default, vmx-linux, vmx-linux-services, ui-phase8, vnic-bind, phase9, phase10, phase11, phase12, phase13, phase14, phase15, phase16, phase17, no-nvme, corrupt-metadata, corrupt-journal, journal-recovery, journal-commit-recovery" >&2
        exit 2
        ;;
esac

if [ "${SMOKE_PROFILE}" != "no-nvme" ]; then
    if [ -z "${NVME_DISK_IMAGE}" ]; then
        NVME_DISK_IMAGE=$(mktemp /tmp/catenary-qemu-disk.XXXXXX)
        NVME_DISK_TEMP=1
    fi
    NVME_DEVICE_ARGS=(-device nvme,serial=deadbeef,drive=nvm -drive "file=${NVME_DISK_IMAGE},format=raw,if=none,id=nvm")
fi

cleanup_temporary_disk() {
    if [ "${NVME_DISK_TEMP}" -eq 1 ]; then
        rm -f "${NVME_DISK_IMAGE}"
    fi
    if [ -n "${OVMF_VARS_TMP}" ]; then
        rm -f "${OVMF_VARS_TMP}"
    fi
}
trap cleanup_temporary_disk EXIT

TIMEOUT_SECS=${TIMEOUT_SECS:-${DEFAULT_TIMEOUT_SECS}}
ZIG_BUILD_ARGS=${ZIG_BUILD_ARGS:-${DEFAULT_ZIG_BUILD_ARGS}}
CORE_PATTERNS=${CORE_PATTERNS:-${DEFAULT_CORE_PATTERNS}}
VMX_EPT_PATTERNS=${VMX_EPT_PATTERNS:-${DEFAULT_VMX_EPT_PATTERNS}}
VMX_LINUX_PATTERNS=${VMX_LINUX_PATTERNS:-${DEFAULT_VMX_LINUX_PATTERNS}}
if [ "${JOURNAL_HEADER_PRESENT}" -eq 1 ]; then
    CORE_PATTERNS="${CORE_PATTERNS};containerd: recovered partition metadata"
fi

pattern_seen() {
    grep -Fq -- "$1" qemu_serial.log
}

echo "[+] Building Catenary OS..."
zig build ${ZIG_BUILD_ARGS}

QEMU_BOOT_ARGS=(-cdrom catenary.iso -boot d)
if [ "${BOOT_FROM_NVME}" -eq 1 ]; then
    echo "[+] Installing Catenary OS onto GPT/FAT32 NVMe image (${NVME_DISK_IMAGE})..."
    ./tools/install_nvme_disk.sh "${NVME_DISK_IMAGE}"
    QEMU_BOOT_ARGS=()
else
    echo "[+] Preparing ISO..."
    mkdir -p iso_root/boot
    mkdir -p iso_root/modules
    mkdir -p iso_root/EFI/BOOT
    cp zig-out/bin/kernel.elf iso_root/boot/
    cp zig-out/bin/netd iso_root/modules/netd.elf
    cp zig-out/bin/storaged iso_root/modules/storaged.elf
    cp zig-out/bin/dashd iso_root/modules/dashd.elf
    cp zig-out/bin/containerd iso_root/modules/containerd.elf
    cp zig-out/bin/clusterd iso_root/modules/clusterd.elf
    cp zig-out/bin/inputd iso_root/modules/inputd.elf
    cp zig-out/bin/windowd iso_root/modules/windowd.elf
    cp zig-out/bin/configd iso_root/modules/configd.elf
    KERNEL_SHA256=$(sha256sum zig-out/bin/kernel.elf | awk '{print $1}')
    sed "/kernel_path:/a\\    cmdline: golden_hash=${KERNEL_SHA256}" limine.conf > iso_root/limine.conf
    cp limine/limine-bios.sys limine/limine-bios-cd.bin limine/limine-uefi-cd.bin iso_root/
    cp limine/BOOTX64.EFI iso_root/EFI/BOOT/BOOTX64.EFI

    xorriso -as mkisofs -b limine-bios-cd.bin \
        -no-emul-boot -boot-load-size 4 -boot-info-table \
        --efi-boot limine-uefi-cd.bin \
        -efi-boot-part --efi-boot-image --protective-msdos-label \
        iso_root -o catenary.iso

    ./limine/limine bios-install catenary.iso
fi

rm -f qemu_serial.log qemu.pid /tmp/catenary_qemu_mon.sock

ACCEL="tcg"
CPU="max,vmx=on"
if [ -e /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    ACCEL="kvm"
    CPU="host,vmx=on"
elif [ "${REQUIRE_KVM}" -eq 1 ]; then
    echo "[!] /dev/kvm is unavailable; nested-VMX smoke test cannot run."
    echo "[!] To override (best-effort TCG), run: REQUIRE_KVM=0 ./test_qemu.sh"
    exit 2
fi

if [ "${SMOKE_PROFILE}" != "no-nvme" ] &&
    { [ ! -f "${NVME_DISK_IMAGE}" ] || [ ! -s "${NVME_DISK_IMAGE}" ]; }; then
    dd if=/dev/zero of="${NVME_DISK_IMAGE}" bs=1M count=64 status=none
fi
if [ "${CORRUPT_METADATA}" -eq 1 ]; then
    printf '\231' | dd of="${NVME_DISK_IMAGE}" bs=1 seek=$((8192 * 512)) conv=notrunc status=none
fi
if [ "${CORRUPT_JOURNAL}" -eq 1 ]; then
    printf '\231' | dd of="${NVME_DISK_IMAGE}" bs=1 seek=$((8191 * 512)) conv=notrunc status=none
fi
if [ "${JOURNAL_RECOVERY}" -eq 1 ]; then
    python3 - "${NVME_DISK_IMAGE}" "${JOURNAL_HEADER_PRESENT}" <<'PY'
import struct
import sys
import zlib

def checksum(data):
    return zlib.crc32(data) & 0xFFFFFFFF

header = bytearray(64)
struct.pack_into("<QIIQQI", header, 0,
                 0x32524150524E524E, 0, 2, 8192, 2048, 0)
header[36:42] = b"rootfs"
struct.pack_into("<I", header, 32, checksum(header))

record = bytearray(96)
struct.pack_into("<QIIQ", record, 0,
                 0x314C4E4A524E524E, 1, 0, 1)
record[24:88] = header
struct.pack_into("<I", record, 88, checksum(record))

with open(sys.argv[1], "r+b") as disk:
    disk.seek(8191 * 512)
    disk.write(record + bytes(512 - len(record)))
    if sys.argv[2] == "1":
        disk.seek(8192 * 512)
        disk.write(header + bytes(512 - len(header)))
PY
fi

if [ "${USE_UEFI}" -eq 1 ]; then
    OVMF_CODE="/usr/share/OVMF/OVMF_CODE_4M.fd"
    OVMF_VARS="/usr/share/OVMF/OVMF_VARS_4M.fd"
    if [ ! -f "${OVMF_CODE}" ] || [ ! -f "${OVMF_VARS}" ]; then
        echo "[!] OVMF firmware not found under /usr/share/OVMF"
        exit 2
    fi
    OVMF_VARS_TMP=$(mktemp /tmp/catenary-ovmf-vars.XXXXXX)
    cp "${OVMF_VARS}" "${OVMF_VARS_TMP}"
    QEMU_UEFI_ARGS=(
        -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE}"
        -drive "if=pflash,format=raw,file=${OVMF_VARS_TMP}"
    )
    echo "[+] Starting QEMU under OVMF UEFI (accel=${ACCEL}, timeout=${TIMEOUT_SECS}s)..."
else
    echo "[+] Starting QEMU (accel=${ACCEL}, timeout=${TIMEOUT_SECS}s)..."
fi
# GTK_PATH= is required to prevent snap-related crashes in some environments
GTK_PATH= qemu-system-x86_64 \
    -M q35 -m 1G \
    -cpu "${CPU}" -accel "${ACCEL}" \
    -smp "${SMP:-2}" \
    "${QEMU_UEFI_ARGS[@]}" \
    "${QEMU_BOOT_ARGS[@]}" \
    -chardev file,id=s0,path=qemu_serial.log \
    -serial chardev:s0 \
    -monitor unix:/tmp/catenary_qemu_mon.sock,server,nowait \
    -display none \
    -pidfile qemu.pid \
    -no-reboot \
    -daemonize \
    ${QEMU_NETDEV_ARGS} ${QEMU_NET_DEVICE_ARGS} \
    "${NVME_DEVICE_ARGS[@]}"

cleanup() {
    if [ -f qemu.pid ]; then
        kill "$(cat qemu.pid)" >/dev/null 2>&1 || true
    fi
    rm -f /tmp/catenary_qemu_mon.sock
    cleanup_temporary_disk
}
trap cleanup EXIT

ui_keys_injected=0
inject_ui_phase8_keys() {
    python3 -c '
import socket, sys, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)
def send_keys(keys, delay=0.12):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

# 1. Step through MicroVM Provisioning Form fields (name -> vcpus -> memory -> kernel -> rootfs -> create_btn) and trigger CREATE & LAUNCH
send_keys(["ret", "ret", "ret", "ret", "ret", "ret"], 0.15)
time.sleep(0.3)

# 2. Switch to Varde Shell pane (F4) and execute Phase 8 shell commands
send_keys(["f4"], 0.2)
for cmd in ["ps", "vmlist", "cluster", "net-stat", "storage-stat"]:
    keys = ["minus" if ch == "-" else ch for ch in cmd] + ["ret"]
    send_keys(keys, 0.08)
    time.sleep(0.2)

if sys.argv[1] == "vnic-bind":
    def send_command(command):
        special = {" ": "spc", "-": "minus", ".": "dot", ":": "shift-semicolon"}
        send_keys([special.get(ch, ch) for ch in command] + ["ret"], 0.08)

    def wait_for(marker, count=1):
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            with open("qemu_serial.log", "r", errors="replace") as log:
                if log.read().count(marker) >= count:
                    return
            time.sleep(0.25)
        raise SystemExit("Missing vNIC milestone: " + marker)

    wait_for("configd: host-assigned vNIC attached (default-deny)")
    send_command("vnic-bind 2 224.0.0.1 -")
    wait_for("[UI] vNIC binding rejected")
    send_command("vnic-bind 2 10.77.0.2 fd00::2")
    wait_for("[UI] vNIC bindings updated (default-deny)")
    # Operator firewall controls: add rules, reject a duplicate, then clear (default-deny).
    send_command("vnic-allow 2 out udp 10.77.0.1 5001")
    wait_for("[UI] vNIC rule added")
    send_command("vnic-allow 2 out udp 10.77.0.1 5001")
    wait_for("[UI] vNIC rule rejected")
    send_command("vnic-allow 2 in icmp fd00::2")
    wait_for("[UI] vNIC rule added", 2)
    send_command("vnic-clear 2")
    wait_for("[UI] vNIC rules cleared (default-deny)")

# The cluster service creates VM 1 in the background; the UI-created running
# VM is therefore VM 2. Stop it and require configd to detach its vNIC.
send_keys(["v", "m", "minus", "s", "t", "o", "p", "spc", "2", "ret"], 0.1)
deadline = time.monotonic() + 20
while time.monotonic() < deadline:
    with open("qemu_serial.log", "r", errors="replace") as log:
        if "configd: vNIC detached" in log.read():
            break
    time.sleep(0.25)
else:
    raise SystemExit("Stopped VM vNIC was not detached")
s.close()
' "${SMOKE_PROFILE}"
}

inject_ui_phase9_keys() {
    python3 -c '
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)
def send_keys(keys, delay=0.12):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

# 1. Advance to memory, select 128 MB for the Linux guest, then create and launch MicroVM 2
send_keys(["ret", "ret"], 0.15)
send_keys(["right", "right"], 0.15)
send_keys(["ret", "ret", "ret", "ret"], 0.15)
time.sleep(0.4)

# 2. Switch to MicroVM 2 and wait until both guest shells can accept input
send_keys(["f6"], 0.2)
send_keys(["f8"], 0.2)

deadline = time.monotonic() + 60
while time.monotonic() < deadline:
    with open("qemu_serial.log", "r", errors="replace") as log:
        output = log.read()
        if "[vm1] guest_rootfs: shell ready" in output and "[vm2] guest_rootfs: shell ready" in output:
            break
    time.sleep(0.25)
else:
    raise SystemExit("Both guest shells did not become ready")

# 3. Exercise input/output on VM 2, switch back to VM 1, and exercise it there too
send_keys(["h", "e", "l", "p", "ret"], 0.1)
deadline = time.monotonic() + 20
while time.monotonic() < deadline:
    with open("qemu_serial.log", "r", errors="replace") as log:
        if "[vm2] help env os-release exit" in log.read():
            break
    time.sleep(0.25)
else:
    raise SystemExit("MicroVM 2 did not answer help")

send_keys(["f7"], 0.2)
send_keys(["h", "e", "l", "p", "ret"], 0.1)
s.close()
'
}

inject_ui_phase10_keys() {
    python3 -c '
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)

def send_keys(keys, delay=0.10):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

def send_command(command, delay=0.07):
    special = {" ": "spc", "-": "minus", ".": "dot", ":": "shift-semicolon"}
    send_keys([special.get(ch, ch) for ch in command] + ["ret"], delay)

def wait_for(marker, count=1, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with open("qemu_serial.log", "r", errors="replace") as log:
            if log.read().count(marker) >= count:
                return
        time.sleep(0.25)
    raise SystemExit(f"Missing Phase 10 milestone ({count}x): {marker}")

# 1. Advance to memory, select 128 MB for the Linux guest, then create and launch MicroVM 2
send_keys(["ret", "ret"], 0.15)
send_keys(["right", "right"], 0.15)
send_keys(["ret", "ret", "ret", "ret"], 0.15)
time.sleep(0.4)

# 2. Switch to Guest Console (F6), select MicroVM 2 (F8), and wait until both guest shells and device attachments are ready
send_keys(["f6"], 0.2)
send_keys(["f8"], 0.2)
wait_for("[vm1] guest_rootfs: shell ready", 1, 60)
wait_for("[vm2] guest_rootfs: shell ready", 1, 60)
wait_for("storaged: per-VM disk attached", 2, 30)
wait_for("configd: host-assigned vNIC attached (default-deny)", 2, 30)

# 3. Exercise per-VM disk extent isolation, out-of-bounds rejection, and FUA write+flush+readback
send_command("blk-test")
wait_for("[vm2] guest_blk: FUA write+flush+readback OK tag=CATENARY-VM2-DISK")

send_keys(["f7"], 0.2)
wait_for("[UI] Switched console to MicroVM #1")
send_command("blk-test")
wait_for("[vm1] guest_blk: FUA write+flush+readback OK tag=CATENARY-VM1-DISK")

# 4. Initialize virtio-net on both guests
send_command("net-init")
wait_for("[vm1] guest_net: ready mac=02:ca:00:00:00:01 vmid=1")

send_keys(["f8"], 0.2)
wait_for("[UI] Switched console to MicroVM #2")
send_command("net-init")
wait_for("[vm2] guest_net: ready mac=02:ca:00:00:00:02 vmid=2")

# 5. Bind dual-stack addresses on both vNICs via Varde Shell (F4)
send_keys(["f4"], 0.2)
send_command("vnic-bind 1 10.77.0.1 fd00::1")
wait_for("[UI] vNIC bindings updated (default-deny)", 1)
send_command("vnic-bind 2 10.77.0.2 fd00::2")
wait_for("[UI] vNIC bindings updated (default-deny)", 2)

# 6. Verify default-deny blocking and anti-spoof rejection before any allow rules exist
send_keys(["f6"], 0.2)
send_keys(["f7"], 0.2)
send_command("net-tx-v4")
wait_for("[vm1] guest_net: udp4 sent", 1)
send_command("net-spoof")
wait_for("[vm1] guest_net: spoof probes sent", 1)

send_keys(["f8"], 0.2)
send_command("net-rx")
wait_for("[vm2] guest_net: rx total=0", 1)

# 7. Add explicit firewall rules for IPv4 UDP (port 5001) and IPv6 ICMPv6 between VM 1 and VM 2
send_keys(["f4"], 0.2)
send_command("vnic-allow 1 out udp 10.77.0.2 5001")
wait_for("[UI] vNIC rule added", 1)
send_command("vnic-allow 2 in udp 10.77.0.2 5001")
wait_for("[UI] vNIC rule added", 2)
send_command("vnic-allow 1 out icmp fd00::2")
wait_for("[UI] vNIC rule added", 3)
send_command("vnic-allow 2 in icmp fd00::2")
wait_for("[UI] vNIC rule added", 4)

# 8. Send ARP, IPv4 UDP, and IPv6 ICMPv6 from VM 1 and verify reception on VM 2
send_keys(["f6"], 0.2)
send_keys(["f7"], 0.2)
send_command("net-arp")
wait_for("[vm1] guest_net: arp sent", 1)
send_command("net-tx-v4")
wait_for("[vm1] guest_net: udp4 sent", 2)
send_command("net-tx-v6")
wait_for("[vm1] guest_net: icmp6 sent", 1)

send_keys(["f8"], 0.2)
send_command("net-rx")
wait_for("[vm2] guest_net: rx arp from 10.77.0.1", 1)
wait_for("[vm2] guest_net: rx udp4 payload=CATENARY-UDP4-OK", 1)
wait_for("[vm2] guest_net: rx icmp6 payload=CATENARY-ICMP6-OK", 1)

# 9. Revoke VM 1 rules (vnic-clear 1) and verify subsequent traffic is blocked again
send_keys(["f4"], 0.2)
send_command("vnic-clear 1")
wait_for("[UI] vNIC rules cleared (default-deny)", 1)

send_keys(["f6"], 0.2)
send_keys(["f7"], 0.2)
send_command("net-tx-v4")
wait_for("[vm1] guest_net: udp4 sent", 3)

send_keys(["f8"], 0.2)
send_command("net-rx")
wait_for("[vm2] guest_net: rx total=0", 2)

# 10. Stop and delete MicroVM 2 via Varde Shell and require disk + vNIC detach and VM deletion
send_keys(["f4"], 0.2)
send_command("vm-stop 2")
wait_for("configd: per-VM disk detached", 1)
wait_for("configd: vNIC detached", 1)
send_command("vm-delete 2")
wait_for("varde_shell: MicroVM deleted", 1)
s.close()
'
}

inject_ui_phase11_keys() {
    python3 -c '
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)

def send_keys(keys, delay=0.08):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

def send_command(command, delay=0.05):
    special = {" ": "spc", "-": "minus", ".": "dot", ":": "shift-semicolon"}
    send_keys([special.get(ch, ch) for ch in command] + ["ret"], delay)

def wait_for(marker, count=1, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with open("qemu_serial.log", "r", errors="replace") as log:
            if log.read().count(marker) >= count:
                return
        time.sleep(0.25)
    raise SystemExit(f"Missing Phase 11 milestone ({count}x): {marker}")

# 1. Switch to Varde Shell (F4)
send_keys(["f4"], 0.2)

# 2. Test Full-VM prerequisite admission rejection (win11-26h2 missing ISO)
send_command("vm-create-full win11-26h2")
wait_for("varde_shell: vm-create-full rejected profile=win11-26h2 reason=missing-installer-media", 1)

# 3. Test Secure Boot dbx revocation rejection (uefi-revoked)
send_command("vm-create-full uefi-revoked")
wait_for("varde_shell: vm-create-full rejected profile=uefi-revoked reason=secure-boot-dbx-revoked", 1)

# 4. Create and launch direct UEFI Full-VM (uefi-test)
send_command("vm-create-full uefi-test")
wait_for("varde_shell: vm-create-full admitted profile=uefi-test", 1)
wait_for("uefi_vm: ready", 1, 60)
wait_for("storaged: per-VM disk attached", 2, 30)

# 5. Send disk-write command to VM 2 via vm-send
send_command("vm-send 2 disk-write")
wait_for("uefi_vm: disk FUA write+flush OK tag=CATENARY-UEFI-PERSIST", 1, 30)

# 6. Trigger warm reboot of VM 2 via vm-reboot
send_command("vm-reboot 2")
wait_for("varde_shell: vm-reboot requested", 1)
wait_for("VMX: warm reboot completed for VM 2", 1, 30)
wait_for("uefi_vm: EFI vars recovered boot_count=2", 1, 30)
wait_for("uefi_vm: ready", 2, 30)

# 7. Send disk-verify command to VM 2 to verify NVMe disk extent persistence across reboot
send_command("vm-send 2 disk-verify")
wait_for("uefi_vm: disk readback after reboot OK tag=CATENARY-UEFI-PERSIST", 1, 30)

s.close()
'
}

inject_ui_phase12_keys() {
    python3 -c '
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)

def send_keys(keys, delay=0.08):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

def send_command(command, delay=0.05):
    special = {" ": "spc", "-": "minus", ".": "dot", ":": "shift-semicolon"}
    send_keys([special.get(ch, ch) for ch in command] + ["ret"], delay)

def wait_for(marker, count=1, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with open("qemu_serial.log", "r", errors="replace") as log:
            if log.read().count(marker) >= count:
                return
        time.sleep(0.25)
    raise SystemExit(f"Missing Phase 12 milestone ({count}x): {marker}")

# 1. Switch to Varde Shell (F4)
send_keys(["f4"], 0.2)

# 2. Create and launch direct UEFI Full-VM (uefi-test)
send_command("vm-create-full uefi-test")
wait_for("varde_shell: vm-create-full admitted profile=uefi-test", 1)
wait_for("uefi_vm: ready", 1, 60)
wait_for("storaged: per-VM disk attached", 2, 30)

# 3. Send disk-write command to VM 2 via vm-send
send_command("vm-send 2 disk-write")
wait_for("uefi_vm: disk FUA write+flush OK tag=CATENARY-UEFI-PERSIST", 1, 30)

# 4. Incomplete coordinated snapshots must be rejected.
send_command("vm-snapshot 2 snap-phase12")
wait_for("varde_shell: vm-snapshot unavailable", 1, 30)

# 5. Restore must also be rejected.
send_command("vm-restore 2 1")
wait_for("varde_shell: vm-restore unavailable", 1, 30)

# 6. Explicitly reboot, then verify the guest can still read its existing disk data.
send_command("vm-reboot 2")
wait_for("varde_shell: vm-reboot requested", 1, 30)
wait_for("uefi_vm: ready", 2, 30)
send_command("vm-send 2 disk-verify")
wait_for("uefi_vm: disk readback after reboot OK tag=CATENARY-UEFI-PERSIST", 1, 30)

s.close()
'
}

inject_ui_phase13_keys() {
    python3 -c '
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)

def send_keys(keys, delay=0.08):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

def send_command(command, delay=0.05):
    special = {" ": "spc", "-": "minus", ".": "dot", ":": "shift-semicolon"}
    send_keys([special.get(ch, ch) for ch in command] + ["ret"], delay)

def wait_for(marker, count=1, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with open("qemu_serial.log", "r", errors="replace") as log:
            if log.read().count(marker) >= count:
                return
        time.sleep(0.25)
    raise SystemExit(f"Missing Phase 13 milestone ({count}x): {marker}")

# 1. Switch to Varde Shell (F4)
send_keys(["f4"], 0.2)

# 2. Create and launch direct UEFI Full-VM (uefi-test)
send_command("vm-create-full uefi-test")
wait_for("varde_shell: vm-create-full admitted profile=uefi-test", 1)
wait_for("uefi_vm: ready", 1, 60)

# 3. Test nested VMX L0 capability
send_command("vm-nested-test 2")
wait_for("varde_shell: nested VMX L0 state machine validated", 1, 30)

s.close()
'
}

inject_ui_phase14_keys() {
    python3 -c '
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)

def send_keys(keys, delay=0.08):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

def send_command(command, delay=0.05):
    special = {" ": "spc", "-": "minus", ".": "dot", ":": "shift-semicolon"}
    send_keys([special.get(ch, ch) for ch in command] + ["ret"], delay)

def wait_for(marker, count=1, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with open("qemu_serial.log", "r", errors="replace") as log:
            if log.read().count(marker) >= count:
                return
        time.sleep(0.25)
    raise SystemExit(f"Missing Phase 14 milestone ({count}x): {marker}")

# 1. Switch to Varde Shell (F4)
send_keys(["f4"], 0.2)

# 2. Create and launch direct UEFI Full-VM (uefi-test)
send_command("vm-create-full uefi-test")
wait_for("varde_shell: vm-create-full admitted profile=uefi-test", 1, 45)
wait_for("uefi_vm: ready", 1, 90)

# 3. Test capability-scoped buffer grants
send_command("vm-grant-test 2")
wait_for("varde_shell: buffer grant capability validated", 1, 45)

s.close()
'
}

inject_ui_phase15_keys() {
    python3 -c '
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)

def send_keys(keys, delay=0.08):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

def send_command(command, delay=0.05):
    special = {" ": "spc", "-": "minus", ".": "dot", ":": "shift-semicolon"}
    send_keys([special.get(ch, ch) for ch in command] + ["ret"], delay)

def wait_for(marker, count=1, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with open("qemu_serial.log", "r", errors="replace") as log:
            if log.read().count(marker) >= count:
                return
        time.sleep(0.25)
    raise SystemExit(f"Missing Phase 15 milestone ({count}x): {marker}")

# 1. Switch to Varde Shell (F4)
send_keys(["f4"], 0.2)

# 2. Test cluster authentication, replay prevention & fencing epochs
send_command("cluster-auth-test")
wait_for("varde_shell: cluster authentication & fencing validated", 1, 45)

s.close()
'
}

inject_ui_phase16_keys() {
    python3 -c '
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)

def send_keys(keys, delay=0.08):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

def send_command(command, delay=0.05):
    special = {" ": "spc", "-": "minus", ".": "dot", ":": "shift-semicolon"}
    send_keys([special.get(ch, ch) for ch in command] + ["ret"], delay)

def wait_for(marker, count=1, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with open("qemu_serial.log", "r", errors="replace") as log:
            if log.read().count(marker) >= count:
                return
        time.sleep(0.25)
    raise SystemExit(f"Missing Phase 16 milestone ({count}x): {marker}")

# 1. Switch to Varde Shell (F4)
send_keys(["f4"], 0.2)

# 2. Test cluster consensus & quorum
send_command("cluster-quorum-test")
wait_for("varde_shell: cluster consensus & quorum validated", 1, 45)

s.close()
'
}

inject_ui_phase17_keys() {
    python3 -c '
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)

def send_keys(keys, delay=0.08):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

def send_command(command, delay=0.05):
    special = {" ": "spc", "-": "minus", ".": "dot", ":": "shift-semicolon"}
    send_keys([special.get(ch, ch) for ch in command] + ["ret"], delay)

def wait_for(marker, count=1, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with open("qemu_serial.log", "r", errors="replace") as log:
            if log.read().count(marker) >= count:
                return
        time.sleep(0.25)
    raise SystemExit(f"Missing Phase 17 milestone ({count}x): {marker}")

# 1. Switch to Varde Shell (F4)
send_keys(["f4"], 0.2)

# 2. Test Replicated State Machine, Failover/Fencing & Management API RBAC
send_command("cluster-rsm-test")
wait_for("varde_shell: cluster RSM & idempotency validated", 1, 45)

send_command("cluster-failover-test")
wait_for("varde_shell: cluster failover & fencing validated", 1, 45)

send_command("cluster-mgmt-test")
wait_for("varde_shell: cluster management API & RBAC validated", 1, 45)

s.close()
'
}

inject_ui_phase18_keys() {
    python3 -c '
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)

def send_keys(keys, delay=0.08):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

def send_command(command, delay=0.05):
    special = {" ": "spc", "-": "minus", ".": "dot", ":": "shift-semicolon"}
    send_keys([special.get(ch, ch) for ch in command] + ["ret"], delay)

def wait_for(marker, count=1, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with open("qemu_serial.log", "r", errors="replace") as log:
            if log.read().count(marker) >= count:
                return
        time.sleep(0.25)
    raise SystemExit(f"Missing Phase 18 milestone ({count}x): {marker}")

# 1. Switch to Varde Shell (F4)
send_keys(["f4"], 0.2)

# 2. Test Span-Weave 2-copy durability, tension-directed repair & fairness, quarantine & joint membership
send_command("storage-weave-test")
wait_for("varde_shell: Span-Weave quorum & 2-copy durability validated", 1, 45)

send_command("storage-repair-test")
wait_for("varde_shell: Span-Weave tension repair & fairness validated", 1, 45)

send_command("storage-reconfig-test")
wait_for("varde_shell: Span-Weave corruption quarantine & joint membership validated", 1, 45)

s.close()
'
}

inject_ui_phase19_keys() {
    python3 -c '
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)

def send_keys(keys, delay=0.08):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

def send_command(command, delay=0.05):
    special = {" ": "spc", "-": "minus", ".": "dot", ":": "shift-semicolon"}
    send_keys([special.get(ch, ch) for ch in command] + ["ret"], delay)

def wait_for(marker, count=1, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with open("qemu_serial.log", "r", errors="replace") as log:
            if log.read().count(marker) >= count:
                return
        time.sleep(0.25)
    raise SystemExit(f"Missing Phase 19 milestone ({count}x): {marker}")

# 1. Switch to Varde Shell (F4)
send_keys(["f4"], 0.2)

# 2. Test Authenticated Overlay (Phase 19) & At-Rest Encryption / Backup Restore (Phase 20)
send_command("net-overlay-test")
wait_for("varde_shell: overlay AEAD, replay, flow & convergence validated", 1, 45)

send_command("storage-crypto-test")
wait_for("varde_shell: Span-Weave at-rest AEAD, key rotation & backup restore validated", 1, 45)

s.close()
'
}

inject_ui_phase22_keys() {
    python3 -c '
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)

def send_keys(keys, delay=0.12):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

def wait_for(marker, count=1, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with open("qemu_serial.log", "r", errors="replace") as log:
            if log.read().count(marker) >= count:
                return
        time.sleep(0.25)
    raise SystemExit(f"Missing Phase 22 milestone ({count}x): {marker}")

# 1. Open Cluster Setup & Operations pane [F9]
send_keys(["f9"], 0.2)
wait_for("[UI] Cluster pane opened", 1, 30)

# 2. Verify RBAC denies genesis when role=viewer
send_keys(["g"], 0.2)
wait_for("[UI] Cluster mgmt status=forbidden", 1, 30)

# 3. Switch RBAC role viewer -> operator -> cluster_admin
send_keys(["r"], 0.2)
wait_for("[UI] Cluster role=operator", 1, 30)
send_keys(["r"], 0.2)
wait_for("[UI] Cluster role=cluster_admin", 1, 30)

# 4. Initialize cluster genesis via ManagementPlane
send_keys(["g"], 0.2)
wait_for("[UI] Cluster mgmt status=ok", 1, 30)

# 5. Rotate cluster key (propagates overlay_rekey to netd)
send_keys(["k"], 0.2)
wait_for("[UI] Cluster mgmt status=ok", 2, 30)

s.close()
'
}

run_phase28_http_probe() {
    python3 - <<'PY'
import hashlib
import hmac
import json
import os
import struct
import time
import urllib.error
import urllib.request
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

SECRET = os.environ.get("CATENARY_CLUSTER_SECRET", "catenary-prod-acceptance-key-2026").encode()
SALT = b"catenary-os-cluster-kdf-salt-v1"
PRK = hmac.new(SALT, SECRET, hashlib.sha256).digest()

def hkdf_key(info: bytes) -> bytes:
    return hmac.new(PRK, info + b"\x01", hashlib.sha256).digest()

MGMT_KEY = hkdf_key(b"catenary-mgmt-auth-v1")
TRANSPORT_KEY = hkdf_key(b"catenary-mgmt-transport-v1")

def make_token(actor_id: int, role_id: int, epoch: int, expiry: int) -> str:
    h = hashlib.sha256()
    h.update(b"CATENARY-MGMT-TOKEN-V1")
    h.update(MGMT_KEY)
    h.update(struct.pack("<IBQQ", actor_id, role_id, epoch, expiry))
    return f"{actor_id}:{role_id}:{epoch}:{expiry}:{h.hexdigest()}"

def http_req(method: str, path: str, headers=None, body: bytes = None):
    req = urllib.request.Request(
        f"http://127.0.0.1:18080{path}",
        data=body,
        headers=headers or {},
        method=method,
    )
    with urllib.request.urlopen(req, timeout=8) as resp:
        return resp.status, resp.read().decode("utf-8", errors="replace")

# 1. GET / HTML dashboard (with brief ARP/listen warmup retry)
for attempt in range(15):
    try:
        st, html = http_req("GET", "/")
        assert st == 200 and "Catenary OS Cluster Console" in html, f"unexpected html: {st}"
        print("[+] HTTP GET / dashboard verified (200 OK)")
        break
    except Exception as exc:
        if attempt == 14:
            raise SystemExit(f"Phase 28 GET / failed: {exc}")
        time.sleep(0.5)

# 2. GET /api/v1/status with signed viewer token (epoch=0 before genesis init)
viewer_tok = make_token(10, 1, 0, 999999)
st, status_raw = http_req("GET", "/api/v1/status", {"X-Catenary-Token": viewer_tok})
status_obj = json.loads(status_raw)
assert st == 200 and status_obj["status"] == "ok", f"status probe failed: {status_raw}"
print(f"[+] HTTP GET /api/v1/status verified: {status_raw.strip()}")

# 2b. Per-node HTML page, SVG favicon, and 404 missing-node page
local_id = status_obj["local_node"]
st_node, node_html = http_req("GET", f"/nodes/{local_id}")
assert st_node == 200 and f"Node #{local_id} - Catenary OS Cluster Console" in node_html, (
    f"per-node HTML probe failed: {st_node}"
)
st_fav, fav_svg = http_req("GET", "/favicon.ico")
assert st_fav == 200 and "<svg" in fav_svg, f"favicon probe failed: {st_fav}"
try:
    http_req("GET", "/nodes/999")
    raise SystemExit("Expected 404 for /nodes/999")
except urllib.error.HTTPError as err:
    assert err.code == 404, f"expected 404 for /nodes/999, got {err.code}"
print(f"[+] HTTP GET /nodes/{local_id}, /favicon.ico, and /nodes/999 (404) verified")

# 3. POST /api/v1/cluster/init with signed cluster_admin token
admin0_tok = make_token(1, 3, 0, 999999)
st, init_raw = http_req("POST", "/api/v1/cluster/init", {
    "X-Catenary-Token": admin0_tok,
    "X-Target-Node": "1",
    "X-Idempotency-Seq": "1",
}, b"{}")
init_obj = json.loads(init_raw)
assert st == 200 and init_obj["status"] == "ok", f"init probe failed: {init_raw}"
print(f"[+] HTTP POST /api/v1/cluster/init verified: {init_raw.strip()}")

# 4. POST /api/encrypted (ChaCha20-Poly1305 authenticated encrypted request + response)
admin1_tok = make_token(1, 3, 1, 999999)
inner_http = (
    f"GET /api/v1/status HTTP/1.1\r\n"
    f"Host: catenary\r\n"
    f"X-Catenary-Token: {admin1_tok}\r\n\r\n"
).encode()
seq = 1
nonce = bytes([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12])
aad_req = b"CATENARY-MGMT-ENC-V1" + struct.pack("<Q", seq)
ct_and_tag = ChaCha20Poly1305(TRANSPORT_KEY).encrypt(nonce, inner_http, aad_req)
ct, tag = ct_and_tag[:-16], ct_and_tag[-16:]
envelope = f"{struct.pack('>Q', seq).hex()}:{nonce.hex()}:{tag.hex()}:{ct.hex()}".encode()

st, enc_raw = http_req("POST", "/api/encrypted", {"Content-Type": "text/plain"}, envelope)
assert st == 200, f"encrypted status={st}"
enc_obj = json.loads(enc_raw)
resp_nh, resp_th, resp_ch = enc_obj["encrypted"].split(":")
resp_nonce = bytes.fromhex(resp_nh)
resp_ct_tag = bytes.fromhex(resp_ch) + bytes.fromhex(resp_th)
aad_rsp = b"CATENARY-MGMT-RSP-V1" + struct.pack("<Q", enc_obj["seq"])
plain_json = ChaCha20Poly1305(TRANSPORT_KEY).decrypt(resp_nonce, resp_ct_tag, aad_rsp).decode()
dec_status = json.loads(plain_json)
assert dec_status["status"] == "ok" and dec_status["initialized"] is True, f"decrypted mismatch: {plain_json}"
print(f"[+] HTTP POST /api/encrypted verified (decrypted): {plain_json.strip()}")

# 5. Replay same encrypted seq=1 -> must be rejected with 403
try:
    http_req("POST", "/api/encrypted", {"Content-Type": "text/plain"}, envelope)
    raise SystemExit("Replay of seq=1 unexpectedly succeeded!")
except urllib.error.HTTPError as err:
    assert err.code == 403, f"expected 403 on replay, got {err.code}"
    print("[+] HTTP POST /api/encrypted replay rejected (403 Forbidden)")
PY
}

inject_ui_phase30_keys() {
    python3 -c '
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect("/tmp/catenary_qemu_mon.sock")
time.sleep(0.2)

def send_keys(keys, delay=0.08):
    for k in keys:
        s.sendall(f"sendkey {k}\n".encode())
        time.sleep(delay)

def send_command(command, delay=0.05):
    special = {" ": "spc", "-": "minus", ".": "dot", ":": "shift-semicolon"}
    send_keys([special.get(ch, ch) for ch in command] + ["ret"], delay)

send_keys(["f4"], 0.2)
send_command("vm-create-full uefi-smp2")
s.close()
'
}

echo "[+] Waiting for all milestones (timeout ${TIMEOUT_SECS}s)..."
ok=0
required_patterns=()

if [ -n "${CORE_PATTERNS}" ]; then
    IFS=';' read -r -a core_patterns <<< "${CORE_PATTERNS}"
    required_patterns+=("${core_patterns[@]}")
else
    core_patterns=()
fi

if [ -n "${VMX_EPT_PATTERNS}" ]; then
    IFS=';' read -r -a vmx_patterns <<< "${VMX_EPT_PATTERNS}"
    required_patterns+=("${vmx_patterns[@]}")
else
    vmx_patterns=()
fi

if [ -n "${VMX_LINUX_PATTERNS}" ]; then
    IFS=';' read -r -a linux_patterns <<< "${VMX_LINUX_PATTERNS}"
    required_patterns+=("${linux_patterns[@]}")
else
    linux_patterns=()
fi

for ((i=0; i<${TIMEOUT_SECS}; i++)); do
    if [ -f qemu_serial.log ]; then
        if { [ "${SMOKE_PROFILE}" = "ui-phase8" ] || [ "${SMOKE_PROFILE}" = "vnic-bind" ]; } && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "configd: MicroVM created via DIPC"; then
                echo "[+] Injecting Phase 8 UI & Varde Shell keystrokes via QEMU monitor..."
                inject_ui_phase8_keys
                ui_keys_injected=1
            fi
        fi
        if [ "${SMOKE_PROFILE}" = "phase9" ] && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "kernel_control: staged MicroVM launched via DIPC"; then
                echo "[+] Injecting Phase 9 Multi-VM & Guest Console keystrokes via QEMU monitor..."
                inject_ui_phase9_keys
                ui_keys_injected=1
            fi
        fi
        if [ "${SMOKE_PROFILE}" = "phase10" ] && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "kernel_control: staged MicroVM launched via DIPC"; then
                echo "[+] Injecting Phase 10 Storage, Networking & Lifecycle keystrokes via QEMU monitor..."
                inject_ui_phase10_keys
                ui_keys_injected=1
            fi
        fi
        if [ "${SMOKE_PROFILE}" = "phase11" ] && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "kernel_control: staged MicroVM launched via DIPC"; then
                echo "[+] Injecting Phase 11 Full-VM Admission, Secure Boot & Warm Reboot keystrokes via QEMU monitor..."
                inject_ui_phase11_keys
                ui_keys_injected=1
            fi
        fi
        if [ "${SMOKE_PROFILE}" = "phase12" ] && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "kernel_control: staged MicroVM launched via DIPC"; then
                echo "[+] Injecting Phase 12 unavailable snapshot/restore and guest reboot checks via QEMU monitor..."
                inject_ui_phase12_keys
                ui_keys_injected=1
            fi
        fi
        if [ "${SMOKE_PROFILE}" = "phase13" ] && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "kernel_control: staged MicroVM launched via DIPC"; then
                echo "[+] Injecting Phase 13 Nested VMX L0 Keystrokes via QEMU monitor..."
                inject_ui_phase13_keys
                ui_keys_injected=1
            fi
        fi
        if [ "${SMOKE_PROFILE}" = "phase14" ] && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "kernel_control: staged MicroVM launched via DIPC"; then
                echo "[+] Injecting Phase 14 Buffer Grant Keystrokes via QEMU monitor..."
                inject_ui_phase14_keys
                ui_keys_injected=1
            fi
        fi
        if [ "${SMOKE_PROFILE}" = "phase15" ] && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "kernel_control: staged MicroVM launched via DIPC"; then
                echo "[+] Injecting Phase 15 Cluster Auth & Fencing Keystrokes via QEMU monitor..."
                inject_ui_phase15_keys
                ui_keys_injected=1
            fi
        fi
        if [ "${SMOKE_PROFILE}" = "phase16" ] && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "kernel_control: staged MicroVM launched via DIPC"; then
                echo "[+] Injecting Phase 16 Cluster Quorum & Consensus Keystrokes via QEMU monitor..."
                inject_ui_phase16_keys
                ui_keys_injected=1
            fi
        fi
        if [ "${SMOKE_PROFILE}" = "phase17" ] && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "kernel_control: staged MicroVM launched via DIPC"; then
                echo "[+] Injecting Phase 17 RSM, Failover & Management API Keystrokes via QEMU monitor..."
                inject_ui_phase17_keys
                ui_keys_injected=1
            fi
        fi
        if [ "${SMOKE_PROFILE}" = "phase18" ] && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "kernel_control: staged MicroVM launched via DIPC"; then
                echo "[+] Injecting Phase 18 Span-Weave Distributed Storage Keystrokes via QEMU monitor..."
                inject_ui_phase18_keys
                ui_keys_injected=1
            fi
        fi
        if [ "${SMOKE_PROFILE}" = "phase19" ] && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "kernel_control: staged MicroVM launched via DIPC"; then
                echo "[+] Injecting Phase 19/20 Overlay & Storage Crypto Keystrokes via QEMU monitor..."
                inject_ui_phase19_keys
                ui_keys_injected=1
            fi
        fi
        if { [ "${SMOKE_PROFILE}" = "phase22" ] || [ "${SMOKE_PROFILE}" = "phase24" ]; } && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "clusterd: registered at endpoint 7"; then
                echo "[+] Injecting Phase 22/24 Cluster Setup & Operations Keystrokes via QEMU monitor..."
                inject_ui_phase22_keys
                ui_keys_injected=1
            fi
        fi
        if { [ "${SMOKE_PROFILE}" = "phase28" ] || [ "${SMOKE_PROFILE}" = "phase31-e1000" ]; } && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "clusterd: HTTP management API listening on TCP 8080"; then
                echo "[+] Probing live host->guest IPv4 HTTP & ChaCha20-Poly1305 API on http://127.0.0.1:18080..."
                run_phase28_http_probe
                ui_keys_injected=1
            fi
        fi
        if [ "${SMOKE_PROFILE}" = "phase30" ] && [ "${ui_keys_injected}" -eq 0 ]; then
            if pattern_seen "windowd: registered at endpoint 9" && pattern_seen "inputd: registered at endpoint 8" && pattern_seen "kernel_control: staged MicroVM launched via DIPC"; then
                echo "[+] Injecting Phase 30 Multi-vCPU SMP Full-VM keystrokes via QEMU monitor..."
                inject_ui_phase30_keys
                ui_keys_injected=1
            fi
        fi
        all_found=1
        for p in "${required_patterns[@]}"; do
            if [ -z "${p}" ]; then
                continue
            fi
            if ! pattern_seen "${p}"; then
                all_found=0
                break
            fi
        done
        if [ "${all_found}" -eq 1 ]; then
            ok=1
            break
        fi
    fi
    sleep 1
done

post_flush_pass=0
if [ "${ok}" -eq 0 ]; then
    cleanup
    if [ -f qemu_serial.log ]; then
        all_found=1
        for p in "${required_patterns[@]}"; do
            if [ -z "${p}" ]; then
                continue
            fi
            if ! pattern_seen "${p}"; then
                all_found=0
                break
            fi
        done
        if [ "${all_found}" -eq 1 ]; then
            ok=1
            post_flush_pass=1
        fi
    fi
fi

echo "[+] Serial log (tail):"
tail -n 200 qemu_serial.log || true

if [ "${ok}" -eq 1 ]; then
    if [ "${SMOKE_PROFILE}" = "phase12" ] &&
        grep -Eq 'varde_shell: vm-snapshot created|varde_shell: vm-restore completed' qemu_serial.log; then
        echo "[!] SMOKE FAIL: incomplete VM snapshot or restore reported success"
        exit 1
    fi
    if [ "${SMOKE_PROFILE}" = "phase24" ]; then
        echo "[+] Phase 24 Boot 1 checkpoint flushed; power-cycling QEMU to verify NVMe journal recovery on Boot 2..."
        if [ -f qemu.pid ]; then
            kill "$(cat qemu.pid)" >/dev/null 2>&1 || true
            sleep 1
        fi
        rm -f qemu_serial.log qemu.pid /tmp/catenary_qemu_mon.sock
        GTK_PATH= qemu-system-x86_64 \
            -M q35 -m 1G \
            -cpu "${CPU}" -accel "${ACCEL}" \
            -smp "${SMP:-2}" \
            -cdrom catenary.iso -boot d \
            -chardev file,id=s0,path=qemu_serial.log \
            -serial chardev:s0 \
            -monitor unix:/tmp/catenary_qemu_mon.sock,server,nowait \
            -display none \
            -pidfile qemu.pid \
            -no-reboot \
            -daemonize \
            -netdev user,id=net0 -device virtio-net-pci,netdev=net0,romfile= \
            "${NVME_DEVICE_ARGS[@]}"

        boot2_ok=0
        for ((j=0; j<60; j++)); do
            if [ -f qemu_serial.log ] && pattern_seen "clusterd: durable NVMe cluster journal recovered"; then
                boot2_ok=1
                break
            fi
            sleep 1
        done
        echo "[+] Boot 2 Serial log (tail):"
        tail -n 60 qemu_serial.log || true
        if [ "${boot2_ok}" -ne 1 ]; then
            echo "[!] SMOKE FAIL: Phase 24 Boot 2 did not recover NVMe cluster journal"
            exit 1
        fi
    fi
    if [ "${SMOKE_PROFILE}" = "phase29" ] || [ "${SMOKE_PROFILE}" = "phase31-nvme" ]; then
        sb_count=$(grep -Fc "SECURE BOOT: Service verified" qemu_serial.log 2>/dev/null || true)
        if [ "${sb_count}" -ne 8 ]; then
            echo "[!] SMOKE FAIL: ${SMOKE_PROFILE} expected 8 verified Ring-3 services, saw ${sb_count}"
            exit 1
        fi
        if grep -Eq "SECURE BOOT WARNING: No golden hash|Permissive mode active|SECURITY WARNING: default cluster secret" qemu_serial.log; then
            echo "[!] SMOKE FAIL: ${SMOKE_PROFILE} permissive/default security warning observed"
            exit 1
        fi
        echo "[+] ${SMOKE_PROFILE} software kernel-hash and 8/8 service-manifest checks passed; this does not prove firmware Secure Boot."
    fi
    if [ "${CORRUPT_METADATA}" -eq 1 ] &&
        grep -Eq "containerd: (smoke block WRITE SUCCESS!|partition header write requested)" qemu_serial.log; then
        echo "[!] SMOKE FAIL: storage writes continued after corrupt metadata"
        exit 1
    fi
    if [ "${CORRUPT_JOURNAL}" -eq 1 ] &&
        grep -Eq "containerd: (smoke block WRITE SUCCESS!|partition journal intent write requested)" qemu_serial.log; then
        echo "[!] SMOKE FAIL: storage writes continued after corrupt journal"
        exit 1
    fi
    if grep -Eq "FATAL: kernel|DOUBLE FAULT|VMEXIT: TRIPLE FAULT|VMEXIT: VM-entry failure" qemu_serial.log; then
        echo "[!] SMOKE FAIL: fatal kernel fault or unexpected VM-exit observed in qemu_serial.log:"
        grep -nE "FATAL: kernel|DOUBLE FAULT|VMEXIT: TRIPLE FAULT|VMEXIT: VM-entry failure" qemu_serial.log | head -n 20 || true
        exit 1
    fi
    if [ "${post_flush_pass}" -eq 1 ]; then
        echo "[+] SMOKE PASS: observed milestones after final serial flush"
        exit 0
    fi
    echo "[+] SMOKE PASS: observed guest and core milestones"
    exit 0
fi

if [ "${ok}" -eq 0 ]; then
    echo "[!] SMOKE FAIL: not all milestones observed within ${TIMEOUT_SECS}s"
    for p in "${required_patterns[@]}"; do
        if [ -z "${p}" ]; then
            continue
        fi
        if ! pattern_seen "${p}" 2>/dev/null; then
            echo "[!]   missing: '${p}'"
        fi
    done
fi

echo "[!] Failure summary (last matching lines):"
grep -nE "VMXON failed|VMCLEAR failed|VMPTRLD failed|VMLAUNCH/VMRESUME failed|VMEXIT: VM-entry failure|VMEXIT: TRIPLE FAULT|VMEXIT: EPT Violation|VMEXIT: unexpected interrupt-like exit|VMEXIT: unhandled" qemu_serial.log 2>/dev/null | tail -n 50 || true

if grep -Fq "VMXON failed" qemu_serial.log 2>/dev/null; then
    echo "[!] Hint: this usually means nested virtualization is disabled on the host."
fi
exit 1
