#!/usr/bin/env bash
# agybox — per-account bwrap sandbox + netns egress lock for agy.
#
# One profile = one slot = one stable identity (machine-id, hostname, UID,
# HOME) + one network namespace whose nft ruleset transparently forces ALL
# TCP through the slot's bound SOCKS5 upstream. No rootfs: the host
# filesystem is bind-mounted read-only; only the account's HOME is
# writable. Identity files are created once and kept stable.
#
# Slots live on 198.18.252.0/24 (inside the Clash/Mihomo fake-ip range
# 198.18.0.0/15 on purpose); per-slot ip rules pin guest<->gateway traffic
# to the main table so transparent-proxy TUN policy routes are bypassed.
#
# Usage:
#   agybox.sh run <profile> [--shell] [agy args...]
#   agybox.sh setup <name> <socks_host> <socks_port> [user] [pass]
#   agybox.sh status
#   agybox.sh teardown <name|slotN|all>
set -euo pipefail

SELF=$(readlink -f -- "$0")
HERE=$(dirname -- "$SELF")
STORE="${AGYBOX_STORE:-/var/lib/agybox}"
RUN="${AGYBOX_RUN:-/run/agybox}"
NETBASE="${AGYBOX_NETBASE:-198.18.252}"   # slot i: gateway .(4i+1), guest .(4i+2), /30
NETPREFIX="${AGYBOX_NET_PREFIX:-agybox}"  # netns/link prefix (keep <= 8 chars)
UPLINK_PORT=3128
UID_BASE=32001               # slot i: agy uid 32001+2i, egress uid 32002+2i
MAX_SLOTS=8
AGYSTORE="${AGYBOX_AGYSTORE:-$HOME/.local/share/agy-switch}"

if [[ $EUID != 0 ]]; then
    # `import` must read the USER's keyring, which root cannot unlock: export
    # the secret to a 0600 temp file first, then re-exec as root to install it.
    if [[ ${1:-} == import && -n ${2:-} ]]; then
        tmp=$(mktemp /tmp/agybox-cred.XXXXXX)
        chmod 600 "$tmp"
        if command -v secret-tool >/dev/null && \
           secret-tool lookup service gemini username antigravity > "$tmp" 2>/dev/null && \
           [[ -s $tmp ]]; then
            :
        elif [[ -s $HOME/.gemini/antigravity-cli/antigravity-oauth-token ]]; then
            cat "$HOME/.gemini/antigravity-cli/antigravity-oauth-token" > "$tmp"
        else
            rm -f "$tmp"
            echo "agybox: no keyring entry and no token file found — log in first" >&2
            exit 1
        fi
        exec sudo -E AGYBOX_AGYSTORE="$AGYSTORE" AGYBOX_IMPORT_SRC="$tmp" \
            bash "$SELF" "$@"
    fi
    exec sudo -E AGYBOX_AGYSTORE="$AGYSTORE" bash "$SELF" "$@"
fi

gw_of()    { echo "$NETBASE.$((4 * $1 + 1))"; }
guest_of() { echo "$NETBASE.$((4 * $1 + 2))"; }
agy_uid()  { echo $((UID_BASE + 2 * $1)); }
egr_uid()  { echo $((UID_BASE + 2 * $1 + 1)); }
ns_name()  { echo "${NETPREFIX}$1"; }
host_link(){ echo "${NETPREFIX}${1}h"; }
peer_link(){ echo "${NETPREFIX}${1}p"; }
slot_dir() { echo "$STORE/slots/slot$1"; }
map_file=$STORE/map.json

read_map_slot() {  # $1=profile -> slot index or empty
    [[ -f $map_file ]] || return 0
    python3 -c 'import json,sys
try: d=json.load(open(sys.argv[1]))
except Exception: d={}
v=d.get(sys.argv[2],"")
print(v if isinstance(v,int) else "")' "$map_file" "$1"
}
map_has_slot() {  # $1=slot -> 0 if some profile uses it
    [[ -f $map_file ]] || return 1
    python3 -c 'import json,sys
try: d=json.load(open(sys.argv[1]))
except Exception: sys.exit(1)
sys.exit(0 if int(sys.argv[2]) in d.values() else 1)' "$map_file" "$1"
}
write_map_slot() {  # $1=profile $2=slot
    python3 - "$map_file" "$1" "$2" <<'PY'
import json, sys, os
path, profile, slot = sys.argv[1:4]
os.makedirs(os.path.dirname(path), exist_ok=True)
try:
    d = json.load(open(path))
except Exception:
    d = {}
d[profile] = int(slot)
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(d, f, indent=1)
PY
}

install_lib() {  # $1=slot
    # Sources must stay unreadable to the login user, yet the in-namespace relay
    # runs as that slot's egress uid. So: the uplink (root) lives in a 0700 root
    # dir, and each slot gets its own copy of the relay owned by its egress uid
    # with mode 0500 — nobody else can read it.
    local i=$1 lib=/usr/local/lib/agybox
    mkdir -p "$lib"; chmod 700 "$lib"
    if [[ $HERE/host_uplink.py -nt $lib/host_uplink.py || ! -f $lib/host_uplink.py ]]; then
        install -m 500 -o root -g root "$HERE/host_uplink.py" "$lib/host_uplink.py"
    fi
    local d=$RUN/lib/slot$i
    mkdir -p "$d"
    chmod 711 "$RUN" "$RUN/lib" "$d"
    if [[ $HERE/slot_relay.py -nt $d/slot_relay.py || ! -f $d/slot_relay.py ]]; then
        install -m 500 -o "$(egr_uid $i)" -g "$(egr_uid $i)" "$HERE/slot_relay.py" "$d/slot_relay.py"
    fi
}

alloc_slot() {  # $1=profile -> sets ALLOC (existing, else lowest free)
    local have i
    ALLOC=""
    have=$(read_map_slot "$1")
    if [[ $have =~ ^[0-9]+$ ]] && (( have < MAX_SLOTS )); then ALLOC=$have; return 0; fi
    for i in $(seq 0 $((MAX_SLOTS - 1))); do
        if ! map_has_slot "$i" && [[ ! -d $(slot_dir $i) ]]; then
            write_map_slot "$1" "$i"; ALLOC=$i; return 0
        fi
    done
    echo "agybox: no free slot (max $MAX_SLOTS)" >&2; return 1
}

