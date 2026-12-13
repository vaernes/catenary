#!/bin/bash
set -euo pipefail

# Catenary OS cluster smoke test:
# - boots two Catenary OS nodes under QEMU connected via a socket
# - verifies they discover each other via DIPC
# - verifies clusterd remote MicroVM launch occurs

TIMEOUT_SECS=${TIMEOUT_SECS:-120}
REQUIRE_KVM=${REQUIRE_KVM:-1}

ZIG_BUILD_ARGS=${ZIG_BUILD_ARGS:-"-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=false"}

# Rebuild
echo "[+] Building Catenary OS..."
zig build ${ZIG_BUILD_ARGS}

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

rm -f qemu_serial_A.log qemu_A.pid qemu_serial_B.log qemu_B.pid test_disk_A.img test_disk_B.img
truncate -s 64M test_disk_A.img
truncate -s 64M test_disk_B.img

ACCEL="tcg"
CPU="max,vmx=on"
if [ -e /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    ACCEL="kvm"
    CPU="host,vmx=on"
elif [ "${REQUIRE_KVM}" -eq 1 ]; then
    echo "[!] /dev/kvm is unavailable; nested-VMX smoke test cannot run."
    exit 2
fi

echo "[+] Starting Node A (accel=${ACCEL})..."
GTK_PATH= stdbuf -o0 qemu-system-x86_64 \
    -M q35 -m 1024 \
    -cpu "${CPU}" -accel "${ACCEL}" \
    -smp "${SMP:-2}" \
    -cdrom catenary.iso -boot d \
    -chardev file,id=s0,path=qemu_serial_A.log \
    -serial chardev:s0 \
    -display none \
    -pidfile qemu_A.pid \
    -no-reboot \
    -daemonize \
    -netdev socket,id=net0,mcast=230.0.0.1:1234,localaddr=127.0.0.1 -device virtio-net-pci,disable-modern=on,netdev=net0,mac=52:54:00:12:34:56,addr=02.0 \
    -device nvme,serial=catenaryA,drive=nvmA \
    -drive file=test_disk_A.img,format=raw,if=none,id=nvmA

sleep 1

echo "[+] Starting Node B (accel=${ACCEL})..."
GTK_PATH= stdbuf -o0 qemu-system-x86_64 \
    -M q35 -m 1024 \
    -cpu "${CPU}" -accel "${ACCEL}" \
    -smp "${SMP:-2}" \
    -cdrom catenary.iso -boot d \
    -chardev file,id=s1,path=qemu_serial_B.log \
    -serial chardev:s1 \
    -display none \
    -pidfile qemu_B.pid \
    -no-reboot \
    -daemonize \
    -netdev socket,id=net0,mcast=230.0.0.1:1234,localaddr=127.0.0.1 -device virtio-net-pci,disable-modern=on,netdev=net0,mac=52:54:00:12:34:57,addr=02.0 \
    -device nvme,serial=catenaryB,drive=nvmB \
    -drive file=test_disk_B.img,format=raw,if=none,id=nvmB

cleanup() {
    if [ -f qemu_A.pid ]; then kill -9 "$(cat qemu_A.pid)" >/dev/null 2>&1 || true; fi
    if [ -f qemu_B.pid ]; then kill -9 "$(cat qemu_B.pid)" >/dev/null 2>&1 || true; fi
    if [ -n "${WATCHDOG_PID:-}" ]; then kill -9 "${WATCHDOG_PID}" >/dev/null 2>&1 || true; fi
    rm -f test_disk_A.img test_disk_B.img
}
trap cleanup EXIT

( sleep "$((TIMEOUT_SECS + 5))" && echo "[!] Hard timeout reached by watchdog" && cleanup ) &
WATCHDOG_PID=$!

echo "[+] Waiting for milestones (timeout ${TIMEOUT_SECS}s)..."

milestone1="clusterd: discovered remote node via registry_sync, requesting remote MicroVM launch"
milestone2="kernel_control: staged MicroVM launched via DIPC"

ok=0
for ((i=0; i<${TIMEOUT_SECS}; i++)); do
    telem_milestone="dashd: cluster telemetry received from remote node"
    enroll_admit="clusterd: peer admitted and authenticated"
    enroll_confirm="clusterd: enrollment handshake confirmed"
    consensus_milestone="clusterd: consensus quorum reached; elected leader"
    rsm_milestone="clusterd: replicated log entry committed by quorum"
    sw_nvme_flush="storaged: Span-Weave extent staged and flushed"
    sw_receipt="clusterd: Span-Weave durable replica receipt accepted"
    sw_commit="clusterd: Span-Weave 2-copy quorum commit recorded"
    ovl_tx="netd: overlay AEAD frame transmitted to peer"
    ovl_rx="netd: overlay AEAD frame verified and decapsulated"
    x25519_cluster="clusterd: X25519 overlay session established with peer"
    x25519_netd="netd: installed X25519 forward-secret overlay keys"
    http_listen="clusterd: HTTP management API listening on TCP 8080"
    http_ok="clusterd: live HTTP/TCP management API peer check OK"

    launch_ok=0
    if grep -Fq "$milestone1" qemu_serial_A.log 2>/dev/null && grep -Fq "$milestone2" qemu_serial_B.log 2>/dev/null; then
        launch_ok=1
    elif grep -Fq "$milestone1" qemu_serial_B.log 2>/dev/null && grep -Fq "$milestone2" qemu_serial_A.log 2>/dev/null; then
        launch_ok=1
    fi

    if [ "$launch_ok" -eq 1 ] &&
       { grep -Fq "$telem_milestone" qemu_serial_A.log 2>/dev/null || grep -Fq "$telem_milestone" qemu_serial_B.log 2>/dev/null; } &&
       { grep -Fq "$enroll_admit" qemu_serial_A.log 2>/dev/null || grep -Fq "$enroll_admit" qemu_serial_B.log 2>/dev/null; } &&
       { grep -Fq "$enroll_confirm" qemu_serial_A.log 2>/dev/null || grep -Fq "$enroll_confirm" qemu_serial_B.log 2>/dev/null; } &&
       { grep -Fq "$consensus_milestone" qemu_serial_A.log 2>/dev/null || grep -Fq "$consensus_milestone" qemu_serial_B.log 2>/dev/null; } &&
       { grep -Fq "$rsm_milestone" qemu_serial_A.log 2>/dev/null || grep -Fq "$rsm_milestone" qemu_serial_B.log 2>/dev/null; } &&
       grep -Fq "$sw_nvme_flush" qemu_serial_A.log 2>/dev/null &&
       grep -Fq "$sw_nvme_flush" qemu_serial_B.log 2>/dev/null &&
       { grep -Fq "$sw_receipt" qemu_serial_A.log 2>/dev/null || grep -Fq "$sw_receipt" qemu_serial_B.log 2>/dev/null; } &&
       grep -Fq "$sw_commit" qemu_serial_A.log 2>/dev/null &&
       grep -Fq "$sw_commit" qemu_serial_B.log 2>/dev/null &&
       { grep -Fq "$ovl_tx" qemu_serial_A.log 2>/dev/null || grep -Fq "$ovl_tx" qemu_serial_B.log 2>/dev/null; } &&
       { grep -Fq "$ovl_rx" qemu_serial_A.log 2>/dev/null || grep -Fq "$ovl_rx" qemu_serial_B.log 2>/dev/null; } &&
       grep -Fq "$x25519_cluster" qemu_serial_A.log 2>/dev/null &&
       grep -Fq "$x25519_cluster" qemu_serial_B.log 2>/dev/null &&
       grep -Fq "$x25519_netd" qemu_serial_A.log 2>/dev/null &&
       grep -Fq "$x25519_netd" qemu_serial_B.log 2>/dev/null &&
       grep -Fq "$http_listen" qemu_serial_A.log 2>/dev/null &&
       grep -Fq "$http_listen" qemu_serial_B.log 2>/dev/null &&
       { grep -Fq "$http_ok" qemu_serial_A.log 2>/dev/null || grep -Fq "$http_ok" qemu_serial_B.log 2>/dev/null; }; then
        ok=1
        echo "[+] PASS: Live 2-node cluster verified (remote launch, telemetry, mutual enrollment, Raft consensus + RSM commit, cross-node Span-Weave 2-copy NVMe replication, Ed25519/X25519 forward-secret overlay, and live HTTP/TCP 8080 Management API)."
        break
    fi
    sleep 1
done

if [ "$ok" -eq 0 ]; then
    echo "[!] FAIL: Did not see all live cluster milestones."
    for m in "$telem_milestone" "$enroll_admit" "$enroll_confirm" "$consensus_milestone" "$rsm_milestone" "$sw_nvme_flush" "$sw_receipt" "$sw_commit" "$ovl_tx" "$ovl_rx" "$x25519_cluster" "$x25519_netd" "$http_listen" "$http_ok"; do
        a_has=$(grep -Fc "$m" qemu_serial_A.log 2>/dev/null || true)
        b_has=$(grep -Fc "$m" qemu_serial_B.log 2>/dev/null || true)
        echo "[!]   milestone '${m}': A=${a_has} B=${b_has}"
    done
    echo "--- Node A tail ---"
    tail -n 30 qemu_serial_A.log || true
    echo "--- Node B tail ---"
    tail -n 30 qemu_serial_B.log || true
    exit 1
fi

exit 0