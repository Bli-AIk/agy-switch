#!/usr/bin/env bash
# agybox offline acceptance — proves, without any real network egress:
#   1. two slots bound to different fake SOCKS5 upstreams each receive
#      ONLY their own slot's CONNECTs (transparent redirect + relay chain)
#   2. HTTP through slot N returns slot N's canned body  (data path works)
#   3. DNS resolves via the slot's SOCKS path to the fixture answer
#      (no DNS leak; remote resolution through the account proxy)
#   4. machine-id / hostname / UID / HOME differ per slot and from host
#   5. agy runs inside the sandbox
# Run: sudo bash accept.sh
set -euo pipefail

HERE=$(cd -- "$(dirname -- "$(readlink -f -- "$0")")" && pwd -P)
[[ $EUID == 0 ]] || exec sudo "$0" "$@"

TMP=$(mktemp -d /tmp/agybox-accept.XXXXXX)
# isolate from real slots: the acceptance store must never touch /var/lib/agybox
export AGYBOX_STORE=/var/lib/agybox-accept
export AGYBOX_RUN=/run/agybox-accept
# separate netns names + address range so acceptance can run while real slots
# are up (netns names are host-global, unlike the store)
export AGYBOX_NET_PREFIX=accbox
export AGYBOX_NETBASE=198.18.253
FIX_PIDS=()
cleanup() {
    bash "$HERE/agybox.sh" teardown all >/dev/null 2>&1 || true
    for pid in "${FIX_PIDS[@]:-}"; do kill "$pid" 2>/dev/null || true; done
    if (( FAIL > 0 )); then
        echo "accept: FAIL!=0 — logs kept under $TMP"
    else
        rm -rf "$TMP"
    fi
}
trap cleanup EXIT

PASS=0; FAIL=0
ok()   { echo "PASS $1"; PASS=$((PASS+1)); }
bad()  { echo "FAIL $1"; FAIL=$((FAIL+1)); }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi }

# --- fake agy-switch store: two profiles bound to two fake SOCKS proxies ---
G0=$AGYBOX_NETBASE.1     # slot 0 gateway
G1=$AGYBOX_NETBASE.5     # slot 1 gateway
mkdir -p "$TMP/profiles"
cat > "$TMP/proxy.json" <<EOF
{"version":3,"active":null,
 "proxies":{
   "fakeA":{"protocol":"socks5","host":"$G0","port":9050},
   "fakeB":{"protocol":"socks5","host":"$G1","port":9050}},
 "bindings":{"t_accA":"fakeA","t_accB":"fakeB"}}
EOF
printf '{"opaque-test-credential":true}' > "$TMP/profiles/t_accA.json"
printf '{"opaque-test-credential":true}' > "$TMP/profiles/t_accB.json"
export AGYBOX_AGYSTORE="$TMP"

# clean experimental state (agybox store holds only slot identities/pids)
bash "$HERE/agybox.sh" teardown all >/dev/null 2>&1 || true
rm -rf "$AGYBOX_STORE" "$AGYBOX_RUN"

echo "== bringing up two slots via 'agybox.sh run' =="
bash "$HERE/agybox.sh" run t_accA --version >/dev/null
bash "$HERE/agybox.sh" run t_accB --version >/dev/null
for s in 0 1; do
    if [[ ! -e /run/netns/accbox$s ]]; then
        echo "FATAL: slot $s did not come up — see /var/lib/agybox/logs/"
        bash "$HERE/agybox.sh" status >&2 || true
        exit 1
    fi
done
ok "both slots up (netns agybox0/1)" 'true'

# --- fake SOCKS5 endpoints on each slot's gateway ---
python3 "$HERE/accept-fixture-socks.py" "$G0" 9050 "$TMP/fa.log" "agybox-A-body" &
FIX_PIDS+=($!)
python3 "$HERE/accept-fixture-socks.py" "$G1" 9050 "$TMP/fb.log" "agybox-B-body" &
FIX_PIDS+=($!)
sleep 0.5

