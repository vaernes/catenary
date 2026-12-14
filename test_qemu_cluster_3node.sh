#!/bin/bash
set -euo pipefail

# Catenary OS 3-node cluster fault-tolerance & live Span-Weave repair test:
# 1. Boots 3 nodes (A, B, C) connected over QEMU multicast with private NVMe disks
# 2. Verifies 3-node mutual enrollment, Raft quorum election, and AEAD Span-Weave replication
# 3. Kills the elected leader -> verifies failover election, stale-leader fencing,
#    Raft log compaction, and tension-directed AEAD Span-Weave repair across the 2 survivors
# 4. Restarts the killed leader with its existing NVMe disk -> verifies controlled rejoin,
#    Raft InstallSnapshot catch-up, and X25519 overlay re-establishment
# 5. Kills both other nodes -> verifies 1-of-3 minority self-fencing and storage quarantine

TIMEOUT_SECS=${TIMEOUT_SECS:-180}
REQUIRE_KVM=${REQUIRE_KVM:-1}
ZIG_BUILD_ARGS=${ZIG_BUILD_ARGS:-"-Dserial_syscall_keepalive=false -Dvmm_active=true -Dvmm_launch_linux=false -Dcluster_secret=catenary-prod-acceptance-key-2026"}

echo "[+] Building Catenary OS..."
zig build ${ZIG_BUILD_ARGS}

echo "[+] Preparing ISO..."
mkdir -p iso_root/boot iso_root/modules iso_root/EFI/BOOT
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

rm -f qemu_serial_A.log qemu_serial_A_rejoin.log qemu_A.pid test_disk_A.img \
      qemu_serial_B.log qemu_serial_B_rejoin.log qemu_B.pid test_disk_B.img \
      qemu_serial_C.log qemu_serial_C_rejoin.log qemu_C.pid test_disk_C.img
truncate -s 64M test_disk_A.img
truncate -s 64M test_disk_B.img
truncate -s 64M test_disk_C.img

ACCEL="tcg"
CPU="max,vmx=on"
if [ -e /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    ACCEL="kvm"
    CPU="host,vmx=on"
elif [ "${REQUIRE_KVM}" -eq 1 ]; then
    echo "[!] /dev/kvm is unavailable; nested-VMX smoke test cannot run."
    exit 2
fi

mac_for_tag() {
    case "$1" in
        A) echo "52:54:00:12:34:56" ;;
        B) echo "52:54:00:12:34:57" ;;
        C) echo "52:54:00:12:34:58" ;;
        *) return 1 ;;
    esac
}

port_for_tag() {
    case "$1" in
        A) echo "18081" ;;
        B) echo "18082" ;;
        C) echo "18083" ;;
        *) return 1 ;;
    esac
}

