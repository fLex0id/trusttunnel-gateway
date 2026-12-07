#!/usr/bin/env bash
set -euo pipefail
source <(sed '$d' dist/hyt.sh)
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
ETC=$d
FW_LEDGER=$d/firewall
LOG=$d/log
touch "$LOG"
hy_valid_port 4433
if hy_valid_port 443; then exit 1; fi
if hy_valid_port 0443; then exit 1; fi
if hy_valid_port 65536; then exit 1; fi
echo "Reserved port and range validation: OK"
(
  CFG=()
  unset PORT
  srv_select_port </dev/null
  [[ $PORT == 443 ]]
  PORT=08443 srv_select_port </dev/null
  [[ $(PORT=08443; srv_select_port >/dev/null; echo "$PORT") == 8443 ]]
  for p in 0 65536 80 080 8008 1987 bad; do
    if srv_valid_port "$p"; then echo "Invalid foreign port accepted: $p"; exit 1; fi
  done
  srv_valid_port 443
  srv_valid_port 8443
  [[ $(srv_port_suffix 443) == "" && $(srv_port_suffix 8443) == :8443 ]]
  port_users(){ printf '%s %s\n' "$1" "$2" >>"$d/foreign-ports"; [[ $2 != 443 ]] || echo teleport; }
  PORT=8443
  srv_preflight_ports
  printf '%s\n' 'tcp 80' 'tcp 8443' 'udp 8443' >"$d/expected-ports"
  [[ $(cat "$d/expected-ports") == "$(cat "$d/foreign-ports")" ]]
  CFG=([PORT]=8443)
  srv_nginx_main | grep -F 'return 301 https://$host:8443$request_uri;' >/dev/null
  CFG=([PORT]=443)
  srv_nginx_main | grep -F 'return 301 https://$host$request_uri;' >/dev/null
)
echo "Foreign port selection, validation, preflight and redirect: OK"
# Firewall manager command harness: no actual changes on the runner.
fw_kind(){ echo firewalld; }
firewall-cmd() {
  printf '%s\n' "$*" >>"$d/calls"
  case "$*" in
    --get-zone-of-interface=*) echo public ;;
    *--query-port=443/tcp*) return 0 ;;
    *--permanent*--query-port=4433/udp*) [[ -e "$d/perm" ]] ;;
    *--permanent*--add-port=4433/udp*) touch "$d/perm" ;;
    *--permanent*--remove-port=4433/udp*) rm -f "$d/perm" ;;
    *--query-port=4433/udp*) [[ -e "$d/runtime" ]] ;;
    *--add-port=4433/udp*) touch "$d/runtime" ;;
    *--remove-port=4433/udp*) rm -f "$d/runtime" ;;
  esac
}
systemctl(){ return 0; }
ip(){ echo "1.1.1.1 via 192.0.2.1 dev eth0"; }
fw_open 443/tcp 4433/udp
grep -Fx 'firewalld-perm public 4433/udp' "$FW_LEDGER"
grep -Fx 'firewalld-runtime public 4433/udp' "$FW_LEDGER"
if grep -q '443/tcp' "$FW_LEDGER"; then exit 1; fi
fw_close 443/tcp 4433/udp
if grep -q -- '--remove-port=443/tcp' "$d/calls"; then exit 1; fi
grep -q -- '--remove-port=4433/udp' "$d/calls"
test ! -e "$d/perm" && test ! -e "$d/runtime"
touch "$d/runtime"
fw_open 4433/udp
grep -Fx 'firewalld-perm public 4433/udp' "$FW_LEDGER"
if grep -q '^firewalld-runtime' "$FW_LEDGER"; then exit 1; fi
fw_close 4433/udp
test ! -e "$d/perm" && test -e "$d/runtime"
echo "Firewalld owned rules only: OK"
fw_kind(){ echo ufw; }
ufw(){
  printf '%s\n' "$*" >>"$d/ufw"
  case "$*" in
    status) printf 'Status: active\n443/tcp ALLOW Anywhere\n' ;;
    'status numbered') printf 'Status: active\n[ 1] 443/tcp ALLOW IN Anywhere\n[ 2] 4433/udp ALLOW IN Anywhere # hyt-4433-udp\n[ 3] 4433/udp (v6) ALLOW IN Anywhere (v6) # hyt-4433-udp\n' ;;
  esac
}
fw_open 443/tcp 4433/udp
grep -Fx 'ufw - 4433/udp' "$FW_LEDGER"
fw_close 443/tcp 4433/udp
grep -Fx -- '--force delete 3' "$d/ufw"
grep -Fx -- '--force delete 2' "$d/ufw"
if grep -Fx -- '--force delete 1' "$d/ufw"; then exit 1; fi
echo "UFW owned numbered rules only: OK"
# Port hopping: range validation, foreign UDP listeners, generated rules.
hy_ephemeral(){ echo "32768 60999"; }
hy_hop_range 20000-30000
hy_hop_range 61000-65535
for r in 1000-2000 30000-33000 40000-50000 30000-20000 20000-20000 20000-70000 20000 '20000-30000;x'; do
  if hy_hop_range "$r"; then echo "Accepted invalid range $r"; exit 1; fi
