#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/sbin:/sbin:${PATH}"

if [ "$#" -lt 1 ]; then
    echo "Usage: $0 <disk_img> [build_dir] [limine_dir]" >&2
    exit 2
fi

DISK_IMG="$1"
BUILD_DIR="${2:-zig-out}"
LIMINE_DIR="${3:-limine}"
LIMINE_CONF_SRC="${LIMINE_CONF_SRC:-limine.conf}"

for req in \
    "${BUILD_DIR}/bin/kernel.elf" \
    "${BUILD_DIR}/bin/netd" \
    "${BUILD_DIR}/bin/storaged" \
    "${BUILD_DIR}/bin/dashd" \
    "${BUILD_DIR}/bin/containerd" \
    "${BUILD_DIR}/bin/clusterd" \
    "${BUILD_DIR}/bin/inputd" \
    "${BUILD_DIR}/bin/windowd" \
    "${BUILD_DIR}/bin/configd" \
    "${LIMINE_DIR}/BOOTX64.EFI" \
    "${LIMINE_CONF_SRC}"
do
    if [ ! -f "${req}" ]; then
        echo "[!] install_nvme_disk.sh: missing required file: ${req}" >&2
        exit 2
    fi
done

for tool in sgdisk mkfs.vfat fsck.vfat python3 sha256sum; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        echo "[!] install_nvme_disk.sh: missing required host tool: ${tool}" >&2
        exit 2
    fi
done

ESP_START_LBA=131072
ESP_SECTORS=73728
ESP_END_LBA=$((ESP_START_LBA + ESP_SECTORS - 1))
DISK_SIZE_MIB=128

ESP_TMP=$(mktemp /tmp/catenary-esp.XXXXXX)
LIMINE_CONF_TMP=$(mktemp /tmp/catenary-limine-conf.XXXXXX)
cleanup() {
    rm -f "${ESP_TMP}" "${LIMINE_CONF_TMP}"
}
trap cleanup EXIT

KERNEL_SHA256=$(sha256sum "${BUILD_DIR}/bin/kernel.elf" | awk '{print $1}')
sed "/kernel_path:/a\\    cmdline: golden_hash=${KERNEL_SHA256}" "${LIMINE_CONF_SRC}" > "${LIMINE_CONF_TMP}"

truncate -s "${DISK_SIZE_MIB}M" "${DISK_IMG}"
sgdisk --zap-all "${DISK_IMG}" >/dev/null
sgdisk \
    -n "1:2048:$((ESP_START_LBA - 1))" -t "1:8300" -c "1:CATENARYDATA" \
    -n "2:${ESP_START_LBA}:${ESP_END_LBA}" -t "2:ef00" -c "2:CATENARYESP" \
    "${DISK_IMG}" >/dev/null

truncate -s "$((ESP_SECTORS * 512))" "${ESP_TMP}"
mkfs.vfat -F 32 -s 1 -n CATENARYESP "${ESP_TMP}" >/dev/null

python3 - "${ESP_TMP}" "${BUILD_DIR}" "${LIMINE_DIR}" "${LIMINE_CONF_TMP}" <<'PY'
import os
import struct
import sys

esp_path, build_dir, limine_dir, limine_conf_path = sys.argv[1:5]

with open(esp_path, "r+b") as f:
    img = bytearray(f.read())

bps = struct.unpack_from("<H", img, 11)[0]
spc = img[13]
rsvd = struct.unpack_from("<H", img, 14)[0]
nfats = img[16]
fatsz = struct.unpack_from("<I", img, 36)[0]
root_clus = struct.unpack_from("<I", img, 44)[0]
fsinfo_sec = struct.unpack_from("<H", img, 48)[0]
tot_sec = struct.unpack_from("<I", img, 32)[0]

cluster_bytes = bps * spc
fat_offsets = [(rsvd + i * fatsz) * bps for i in range(nfats)]
data_start = (rsvd + nfats * fatsz) * bps
total_clusters = (tot_sec - (rsvd + nfats * fatsz)) // spc
next_cluster = root_clus + 1

def cluster_offset(c: int) -> int:
    return data_start + (c - 2) * cluster_bytes