start_node() {
    local tag="$1"
    local mac="$2"
    local log="${3:-qemu_serial_${tag}.log}"
    local pid="qemu_${tag}.pid"
    local disk="test_disk_${tag}.img"
    local http_port
    http_port=$(port_for_tag "$tag")
    echo "[+] Starting Node ${tag} (accel=${ACCEL}, mac=${mac}, http=http://127.0.0.1:${http_port}/, log=${log})..."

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

start_node A "52:54:00:12:34:56"
sleep 0.5
start_node B "52:54:00:12:34:57"
sleep 0.5
start_node C "52:54:00:12:34:58"

cleanup() {
    for tag in A B C; do
        if [ -f "qemu_${tag}.pid" ]; then kill -9 "$(cat "qemu_${tag}.pid")" >/dev/null 2>&1 || true; fi
    done
    if [ -n "${WATCHDOG_PID:-}" ]; then kill -9 "${WATCHDOG_PID}" >/dev/null 2>&1 || true; fi
    rm -f test_disk_A.img test_disk_B.img test_disk_C.img
}
trap cleanup EXIT

( sleep "$((TIMEOUT_SECS + 5))" && echo "[!] Hard timeout reached by watchdog" && cleanup ) &
WATCHDOG_PID=$!

count_in() {
    local pattern="$1"
    local file="$2"
    grep -Fc "$pattern" "$file" 2>/dev/null || true
}

echo "[+] Stage 1: Waiting for 3-node quorum, enrollment, and AEAD Span-Weave replication..."
leader_tag=""
stage1_ok=0
for ((i=0; i<45; i++)); do
    leader_hits=0
    leader_candidate=""
    follower_hb_nodes=0
    for tag in A B C; do
        log="qemu_serial_${tag}.log"
        if [ "$(count_in "clusterd: consensus quorum reached; elected leader" "$log")" -ge 1 ]; then
            leader_hits=$((leader_hits + 1))
            leader_candidate="$tag"
        fi
        if [ "$(count_in "clusterd: follower accepted leader heartbeat" "$log")" -ge 1 ]; then
            follower_hb_nodes=$((follower_hb_nodes + 1))
        fi
    done

    sw_sealed=0
    sw_committed=0
    x25519_cluster_nodes=0
    x25519_netd_nodes=0
    for tag in A B C; do
        log="qemu_serial_${tag}.log"
        if [ "$(count_in "storaged: Span-Weave extent sealed (AEAD) and flushed" "$log")" -ge 1 ]; then
            sw_sealed=$((sw_sealed + 1))
        fi
        if [ "$(count_in "clusterd: Span-Weave 2-copy quorum commit recorded" "$log")" -ge 1 ]; then
            sw_committed=$((sw_committed + 1))
        fi
        if [ "$(count_in "clusterd: X25519 overlay session established with peer" "$log")" -ge 1 ]; then
            x25519_cluster_nodes=$((x25519_cluster_nodes + 1))
        fi
        if [ "$(count_in "netd: installed X25519 forward-secret overlay keys" "$log")" -ge 1 ]; then
            x25519_netd_nodes=$((x25519_netd_nodes + 1))
        fi
    done

    if [ "$leader_hits" -ge 1 ] && [ "$follower_hb_nodes" -ge 2 ] && [ "$sw_sealed" -ge 2 ] && [ "$sw_committed" -eq 3 ] && [ "$x25519_cluster_nodes" -ge 2 ] && [ "$x25519_netd_nodes" -ge 2 ]; then
        leader_tag="$leader_candidate"
        stage1_ok=1
        echo "[+] Stage 1 OK: Leader=${leader_tag}, all 3 nodes committed encrypted Span-Weave extent and established X25519 overlay."
        break
    fi
    sleep 1
done

if [ "$stage1_ok" -eq 0 ]; then
    echo "[!] FAIL Stage 1: 3-node healthy baseline did not converge."
    for tag in A B C; do
        echo "  Node ${tag}: leader=$(count_in "clusterd: consensus quorum reached; elected leader" "qemu_serial_${tag}.log") hb=$(count_in "clusterd: follower accepted leader heartbeat" "qemu_serial_${tag}.log") sw_seal=$(count_in "storaged: Span-Weave extent sealed (AEAD) and flushed" "qemu_serial_${tag}.log") sw_commit=$(count_in "clusterd: Span-Weave 2-copy quorum commit recorded" "qemu_serial_${tag}.log") x25519_c=$(count_in "clusterd: X25519 overlay session established with peer" "qemu_serial_${tag}.log") x25519_n=$(count_in "netd: installed X25519 forward-secret overlay keys" "qemu_serial_${tag}.log")"
    done
    exit 1
fi

# Verify Secure Boot 8/8 across all 3 nodes
for tag in A B C; do
    sb_cnt=$(count_in "SECURE BOOT: Service verified" "qemu_serial_${tag}.log")
    if [ "$sb_cnt" -ne 8 ]; then
        echo "[!] FAIL: Node ${tag} Secure Boot count=${sb_cnt} (expected 8)"
        exit 1
    fi
done

echo "[+] Stage 1b: Verifying live per-node HTTP HTML pages on all 3 nodes (18081, 18082, 18083)..."
python3 - <<'PY'
import time
import urllib.error
import urllib.request

NODES = [(86, 18081), (87, 18082), (88, 18083)]

def get(port: int, path: str):
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method="GET")
    with urllib.request.urlopen(req, timeout=8) as resp:
        return resp.status, resp.read().decode("utf-8", errors="replace")

