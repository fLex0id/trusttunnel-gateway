#!/usr/bin/env bash
set -euo pipefail
source <(sed '$d' dist/hytr.sh)
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
CFG=([ROLE]=gateway [LINK_MODE]=reverse-hy2)
curl() {
  printf "%s\n" "$*" >>"$d/calls"
  if [[ $* == *socks5h* ]]; then
    printf "1000000 100000 200 0.1 10.0"; return 28
  fi
  printf "25000000 10000000 200 0.2 2.5"
}
if hy_speedtest >"$d/out" 2>&1; then echo "Partial test must fail"; exit 1; fi
grep -F "Через зарубежный выход: 0.80 Мбит/с" "$d/out"
grep -F "Прямой выход этого VPS: 80.00 Мбит/с" "$d/out"
grep -F "неполный или неуспешный тест" "$d/out"
test "$(wc -l <"$d/calls")" = 2
grep -F -- "--noproxy *" "$d/calls"
CFG=([ROLE]=server [LINK_MODE]=direct-tt)
: >"$d/calls"
hy_speedtest >"$d/server"
test "$(wc -l <"$d/calls")" = 1
! grep -F socks5h "$d/calls"
bash -n tools/hytr-uninstall.sh
echo "PASS partial download detection, direct measurement despite tunnel failure, role-specific test, uninstall syntax"

# Mock sysctl: no changes to the host in the unit test.
declare -A sys=([net.core.rmem_max]=212992 [net.core.wmem_max]=33554432 [net.core.rmem_default]=212992)
sysctl() {
  case $1 in
    -n) [[ -v sys[$2] ]] || return 1; printf "%s\n" "${sys[$2]}" ;;
    -w) local k=${2%%=*} v=${2#*=}; printf "%s\n" "$2" >>"$d/writes"; sys[$k]=$v ;;
    *) return 1 ;;
  esac
}
hytr_udp_buffers >"$d/tune"
[[ ${sys[net.core.rmem_max]} == 16777216 && ${sys[net.core.wmem_max]} == 33554432 && ${sys[net.core.rmem_default]} == 1048576 ]]
grep -Fx "net.core.rmem_max=16777216" "$d/writes"
grep -Fx "net.core.rmem_default=1048576" "$d/writes"
! grep -q wmem_max "$d/writes"
[[ $(wc -l <"$d/writes") == 2 ]]
hytr_udp_buffers >/dev/null
[[ $(wc -l <"$d/writes") == 2 ]]
grep -Fq "ExecStartPre=+\$BIN tune-udp" dist/hytr.sh
# A read-only / constrained host must not turn a performance warning into a service outage.
sysctl() { if [[ $1 == -n ]]; then echo 212992; else return 1; fi; }
hytr_udp_buffers >"$d/denied" 2>&1
grep -F "запуск транспорта продолжается" "$d/denied"
grep -F "недостаточный rmem_max" "$d/denied"
echo "PASS UDP floor, higher administrator value preserved, repeat no-op, nonfatal restricted kernel, service hook"
