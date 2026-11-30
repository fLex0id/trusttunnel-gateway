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
! grep -q '443/tcp' "$FW_LEDGER"
fw_close 443/tcp 4433/udp
! grep -q -- '--remove-port=443/tcp' "$d/calls"
grep -q -- '--remove-port=4433/udp' "$d/calls"
test ! -e "$d/perm" && test ! -e "$d/runtime"
touch "$d/runtime"
fw_open 4433/udp
grep -Fx 'firewalld-perm public 4433/udp' "$FW_LEDGER"
! grep -q '^firewalld-runtime' "$FW_LEDGER"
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
! grep -Fx -- '--force delete 1' "$d/ufw"
echo "UFW owned numbered rules only: OK"