for nid, port in NODES:
    for attempt in range(12):
        try:
            st, html = get(port, "/")
            assert st == 200, f"GET / status={st}"
            assert "Catenary OS Cluster Console" in html, "missing console title"
            assert f"Local Node #{nid}" in html, f"missing Local Node #{nid} on port {port}"
            for peer_id, _ in NODES:
                assert f"/nodes/{peer_id}" in html, f"missing /nodes/{peer_id} link on port {port}"
            break
        except Exception as exc:
            if attempt == 11:
                raise SystemExit(f"Node #{nid} (port {port}) GET / failed: {exc}")
            time.sleep(0.5)

    for target_id, _ in NODES:
        st, nhtml = get(port, f"/nodes/{target_id}")
        assert st == 200 and f"Node #{target_id} - Catenary OS Cluster Console" in nhtml, (
            f"Node #{nid} /nodes/{target_id} mismatch: status={st}"
        )

    st_fav, fav = get(port, "/favicon.ico")
    assert st_fav == 200 and "<svg" in fav, f"favicon failed on port {port}"

    try:
        get(port, "/nodes/999")
        raise SystemExit(f"Expected 404 for /nodes/999 on port {port}")
    except urllib.error.HTTPError as err:
        body = err.read().decode("utf-8", errors="replace")
        assert err.code == 404 and "Node Not Found" in body, f"unexpected 404 body on port {port}: {err.code}"

print("[+] Stage 1b OK: All 3 nodes serving rich HTML overview, per-node /nodes/<id> pages, SVG favicon, and 404 handler.")
PY

echo "[+] Stage 2: Killing initial leader Node ${leader_tag} to trigger failover & Span-Weave repair..."
kill -9 "$(cat "qemu_${leader_tag}.pid")" >/dev/null 2>&1 || true

survivors=()
for tag in A B C; do
    if [ "$tag" != "$leader_tag" ]; then
        survivors+=("$tag")
    fi
done
s1="${survivors[0]}"
s2="${survivors[1]}"

new_leader_tag=""
stage2_ok=0
for ((i=0; i<60; i++)); do
    log1="qemu_serial_${s1}.log"
    log2="qemu_serial_${s2}.log"

    failover_cnt=0
    fenced_leader_tag=""
    compacted_nodes=0
    repair_init_cnt=0
    repair_seal_nodes=0
    repair_commit_nodes=0

    for tag in "$s1" "$s2"; do
        log="qemu_serial_${tag}.log"
        [ "$(count_in "clusterd: leader timeout; initiating failover election" "$log")" -ge 1 ] && failover_cnt=$((failover_cnt + 1))
        [ "$(count_in "clusterd: stale leader fenced at new epoch" "$log")" -ge 1 ] && fenced_leader_tag="$tag"
        [ "$(count_in "clusterd: Raft log compacted to snapshot" "$log")" -ge 1 ] && compacted_nodes=$((compacted_nodes + 1))
        [ "$(count_in "clusterd: Span-Weave degraded replica detected; initiating tension-directed repair" "$log")" -ge 1 ] && repair_init_cnt=$((repair_init_cnt + 1))
        [ "$(count_in "storaged: Span-Weave extent repair sealed (AEAD) and flushed" "$log")" -ge 1 ] && repair_seal_nodes=$((repair_seal_nodes + 1))
        [ "$(count_in "clusterd: Span-Weave repair placement commit recorded" "$log")" -ge 1 ] && repair_commit_nodes=$((repair_commit_nodes + 1))
    done

    if [ "$failover_cnt" -ge 1 ] && [ -n "$fenced_leader_tag" ] && [ "$compacted_nodes" -ge 1 ] && [ "$repair_init_cnt" -ge 1 ] && [ "$repair_seal_nodes" -eq 2 ] && [ "$repair_commit_nodes" -eq 2 ]; then
        new_leader_tag="$fenced_leader_tag"
        stage2_ok=1
        echo "[+] Stage 2 OK: New Leader=${new_leader_tag}, stale leader fenced, Raft log compacted, AEAD Span-Weave repaired on both survivors (${s1}, ${s2})."
        break
    fi
    sleep 1
done

if [ "$stage2_ok" -eq 0 ]; then
    echo "[!] FAIL Stage 2: Failover / stale-leader fencing / Raft compaction / Span-Weave repair did not complete."
    for tag in "$s1" "$s2"; do
        log="qemu_serial_${tag}.log"
        echo "  Survivor ${tag}: timeout=$(count_in "clusterd: leader timeout; initiating failover election" "$log") fenced_old=$(count_in "clusterd: stale leader fenced at new epoch" "$log") compacted=$(count_in "clusterd: Raft log compacted to snapshot" "$log") repair_init=$(count_in "clusterd: Span-Weave degraded replica detected; initiating tension-directed repair" "$log") repair_seal=$(count_in "storaged: Span-Weave extent repair sealed (AEAD) and flushed" "$log") repair_commit=$(count_in "clusterd: Span-Weave repair placement commit recorded" "$log")"
    done
    exit 1