def set_fat(c: int, val: int) -> None:
    val &= 0x0FFFFFFF
    for foff in fat_offsets:
        cur = struct.unpack_from("<I", img, foff + c * 4)[0]
        struct.pack_into("<I", img, foff + c * 4, (cur & 0xF0000000) | val)

def alloc_clusters(n: int) -> list[int]:
    global next_cluster
    if n <= 0:
        n = 1
    if next_cluster + n - 2 > total_clusters:
        raise RuntimeError("ESP FAT32 image out of space")
    cs = list(range(next_cluster, next_cluster + n))
    next_cluster += n
    for i, c in enumerate(cs):
        set_fat(c, 0x0FFFFFFF if i + 1 == len(cs) else cs[i + 1])
    return cs

def write_cluster_data(cs: list[int], data: bytes) -> None:
    for i, c in enumerate(cs):
        off = cluster_offset(c)
        chunk = data[i * cluster_bytes:(i + 1) * cluster_bytes]
        img[off:off + cluster_bytes] = chunk + bytes(cluster_bytes - len(chunk))

def short_name_83(name: str, used: set[bytes]) -> tuple[bytes, bool]:
    # Returns (11-byte 8.3 name, needs_lfn)
    if "." in name:
        base, ext = name.rsplit(".", 1)
    else:
        base, ext = name, ""
    up_base = base.upper()
    up_ext = ext.upper()
    pure_83 = (
        name == name.upper()
        and len(base) <= 8
        and len(ext) <= 3
        and all(ch.isalnum() or ch in "_-" for ch in base)
        and all(ch.isalnum() or ch in "_-" for ch in ext)
    )
    if len(up_base) <= 8 and len(up_ext) <= 3:
        cand = up_base.encode("ascii").ljust(8, b" ") + up_ext[:3].encode("ascii").ljust(3, b" ")
        if cand not in used:
            used.add(cand)
            return cand, not pure_83
    prefix = "".join(ch for ch in up_base if ch.isalnum() or ch in "_")[:6]
    idx = 1
    while True:
        tag = f"~{idx}"
        stem = (prefix[: 8 - len(tag)] + tag).encode("ascii").ljust(8, b" ")
        cand = stem + up_ext[:3].encode("ascii").ljust(3, b" ")
        if cand not in used:
            used.add(cand)
            return cand, True
        idx += 1

def lfn_checksum(short11: bytes) -> int:
    s = 0
    for b in short11:
        s = (((s & 1) << 7) + (s >> 1) + b) & 0xFF
    return s

def make_lfn_entries(name: str, short11: bytes) -> bytes:
    ck = lfn_checksum(short11)
    u16 = name.encode("utf-16le") + b"\x00\x00"
    rem = len(u16) % 26
    if rem:
        u16 += b"\xff" * (26 - rem)
    chunks = [u16[i:i + 26] for i in range(0, len(u16), 26)]
    out = bytearray()
    n = len(chunks)
    for idx in range(n - 1, -1, -1):
        ord_byte = (idx + 1) | (0x40 if idx == n - 1 else 0)
        ch = chunks[idx]
        entry = bytearray(32)
        entry[0] = ord_byte
        entry[1:11] = ch[0:10]
        entry[11] = 0x0F
        entry[12] = 0
        entry[13] = ck
        entry[14:26] = ch[10:22]
        entry[26:28] = b"\x00\x00"
        entry[28:32] = ch[22:26]
        out.extend(entry)
    return bytes(out)

def make_short_entry(short11: bytes, attr: int, clus: int, size: int) -> bytes:
    entry = bytearray(32)
    entry[0:11] = short11
    entry[11] = attr
    struct.pack_into("<HH", entry, 20, (clus >> 16) & 0xFFFF, 0)
    struct.pack_into("<HHI", entry, 24, 0, clus & 0xFFFF, size)
    return bytes(entry)

