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