fi

other_survivor="$s1"
if [ "$new_leader_tag" = "$s1" ]; then
    other_survivor="$s2"
fi

rejoin_log="qemu_serial_${leader_tag}_rejoin.log"
echo "[+] Stage 3: Restarting killed Node ${leader_tag} with existing NVMe disk to verify rejoin & Raft InstallSnapshot catch-up..."
start_node "$leader_tag" "$(mac_for_tag "$leader_tag")" "$rejoin_log"

stage3_ok=0
for ((i=0; i<60; i++)); do
    leader_log="qemu_serial_${new_leader_tag}.log"
    if [ "$(count_in "clusterd: fenced peer re-admitted as follower at current epoch" "$leader_log")" -ge 1 ] &&
       [ "$(count_in "clusterd: leader sent Raft InstallSnapshot to lagging peer" "$leader_log")" -ge 1 ] &&
       [ "$(count_in "clusterd: Raft snapshot installed" "$rejoin_log")" -ge 1 ] &&
       [ "$(count_in "clusterd: X25519 overlay session established with peer" "$rejoin_log")" -ge 1 ] &&
       [ "$(count_in "clusterd: leader InstallSnapshot acknowledged by follower" "$leader_log")" -ge 1 ]; then
        stage3_ok=1
        echo "[+] Stage 3 OK: Node ${leader_tag} re-admitted as follower, caught up via Raft InstallSnapshot, and re-established X25519 overlay."
        break
    fi
    sleep 1
done

if [ "$stage3_ok" -eq 0 ]; then
    echo "[!] FAIL Stage 3: Killed Node ${leader_tag} did not complete controlled rejoin / InstallSnapshot catch-up."
    echo "  Leader ${new_leader_tag}: readmit=$(count_in "clusterd: fenced peer re-admitted as follower at current epoch" "qemu_serial_${new_leader_tag}.log") snap_sent=$(count_in "clusterd: leader sent Raft InstallSnapshot to lagging peer" "qemu_serial_${new_leader_tag}.log") snap_ack=$(count_in "clusterd: leader InstallSnapshot acknowledged by follower" "qemu_serial_${new_leader_tag}.log")"
    echo "  Rejoin ${leader_tag}: snap_inst=$(count_in "clusterd: Raft snapshot installed" "$rejoin_log") x25519=$(count_in "clusterd: X25519 overlay session established with peer" "$rejoin_log")"
    tail -n 30 "$rejoin_log" || true
    exit 1
fi

echo "[+] Stage 4: Killing survivor Node ${other_survivor} and rejoined Node ${leader_tag} -> verifying 1-of-3 minority self-fencing on Node ${new_leader_tag}..."
kill -9 "$(cat "qemu_${other_survivor}.pid")" >/dev/null 2>&1 || true
kill -9 "$(cat "qemu_${leader_tag}.pid")" >/dev/null 2>&1 || true

stage4_ok=0
for ((i=0; i<45; i++)); do
    log="qemu_serial_${new_leader_tag}.log"
    if [ "$(count_in "clusterd: leader lease expired; self-fenced and quarantined" "$log")" -ge 1 ] &&
       [ "$(count_in "storaged: node-wide storage fenced by cluster epoch" "$log")" -ge 1 ]; then
        stage4_ok=1
        echo "[+] Stage 4 OK: Node ${new_leader_tag} self-fenced and quarantined storage after losing 2-of-3 majority."
        break
    fi
    sleep 1
done

if [ "$stage4_ok" -eq 0 ]; then
    echo "[!] FAIL Stage 4: Sole surviving leader ${new_leader_tag} did not self-fence."
    tail -n 30 "qemu_serial_${new_leader_tag}.log" || true
    exit 1
fi

echo "[+] PASS: Live 3-node cluster failover, fencing, Raft compaction & InstallSnapshot rejoin, X25519 overlay, encrypted Span-Weave repair, and minority self-fencing verified."