make_identity() {  # $1=slot $2=name — created ONCE, kept stable
    local d etc uid
    d=$(slot_dir $1); etc=$d/etc
    mkdir -p "$etc" "$d/home"
    if [[ -f $etc/machine-id ]]; then     # stable identity: never regenerate
        if [[ ! -f $etc/mac ]]; then
            printf '02:%02x:%02x:%02x:%02x:%02x\n' \
                $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)) \
                $((RANDOM % 256)) $((RANDOM % 256)) > "$etc/mac"
        fi
        chown -R "$(agy_uid $1):$(agy_uid $1)" "$d/home" 2>/dev/null || true
        return 0
    fi
    uid=$(agy_uid $1)
    local hn mid
    hn="agybox-$(echo "$2" | tr -c 'a-zA-Z0-9' '-')-$(head -c4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    mid=$(head -c16 /dev/urandom | od -An -tx1 | tr -d ' \n')
    printf '%s\n' "$hn"                                        > "$etc/hostname"
    printf '127.0.0.1 localhost %s\n::1 localhost\n' "$hn"      > "$etc/hosts"
    printf '%s\n' "$mid"                                       > "$etc/machine-id"
    printf 'nameserver 1.1.1.1\n'                             > "$etc/resolv.conf"
    printf 'agy:x:%s:%s:agy:/home/agy:/bin/bash\n' "$uid" "$uid" > "$etc/passwd"
    printf 'agy:x:%s:\n' "$uid"                                > "$etc/group"
    printf 'passwd: files\ngroup: files\nhosts: files dns\n'   > "$etc/nsswitch.conf"
    # stable per-slot MAC: a fresh veth MAC on every restart looks like a NEW
    # device to upstream risk engines and forces re-verification
    if [[ ! -f $etc/mac ]]; then
        printf '02:%02x:%02x:%02x:%02x:%02x\n' \
            $((0x$(head -c1 /dev/urandom | od -An -tx1 | tr -d ' '))) \
            $((0x$(head -c1 /dev/urandom | od -An -tx1 | tr -d ' '))) \
            $((0x$(head -c1 /dev/urandom | od -An -tx1 | tr -d ' '))) \
            $((0x$(head -c1 /dev/urandom | od -An -tx1 | tr -d ' '))) \
            $((0x$(head -c1 /dev/urandom | od -An -tx1 | tr -d ' '))) > "$etc/mac"
    fi
    mkdir -p "$d/home/.gemini/antigravity-cli" "$d/home/.config"
    chown -R "$uid:$uid" "$d/home"
    chmod 700 "$d/home"
}

ensure_hw_profile() {  # $1=slot $2=name — stable fake hardware, ~0 bytes
    local d etc
    d=$(slot_dir $1); etc=$d/etc
    [[ -f $etc/meminfo && -f $etc/cpuinfo ]] && return 0
    python3 - "$etc" "$2" <<'PYH'
import glob, os, random, sys
etc, name = sys.argv[1], sys.argv[2]
r = random.SystemRandom()

# total RAM is one of the strongest "same machine" tells: never repeat it
# across slots either
used_mem = set()
for f in glob.glob(os.path.join(etc, "..", "..", "slot*/etc/meminfo")):
    try:
        for line in open(f):
            if line.startswith("MemTotal:"):
                used_mem.add(int(line.split()[1]))
                break
    except OSError:
        pass
mem_pool = [m for m in (8192, 16384, 32768, 12288, 24576) if m * 1024 not in used_mem]
mem_mb = r.choice(mem_pool or [8192, 16384, 32768])
models = [
    ("Intel(R) Core(TM) i7-1165G7 @ 2.80GHz", "GenuineIntel", 8),
    ("Intel(R) Core(TM) i5-1240P", "GenuineIntel", 16),
    ("Intel(R) Core(TM) i7-10750H CPU @ 2.60GHz", "GenuineIntel", 12),
    ("Intel(R) Core(TM) i7-9750H CPU @ 2.60GHz", "GenuineIntel", 12),
    ("AMD Ryzen 5 5600U with Radeon Graphics", "AuthenticAMD", 12),
    ("AMD Ryzen 7 4800H with Radeon Graphics", "AuthenticAMD", 16),
    ("AMD Ryzen 5 4600H with Radeon Graphics", "AuthenticAMD", 12),
    ("Intel(R) Core(TM) i7-11800H @ 2.30GHz", "GenuineIntel", 16),
]
# never mirror the host CPU, and never reuse another slot's model: a repeated
# model string is exactly the correlation signal we are trying to remove.
host_model = ""
try:
    for line in open("/proc/cpuinfo"):
        if line.startswith("model name"):
            host_model = line.split(":", 1)[1].strip()
            break
except OSError:
    pass
used = set()

for f in glob.glob(os.path.join(etc, "..", "..", "slot*/etc/cpuinfo")):
    try:
        with open(f) as fh:
            for line in fh:
                if line.startswith("model name"):
                    used.add(line.split(":", 1)[1].strip())
                    break
    except OSError:
        pass
pool = [m for m in models if m[0] != host_model and m[0] not in used]
if not pool:
    pool = [m for m in models if m[0] != host_model] or models
model, vendor, cores = r.choice(pool)
mhz = round(r.uniform(1800, 3200), 3)

total_kb = mem_mb * 1024
free_kb = int(total_kb * r.uniform(0.10, 0.30))
avail_kb = int(total_kb * r.uniform(0.35, 0.65))
buf_kb = int(total_kb * r.uniform(0.01, 0.04))
cached_kb = int(total_kb * r.uniform(0.20, 0.45))
swap_kb = 0

lines = [
    f"MemTotal:       {total_kb:8d} kB",
    f"MemFree:        {free_kb:8d} kB",
    f"MemAvailable:   {avail_kb:8d} kB",
    f"Buffers:        {buf_kb:8d} kB",
    f"Cached:         {cached_kb:8d} kB",
    "SwapCached:            0 kB",
    f"SwapTotal:      {swap_kb:8d} kB",
    "SwapFree:              0 kB",
    f"Dirty:              {int(total_kb*0.0002):8d} kB",
    f"Writeback:                0 kB",
    "AnonPages:                 0 kB",
    f"Mapped:             {int(total_kb*0.02):8d} kB",
    f"Shmem:              {int(total_kb*0.01):8d} kB",
    "Slab:                      0 kB",
    "PageTables:                0 kB",
    f"CommitLimit:    {int(total_kb*0.8):8d} kB",
    f"Committed_AS:   {int(total_kb*0.25):8d} kB",
]
open(etc + "/meminfo", "w").write("\n".join(lines) + "\n")

flags = ("fpu vme de pse tsc msr pae mce cx8 apic sep mtrr pge mca cmov pat pse36 "
         "clflush mmx fxsr sse sse2 ss ht syscall nx pdpe1gb rdtscp lm constant_tsc "
         "rep_good nopl xtopology cpuid pni pclmulqdq ssse3 fma cx16 pcid sse4_1 "
         "sse4_2 movbe popcnt aes xsave avx f16c rdrand lahf_lm abm 3dnowprefetch "
         "invpcid_single ssbd ibrs ibpb stibp fsgsbase bmi1 avx2 smep bmi2 erms "
         "invpcid rdseed adx smap clflushopt clwb sha_ni xsaveopt xsavec xgetbv1 "
         "arat umip pku ospke md_clear")
blocks = []
for i in range(cores):
    blocks.append("\n".join([
        f"processor\t: {i}",
        f"vendor_id\t: {vendor}",
        "cpu family\t: 25" if vendor == "AuthenticAMD" else "cpu family\t: 6",
        f"model\t\t: {r.randint(60, 160)}",
        f"model name\t: {model}",
        "stepping\t: 1",
        f"cpu MHz\t\t: {mhz}",
        "cache size\t: 512 KB",
        f"physical id\t: 0",
        f"siblings\t: {cores}",
        f"core id\t\t: {i // 2}",
        f"cpu cores\t: {max(1, cores // 2)}",
        f"flags\t\t: {flags}",
    ]))
open(etc + "/cpuinfo", "w").write("\n\n".join(blocks) + "\n")
PYH
    # timezone: keep the human's real one by default (a TZ that contradicts the
    # egress IP is itself a signal); override per slot with AGYBOX_TZ.
    if [[ ! -f $etc/timezone ]]; then
        echo "${AGYBOX_TZ:-$(cat /etc/timezone 2>/dev/null || echo Asia/Shanghai)}" > "$etc/timezone"
    fi
    if [[ ! -f $etc/localtime ]]; then
        cp "/usr/share/zoneinfo/$(cat "$etc/timezone")" "$etc/localtime" 2>/dev/null || \
            cp /etc/localtime "$etc/localtime"
    fi
    chmod 644 "$etc/meminfo" "$etc/cpuinfo" "$etc/timezone" "$etc/localtime"
}

