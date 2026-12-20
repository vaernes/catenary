#!/bin/bash
set -euo pipefail

echo "[+] Building Catenary OS..."
zig build ${ZIG_BUILD_ARGS:-}

echo "[+] Preparing ISO directory..."
rm -rf iso_root
mkdir -p iso_root/boot iso_root/modules iso_root/EFI/BOOT
cp zig-out/bin/kernel.elf iso_root/boot/
for svc in netd storaged dashd containerd clusterd inputd windowd configd; do
    cp "zig-out/bin/${svc}" "iso_root/modules/${svc}.elf"
done

GOLDEN_HASH=$(sha256sum zig-out/bin/kernel.elf | awk '{print $1}')
sed "s|cmdline:.*|cmdline: golden_hash=${GOLDEN_HASH}|" limine.conf > iso_root/boot/limine.conf
cp limine/limine-bios.sys limine/limine-bios-cd.bin limine/limine-uefi-cd.bin iso_root/boot/
if [ -f limine/BOOTX64.EFI ]; then
    cp limine/BOOTX64.EFI iso_root/EFI/BOOT/BOOTX64.EFI
fi

echo "[+] Generating ISO..."
xorriso -as mkisofs -b boot/limine-bios-cd.bin \
    -no-emul-boot -boot-load-size 4 -boot-info-table \
    --efi-boot boot/limine-uefi-cd.bin \
    -efi-boot-part --efi-boot-image --protective-msdos-label \
    iso_root -o catenary.iso >/dev/null 2>&1
./limine/limine bios-install catenary.iso >/dev/null 2>&1

if [ ! -f test_disk.img ]; then
    truncate -s 64M test_disk.img
fi

ACCEL="tcg"
CPU="qemu64,+vmx"
if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    ACCEL="kvm"
    CPU="host"
fi

CLUSTER_SECRET="catenary-dev-cluster-secret"
for arg in ${ZIG_BUILD_ARGS:-}; do
    case "$arg" in
        -Dcluster_secret=*)
            CLUSTER_SECRET="${arg#-Dcluster_secret=}"
            ;;
    esac
done

echo "[+] Web UI: http://127.0.0.1:18080/"
if command -v python3 >/dev/null 2>&1; then
    CATENARY_SECRET="${CLUSTER_SECRET}" python3 - <<'EOF'
import hashlib, hmac, os, struct

secret = os.environ["CATENARY_SECRET"].encode()
prk = hmac.new(b"catenary-os-cluster-kdf-salt-v1", secret, hashlib.sha256).digest()
mgmt_key = hmac.new(prk, b"catenary-mgmt-auth-v1\x01", hashlib.sha256).digest()

def make_token(actor_id: int, role_id: int, epoch: int, expiry: int) -> str:
    h = hashlib.sha256()
    h.update(b"CATENARY-MGMT-TOKEN-V1")
    h.update(mgmt_key)
    h.update(struct.pack("<IBQQ", actor_id, role_id, epoch, expiry))
    return f"{actor_id}:{role_id}:{epoch}:{expiry}:{h.hexdigest()}"

print(f"    cluster_admin token (epoch 0, before Init): {make_token(100, 3, 0, 999999)}")
print(f"    cluster_admin token (epoch 1, after Init):  {make_token(100, 3, 1, 999999)}")
EOF
fi

echo "[+] Launching QEMU (accel=${ACCEL}, smp=${SMP:-2})..."
exec qemu-system-x86_64 \
    -M q35 -m 1G \
    -cpu "${CPU}" -accel "${ACCEL}" \
    -smp "${SMP:-2}" \
    -cdrom catenary.iso -boot d \
    -serial stdio \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:18080-10.0.2.15:8080 \
    -device virtio-net-pci,netdev=net0,romfile= \
    -drive file=test_disk.img,format=raw,if=none,id=nvm0 \
    -device nvme,serial=deadbeef,drive=nvm0
