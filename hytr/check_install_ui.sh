#!/usr/bin/env bash
set -euo pipefail
source <(sed '$d' dist/hytr.sh)
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
ETC=$d; CONF=$d/tt.conf; LOG=$d/log
touch "$LOG"
hytr_initial_menu >"$d/menu"
for label in 'Новая установка' 'Direct TrustTunnel' 'Reverse interserver link' 'Direct interserver link' 'Join by pairing code' 'Продолжение установки' 'Начните с VPS-1' 'Начните с VPS-2'; do
  grep -F "$label" "$d/menu" >/dev/null
done
! grep -F 'VPS-2 first' "$d/menu"
CFG=([ROLE]=gateway [LINK_MODE]=reverse-hy2)
hytr_install_intro reverse-hy2 'VPS-1 — подготовка транспорта' >"$d/intro"
grep -F '3. VPS-1: выполните hytr install' "$d/intro"
HYTR_INTRO_SHOWN=1
hy_welcome >"$d/welcome"
! grep -F 'Порядок установки' "$d/welcome"
grep -F 'VPS-1' "$d/welcome"
HYTR_INTRO_SHOWN=0
CFG=([ROLE]=gateway [LINK_MODE]=reverse-hy2)
hytr_install_memo pairing >"$d/reverse-first"
grep -F 'ЭТАП 1/3' "$d/reverse-first"
grep -F 'ПЕРЕЙДИТЕ НА VPS-2: bash hytr.sh install' "$d/reverse-first"
grep -F 'ВЕРНИТЕСЬ НА VPS-1 и выполните: hytr install' "$d/reverse-first"
CFG=([ROLE]=server [LINK_MODE]=reverse-hy2)
hytr_install_memo >"$d/reverse-second"
grep -F 'ЭТАП 2/3' "$d/reverse-second"
grep -F 'ВЕРНИТЕСЬ НА VPS-1 и выполните: hytr install' "$d/reverse-second"
CFG=([ROLE]=server [LINK_MODE]=direct-hy2)
hytr_install_memo >"$d/direct-link"
grep -F 'ПЕРЕЙДИТЕ НА VPS-1: bash hytr.sh install → пункт 4' "$d/direct-link"
CFG=([ROLE]=server [LINK_MODE]=direct-tt)
hytr_install_memo >"$d/direct-tt"
grep -F 'ПЕРЕЙДИТЕ НА VPS-1: bash hytr.sh install → пункт 1' "$d/direct-tt"
CFG=()
hy_welcome server >"$d/direct"
grep -F 'VPS-2 — настройка TrustTunnel' "$d/direct"
# Event logging is not a terminal transcript.
HYTR_INSTALL_LOG=$d/session
touch "$HYTR_INSTALL_LOG"
LOG=$HYTR_INSTALL_LOG
section 'Проверка этапа'
printf '%s\n' 'H2-FIXTURE-SECRET' 'ttgw:FIXTURE-SECRET' 'tt://FIXTURE-SECRET' >/dev/null
run 'Операция' true
if run 'Ожидаемая ошибка' false; then exit 1; fi
grep -F '[INFO] Проверка этапа' "$LOG"
grep -F '[OK] Операция' "$LOG"
grep -F '[ERROR] Ожидаемая ошибка' "$LOG"
! grep -F 'FIXTURE-SECRET' "$LOG"
echo 'HYTR grouped initial menu, scenario guide and installation event log: OK'