start_netns() {  # $1=slot (idempotent)
    local i=$1 ns gw guest pref
    ns=$(ns_name $i); gw=$(gw_of $i); guest=$(guest_of $i); pref=$((50 + i))
    # healthy only if the namespace, its veth and the gateway address all exist
    if [[ -e /run/netns/$ns ]] && ip link show "$(host_link $i)" >/dev/null 2>&1 \
       && ip -4 addr show dev "$(host_link $i)" 2>/dev/null | grep -q "$gw/"; then
        return 0
    fi
    stop_netns "$i" 2>/dev/null || true    # clear leftovers from an unclean exit
    ip netns add "$ns"
    ip link add "$(host_link $i)" type veth peer name "$(peer_link $i)" netns "$ns"
    ip -n "$ns" link set lo up
    local mac
    mac=$(cat "$(slot_dir $i)/etc/mac" 2>/dev/null || true)
    [[ -n $mac ]] && ip -n "$ns" link set dev "$(peer_link $i)" address "$mac" 2>/dev/null || true
    ip -n "$ns" address add "$guest/30" dev "$(peer_link $i)"
    ip -n "$ns" link set "$(peer_link $i)" up
    ip -n "$ns" route add default via "$gw" dev "$(peer_link $i)" onlink
    ip netns exec "$ns" nft -f - <<EOF
table inet agybox_out {
  chain translate {
    type nat hook output priority -100; policy accept;
    meta skuid $(egr_uid $i) return
    ip daddr 127.0.0.0/8 return
    meta l4proto udp udp dport 53 redirect to :1053
    meta l4proto tcp tcp dport 53 redirect to :1053
    meta l4proto tcp redirect to :1080
  }
  chain restrict {
    type filter hook output priority 0; policy drop;
    oifname "lo" accept
    ct status dnat accept
    meta skuid $(egr_uid $i) ip daddr $gw tcp dport $UPLINK_PORT accept
  }
  chain inbound {
    type filter hook input priority 0; policy drop;
    iifname "lo" accept
    ct state established,related accept
  }
}
EOF
    # host side: per-slot input chain — only the uplink port is reachable
    nft list table inet agybox_host >/dev/null 2>&1 || nft add table inet agybox_host
    if ! nft list chain inet agybox_host "in_slot$i" >/dev/null 2>&1; then
        nft add chain inet agybox_host "in_slot$i" "{ type filter hook input priority -20; policy accept; }"
    fi
    nft add rule inet agybox_host "in_slot$i" iifname "$(host_link $i)" ip daddr "$gw" tcp dport "$UPLINK_PORT" accept
    nft add rule inet agybox_host "in_slot$i" iifname "$(host_link $i)" drop
    ip address add "$gw/30" dev "$(host_link $i)"
    ip link set "$(host_link $i)" up
    [[ -w /proc/sys/net/ipv4/conf/$(host_link $i)/rp_filter ]] && \
        echo 2 > "/proc/sys/net/ipv4/conf/$(host_link $i)/rp_filter" || true
    # bypass transparent-proxy TUN policy routes (Clash/Mihomo fake-ip range)
    ip -4 rule del pref "$pref" to "$guest/32" lookup main 2>/dev/null || true
    ip -4 rule del pref "$pref" from "$guest/32" lookup main 2>/dev/null || true
    ip -4 rule add pref "$pref" to "$guest/32" lookup main
    ip -4 rule add pref "$pref" from "$guest/32" lookup main
    mkdir -p "/etc/netns/$ns"
    printf 'nameserver 1.1.1.1\n' > "/etc/netns/$ns/resolv.conf"
}