echo "== slot0 http egress (must traverse fakeA and return its body) =="
# strip host proxy env (pam_env injects http_proxy from /etc/environment);
# the slot's own redirect must be the ONLY path
STRIP=(env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY)
A=$(ip netns exec accbox0 "${STRIP[@]}" curl -s --max-time 10 http://203.0.113.10/ || true)
check "slot0 body from fakeA"            '[[ "$A" == "agybox-A-body" ]]'
B=$(ip netns exec accbox1 "${STRIP[@]}" curl -s --max-time 10 http://203.0.113.20/ || true)
check "slot1 body from fakeB"            '[[ "$B" == "agybox-B-body" ]]'

echo "== each slot reached ONLY its own upstream =="
check "fakeA saw slot0 CONNECT"          'grep -q "CONNECT 203.0.113.10:80" "$TMP/fa.log"'
check "fakeB saw slot1 CONNECT"          'grep -q "CONNECT 203.0.113.20:80" "$TMP/fb.log"'
check "fakeA never saw slot1 target"    '! grep -q "203.0.113.20" "$TMP/fa.log"'
check "fakeB never saw slot0 target"    '! grep -q "203.0.113.10" "$TMP/fb.log"'
check "slot0 never touched fakeB"       '! grep -q "$G1:9050" "$TMP/fa.log"'
check "slot1 never touched fakeA"       '! grep -q "$G0:9050" "$TMP/fb.log"'

echo "== DNS forced through the slot SOCKS path (no local resolver) =="
D=$(ip netns exec accbox0 "${STRIP[@]}" timeout 10 python3 -c \
    "import socket; print(socket.gethostbyname('agybox.test'))" 2>/dev/null || true)
check "slot0 DNS answer via fakeA"       '[[ "$D" == "1.2.3.4" ]]'
check "fakeA saw DNS CONNECT"            'grep -q "CONNECT 1.1.1.1:53" "$TMP/fa.log"'
check "fakeB saw no DNS from slot0"      '! grep -q "CONNECT 1.1.1.1:53" "$TMP/fb.log"'

echo "== SOCKS5 mode on :1080 (domain-preserving — the agy env-proxy path) =="
S5=$(ip netns exec accbox0 "${STRIP[@]}" timeout 10 python3 - <<'PY'
import socket, struct, time
def rx(s, n):
    d = b""
    while len(d) < n:
        c = s.recv(n - len(d))
        if not c: raise SystemExit(1)
        d += c
    return d
s = socket.create_connection(("127.0.0.1", 1080), timeout=5)
s.sendall(b"\x05\x01\x00"); assert rx(s, 2) == b"\x05\x00"
name = b"agybox.domain.test"
s.sendall(b"\x05\x01\x00\x03" + bytes([len(name)]) + name + struct.pack(">H", 80))
r = rx(s, 4); assert r[1] == 0, r
rx(s, 6)
s.sendall(b"GET / HTTP/1.0\r\nHost: agybox.domain.test\r\n\r\n")
time.sleep(0.5)
data = s.recv(4096).decode("latin-1", "replace")
print("BODY-OK" if "agybox-A-body" in data else data[:60])
PY
)
check "socks5 mode returns fakeA body"     '[[ "$S5" == *BODY-OK* ]]'
check "fakeA saw DOMAIN CONNECT"           'grep -q "CONNECT agybox.domain.test:80" "$TMP/fa.log"'
check "fakeB saw no domain CONNECT"       '! grep -q "agybox.domain.test" "$TMP/fb.log"'

echo "== idle stream survives (10s-timeout regression) =="
IDLE=$(ip netns exec accbox0 "${STRIP[@]}" timeout 60 python3 - <<'IDLE_PY' 2>/dev/null
import socket, struct, time
s = socket.create_connection(("127.0.0.1", 1080), timeout=10)
s.sendall(b"\x05\x01\x00"); s.recv(2)
name = b"idle.probe"
s.sendall(b"\x05\x01\x00\x03" + bytes([len(name)]) + name + struct.pack(">H", 90))
r = s.recv(4)
if r[1] != 0:
    raise SystemExit(1)
if r[3] == 1:
    s.recv(6)
elif r[3] == 3:
    n = s.recv(1)[0]; s.recv(n + 2)
else:
    s.recv(18)
s.settimeout(None)
time.sleep(20)
print(s.recv(16).decode() or "EMPTY")
IDLE_PY
)
check "idle 20s stream still delivered"   '[[ "$IDLE" == "IDLE-OK" ]]'

echo "== per-slot fingerprint isolation (inside bwrap) =="
FP_A=$(bash "$HERE/agybox.sh" run t_accA --shell -c \
    'printf "%s\n%s\n%s\n%s\n" "$(hostname)" "$(cat /etc/machine-id)" "$(id -u)" "$HOME"; agy --version' 2>/dev/null)
FP_B=$(bash "$HERE/agybox.sh" run t_accB --shell -c \
    'printf "%s\n%s\n%s\n%s\n" "$(hostname)" "$(cat /etc/machine-id)" "$(id -u)" "$HOME"; agy --version' 2>/dev/null)
HN_A=$(sed -n 1p <<<"$FP_A"); MID_A=$(sed -n 2p <<<"$FP_A")
UID_A=$(sed -n 3p <<<"$FP_A"); HOM_A=$(sed -n 4p <<<"$FP_A")
AGYV_A=$(sed -n 5p <<<"$FP_A")
HN_B=$(sed -n 1p <<<"$FP_B"); MID_B=$(sed -n 2p <<<"$FP_B")
UID_B=$(sed -n 3p <<<"$FP_B")
HOST_MID=$(cat /etc/machine-id 2>/dev/null || echo none)

check "hostnames differ per slot"        '[[ "$HN_A" != "$HN_B" ]]'
check "machine-ids differ per slot"      '[[ "$MID_A" != "$MID_B" ]]'
check "machine-id differs from host"     '[[ "$MID_A" != "$HOST_MID" && "$MID_B" != "$HOST_MID" ]]'
check "slot0 machine-id is hex32"        '[[ "$MID_A" =~ ^[0-9a-f]{32}$ ]]'
# the sandbox now runs as the WORKSPACE OWNER (so writes land as that user),
# not as a fixed per-slot uid
mkdir -p "$TMP/wsA" "$TMP/wsB"
chown 32001:32001 "$TMP/wsA" 2>/dev/null || true
chown 32003:32003 "$TMP/wsB" 2>/dev/null || true
UA=$( cd "$TMP/wsA" && bash "$HERE/agybox.sh" run t_accA --shell -c 'id -u' 2>/dev/null )
UB=$( cd "$TMP/wsB" && bash "$HERE/agybox.sh" run t_accB --shell -c 'id -u' 2>/dev/null )
check "sandbox runs as workspace owner (A=$UA B=$UB)" '[[ "$UA" == 32001 && "$UB" == 32003 ]]'
( cd "$TMP/wsA" && bash "$HERE/agybox.sh" run t_accA --shell -c 'echo ok > w.txt' >/dev/null 2>&1 )
check "workspace is writable as its owner" '[[ -f "$TMP/wsA/w.txt" && $(stat -c %u "$TMP/wsA/w.txt") == 32001 ]]'

check "HOME isolated in slot"            '[[ "$HOM_A" == "/home/agy" ]]'
check "agy runs inside sandbox"          '[[ "$AGYV_A" == *"1.5.21"* ]] || [[ "$AGYV_A" == agy* ]]'

echo "== hardware profile masking (A+) =="
hw() { bash "$HERE/agybox.sh" run "$1" --shell -c '
  printf "%s|%s|%s|%s\n" "$(awk "/MemTotal/{print \$2}" /proc/meminfo)" \
    "$(grep -m1 "model name" /proc/cpuinfo | cut -d: -f2 | xargs)" \
    "$(grep -c ^processor /proc/cpuinfo)" "$(nproc)"' 2>/dev/null; }
HW_A=$(hw t_accA); HW_B=$(hw t_accB)
MEM_A=$(cut -d'|' -f1 <<<"$HW_A"); MEM_B=$(cut -d'|' -f1 <<<"$HW_B")
CPU_A=$(cut -d'|' -f2 <<<"$HW_A"); CPU_B=$(cut -d'|' -f2 <<<"$HW_B")
CNT_A=$(cut -d'|' -f3 <<<"$HW_A"); NPROC_A=$(cut -d'|' -f4 <<<"$HW_A")
HOST_CPU=$(grep -m1 "model name" /proc/cpuinfo | cut -d: -f2 | xargs)
check "mem totals differ per slot"       '[[ -n "$MEM_A" && "$MEM_A" != "$MEM_B" ]]'
check "cpu models differ per slot"       '[[ -n "$CPU_A" && "$CPU_A" != "$CPU_B" ]]'
check "cpu models differ from host"      '[[ "$CPU_A" != "$HOST_CPU" && "$CPU_B" != "$HOST_CPU" ]]'
check "nproc matches fake cpuinfo count" '[[ "$CNT_A" == "$NPROC_A" ]]'

echo "== nft egress lock in place (fail-closed policy) =="
R=$(ip netns exec accbox0 nft list chain inet agybox_out restrict)
check "restrict chain policy drop"       'grep -q "policy drop" <<<"$R"'
check "only egress uid may bypass"       'grep -q "meta skuid" <<<"$R"'

echo
echo "PASS=$PASS FAIL=$FAIL (logs: $TMP kept until exit)"
[[ $FAIL == 0 ]]