done
ss(){ printf 'UNCONN 0 0 %s 0.0.0.0:*\n' 0.0.0.0:4433 127.0.0.1:20001 0.0.0.0:20002; }
test "$(hy_hop_busy 4000-30000 4433)" = '20002 '
HY_CONFIG=$d/sb.json
echo '{"dns":{"servers":[]}}' >"$HY_CONFIG"
id(){ echo 990; }
nft(){ cat >"$d/nft"; }
CFG=([HY_PORT]=4433)
hy_guard
if grep -q redirect "$d/nft"; then exit 1; fi
grep -Fx 'delete table ip hyt_hop' "$d/nft"
CFG[HY_HOP]=20000-30000
# A foreign UDP listener must prevent the rule from being installed.
if hy_guard; then echo "Foreign UDP listener accepted"; exit 1; fi
ss(){ printf 'UNCONN 0 0 %s 0.0.0.0:*\n' 0.0.0.0:4433 127.0.0.1:20001; }
hy_guard
grep -F 'udp dport 20000-30000 counter redirect to :4433' "$d/nft"
for r in '20000-30000 accept' 40000-50000 20000-20000 0100-2000 20000-70000; do
  CFG[HY_HOP]=$r
  if hy_guard; then echo "Invalid range accepted at apply: $r"; exit 1; fi
done
CFG[HY_HOP]=20000-30000
CFG[HY_PORT]=0443
if hy_guard; then echo "Reserved port accepted at apply"; exit 1; fi
unset -f id nft
echo "Port hopping validation and rules: OK"
# A dead tunnel must not roll back local changes, but still rejects changes that depend on it.
unit_up(){ return 0; }; ss(){ echo sing-box; }; nft(){ return 0; }; gw_exit_ip(){ return 1; }; sleep(){ :; }
CFG=([HY_PORT]=4433)
for c in del:phone obfs:none hop:off renew: enable: udp:block ru:disable; do
  hy_set_optional "${c%%:*}" "${c#*:}"
  gw_health >/dev/null 2>&1 || { echo "Rejected with tunnel down: $c"; exit 1; }
done
for c in install: endpoint: repin: components: udp:auto ru:enable ru:update; do
  hy_set_optional "${c%%:*}" "${c#*:}"
  if gw_health >/dev/null 2>&1; then echo "Accepted with tunnel down: $c"; exit 1; fi