stop_netns() {  # $1=slot — removes ONLY this slot's rules
    local i=$1 ns pref
    ns=$(ns_name $i); pref=$((50 + i))
    [[ -e /run/netns/$ns ]] && ip netns del "$ns"
    # deleting the ns usually takes the veth peer with it; when it does not the
    # host link survives with its address and blocks the next create
    if ip link show "$(host_link $i)" >/dev/null 2>&1; then
        ip link del "$(host_link $i)" 2>/dev/null || true
    fi
    if nft list chain inet agybox_host "in_slot$i" >/dev/null 2>&1; then
        nft flush chain inet agybox_host "in_slot$i"
        nft delete chain inet agybox_host "in_slot$i"
    fi
    ip -4 rule del pref "$pref" to "$(guest_of $i)/32" lookup main 2>/dev/null || true
    ip -4 rule del pref "$pref" from "$(guest_of $i)/32" lookup main 2>/dev/null || true
    rm -rf "/etc/netns/$ns"
}

relays_alive() {  # $1=slot — functional probe, never trusts pidfiles
    local i=$1 ns gw
    ns=$(ns_name $i); gw=$(gw_of $i)
    [[ -e /run/netns/$ns ]] || return 1
    ip netns exec "$ns" python3 -c '
import socket, sys
try:
    socket.create_connection(("127.0.0.1", 1080), 1.5).close()
except OSError:
    sys.exit(1)' 2>/dev/null || return 1
    python3 -c '
import socket, sys
try:
    socket.create_connection((sys.argv[1], int(sys.argv[2])), 1.5).close()
except OSError:
    sys.exit(1)' "$gw" "$UPLINK_PORT" 2>/dev/null || return 1
}

start_relays() {  # $1=slot $2=up_host $3=up_port [$4=user $5=pass]
    local i=$1 ns gw
    ns=$(ns_name $i); gw=$(gw_of $i)
    mkdir -p "$STORE/logs" "$RUN"
    install_lib "$i"
    # transient systemd units: a plain nohup child dies with the caller's
    # session cgroup, which silently cut the slot network whenever the
    # invoking shell/agent went away
    systemctl stop "${NETPREFIX}-relay-slot$i.service" >/dev/null 2>&1 || true
    systemctl stop "${NETPREFIX}-uplink-slot$i.service" >/dev/null 2>&1 || true
    systemctl reset-failed "${NETPREFIX}-relay-slot$i.service" >/dev/null 2>&1 || true
    systemctl reset-failed "${NETPREFIX}-uplink-slot$i.service" >/dev/null 2>&1 || true
    systemd-run --unit="${NETPREFIX}-relay-slot$i" --collect --quiet \
        --property=Restart=always --property=RestartSec=2 \
        ip netns exec "$ns" setpriv --reuid="$(egr_uid $i)" --regid="$(egr_uid $i)" \
        --clear-groups python3 "$RUN/lib/slot$i/slot_relay.py" "$gw" "$UPLINK_PORT" \
        || { echo "agybox: cannot start slot relay" >&2; return 1; }
    systemd-run --unit="${NETPREFIX}-uplink-slot$i" --collect --quiet \
        --property=Restart=always --property=RestartSec=2 \
        python3 /usr/local/lib/agybox/host_uplink.py "$gw" "$UPLINK_PORT" "$2" "$3" "${4:-}" "${5:-}" \
        || { echo "agybox: cannot start host uplink" >&2; return 1; }
    sleep 1.2
    relays_alive "$i" || { echo "agybox: slot network did not come up" >&2; return 1; }
}

stop_relays() {  # $1=slot
    local i=$1
    systemctl stop "${NETPREFIX}-relay-slot$i.service" >/dev/null 2>&1 || true
    systemctl stop "${NETPREFIX}-uplink-slot$i.service" >/dev/null 2>&1 || true
    systemctl reset-failed "${NETPREFIX}-relay-slot$i.service" >/dev/null 2>&1 || true
    systemctl reset-failed "${NETPREFIX}-uplink-slot$i.service" >/dev/null 2>&1 || true
    rm -f "$RUN/relay-slot$i.pid" "$RUN/uplink-slot$i.pid"
    # processes from before the systemd migration hold 1080/3128; a new unit
    # would fail to bind and exit silently, leaving a stale-but-working slot
    local gw; gw=$(gw_of "$i")
    pkill -f "slot_relay.py $gw " 2>/dev/null || true
    pkill -f "host_uplink.py $gw $UPLINK_PORT" 2>/dev/null || true
    sleep 0.4
    return 0
}

ensure_slot() {  # $1=name $2=up_host $3=up_port [$4=user $5=pass] -> sets ENSURED
    local i d meta_up
    ENSURED=""
    alloc_slot "$1" || return 1
    i=$ALLOC
    d=$(slot_dir $i)
    make_identity "$i" "$1"
    ensure_hw_profile "$i" "$1"
    start_netns "$i"
    meta_up=""
    [[ -f $d/meta.json ]] && meta_up=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["upstream"])' "$d/meta.json" 2>/dev/null || true)
    local want="socks5://$2:$3"
    if [[ $meta_up == "$want" ]] && relays_alive "$i"; then
        ENSURED=$i; return 0
    fi
    stop_relays "$i"; sleep 0.3
    start_relays "$i" "$2" "$3" "${4:-}" "${5:-}"
    python3 - "$d/meta.json" "$i" "$want" "$(gw_of $i)" "$(guest_of $i)" "$(agy_uid $i)" \
        "${4:-}" "${5:-}" <<'PYM'
import json, os, sys
path, slot, up, gw, guest, uid, user, pw = sys.argv[1:9]
meta = {"slot": int(slot), "upstream": up, "gateway": gw, "guest": guest,
        "uid": int(uid), "user": user, "pass": pw}
os.makedirs(os.path.dirname(path), exist_ok=True)
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(meta, f)
PYM
    printf '%s\n' "$1" > "$d/name"
    ENSURED=$i
}

proxy_cfg_for_profile() {  # $1=profile -> "host port user pass"
    local db="$AGYSTORE/proxy.json"
    [[ -f $db ]] || { echo "agybox: no $db — run 'agy-switch proxy add' first" >&2; return 1; }
    python3 - "$db" "$1" <<'PY'
import json, sys
db, profile = json.load(open(sys.argv[1])), sys.argv[2]
name = (db.get("bindings") or {}).get(profile)
if name is None:
    sys.exit(f"agybox: profile '{profile}' is not bound — run 'agy-switch proxy bind {profile} <proxy>'")
cfg = (db.get("proxies") or {}).get(name)
if cfg is None:
    sys.exit(f"agybox: profile '{profile}' binds missing proxy '{name}'")
proto = (cfg.get("protocol") or "").lower()
if proto not in ("socks5", "socks5h"):
    sys.exit(f"agybox: proxy '{name}' is {proto or 'http'} — agybox requires SOCKS5")
print(cfg.get("host",""), cfg.get("port",""), cfg.get("username") or "", cfg.get("password") or "")
PY
}