def write_dir_tree(parent_clus: int | None, tree: dict) -> int:
    dir_entries = bytearray()
    used_short: set[bytes] = set()
    dir_clus_list = alloc_clusters(1)
    self_clus = dir_clus_list[0]

    if parent_clus is not None:
        dot = b".          "
        dotdot = b"..         "
        dir_entries.extend(make_short_entry(dot, 0x10, self_clus, 0))
        parent_ref = 0 if parent_clus == root_clus else parent_clus
        dir_entries.extend(make_short_entry(dotdot, 0x10, parent_ref, 0))

    for name, item in tree.items():
        short11, needs_lfn = short_name_83(name, used_short)
        if needs_lfn:
            dir_entries.extend(make_lfn_entries(name, short11))
        if isinstance(item, dict):
            sub_clus = write_dir_tree(self_clus if parent_clus is not None else root_clus, item)
            dir_entries.extend(make_short_entry(short11, 0x10, sub_clus, 0))
        else:
            data = item
            nclus = max(1, (len(data) + cluster_bytes - 1) // cluster_bytes)
            fclus = alloc_clusters(nclus)
            write_cluster_data(fclus, data)
            dir_entries.extend(make_short_entry(short11, 0x20, fclus[0], len(data)))

    # Ensure directory fits or grows
    needed = (len(dir_entries) + cluster_bytes - 1) // cluster_bytes
    if needed > 1:
        extra = alloc_clusters(needed - 1)
        set_fat(self_clus, extra[0])
        dir_clus_list.extend(extra)
    write_cluster_data(dir_clus_list, bytes(dir_entries))
    return self_clus

def read_bytes(path: str) -> bytes:
    with open(path, "rb") as fp:
        return fp.read()

tree = {
    "EFI": {
        "BOOT": {
            "BOOTX64.EFI": read_bytes(os.path.join(limine_dir, "BOOTX64.EFI")),
        },
    },
    "boot": {
        "kernel.elf": read_bytes(os.path.join(build_dir, "bin", "kernel.elf")),
    },
    "modules": {
        f"{svc}.elf": read_bytes(os.path.join(build_dir, "bin", svc))
        for svc in ("netd", "storaged", "dashd", "containerd", "clusterd", "inputd", "windowd", "configd")
    },
    "limine.conf": read_bytes(limine_conf_path),
}

# Build root directly into root_clus
root_entries = bytearray()
root_entries.extend(make_short_entry(b"CATENARYESP", 0x08, 0, 0))
used_short: set[bytes] = set()
for name, item in tree.items():
    short11, needs_lfn = short_name_83(name, used_short)
    if needs_lfn:
        root_entries.extend(make_lfn_entries(name, short11))
    if isinstance(item, dict):
        sub_clus = write_dir_tree(root_clus, item)
        root_entries.extend(make_short_entry(short11, 0x10, sub_clus, 0))
    else:
        data = item
        nclus = max(1, (len(data) + cluster_bytes - 1) // cluster_bytes)
        fclus = alloc_clusters(nclus)
        write_cluster_data(fclus, data)
        root_entries.extend(make_short_entry(short11, 0x20, fclus[0], len(data)))

root_list = [root_clus]
needed_root = (len(root_entries) + cluster_bytes - 1) // cluster_bytes
if needed_root > 1:
    extra = alloc_clusters(needed_root - 1)
    set_fat(root_clus, extra[0])
    root_list.extend(extra)
write_cluster_data(root_list, bytes(root_entries))

# Update FSInfo free cluster count & next free cluster
free_clusters = total_clusters - (next_cluster - 2)
fsi_off = fsinfo_sec * bps
struct.pack_into("<II", img, fsi_off + 488, free_clusters, next_cluster)

with open(esp_path, "r+b") as f:
    f.seek(0)
    f.write(img)
PY

if ! fsck_out=$(fsck.vfat -n "${ESP_TMP}" 2>&1); then
    echo "${fsck_out}" >&2
    exit 1
fi
dd if="${ESP_TMP}" of="${DISK_IMG}" bs=512 seek="${ESP_START_LBA}" conv=notrunc status=none
echo "[+] Installed Catenary OS GPT/FAT32 ESP to ${DISK_IMG} (ESP LBA ${ESP_START_LBA}..${ESP_END_LBA}, kernel sha256=${KERNEL_SHA256})"