done
tunnel_alive(){ return 0; }; hy_set_optional apply ''; test "$HY_TUNNEL_OPTIONAL" = 0
tunnel_alive(){ return 1; }; hy_set_optional apply ''; test "$HY_TUNNEL_OPTIONAL" = 1
unset -f unit_up ss nft gw_exit_ip sleep tunnel_alive
echo "Tunnel-independent changes: OK"
# Client links with and without port hopping, produced by the embedded Python.
CONF=$d/tt.conf; LIB=$d/lib; PY=$LIB/tt.py; export TT_ETC=$d
py_install
conf_set HY_HOST gw.example.test HY_PORT 4433 HY_MODE salamander HY_HOP ''
py hy init phone
test "$(hy_links phone 2>/dev/null | wc -l)" = 1
conf_set HY_HOP 20000-30000
links=$(hy_links phone 2>/dev/null)
grep -q '@gw\.example\.test:4433/?.*mport=20000-30000' <<<"$links"
grep -q '@gw\.example\.test:20000-30000/?' <<<"$links"
echo "Client links: OK"

# Native deeplink static fixture (no production secrets), long varints, retries through parser.
fixture=$(python3 - <<'PY'
import base64
def v(n): return bytes([n]) if n<64 else (n|0x4000).to_bytes(2,"big")
def t(tag,b): return v(tag)+v(len(b))+b
parts=[(0,b"\x02"),(1,b"vpn.example.test"),(2,b"192.0.2.1:443"),(2,b"192.0.2.2:443"),(5,b"fixture"),(6,b"x"*150),(9,b"\x02"),(16,b"\x03"),(45,b"unknown")]
print("tt://?"+base64.urlsafe_b64encode(b"".join(t(k,b) for k,b in parts)).decode().rstrip("="))
PY
)
TT_KEY="$fixture" hy_import
python3 - "$d/endpoint.json" <<'PY'
import json,sys
e=json.load(open(sys.argv[1]))
assert e["username"]=="fixture" and e["password"]=="x"*150
assert e["addresses"]==["192.0.2.1:443","192.0.2.2:443"]
assert e["upstream_protocol"]=="http3" and e["tls_profile"]=="firefox"
assert not e["has_ipv6"]
PY
cp "$d/endpoint.json" "$d/endpoint.before"
if TT_KEY=tt://?garbage hy_import; then exit 1; fi
files_equal "$d/endpoint.json" "$d/endpoint.before"
TT_HOST=vpn.example.test:8443 TT_USER=manual TT_PASS=fixture-secret TT_PROTO=http2 hy_import
python3 - "$d/endpoint.json" <<'PY'
import json,sys
e=json.load(open(sys.argv[1]))
assert e["username"]=="manual" and e["addresses"]==["vpn.example.test:8443"]
PY
echo "Native tt://, malformed-link rollback, manual endpoint: OK"

# A noninteractive default must pass the same validator as interactive input.
if ( unset test_port; ask test_port "Reserved port" 443 "" "Reserved" hy_valid_port </dev/null ); then
  echo "Reserved default accepted"; exit 1
fi
unset test_port
ask test_port "Valid port" 4433 "" "Invalid" hy_valid_port </dev/null
test "$test_port" = 4433
echo "Noninteractive defaults use validators: OK"

# Certificate source is role-specific, including legacy/unknown state.
CFG=([ROLE]=gateway [HY_CERT_MODE]=external)
test "$(hy_cert_source)" = external
CFG[HY_CERT_MODE]=teleport
test "$(hy_cert_source)" = teleport
CFG=([ROLE]=server [CERT_CLIENT]=certbot)
test "$(hy_cert_source)" = certbot
CFG[CERT_CLIENT]=acme
test "$(hy_cert_source)" = acme.sh
CFG[CERT_CLIENT]=self
test "$(hy_cert_source)" = 'self (тестовый)'
CFG[CERT_CLIENT]=external
test "$(hy_cert_source)" = external
unset 'CFG[CERT_CLIENT]'
test "$(hy_cert_source)" = 'не указан'
echo "Role-specific certificate source: OK"