copy_credential() {  # $1=profile $2=slot — opaque byte copy, never printed
    local src="$AGYSTORE/profiles/$1.json" dst uid
    if [[ ! -s $src ]]; then
        # no snapshot (agy >=1.5.21 keeps creds in the keyring, not files):
        # keep whatever credential already lives in the slot HOME so an
        # in-slot `agy login` can populate it
        echo "agybox: no profile snapshot '$1' — keeping existing slot token" >&2
        return 0
    fi
    uid=$(agy_uid $2)
    dst="$(slot_dir $2)/home/.gemini/antigravity-cli/antigravity-oauth-token"
    cat "$src" > "$dst"          # byte-for-byte; contents never parsed or logged
    chown "$uid:$uid" "$dst"; chmod 600 "$dst"
}

enter_slot() {  # $1=slot mode; rest -> agy args
    local i=$1 mode=$2; shift 2
    local d etc uid ns hn
    d=$(slot_dir $i); etc=$d/etc; uid=$(agy_uid $i); ns=$(ns_name $i)
    ensure_hw_profile "$i" ""      # idempotent: older slots get one on demand
    hn=$(<"$etc/hostname")
    local -a cmd=(agy "$@")
    [[ $mode == shell ]] && cmd=(bash -i "$@")
    # Mount the caller's project at its ORIGINAL absolute path so `agy -p` sees
    # the same files it would on the host. Never bind $HOME or / (too broad).
    local wd="${AGYBOX_WORKDIR:-$PWD}"
    # Run as the workspace owner: agy must be able to write where the human
    # writes, and files it creates should belong to that user. Falls back to
    # the slot uid for paths we cannot stat.
    local runuid=$uid rungid=$uid
    if [[ -d $wd ]]; then
        local _o
        _o=$(stat -c '%u:%g' "$wd" 2>/dev/null || true)
        [[ -n $_o ]] && { runuid=${_o%%:*}; rungid=${_o##*:}; }
    fi
    if [[ $(stat -c %u "$d/home" 2>/dev/null) != "$runuid" ]]; then
        chown -R "$runuid:$rungid" "$d/home" 2>/dev/null || true
    fi
    local -a workargs=(--chdir /home/agy)
    local -a pathargs=()
    if [[ -d $wd && $wd != / && $wd != "$HOME" && $wd != /root* \
          && $wd != /var/lib/agybox* && $wd != /etc* && $wd != /usr* && $wd != /boot* ]]; then
        # recreate the ancestors with world-traversable perms: bwrap creates
        # missing parents as root 0700 and the dropped uid then cannot enter
        local anc=$wd
        local -a anc_list=()
        while [[ $anc != / && $anc != . ]]; do
            anc=$(dirname "$anc")
            anc_list=("$anc" "${anc_list[@]}")
        done
        local a
        for a in "${anc_list[@]}"; do
            pathargs+=(--perms 0755 --dir "$a")
        done
        workargs=(--bind "$wd" "$wd" --chdir "$wd")
    elif [[ -d $wd && $wd != / ]]; then
        echo "agybox: '$wd' is too broad to bind (home/system path); running in /home/agy" >&2
    fi
    # keep sched affinity consistent with the fake cpuinfo: nproc reads the
    # affinity mask, /proc/cpuinfo is ours — a mismatch is a signal by itself.
    # host parity: expose the caller's home at its real path so MCP servers,
    # tool binaries and project paths behave exactly as on the host. The
    # sandbox already runs as that same uid, so permissions are identical.
    local host_home
    host_home=$(getent passwd "$runuid" 2>/dev/null | cut -d: -f6)
    [[ -n $host_home && -d $host_home ]] || host_home="$HOME"
    # Host sharing is OPT-IN (default: no host paths inside the sandbox).
    #   AGYBOX_MOUNT_HOME=1  bind the home at its real path (implies MCP share)
    #   AGYBOX_SHARE_MCP=1   share ~/.gemini/config + the MCP cache
    #   AGYBOX_SHARE_SKILLS=1 share skills/ only
    local -a hostargs=()
    if [[ ${AGYBOX_SHARE_MCP:-0} == 1 || ${AGYBOX_MOUNT_HOME:-0} == 1 ]]; then
        hostargs+=(--bind-try "$host_home/.gemini/config" /home/agy/.gemini/config
                   --bind-try "$host_home/.gemini/antigravity-cli/mcp" /home/agy/.gemini/antigravity-cli/mcp
                   --bind-try "$host_home/.gemini/antigravity-cli/plugin_data" /home/agy/.gemini/antigravity-cli/plugin_data)
    fi
    if [[ ${AGYBOX_SHARE_SKILLS:-0} == 1 || ${AGYBOX_SHARE_MCP:-0} == 1 || ${AGYBOX_MOUNT_HOME:-0} == 1 ]]; then
        hostargs+=(--bind-try "$host_home/.gemini/antigravity-cli/skills" /home/agy/.gemini/antigravity-cli/skills)
    fi
    if [[ ${AGYBOX_MOUNT_HOME:-0} == 1 ]]; then
        hostargs+=(--bind-try "$host_home" "$host_home")
    fi
    local cores
    cores=$(grep -c '^processor' "$etc/cpuinfo")
    # bwrap runs as root so it can bind a source under the user's 0700 home;
    # the uid drop happens INSIDE the sandbox, right before agy.
    exec ip netns exec "$ns" taskset -c "0-$((cores - 1))" \
        bwrap \
        --ro-bind /usr /usr \
        --symlink usr/lib /lib --symlink usr/bin /bin \
        --symlink usr/lib64 /lib64 --symlink usr/sbin /sbin \
        --perms 0755 --dir /etc \
        --ro-bind /etc/ssl /etc/ssl \
        --ro-bind-try /etc/ca-certificates /etc/ca-certificates \
        --ro-bind-try /etc/pki /etc/pki \
        --ro-bind /usr/lib/os-release /etc/os-release \
        --ro-bind "$etc/localtime" /etc/localtime \
        --ro-bind "$etc/hostname" /etc/hostname \
        --ro-bind "$etc/hosts" /etc/hosts \
        --ro-bind "$etc/machine-id" /etc/machine-id \
        --ro-bind "$etc/resolv.conf" /etc/resolv.conf \
        --ro-bind "$etc/passwd" /etc/passwd \
        --ro-bind "$etc/group" /etc/group \
        --ro-bind "$etc/nsswitch.conf" /etc/nsswitch.conf \
        --proc /proc --dev /dev --tmpfs /dev/shm --tmpfs /tmp --dir /run \
        --ro-bind "$etc/meminfo" /proc/meminfo \
        --ro-bind "$etc/cpuinfo" /proc/cpuinfo \
        --perms 0755 --dir /home \
        --bind "$d/home" /home/agy \
        "${hostargs[@]}" \
        --unshare-pid --unshare-ipc --unshare-uts --die-with-parent \
        --clearenv \
        --hostname "$hn" \
        --setenv HOME /home/agy --setenv USER agy --setenv LOGNAME agy \
        --setenv SHELL /bin/bash \
        --setenv PATH /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        --setenv TERM "${TERM:-xterm-256color}" \
        --setenv TZ "$(<"$etc/timezone")" \
        --setenv http_proxy socks5://127.0.0.1:1080 \
        --setenv https_proxy socks5://127.0.0.1:1080 \
        --setenv all_proxy socks5://127.0.0.1:1080 \
        --setenv HTTP_PROXY socks5://127.0.0.1:1080 \
        --setenv HTTPS_PROXY socks5://127.0.0.1:1080 \
        --setenv ALL_PROXY socks5://127.0.0.1:1080 \
        --setenv NO_PROXY localhost,127.0.0.1,::1 \
        --setenv no_proxy localhost,127.0.0.1,::1 \
        "${pathargs[@]}" \
        "${workargs[@]}" \
        /usr/bin/setpriv --reuid="$runuid" --regid="$rungid" --clear-groups \
        "${cmd[@]}"
}

ensure_slot_up() {  # $1=slot — repair netns/relays for an existing slot
    local i=$1 meta up host port user pw alive
    meta=$(slot_dir "$i")/meta.json
    [[ -f $meta ]] || return 1
    read -r up host port user pw <<EOF
$(python3 -c 'import json,sys
m=json.load(open(sys.argv[1]))
u=m.get("upstream","").replace("socks5://","")
h,p=u.rsplit(":",1)
print(u, h, p, m.get("user",""), m.get("pass",""))' "$meta")
EOF
    make_identity "$i" ""
    ensure_hw_profile "$i" ""
    start_netns "$i" || return 1
    if ! relays_alive "$i"; then
        stop_relays "$i" 2>/dev/null || true
        start_relays "$i" "$host" "$port" "$user" "$pw" || return 1
    fi
    return 0
}

cmd_setup() {  # name socks_host socks_port [user pass]
    ensure_slot "$@" || return 1
    echo "agybox: slot $ENSURED ready ($1) -> socks5://$2:$3"
}

slot_name_of() {  # $1=slot -> profile name recorded at setup time
    local f
    f=$(slot_dir "$1")/name
    [[ -f $f ]] && cat "$f"
}

slot_is_setup() {  # $1=name -> echoes slot if a slot was created for it
    local i
    i=$(read_map_slot "$1")
    [[ $i =~ ^[0-9]+$ ]] || return 1
    [[ -f $(slot_dir "$i")/meta.json ]] || return 1
    echo "$i"
}

cmd_import() {  # import <name> — copy the user's existing credential into the slot
    local name=$1 src=${AGYBOX_IMPORT_SRC:-} i uid d dst
    i=$(slot_is_setup "$name") || { echo "agybox: no slot for '$name' (run setup first)" >&2; return 1; }
    [[ -n $src && -s $src ]] || { echo "agybox: no credential source" >&2; return 1; }
    uid=$(agy_uid "$i"); d=$(slot_dir "$i")
    dst="$d/home/.gemini/antigravity-cli/antigravity-oauth-token"
    mkdir -p "$(dirname "$dst")"
    install -m 600 -o "$uid" -g "$uid" "$src" "$dst"
    rm -f "$src"
    echo "agybox: imported credential into slot $i ($(stat -c %s "$dst") bytes) — no OAuth needed"
    echo "        note: this account's login was ORIGINALLY done on the host; Google has"
    echo "        already seen that pairing. For a fresh account, log in inside the slot."
}

cmd_login() {  # login <name> — OAuth happens INSIDE the slot (IP + fingerprint)
    local name=$1 i ns
    shift || true
    i=$(slot_is_setup "$name") || {
        cat >&2 <<EOF
agybox: no slot named '$name' yet — create it FIRST, with the account's egress:
  agybox.sh setup $name <socks5_host> <socks5_port> [user] [pass]
Then:  agybox.sh login $name
EOF
        return 1
    }
    ensure_slot_up "$i" || return 1
    ns=$(ns_name "$i")
    echo "agybox: logging in inside slot $i ($(guest_of $i)) — the OAuth request" >&2
    echo "        and the session will leave from this slot's proxy, not your host." >&2
    echo "        open the printed URL with:  agybox.sh browser $name '<url>'" >&2
    echo "        (a browser in the slot, so the localhost callback lands here too)" >&2
    enter_slot "$i" agy "$@"
}

cmd_browser() {  # browser <name> [url] [--launch]
    # SAFETY: this command never touches the user's real Chrome profile, and by
    # default it does NOT launch anything either — it prints the exact command
    # so the human runs it themselves. Launching a browser that will handle a
    # Google login is a decision the human makes, not the tool.
    local name=$1 url=${2:-} launch=0 i ns uid d
    [[ ${3:-} == --launch ]] && launch=1
    i=$(slot_is_setup "$name") || { echo "agybox: no slot for '$name'" >&2; return 1; }
    ns=$(ns_name "$i"); uid=$(agy_uid "$i"); d="$(slot_dir "$i")/home/.browser"
    local -a cmd=(ip netns exec "$ns" setpriv --reuid="$uid" --regid="$uid" --clear-groups
                  env HOME="$(slot_dir "$i")/home" DISPLAY="${DISPLAY:-}"
                  google-chrome-stable --user-data-dir="$d" --no-first-run
                  --no-default-browser-check --new-window "$url")
    if (( ! launch )); then
        echo "# 在你自己终端里执行（会弹出一个全新的、只属于这个槽的 Chrome）：" >&2
        printf 'sudo'; printf ' %q' "${cmd[@]}"; printf '\n'
        echo "# 注意：这是槽内独立 profile，不含你日常 Chrome 的任何登录态；" >&2
        echo "#       但登录后该 profile 目录 root 可读，OAuth 完成可整目录删除。" >&2
        return 0
    fi
    command -v google-chrome-stable >/dev/null || { echo "agybox: chrome not found" >&2; return 1; }
    mkdir -p "$d"; chown -R "$uid:$uid" "$d"
    exec "${cmd[@]}"
}

cmd_run() {  # run <profile> [--shell] [agy args...]
    local profile=$1 mode=agy; shift
    [[ ${1:-} == --shell ]] && { mode=shell; shift; }
    local cfg i
    # a slot created by `setup` carries its own upstream: no agy-switch needed
    i=$(slot_is_setup "$profile") || i=""
    if [[ -n $i ]]; then
        ensure_slot_up "$i" || return 1
    else
        cfg=$(proxy_cfg_for_profile "$profile") || return 1
        read -r up_host up_port up_user up_pass <<< "$cfg"
        ensure_slot "$profile" "$up_host" "$up_port" "$up_user" "$up_pass" || return 1
        i=$ENSURED
        copy_credential "$profile" "$i"
    fi
    echo "agybox: slot $i ready" >&2
    enter_slot "$i" "$mode" "$@"
}

slot_token_stale() {  # $1=slot — true when the access token is expired/absent
    local f
    f="$(slot_dir "$1")/home/.gemini/antigravity-cli/antigravity-oauth-token"
    [[ -f $f ]] || return 0
    python3 - "$f" <<'TOK'
import datetime, json, sys
try:
    d = json.load(open(sys.argv[1]))
    t = d.get("token", d)
    exp = t.get("expiry")
    if not exp:
        sys.exit(0)
    dt = datetime.datetime.fromisoformat(exp.replace("Z", "+00:00"))
    now = datetime.datetime.now(dt.tzinfo)
    sys.exit(0 if dt - now < datetime.timedelta(seconds=120) else 1)
except Exception:
    sys.exit(0)
TOK
}

warm_slot() {  # $1=slot $2=name — refresh the token before a print-mode call
    slot_token_stale "$1" || return 0
    # agy does not retry a failed refresh in print mode: it drops into an
    # interactive OAuth flow and dies after 60s. Refresh deliberately first.
    local attempt
    for attempt in 1 2; do
        ( AGYBOX_WORKDIR="${AGYBOX_WORKDIR:-$PWD}" cmd_run "$2" --shell -c 'agy models >/dev/null 2>&1' \
          ) >/dev/null 2>&1 || true
        slot_token_stale "$1" || return 0
        sleep 2
    done
    echo "agybox: credential refresh failed (network?) — retry, or log in again with 'agybox login $2'" >&2
    return 1
}

cmd_ask() {  # ask <slot> <prompt> — non-interactive call inside the slot
    local slot=$1; shift
    [[ -n $slot && $# -gt 0 ]] || { echo "usage: agybox.sh ask <slot> <prompt>" >&2; return 2; }
    local si
    si=$(slot_is_setup "$slot") || si=""
    [[ -n $si ]] && { warm_slot "$si" "$slot" || return 1; }
    cmd_run "$slot" -p "$*"
}

cmd_list() {  # list — slot names, one per line (fzf-friendly)
    local i n
    for i in $(seq 0 $((MAX_SLOTS - 1))); do
        [[ -d $(slot_dir "$i") ]] || continue
        n=$(cat "$(slot_dir "$i")/name" 2>/dev/null || true)
        [[ -n $n ]] && echo "$n"
    done
}

pick_slot() {  # resolve a slot interactively when the caller omitted it
    local names count
    names=$(cmd_list)
    [[ -n $names ]] || { echo "agybox: no slots configured" >&2; return 1; }
    count=$(printf '%s\n' "$names" | wc -l)
    if [[ $count -eq 1 ]]; then
        printf '%s\n' "$names"
        return 0
    fi
    if command -v fzf >/dev/null 2>&1 && [[ -e /dev/tty ]]; then
        printf '%s\n' "$names" | fzf --prompt="agy> " --height=40% --reverse --select-1 2>/dev/tty
        return 0
    fi
    echo "agybox: multiple slots — pass one of: $(printf '%s ' $names)" >&2
    return 1
}

cmd_export() {  # export <slot> <session-id|prefix> [outdir]
    local name=$1 sess=${2:-} out=${3:-}
    [[ -n $sess ]] || { echo "usage: agybox.sh export <slot> <session-id|prefix> [outdir]" >&2; return 2; }
    local i
    i=$(slot_is_setup "$name") || { echo "agybox: no slot '$name'" >&2; return 1; }
    local base; base="$(slot_dir "$i")/home/.gemini/antigravity-cli"
    local hit
    hit=$(ls -d "$base"/brain/"$sess"* 2>/dev/null | head -1)
    [[ -n $hit ]] || hit=$(ls "$base"/conversations/"$sess"*.db 2>/dev/null | head -1 | sed 's|\.db$||')
    [[ -n $hit ]] || { echo "agybox: no session matching '$sess' in slot $i" >&2; return 1; }
    local id; id=$(basename "$hit"); id=${id%.db}
    out=${out:-./agybox-export-$id}
    mkdir -p "$out"
    local logdir="$base/brain/$id/.system_generated/logs"
    [[ -f $logdir/transcript.jsonl ]] && cp "$logdir/transcript.jsonl" "$out/transcript.jsonl"
    [[ -f $logdir/transcript_full.jsonl ]] && cp "$logdir/transcript_full.jsonl" "$out/transcript_full.jsonl"
    [[ -f $base/conversations/$id.db ]] && cp "$base/conversations/$id.db" "$out/conversation.db"
    python3 - "$out/transcript.jsonl" "$out/transcript.md" "$id" <<'EXP'
import json, os, sys
src, dst, sid = sys.argv[1], sys.argv[2], sys.argv[3]
if not os.path.exists(src):
    sys.exit("no transcript.jsonl in this session")
out = ["# conversation %s" % sid, ""]
for line in open(src, encoding="utf-8", errors="replace"):
    line = line.strip()
    if not line:
        continue
    try:
        d = json.loads(line)
    except ValueError:
        continue
    t = d.get("type")
    when = (d.get("created_at") or "")[:19].replace("T", " ")
    content = (d.get("content") or "").strip()
    if t == "USER_INPUT":
        out += ["", "## User · %s" % when, "", content]
    elif t == "PLANNER_RESPONSE":
        usage = ""
        if d.get("output_tokens"):
            usage = " _(%s in / %s out)_" % (d.get("input_tokens", 0), d.get("output_tokens"))
        out += ["", "## Assistant · %s%s" % (when, usage), "", content]
    else:
        tools = d.get("tool_calls") or []
        names = [c.get("name") for c in tools if isinstance(c, dict) and c.get("name")]
        label = "step"
        if names:
            label = "tool: " + ", ".join(names)
        body = content[:400].replace("\n", " ")
        out += ["", "<sub>%s · %s%s</sub>" % (when, label,
                (" — " + body) if body else "")]
open(dst, "w", encoding="utf-8").write("\n".join(out) + "\n")
print("wrote", dst)
EXP
    chown -R "${SUDO_UID:-$(id -u)}:${SUDO_GID:-$(id -g)}" "$out" 2>/dev/null || true
    echo "agybox: exported session $id -> $out"
    ls -1 "$out"
}

cmd_quota() {  # quota [slot] — official quota via agy's own /usage
    local name=${1:-jp2}
    slot_is_setup "$name" >/dev/null || { echo "agybox: no slot '$name'" >&2; return 1; }
    cmd_run "$name" -p '/usage' | python3 -c '
import sys, datetime
rows = []
for line in sys.stdin:
    parts = line.rstrip("\n").split("\t")
    if len(parts) < 4 or not parts[2].endswith("%"):
        continue
    grp, win, pct, reset = parts[0], parts[1], parts[2], parts[3]
    if reset.startswith("1970"):
        reset_s = "-"
    else:
        try:
            dt = datetime.datetime.strptime(reset, "%Y-%m-%dT%H:%M:%SZ")
            reset_s = dt.replace(tzinfo=datetime.timezone.utc).astimezone().strftime("%m-%d %H:%M")
        except ValueError:
            reset_s = reset
    rows.append((grp, win, pct, reset_s))
if not rows:
    sys.exit("no quota rows returned")
w1 = max(len(r[0]) for r in rows) + 2
w2 = max(len(r[1]) for r in rows) + 2
for grp, win, pct, reset_s in rows:
    print("%-*s%-*s%5s   reset %s" % (w1, grp, w2, win, pct, reset_s))
'
}

cmd_teardown() {
    local target=${1:-all} i
    if [[ $target == all ]]; then
        for i in $(seq 0 $((MAX_SLOTS - 1))); do
            [[ -e /run/netns/$(ns_name $i) ]] || continue
            stop_relays "$i"; stop_netns "$i"
            echo "agybox: slot $i torn down"
        done
        return 0
    fi
    if [[ $target =~ ^slot([0-9]+)$ ]]; then
        i=${target#slot}; stop_relays "$i"; stop_netns "$i"
        echo "agybox: slot $i torn down"; return 0
    fi
    i=$(read_map_slot "$target")
    [[ $i =~ ^[0-9]+$ ]] || { echo "agybox: no slot named '$target'" >&2; return 1; }
    stop_relays "$i"; stop_netns "$i"
    echo "agybox: slot $i ($target) torn down"
}

cmd_status() {
    local i n
    echo "agybox slots (net $NETBASE.0/24, uplink :$UPLINK_PORT):"
    for i in $(seq 0 $((MAX_SLOTS - 1))); do
        if [[ -e /run/netns/$(ns_name $i) ]]; then
            n=$(cat "$(slot_dir "$i")/name" 2>/dev/null || echo "?")
            printf '  slot%d  %-10s %s\n' "$i" "$n" \
                "$(relays_alive "$i" && echo running || echo stopped)"
        fi
    done
    echo "ip rules:"; ip -4 rule show | grep "pref 5[0-9] " || echo "  (none)"
}

# leading options: agybox --mount-home --share-mcp <command> ...
while [[ ${1:-} == --* ]]; do
    case $1 in
        --mount-home)   AGYBOX_MOUNT_HOME=1; export AGYBOX_MOUNT_HOME ;;
        --share-mcp)    AGYBOX_SHARE_MCP=1; export AGYBOX_SHARE_MCP ;;
        --share-skills) AGYBOX_SHARE_SKILLS=1; export AGYBOX_SHARE_SKILLS ;;
        --share-all)    AGYBOX_MOUNT_HOME=1; export AGYBOX_MOUNT_HOME ;;
        --isolated)     AGYBOX_MOUNT_HOME=0; AGYBOX_SHARE_MCP=0; AGYBOX_SHARE_SKILLS=0
                        export AGYBOX_MOUNT_HOME AGYBOX_SHARE_MCP AGYBOX_SHARE_SKILLS ;;
        *) echo "agybox: unknown option $1" >&2; exit 2 ;;
    esac
    shift
done

case ${1:-} in
    list)     cmd_list ;;
    setup)    shift; cmd_setup "$@" ;;
    login)    shift; cmd_login "$@" ;;
    import)   shift; cmd_import "$@" ;;
    browser)  shift; cmd_browser "$@" ;;
    run)      shift; [[ -z ${1:-} ]] && set -- "$(pick_slot)" "$@"; cmd_run "$@" ;;
    ask)      shift
              # one argument == prompt (slot auto-picked); two+ == slot prompt...
              if [[ $# -eq 1 ]]; then set -- "$(pick_slot)" "$1"; fi
              cmd_ask "$@" ;;
    quota)    shift; [[ -z ${1:-} ]] && set -- "$(pick_slot)" "$@"; cmd_quota "$@" ;;
    export)   shift; cmd_export "$@" ;;
    status)   cmd_status ;;
    teardown) shift; cmd_teardown "${1:-all}" ;;
    *) sed -n '2,15p' "$0"; exit 2 ;;
esac
