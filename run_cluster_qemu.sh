#!/bin/bash
set -euo pipefail

# Launch an interactive 3-node Catenary OS cluster in QEMU with per-node
# host-forwarded HTTP consoles:
#   Node A (#86): http://127.0.0.1:18081/  (node page: /nodes/86)
#   Node B (#87): http://127.0.0.1:18082/  (node page: /nodes/87)
#   Node C (#88): http://127.0.0.1:18083/  (node page: /nodes/88)

ZIG_BUILD_ARGS=${ZIG_BUILD_ARGS:-"-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=false"}

echo "[+] Building Catenary OS..."
zig build ${ZIG_BUILD_ARGS}

echo "[+] Preparing ISO..."
rm -rf iso_root
mkdir -p iso_root/boot iso_root/modules iso_root/EFI/BOOT
cp zig-out/bin/kernel.elf iso_root/boot/
for svc in netd storaged dashd containerd clusterd inputd windowd configd; do
    cp "zig-out/bin/${svc}" "iso_root/modules/${svc}.elf"
done

KERNEL_SHA256=$(sha256sum zig-out/bin/kernel.elf | awk '{print $1}')
sed "/kernel_path:/a\\    cmdline: golden_hash=${KERNEL_SHA256}" limine.conf > iso_root/limine.conf
cp limine/limine-bios.sys limine/limine-bios-cd.bin limine/limine-uefi-cd.bin iso_root/
cp limine/BOOTX64.EFI iso_root/EFI/BOOT/BOOTX64.EFI

xorriso -as mkisofs -b limine-bios-cd.bin \
    -no-emul-boot -boot-load-size 4 -boot-info-table \
    --efi-boot limine-uefi-cd.bin \
    -efi-boot-part --efi-boot-image --protective-msdos-label \
    iso_root -o catenary.iso >/dev/null 2>&1
./limine/limine bios-install catenary.iso >/dev/null 2>&1

ACCEL="tcg"
CPU="max,vmx=on"
if [ -e /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    ACCEL="kvm"
    CPU="host,vmx=on"
fi

cleanup() {
    echo ""
    echo "[+] Shutting down 3-node cluster..."
    for tag in A B C; do
        if [ -f "qemu_${tag}.pid" ]; then
            kill -9 "$(cat "qemu_${tag}.pid")" >/dev/null 2>&1 || true
            rm -f "qemu_${tag}.pid"
        fi
    done
}
trap cleanup EXIT INT TERM

start_cluster_node() {
    local tag="$1"
    local mac="$2"
    local log="qemu_serial_${tag}.log"
    local pid="qemu_${tag}.pid"
    local disk="test_disk_${tag}.img"

    rm -f "${log}" "${pid}"
    if [ ! -f "${disk}" ]; then
        truncate -s 64M "${disk}"
    fi

    local net_args=()
    if [ "$tag" = "A" ]; then
        net_args=(
            -netdev socket,id=mcast0,mcast=230.0.0.1:1234,localaddr=127.0.0.1
            -netdev hubport,id=hp_mcast,hubid=0,netdev=mcast0
            -netdev "user,id=user0,ipv6=off,net=10.0.2.0/24,hostfwd=tcp:127.0.0.1:18081-10.0.2.86:8080,hostfwd=tcp:127.0.0.1:18082-10.0.2.87:8080,hostfwd=tcp:127.0.0.1:18083-10.0.2.88:8080"
            -netdev hubport,id=hp_user,hubid=0,netdev=user0
            -netdev hubport,id=hp_nic,hubid=0
            -device "virtio-net-pci,disable-modern=on,netdev=hp_nic,mac=${mac},addr=02.0"
        )
    else
        net_args=(
            -netdev socket,id=net0,mcast=230.0.0.1:1234,localaddr=127.0.0.1
            -device "virtio-net-pci,disable-modern=on,netdev=net0,mac=${mac},addr=02.0"
        )
    fi

    GTK_PATH= stdbuf -o0 qemu-system-x86_64 \
        -M q35 -m 1024 \
        -cpu "${CPU}" -accel "${ACCEL}" \
        -smp "${SMP:-2}" \
        -cdrom catenary.iso -boot d \
        -chardev "file,id=s${tag},path=${log}" \
        -serial "chardev:s${tag}" \
        -display none \
        -pidfile "${pid}" \
        -no-reboot \
        -daemonize \
        "${net_args[@]}" \
        -device "nvme,serial=catenary${tag},drive=nvm${tag}" \
        -drive "file=${disk},format=raw,if=none,id=nvm${tag}"
}

start_cluster_node A "52:54:00:12:34:56"
sleep 0.5
start_cluster_node B "52:54:00:12:34:57"
sleep 0.5
start_cluster_node C "52:54:00:12:34:58"

echo "[+] 3-node Catenary OS cluster running (accel=${ACCEL}, smp=${SMP:-2})"
echo "    Node A (#86): http://127.0.0.1:18081/  (node page: http://127.0.0.1:18081/nodes/86)"
echo "    Node B (#87): http://127.0.0.1:18082/  (node page: http://127.0.0.1:18082/nodes/87)"
echo "    Node C (#88): http://127.0.0.1:18083/  (node page: http://127.0.0.1:18083/nodes/88)"
echo "    Serial logs: qemu_serial_A.log, qemu_serial_B.log, qemu_serial_C.log"
echo "    Press Ctrl+C to stop all nodes."

while true; do
    sleep 2
done
