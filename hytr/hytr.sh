#!/usr/bin/env bash
# hytr: standalone Hysteria2 + TrustTunnel
set -uo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 022
SELF_VERSION=0.2.0
PY_SHA=2618ba454469e8d2
# shellcheck shell=bash
# ── Единый интерфейс: сообщения, шаги, вопросы, меню, карточки ─────────────────
# Общий для tt-endpoint.sh (ttctl) и tt-gateway.sh (ttgwctl).

# UTF-8 нужен для рамок и ровных колонок с кириллицей
[[ $(locale charmap 2>/dev/null) == UTF-8 ]] || export LC_ALL=C.UTF-8 2>/dev/null || true

if [[ -t 1 && -z ${NO_COLOR:-} && ${TERM:-dumb} != dumb ]]; then
  c_acc=$'\e[38;5;39m'; c_ok=$'\e[38;5;42m'; c_warn=$'\e[38;5;214m'; c_err=$'\e[38;5;203m'
  c_dim=$'\e[38;5;245m'; c_b=$'\e[1m'; c_0=$'\e[0m'
else
  c_acc=; c_ok=; c_warn=; c_err=; c_dim=; c_b=; c_0=
fi
UI_TTY=0; [[ -t 0 && -t 1 ]] && UI_TTY=1
LOG=${LOG:-/dev/null}

ok()   { printf '  %s✓%s %s\n' "$c_ok" "$c_0" "$*"; }
log()  { ok "$@"; }
note() { printf '  %s%s%s\n' "$c_dim" "$*" "$c_0"; }
warn() { printf '  %s!%s %s\n' "$c_warn" "$c_0" "$*" >&2; }
err()  { printf '  %s✗%s %s\n' "$c_err" "$c_0" "$*" >&2; }
die()  { printf '\n' >&2; err "$*"; printf '\n' >&2; exit 1; }

trim() { local s=$*; s=${s#"${s%%[![:space:]]*}"}; s=${s%"${s##*[![:space:]]}"}; printf '%s' "$s"; }
pad()  { local s=$1 w=$2; printf '%s%*s' "$s" $(( w > ${#s} ? w - ${#s} : 0 )) ''; }   # ширина в символах
rule() { printf '  %s%s%s\n' "$c_dim" "──────────────────────────────────────────────────────" "$c_0"; }
cls()  { [[ $UI_TTY == 1 ]] && printf '\e[H\e[2J' || true; }

banner() { # banner "Продукт" "роль"
  printf '\n  %s◆%s %s%s%s  %s%s%s\n' "$c_acc" "$c_0" "$c_b" "$1" "$c_0" "$c_dim" "${2:-}" "$c_0"
  rule
}

# Шаги установки: steps N, затем step "Название" → «3/7  Название»
UI_STEP=0; UI_STEPS=0
steps() { UI_STEPS=$1; UI_STEP=0; }
step() {
  UI_STEP=$((UI_STEP + 1))
  printf '\n  %s%d/%d%s  %s%s%s\n' "$c_dim" "$UI_STEP" "$UI_STEPS" "$c_0" "$c_b" "$*" "$c_0"
  printf '\n=== %s %s\n' "$(date '+%F %T')" "$*" >>"$LOG" 2>/dev/null || true
}
section() { printf '\n  %s%s%s\n' "$c_b$c_acc" "$1" "$c_0"; shift; local l; for l in "$@"; do note "$l"; done; }

ui_dur() { local s=$1; if (( s >= 60 )); then printf '%d мин %d с' $((s / 60)) $((s % 60)); else printf '%d с' "$s"; fi; }

# run "Что делаем" команда… — вывод команды уходит в журнал $LOG, на экране спиннер и итог
run() {
  local msg=$1 t0=$SECONDS rc=0 pid i=0 fr='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  shift
  printf -- '--- %s: %s\n' "$(date +%T)" "$msg" >>"$LOG" 2>/dev/null || true
  if [[ $UI_TTY == 1 ]]; then
    ( "$@" ) >>"$LOG" 2>&1 </dev/null &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
      printf '\r  %s%s%s %s' "$c_acc" "${fr:i++%10:1}" "$c_0" "$msg"
      sleep 0.1
    done
    wait "$pid" || rc=$?
    printf '\r\e[K'
  else
    ( "$@" ) >>"$LOG" 2>&1 </dev/null || rc=$?
  fi
  if (( rc == 0 )); then
    if (( SECONDS - t0 >= 3 )); then
      printf '  %s✓%s %s  %s%s%s\n' "$c_ok" "$c_0" "$msg" "$c_dim" "$(ui_dur $((SECONDS - t0)))" "$c_0"
    else
      printf '  %s✓%s %s\n' "$c_ok" "$c_0" "$msg"
    fi
  else
    err "$msg"
    if [[ -f $LOG ]]; then
      tail -n 12 "$LOG" | sed "s/^/      $c_dim/; s/\$/$c_0/" >&2
      note "  полный журнал: $LOG" >&2
    fi
  fi
  return "$rc"
}

# Подсказки вопросов. Escape-последовательности обёрнуты в \001…\002, чтобы readline верно считал ширину.
ui_prompt() { # текст [умолчание] → готовая строка для read -p
  local q=$1 d=${2:-} p
  p="  "$'\001'"$c_b"$'\002'"$q"$'\001'"$c_0"$'\002'
  [[ -n $d ]] && p+=" "$'\001'"$c_dim"$'\002'"[$d]"$'\001'"$c_0"$'\002'
  p+=" "$'\001'"$c_acc"$'\002'"›"$'\001'"$c_0"$'\002'" "
  printf '%s' "$p"
}

# ask ПЕРЕМЕННАЯ "Вопрос" [умолчание] [regex] [текст ошибки] [функция-проверка]
# Значение, заранее заданное в окружении, принимается без вопроса (если корректно).
# Все локальные переменные — с префиксом _u: функции пишут в переменную вызывающего по имени,
# и совпадение имён (например, «k» у вызывающего и у choose) иначе ломало бы ответ.
ask() {
  local _uv=$1 _uq=$2 _ud=${3:-} _ure=${4:-} _um=${5:-Неверный формат} _uf=${6:-} _ua _up=${!1:-}
  if [[ -n $_up ]]; then
    _up=$(trim "$_up")
    if [[ -z $_ure || $_up =~ $_ure ]] && { [[ -z $_uf ]] || "$_uf" "$_up"; }; then printf -v "$_uv" '%s' "$_up"; return 0; fi
    warn "Заданное значение $_uv=«$_up» не подходит"
  fi
  if [[ ! -t 0 ]]; then
    if [[ -n $_ud ]] && [[ -z $_ure || $_ud =~ $_ure ]] && { [[ -z $_uf ]] || "$_uf" "$_ud"; }; then printf -v "$_uv" '%s' "$_ud"; return 0; fi
    die "Нет ответа на вопрос «$_uq» (запуск без терминала)"
  fi
  while :; do
    IFS= read -r -e -p "$(ui_prompt "$_uq" "$_ud")" _ua || die "Ввод прерван"
    _ua=$(trim "$_ua"); _ua=${_ua:-$_ud}
    if [[ -z $_ure || $_ua =~ $_ure ]] && { [[ -z $_uf ]] || "$_uf" "$_ua"; }; then printf -v "$_uv" '%s' "$_ua"; return 0; fi
    warn "$_um"
  done
}

# ask_secret ПЕРЕМЕННАЯ "Вопрос" — ввод скрыт, пустое значение не принимается
ask_secret() {
  local _uv=$1 _uq=$2 _ua
  [[ -n ${!1:-} ]] && return 0
  [[ -t 0 ]] || die "Нет ответа на вопрос «$_uq» (запуск без терминала)"
  while :; do
    IFS= read -r -s -p "$(ui_prompt "$_uq")" _ua || die "Ввод прерван"
    echo
    [[ -n $_ua ]] && { printf -v "$_uv" '%s' "$_ua"; return 0; }
    warn "Пустое значение не подходит"
  done
}

# yesno "Вопрос" y|n   (0 = да). ASSUME_YES=1 или запуск без терминала — ответ по умолчанию.
yesno() {
  local _uq=$1 _ud=${2:-n} _ua _uh
  [[ $_ud == y ]] && _uh='Y/n' || _uh='y/N'
  if [[ ${ASSUME_YES:-0} == 1 || ! -t 0 ]]; then [[ $_ud == y ]]; return; fi
  while :; do
    IFS= read -r -p "$(ui_prompt "$_uq" "$_uh")" _ua || die "Ввод прерван"
    _ua=${_ua,,}; _ua=${_ua:-$_ud}
    case $_ua in
      y|yes|д|да) return 0 ;;
      n|no|н|нет) return 1 ;;
      *) warn "Ответьте y (да) или n (нет)" ;;
    esac
  done
}

# choose ПЕРЕМЕННАЯ "Заголовок" "ключ-по-умолчанию" "ключ|Название|пояснение" …
# Заранее заданное (в окружении) значение-ключ принимается без вопроса.
choose() {
  local _uv=$1 _ut=$2 _ud=$3 _ui _uk _un _ux _uc=0 _uw=0 _udn=1 _ua _upre=${!1:-}
  shift 3
  local -a _ukeys=()
  for _ui in "$@"; do IFS='|' read -r _uk _un _ux <<<"$_ui"; _ukeys+=("$_uk"); (( ${#_un} > _uw )) && _uw=${#_un}; done
  if [[ -n $_upre ]]; then
    for _uk in "${_ukeys[@]}"; do [[ $_uk == "$_upre" ]] && return 0; done
    warn "Заданное значение $_uv=«$_upre» не подходит"
  fi
  if [[ ! -t 0 ]]; then printf -v "$_uv" '%s' "$_ud"; return 0; fi
  [[ -n $_ut ]] && printf '  %s%s%s\n' "$c_b" "$_ut" "$c_0"
  for _ui in "$@"; do
    IFS='|' read -r _uk _un _ux <<<"$_ui"
    _uc=$((_uc + 1)); [[ $_uk == "$_ud" ]] && _udn=$_uc
    printf '    %s%2d%s  %s  %s%s%s\n' "$c_acc" "$_uc" "$c_0" "$(pad "$_un" "$_uw")" "$c_dim" "$_ux" "$c_0"
  done
  while :; do
    IFS= read -r -p "$(ui_prompt "Выбор" "$_udn")" _ua || die "Ввод прерван"
    _ua=$(trim "$_ua"); _ua=${_ua:-$_udn}
    if [[ $_ua =~ ^[0-9]{1,6}$ ]] && (( 10#$_ua >= 1 && 10#$_ua <= ${#_ukeys[@]} )); then
      _ua=$((10#$_ua))
      printf -v "$_uv" '%s' "${_ukeys[_ua - 1]}"
      return 0
    fi
    warn "Введите число от 1 до ${#_ukeys[@]}"
  done
}

# Карточки: card "Заголовок"; kv "ключ" "значение"; card_end
card()     { printf '\n  %s┌─%s %s%s%s\n' "$c_dim" "$c_0" "$c_b" "$1" "$c_0"; }
kv()       { printf '  %s│%s %s%s%s %s\n' "$c_dim" "$c_0" "$c_dim" "$(pad "$1" "${KV_W:-17}")" "$c_0" "$2"; }
card_line(){ printf '  %s│%s %s\n' "$c_dim" "$c_0" "$*"; }
card_end() { printf '  %s└──────────────────────────────────────────────────────%s\n' "$c_dim" "$c_0"; }

# Меню: mhead "Группа"; mi N "Пункт" ["значение справа"]; mpick ПЕРЕМЕННАЯ
mhead() { printf '\n  %s%s%s\n' "$c_dim" "$1" "$c_0"; }
mi()    { printf '    %s%2s%s  %s%s%s%s\n' "$c_acc" "$1" "$c_0" "$(pad "$2" "${MI_W:-30}")" "$c_dim" "${3:-}" "$c_0"; }
mpick() { local a; echo; IFS= read -r -p "$(ui_prompt "Выбор")" a || a=0; printf -v "$1" '%s' "$(trim "$a")"; }
pause() { [[ -t 0 ]] || return 0; echo; read -r -s -n 1 -p "  ${c_dim}Любая клавиша — назад${c_0}" _ || true; echo; }

dot_state() { # dot_state служба → цветной «● работает» / «● остановлена»
  if systemctl is-active --quiet "$1" 2>/dev/null; then printf '%s●%s работает' "$c_ok" "$c_0"
  else printf '%s●%s остановлена' "$c_err" "$c_0"; fi
}

# pick_from ПЕРЕМЕННАЯ "Вопрос" элемент… — выбор из списка по номеру или имени (один элемент — по Enter)
pick_from() {
  local _pv=$1 _pq=$2 _pa _pi=0 _px
  shift 2
  (( $# )) || { warn "Список пуст"; return 1; }
  echo
  for _px in "$@"; do _pi=$((_pi + 1)); printf '    %s%2d%s  %s\n' "$c_acc" "$_pi" "$c_0" "$_px"; done
  IFS= read -r -p "$(ui_prompt "$_pq" "$( (( $# == 1 )) && echo 1)")" _pa || return 1
  _pa=$(trim "$_pa"); [[ -z $_pa && $# == 1 ]] && _pa=1
  [[ -n $_pa ]] || return 1
  if [[ $_pa =~ ^[0-9]{1,6}$ ]] && (( 10#$_pa >= 1 && 10#$_pa <= $# )); then _pa=$((10#$_pa)); _pa=${!_pa}; fi
  for _px in "$@"; do [[ $_px == "$_pa" ]] && { printf -v "$_pv" '%s' "$_pa"; return 0; }; done
  warn "«$_pa» нет в списке"; return 1
}

# shellcheck shell=bash
# ── Ядро: пути, настройки, система, загрузки, применение конфигураций ─────────

TT_REPO=fLex0id/trusttunnel-gateway
ETC=/etc/tt
CONF=$ETC/tt.conf
LIB=/usr/local/lib/tt
PY=$LIB/tt.py
BIN=/usr/local/sbin/hytr
STATE=/var/lib/tt
BK_DIR=$STATE/backup
export LOG=/var/log/tt.log
TT_DIR=/opt/trusttunnel
TTC_DIR=/opt/trusttunnel_client
SB_BIN=/usr/local/bin/sing-box
TT_PINNED=v1.3.1     # версии, проверяемые CI; резерв при недоступности GitHub API
TTC_PINNED=v1.3.0
SB_PINNED=v1.14.6
SOCKS_PORT=1080
TEST_PORT=18080
DECOY_PORT=8008
WG_IF=wg0

# ── настройки: /etc/tt/tt.conf — единственный источник правды ────────────────
declare -gA CFG=()
conf_load() {
  CFG=()
  [[ -r $CONF ]] || return 0
  local k v
  while IFS='=' read -r k v; do
    [[ $k =~ ^[A-Z][A-Z0-9_]*$ ]] || continue
    v=${v#\"}; v=${v%\"}
    CFG[$k]=$v
  done <"$CONF"
}
cf() { local v=${CFG[$1]:-}; printf '%s' "${v:-${2:-}}"; }     # cf КЛЮЧ [умолчание]
conf_set() {
  (( $# > 0 && $# % 2 == 0 )) || return 1
  local i j k tmp
  for ((i=1; i<$#; i+=2)); do
    j=$((i+1))
    [[ ${!i} =~ ^[A-Z][A-Z0-9_]*$ ]] || return 1
    [[ ${!j} == *[\"\$\`\\]* || ${!j} == *$'\n'* ]] && { warn "Недопустимые символы в значении ${!i}"; return 1; }
  done
  while (( $# >= 2 )); do CFG[$1]=$2; shift 2; done
  install -d -m 700 "$ETC" || { conf_load; return 1; }
  tmp=$(mktemp "$ETC/.tt.conf.XXXXXX") || { conf_load; return 1; }
  { echo "# Настройки tt. Меняйте командами hytr — после правки вручную выполните: hytr apply"
    for k in $(printf '%s\n' "${!CFG[@]}" | sort); do printf '%s=\"%s\"\n' "$k" "${CFG[$k]}"; done
  } >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$CONF" || { rm -f "$tmp"; conf_load; return 1; }
}
role() { cf ROLE; }
settings_transaction() {
  local apply=$1 bk
  shift
  bk=$(mktemp -d) || return 1
  snapshot_files "$bk" "$ETC" tt.conf || { rm -rf "${bk:?}"; return 1; }
  if conf_set "$@" && "$apply"; then rm -rf "${bk:?}"; return 0; fi
  if restore_files "$bk" "$ETC" tt.conf && conf_load && "$apply" >>"$LOG" 2>&1; then
    rm -rf "${bk:?}"; warn "Предыдущие настройки восстановлены"
  else
    warn "Откат настроек не подтверждён; копия: $bk"
  fi
  return 1
}

# ── встроенный Python-модуль ─────────────────────────────────────────────────
py_install() { # встроенный tt.py → /usr/local/lib/tt/tt.py, если содержимое изменилось (сверка по SHA256)
  local tmp
  if [[ ! -f $PY ]] || ! grep -qx "# tt-build: $PY_SHA" "$PY"; then
    install -d -m 755 "$LIB" || return 1
    tmp=$(mktemp "$LIB/.tt.py.XXXXXX") || return 1
    { py_source; echo "# tt-build: $PY_SHA"; } >"$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$PY" || { rm -f "$tmp"; return 1; }
  fi
}
py() { python3 -I "$PY" "$@"; }

# ── система ──────────────────────────────────────────────────────────────────
os_detect() {
  OS_ID=; OS_VER=; OS_NAME=Linux; PM=
  if [[ -r /etc/os-release ]]; then
    OS_ID=$(. /etc/os-release; echo "${ID:-}"); OS_VER=$(. /etc/os-release; echo "${VERSION_ID%%.*}")
    OS_NAME=$(. /etc/os-release; echo "${PRETTY_NAME:-Linux}")
  fi
  if command -v dnf >/dev/null 2>&1; then PM=dnf; elif command -v apt-get >/dev/null 2>&1; then PM=apt; fi
}
os_supported() { # 0 — проверено; 1 — «должно работать»; 2 — нет
  case $OS_ID:$OS_VER in
    rocky:9|rocky:10|debian:12|debian:13) return 0 ;;
    almalinux:9|almalinux:10|rhel:9|rhel:10|ubuntu:22|ubuntu:24) return 1 ;;
  esac
  [[ -n $PM ]] && return 1
  return 2
}
APT_UPDATED=0
pkg_install() {
  case $PM in
    dnf) dnf -y install "$@" ;;
    apt) if (( APT_UPDATED == 0 )); then apt-get update -y || return 1; APT_UPDATED=1; fi
         DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@" ;;
    *) return 1 ;;
  esac
}
arch() { case $(uname -m) in x86_64|amd64) echo x86_64 ;; aarch64|arm64) echo aarch64 ;; *) return 1 ;; esac; }
mem_mb() { awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo; }
sys_line() {
  printf '%s · %s · RAM %s ГБ · свободно %s ГБ' "$OS_NAME" "$(uname -m)" \
    "$(LC_ALL=C awk '/^MemTotal:/{printf "%.1f", $2/1048576}' /proc/meminfo)" \
    "$(df -Pm / | LC_ALL=C awk 'NR==2{printf "%.1f", $4/1024}')"
}
ensure_swap() { # маленький VPS без swap: менеджер пакетов убивает OOM-killer (код 137)
  local mem swap free f=/swapfile
  mem=$(mem_mb); swap=$(awk '/^SwapTotal:/{print $2}' /proc/meminfo)
  (( mem < 2000 && swap == 0 )) || return 0
  if [[ -e $f || -L $f ]]; then
    if [[ -f $f && ! -L $f ]] && swapon "$f" 2>/dev/null; then ok "Подключён swap $f"; else warn "Существующий $f не изменён: не удалось подключить swap"; fi
    return 0
  fi
  free=$(df -Pm / | awk 'NR==2{print $4}')
  (( free >= 2048 )) || { warn "RAM $mem МБ без swap и мало места на диске — установка пакетов может прерваться"; return 0; }
  if dd if=/dev/zero of="$f" bs=1M count=1024 status=none && chmod 600 "$f" && mkswap "$f" >/dev/null && swapon "$f"; then
    grep -q "^$f " /etc/fstab || echo "$f none swap defaults 0 0" >>/etc/fstab
    ok "RAM $mem МБ — добавлен swap 1 ГБ, чтобы установке хватило памяти"
  else
    rm -f "$f"; warn "Не удалось создать swap"
  fi
}
public_ip() {
  local ip u
  for u in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
    ip=$(curl -4 -fsS --max-time 6 "$u" 2>/dev/null | tr -d '[:space:]') || ip=
    [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && { echo "$ip"; return 0; }
  done
  ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1
}
resolve4() { getent ahostsv4 "$1" 2>/dev/null | awk '{print $1; exit}'; }
port_users() { ss -H -l"${1:0:1}"np "sport = :$2" 2>/dev/null | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | sort -u | tr '\n' ' ' | sed 's/ $//'; }

# Файрвол: firewalld или ufw, если включены; иначе правила не нужны
fw_kind() {
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then echo firewalld
  elif command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then echo ufw
  else echo none; fi
}

# ── загрузки с GitHub и проверка подписи ─────────────────────────────────────
fetch() { curl -q -fsSL --proto '=https' --proto-redir '=https' --retry 3 --retry-delay 3 --connect-timeout 15 -m 600 -o "$2" "$1"; }
gh_latest() { # репозиторий → последний стабильный тег (бета-версии в «latest» не попадают)
  # Через перенаправление страницы релизов: у API GitHub лимит 60 запросов в час на IP (за общим NAT кончается быстро)
  local v
  v=$(curl -fsS -o /dev/null --retry 2 --max-time 15 -w '%{redirect_url}' "https://github.com/$1/releases/latest" 2>/dev/null)
  v=${v##*/tag/}
  if [[ ! $v =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    v=$(curl -fsS --max-time 15 "https://api.github.com/repos/$1/releases/latest" 2>/dev/null \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
  fi
  [[ $v =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] && echo "v${v#v}"
  return 0
}
gpg_verify() { # файл… — у каждого рядом файл .sig; ключ AdGuard встроен в tt (сервер ключей не нужен)
  local g f rc=0
  command -v gpg >/dev/null 2>&1 || { echo "gpg не установлен"; return 1; }
  g=$(mktemp -d); chmod 700 "$g"
  gpg_key | GNUPGHOME=$g gpg --batch --quiet --import 2>/dev/null || { rm -rf "${g:?}"; return 1; }
  for f in "$@"; do
    if [[ ! -f $f.sig ]]; then echo "нет подписи для $f"; rc=1; continue; fi
    GNUPGHOME=$g gpg --batch --quiet --verify "$f.sig" "$f" 2>/dev/null || { echo "ПОДПИСЬ НЕ СОВПАЛА: $f"; rc=1; }
  done
  rm -rf "${g:?}"
  return "$rc"
}
# bin_install server|client ВЕРСИЯ — релиз TrustTunnel с GitHub: загрузка, проверка подписи, установка
bin_install() {
  local kind=$1 ver=$2 a repo name dir tmp src f
  a=$(arch) || { echo "процессор $(uname -m) не поддерживается"; return 1; }
  case $kind in
    server) repo=TrustTunnel/TrustTunnel; name=trusttunnel; dir=$TT_DIR; f="trusttunnel_endpoint" ;;
    client) repo=TrustTunnel/TrustTunnelClient; name=trusttunnel_client; dir=$TTC_DIR; f="trusttunnel_client" ;;
  esac
  [[ $ver =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  tmp=$(mktemp -d) || return 1
  fetch "https://github.com/$repo/releases/download/$ver/$name-$ver-linux-$a.tar.gz" "$tmp/r.tgz" || { rm -rf "${tmp:?}"; return 1; }
  tar -xzf "$tmp/r.tgz" -C "$tmp" || { rm -rf "${tmp:?}"; return 1; }
  src=$(dirname "$(find "$tmp" -type f -name "$f" | head -1)")
  [[ -x $src/$f ]] || { echo "в архиве нет $f"; rm -rf "${tmp:?}"; return 1; }
  gpg_verify "$src/$f" || { rm -rf "${tmp:?}"; return 1; }
  install -d -m 755 "$dir" || { rm -rf "${tmp:?}"; return 1; }
  if ! install -m 0755 "$src/$f" "$dir/$f.new" || ! mv -f "$dir/$f.new" "$dir/$f"; then
    rm -f "$dir/$f.new"; rm -rf "${tmp:?}"; return 1
  fi
  [[ -f $src/$f.sig ]] && install -m 0644 "$src/$f.sig" "$dir/$f.sig"
  rm -rf "${tmp:?}"
  if command -v chcon >/dev/null 2>&1 && [[ $(getenforce 2>/dev/null) == Enforcing ]]; then chcon -t bin_t "$dir/$f" || true; fi
  echo "$ver" >"$dir/VERSION"
}
bin_version() { cat "${1}/VERSION" 2>/dev/null || echo "?"; }

# Снимок файлов одного каталога. Отсутствие файла также является частью снимка.
snapshot_files() {
  local backup=$1 dir=$2 name
  shift 2
  for name in "$@"; do
    if [[ -e $dir/$name || -L $dir/$name ]]; then
      cp -a -- "$dir/$name" "$backup/$name" || return 1
    else
      : >"$backup/$name.absent" || return 1
    fi
  done
}
restore_files() {
  local backup=$1 dir=$2 name rc=0
  shift 2
  for name in "$@"; do
    if [[ -f $backup/$name.absent ]]; then
      rm -f -- "$dir/$name" || rc=1
    elif [[ -e $backup/$name || -L $backup/$name ]]; then
      cp -a --remove-destination -- "$backup/$name" "$dir/$name" || rc=1
    else
      rc=1
    fi
  done
  return "$rc"
}

# ── применение конфигурации: собрать → сравнить → подменить → перезапустить → проверить → откатить ──
# Роль печатает манифест строк «файл|путь|режим|владелец|действие», где действие:
#   daemon — перечитать юниты; restart:юнит; reload:юнит; nginx — проверка + reload; wg — синхронизация wg0
# Минимальные образы Rocky могут не содержать cmp (diffutils).
files_equal() {
  local a b
  [[ -f $1 && -f $2 ]] || return 1
  if command -v cmp >/dev/null 2>&1; then cmp -s "$1" "$2"; return $?; fi
  a=$(sha256sum "$1") && b=$(sha256sum "$2") || return 1
  [[ ${a%% *} == "${b%% *}" ]]
}
APPLY_CHANGED=0
apply_manifest() { # каталог-сборки манифест функция-проверки
  local stage=$1 manifest=$2 health=$3 bk line f dst mode own act i=0 rc=0 done_count=0 activated=0 rollback_rc=0
  local -a changed=() acts=()
  local -A old_active=() old_enabled=() old_load=()
  while IFS='|' read -r f dst mode own act; do
    [[ -n $f ]] || continue
    [[ -f $stage/$f && -n $dst ]] || { warn "Не найден файл сборки: $f"; return 1; }
    files_equal "$stage/$f" "$dst" && continue
    changed+=("$f|$dst|$mode|$own|$act")
  done <<<"$manifest"
  APPLY_CHANGED=${#changed[@]}
  if (( APPLY_CHANGED == 0 )); then "$health"; return $?; fi
  install -d -m 700 "$BK_DIR" || return 1
  bk=$(mktemp -d "$BK_DIR/$(date +%Y%m%d-%H%M%S).XXXXXX") || return 1
  # Сначала сохранить ВСЕ файлы: при ошибке резервирования ничего не меняется.
  for line in "${changed[@]}"; do
    IFS='|' read -r f dst mode own act <<<"$line"
    i=$((i + 1))
    if [[ -e $dst || -L $dst ]]; then
      cp -a -- "$dst" "$bk/$i" || { warn "Не удалось создать копию $dst"; return 1; }
    else
      : >"$bk/$i.absent" || return 1
    fi
    printf '%s\n' "$dst" >"$bk/$i.path" || return 1
    [[ " ${acts[*]} " == *" $act "* ]] || acts+=("$act")
  done
  local action u
  for action in "${acts[@]}"; do
    case $action in restart:*|reload:*) u=${action#*:};; nginx) u=nginx;; *) continue;; esac
    old_active[$u]=$(systemctl is-active "$u" 2>/dev/null || true)
    old_enabled[$u]=$(systemctl is-enabled "$u" 2>/dev/null || true)
    old_load[$u]=$(systemctl show "$u" -p LoadState --value 2>/dev/null || true)
  done
  for line in "${changed[@]}"; do
    IFS='|' read -r f dst mode own act <<<"$line"
    done_count=$((done_count + 1))
    if ! install -d "$(dirname "$dst")" ||
       ! install -m "$mode" -o "${own%%:*}" -g "${own##*:}" "$stage/$f" "$dst.tt-new" ||
       ! mv -f "$dst.tt-new" "$dst"; then
      rm -f -- "$dst.tt-new"
      warn "Не удалось установить $dst"
      rc=1; break
    fi
  done
  if (( rc == 0 )); then
    command -v restorecon >/dev/null 2>&1 && restorecon -R "$ETC" /etc/systemd/system /etc/nginx /etc/sing-box 2>/dev/null || true
    activated=1
    apply_actions "${acts[@]}" && "$health" || rc=1
  fi
  if (( rc )); then
    if (( activated )); then
      journalctl -u trusttunnel-client -u sing-box -u trusttunnel -n 40 --no-pager >>"$LOG" 2>&1 || true
      for u in "${!old_load[@]}"; do
        if [[ ${old_load[$u]} == not-found || -z ${old_load[$u]} ]]; then
          systemctl stop "$u" >>"$LOG" 2>&1 || true
          systemctl disable "$u" >>"$LOG" 2>&1 || true
        fi
      done
    fi
    for ((i = done_count; i >= 1; i--)); do
      dst=$(cat "$bk/$i.path")
      if [[ -e $bk/$i.absent ]]; then
        rm -f -- "$dst" || rollback_rc=1
      else
        cp -a --remove-destination -- "$bk/$i" "$dst" || rollback_rc=1
      fi
    done
    if (( activated )); then
      systemctl daemon-reload >>"$LOG" 2>&1 || rollback_rc=1
      for u in "${!old_load[@]}"; do
        [[ ${old_load[$u]} != not-found && -n ${old_load[$u]} ]] || continue
        if [[ ${old_enabled[$u]} == disabled ]]; then systemctl disable "$u" >>"$LOG" 2>&1 || rollback_rc=1; fi
        if [[ ${old_active[$u]} == active ]]; then systemctl restart "$u" >>"$LOG" 2>&1 || rollback_rc=1
        else systemctl stop "$u" >>"$LOG" 2>&1 || rollback_rc=1; fi
      done
    fi
    if (( rollback_rc )); then
      warn "Откат неполный — нужна ручная проверка (копия: $bk)"
    else
      warn "Новые настройки не заработали — прежние файлы возвращены (копия: $bk)"
    fi
    return 1
  fi
  { ls -1dt "$BK_DIR"/*/ 2>/dev/null | tail -n +11 | xargs -r rm -rf; } || true
  return 0
}
apply_actions() {
  local a u
  if [[ " $* " == *" daemon "* ]]; then systemctl daemon-reload || return 1; fi
  for a in "$@"; do
    case $a in
      daemon|none|"") ;;
      restart:*) u=${a#restart:}; systemctl is-enabled --quiet "$u" 2>/dev/null || systemctl enable "$u" >>"$LOG" 2>&1 || true
                 systemctl restart "$u" >>"$LOG" 2>&1 || return 1 ;;
      reload:*)  u=${a#reload:}; systemctl reload-or-restart "$u" >>"$LOG" 2>&1 || return 1 ;;
      nginx)     nginx -t >>"$LOG" 2>&1 || return 1; systemctl enable nginx >>"$LOG" 2>&1 || true
                 systemctl reload-or-restart nginx >>"$LOG" 2>&1 || return 1 ;;
      wg)        wg_sync || return 1 ;;
      sysctl)    sysctl -q -p /etc/sysctl.d/99-tt.conf >>"$LOG" 2>&1 || return 1 ;;
    esac
  done
}
unit_up() { # unit_up юнит [секунд] — служба активна 3 проверки подряд
  local i n=0
  for ((i = 0; i < ${2:-10}; i++)); do
    sleep 1
    if systemctl is-active --quiet "$1"; then n=$((n + 1)); else n=0; fi
    (( n >= 3 )) && return 0
  done
  return 1
}

# ── Telegram (по желанию) ─────────────────────────────────────────────────────
tg_send() { # текст — через туннель, если он работает, иначе напрямую
  local tok chat
  [[ -r $ETC/telegram.conf ]] || return 0
  tok=$(sed -n 's/^TOKEN=//p' "$ETC/telegram.conf"); chat=$(sed -n 's/^CHAT=//p' "$ETC/telegram.conf")
  [[ -n $tok && -n $chat ]] || return 0
  local px=()
  ss -Hlnt "sport = :$SOCKS_PORT" 2>/dev/null | grep -q . && px=(-x "socks5h://127.0.0.1:$SOCKS_PORT")
  curl -fsS -m 15 "${px[@]}" "https://api.telegram.org/bot$tok/sendMessage" -d chat_id="$chat" \
       --data-urlencode text="$(hostname -s): $1" >/dev/null 2>&1 \
    || curl -fsS -m 15 "https://api.telegram.org/bot$tok/sendMessage" -d chat_id="$chat" \
       --data-urlencode text="$(hostname -s): $1" >/dev/null 2>&1
}
tg_setup() { # вопрос при установке; токен и chat_id → /etc/tt/telegram.conf
  local tok='' chat=''
  section "Уведомления в Telegram" "Сообщат, если туннель перестанет работать и когда он восстановится." \
    "Нужны токен бота (у @BotFather) и ваш chat_id (например, у @userinfobot)."
  yesno "Включить уведомления?" n || { rm -f "$ETC/telegram.conf"; return 0; }
  ask tok "Токен бота" "" '^[0-9]+:[A-Za-z0-9_-]{30,}$' "Токен вида 123456789:AA…"
  ask chat "chat_id" "" '^-?[0-9]{5,}$' "Число, например 123456789"
  install -d -m 700 "$ETC"
  (umask 077; printf 'TOKEN=%s\nCHAT=%s\n' "$tok" "$chat" >"$ETC/telegram.conf")
  if tg_send "Уведомления TrustTunnel подключены ✓"; then ok "Тестовое сообщение отправлено"
  else warn "Тестовое сообщение не дошло — проверьте токен и chat_id (позже: tt notify)"; fi
}

# ── самообновление скрипта ───────────────────────────────────────────────────
SELF_UPDATED=0

# shellcheck shell=bash
# ── Роль «сервер»: TrustTunnel за рубежом + сайт-заглушка + сертификат ────────

ACME_HOME=/opt/acme.sh
ACME_BIN=$ACME_HOME/acme.sh
DECOY_ROOT=/var/www/tt-decoy
ACME_ROOT=/var/www/tt-acme
NAME_RE='^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$'
DOMAIN_RE='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9-]{2,63}$'

srv_domain() { cf DOMAIN; }
srv_port() { cf PORT 443; }
srv_port_suffix() { [[ $1 == 443 ]] || printf ':%s' "$1"; return 0; }
srv_valid_port() {
  v_port "$1" && (( 10#$1 != 80 && 10#$1 != DECOY_PORT && 10#$1 != 1987 ))
}
srv_select_port() {
  section "Порт зарубежного сервера" "TrustTunnel слушает выбранный порт TCP и UDP. По умолчанию 443." "80/tcp нужен для ACME; 8008 и 1987 — внутренние порты."
  local default_port
  default_port=$(cf PORT 443)
  if [[ -n ${PORT:-} ]]; then
    srv_valid_port "$PORT" || die "Недопустимый порт TrustTunnel: $PORT"
  else
    PORT=
    ask PORT "Порт TrustTunnel (TCP + UDP)" "$default_port" "" "Порт 1–65535, кроме 80, 8008 и 1987" srv_valid_port
  fi
  PORT=$((10#$PORT))
}
cert_dir() { echo "$ETC/certs/$(srv_domain)"; }
creds() { py creds "$@"; }
user_names() { creds list 2>/dev/null | cut -f1; }

dns_name() {
  case ${1:-} in
    "") echo "как в приложении" ;; tls://1.1.1.1) echo "Cloudflare" ;; tls://9.9.9.9) echo "Quad9" ;;
    tls://8.8.8.8) echo "Google" ;; tls://208.67.222.222) echo "OpenDNS" ;; *) echo "$1" ;;
  esac
}
theme_name() { case ${1:-random} in studio) echo "студия дизайна" ;; blog) echo "личный блог" ;; workshop) echo "мастерская" ;; *) echo "по имени домена" ;; esac; }
choose_theme() { # ПЕРЕМЕННАЯ умолчание
  choose "$1" "" "$2" \
    "studio|Студия дизайна|портфолио небольшой веб-студии" \
    "blog|Личный блог|заметки о технике, велосипеде и кофе" \
    "workshop|Мастерская|мебель ручной работы" \
    "random|По имени домена|выбор по домену, всегда один и тот же"
}
pick_app_dns() { # → APP_DNS (по текущему значению)
  local k cur=${APP_DNS:-} u def
  case $cur in tls://1.1.1.1) def=cloudflare ;; tls://9.9.9.9) def=quad9 ;; tls://8.8.8.8) def=google ;;
    tls://208.67.222.222) def=opendns ;; "") def=${1:-cloudflare} ;; *) def=custom ;; esac
  k=
  choose k "" "$def" \
    "cloudflare|Cloudflare|1.1.1.1 · самый быстрый" \
    "quad9|Quad9|9.9.9.9 · блокирует вредоносные сайты" \
    "google|Google|8.8.8.8" \
    "opendns|OpenDNS|208.67.222.222 · Cisco" \
    "app|Как в приложении|ничего не менять" \
    "custom|Свой сервер|tls://…, https://… или quic://…"
  case $k in
    cloudflare) APP_DNS=tls://1.1.1.1 ;; quad9) APP_DNS=tls://9.9.9.9 ;; google) APP_DNS=tls://8.8.8.8 ;;
    opendns) APP_DNS=tls://208.67.222.222 ;; app) APP_DNS= ;;
    custom) u=; [[ $def == custom ]] && u=$cur; APP_DNS=
            ask APP_DNS "Адрес DNS-сервера" "$u" '^(https|tls|quic)://[A-Za-z0-9._:/@%-]+$' "Нужен адрес вида tls://9.9.9.9 или https://dns.example/dns-query" ;;
  esac
}
dns_explain_app() {
  section "DNS для приложений" \
    "Через него приложения TrustTunnel на телефонах и компьютерах узнают адреса сайтов." \
    "Запросы идут внутри туннеля, провайдер их не видит. На шлюз не влияет — у него свой DNS."
}

# ── сборка конфигурации ──────────────────────────────────────────────────────
srv_nginx_main() {
  local usr=nginx
  getent passwd nginx >/dev/null || usr=www-data
  cat <<EOF
# Создано tt. Порт 80 — проверка Let's Encrypt; сайт-заглушку показывает TrustTunnel на $(srv_port).
user $usr;
worker_processes auto;
pid /run/nginx.pid;
error_log /var/log/nginx/error.log warn;
events { worker_connections 1024; }
http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    server_tokens off;
    sendfile on;
    keepalive_timeout 65;
    access_log /var/log/nginx/access.log;
    gzip on;
    gzip_types text/plain text/css application/javascript image/svg+xml;
    server {
        listen 80 default_server;
$([[ -e /proc/net/if_inet6 ]] && echo "        listen [::]:80 default_server;")
        server_name _;
        location ^~ /.well-known/acme-challenge/ { root $ACME_ROOT; default_type text/plain; }
        location / { return 301 https://\$host$(srv_port_suffix "$(srv_port)")\$request_uri; }
    }
    server {
        listen 127.0.0.1:$DECOY_PORT;
        server_name _;
        root $DECOY_ROOT;
        index index.html;
        error_page 404 /404.html;
        add_header X-Content-Type-Options nosniff always;
        add_header Referrer-Policy strict-origin-when-cross-origin always;
        location / { try_files \$uri \$uri/ =404; }
        location ~ /\. { return 404; }
    }
}
EOF
}
srv_unit() {
  cat <<EOF
[Unit]
Description=TrustTunnel (сервер)
After=network-online.target nginx.service
Wants=network-online.target

[Service]
WorkingDirectory=$TT_DIR
ExecStart=$TT_DIR/trusttunnel_endpoint $TT_DIR/vpn.toml $TT_DIR/hosts.toml
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
}
srv_renew_units() { # $1 — каталог
  local cmd
  case $(cf CERT_CLIENT) in
    certbot) cmd="$(certbot_bin) renew --quiet --deploy-hook $LIB/cert-hook.sh" ;;
    acme) cmd="$ACME_BIN --home $ACME_HOME --cron" ;;
    *) return 0 ;;
  esac
  printf '[Unit]\nDescription=TrustTunnel: продление сертификата\n[Service]\nType=oneshot\nExecStart=%s\n' "$cmd" >"$1/tt-cert.service"
  printf '[Unit]\nDescription=TrustTunnel: ежедневная проверка сертификата\n[Timer]\nOnCalendar=*-*-* 03:17:00\nRandomizedDelaySec=1h\nPersistent=true\n[Install]\nWantedBy=timers.target\n' >"$1/tt-cert.timer"
}
srv_stage() { # каталог → манифест
  local s=$1
  py render server "$s" || return 1
  srv_nginx_main >"$s/nginx.conf"
  srv_unit >"$s/trusttunnel.service"
  srv_renew_units "$s"
  cat <<EOF
trusttunnel.service|/etc/systemd/system/trusttunnel.service|644|root:root|daemon
$([[ -f $s/tt-cert.service ]] && printf "%s\n" "tt-cert.service|/etc/systemd/system/tt-cert.service|644|root:root|daemon" "tt-cert.timer|/etc/systemd/system/tt-cert.timer|644|root:root|restart:tt-cert.timer")
nginx.conf|/etc/nginx/nginx.conf|644|root:root|nginx
vpn.toml|$TT_DIR/vpn.toml|600|root:root|restart:trusttunnel
hosts.toml|$TT_DIR/hosts.toml|600|root:root|restart:trusttunnel
rules.toml|$TT_DIR/rules.toml|600|root:root|restart:trusttunnel
EOF
}
srv_health() {
  local c d=${CFG[DECOY_DOMAIN]:-$(srv_domain)}
  unit_up trusttunnel 10 || { err "TrustTunnel не запустился"; journalctl -u trusttunnel -n 15 --no-pager >>"$LOG" 2>&1; return 1; }
  ss -Hlnt "sport = :$(srv_port)" | grep -q . || { err "TrustTunnel не слушает TCP $(srv_port)"; return 1; }
  ss -Hlnu "sport = :$(srv_port)" | grep -q . || { err "TrustTunnel не слушает UDP $(srv_port)"; return 1; }
  c=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 8 --resolve "$d:$(srv_port):127.0.0.1" "https://$d:$(srv_port)/" 2>/dev/null || true)
  [[ $c == 200 ]] || { err "Сайт-заглушка не открывается (ответ: ${c:-нет})"; return 1; }
}
srv_decoy() { # пересоздать сайт, если сменились домен или тема
  local want out
  want="$(cf DECOY_DOMAIN "$(srv_domain)") $(cf THEME random)"
  [[ -d $DECOY_ROOT && $(cat "$STATE/decoy.stamp" 2>/dev/null) == "$want" ]] && return 0
  out=$(py decoy "$DECOY_ROOT" $want) || return 1
  echo "$want" >"$STATE/decoy.stamp"
  command -v restorecon >/dev/null 2>&1 && restorecon -R "$DECOY_ROOT" 2>/dev/null
  DECOY_INFO=$out
}
# IPv6 на выходе сервера выключен: у TrustTunnel нет перехода на IPv4, и при нерабочем или частично
# рабочем IPv6 каждое соединение к сайту с IPv6-адресом ждёт 30 с и обрывается (проверено на реальном VPS).
# Сайты открываются по IPv4; шлюз IPv6 не пропускает. Включить вручную: IPV6_EGRESS="1" в tt.conf + tt apply.
ipv6_ok() {
  ip -6 route get 2001:4860:4860::8888 >/dev/null 2>&1 || return 1
  curl -6 -fsS -o /dev/null -m 6 https://www.google.com/generate_204 2>/dev/null \
    || curl -6 -fsS -o /dev/null -m 6 https://cloudflare.com/cdn-cgi/trace 2>/dev/null
}
srv_apply() {
  local s m rc=0
  if [[ -n ${CFG[IPV6]:-} ]]; then   # наследие 3.0.0–3.0.1: ключ IPV6 включался автоматически
    unset 'CFG[IPV6]'; conf_set IPV6_EGRESS "$(cf IPV6_EGRESS 0)"
    echo "$(date '+%F %T') IPv6 на выходе сервера выключен (ключ IPV6 заменён на IPV6_EGRESS=0)" >>"$LOG"
  fi
  install -d -m 755 "$STATE"; install -d -m 755 "$ACME_ROOT"
  srv_decoy || { err "Не удалось создать сайт-заглушку"; return 1; }
  s=$(mktemp -d)
  m=$(srv_stage "$s") || { rm -rf "${s:?}"; return 1; }
  apply_manifest "$s" "$m" srv_health || rc=1
  rm -rf "${s:?}"
  return "$rc"
}
srv_restart_checked() {
  local bk=$1
  if systemctl restart trusttunnel >>"$LOG" 2>&1 && srv_health; then rm -f "$bk"; return 0; fi
  if cp -a -- "$bk" "$TT_DIR/credentials.toml" && systemctl restart trusttunnel >>"$LOG" 2>&1 && srv_health; then
    rm -f "$bk"; warn "Изменение не применилось — прежние пользователи возвращены"
  else
    warn "Откат пользователей не подтверждён; копия: $bk"
  fi
  return 1
}
creds_backup() {
  local b
  b=$(mktemp "$STATE/creds.XXXXXX") || return 1
  cp -a "$TT_DIR/credentials.toml" "$b" || { rm -f "$b"; return 1; }
  echo "$b"
}

# ── сертификат ───────────────────────────────────────────────────────────────
certbot_bin() { command -v certbot 2>/dev/null || echo /opt/certbot/bin/certbot; }
acme_install() {
  [[ -x $ACME_BIN ]] && return 0
  local tmp; tmp=$(mktemp -d)
  fetch https://github.com/acmesh-official/acme.sh/archive/refs/heads/master.tar.gz "$tmp/a.tgz" && tar -xzf "$tmp/a.tgz" -C "$tmp" \
    && (cd "$tmp"/acme.sh-master && sh ./acme.sh --install --home "$ACME_HOME" --nocron --no-profile ${CFG[EMAIL]:+--accountemail "${CFG[EMAIL]}"}) \
    || { rm -rf "${tmp:?}"; return 1; }
  rm -rf "${tmp:?}"
  "$ACME_BIN" --home "$ACME_HOME" --set-default-ca --server letsencrypt
}
certbot_install() {
  command -v certbot >/dev/null 2>&1 || [[ -x /opt/certbot/bin/certbot ]] && return 0
  pkg_install certbot && return 0
  python3 -m venv /opt/certbot && /opt/certbot/bin/pip install --quiet --upgrade pip certbot
}
cert_hook_write() { # копия сертификата + SIGHUP: TrustTunnel перечитывает его без разрыва подключений
  install -d -m 755 "$LIB"
  cat >"$LIB/cert-hook.sh" <<EOF
#!/bin/sh
D=\$(sed -n 's/^DOMAIN="\\(.*\\)"/\\1/p' $CONF)
if [ -n "\${RENEWED_LINEAGE:-}" ] && [ -f "\$RENEWED_LINEAGE/fullchain.pem" ]; then
  mkdir -p "$ETC/certs/\$D" && chmod 700 "$ETC/certs/\$D"
  cp -L "\$RENEWED_LINEAGE/fullchain.pem" "$ETC/certs/\$D/fullchain.pem"
  cp -L "\$RENEWED_LINEAGE/privkey.pem" "$ETC/certs/\$D/privkey.pem"; chmod 600 "$ETC/certs/\$D/privkey.pem"
fi
systemctl is-active trusttunnel >/dev/null 2>&1 && systemctl reload trusttunnel || true
EOF
  chmod 755 "$LIB/cert-hook.sh"
}
cert_names_ok() {
  local crt have want
  crt=$(cert_dir)/fullchain.pem
  [[ -s $crt ]] || return 1
  have=$(openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null | grep -o 'DNS:[^,[:space:]]*' | cut -d: -f2 | sort -u | tr '\n' ' ')
  want=$(printf '%s\n' "$(srv_domain)" ${CFG[DECOY_DOMAIN]:+"${CFG[DECOY_DOMAIN]}"} | sort -u | tr '\n' ' ')
  [[ $have == "$want" ]]
}
cert_days() {
  local e; e=$(openssl x509 -enddate -noout -in "$(cert_dir)/fullchain.pem" 2>/dev/null | cut -d='' -f2) || { echo "-"; return; }
  [[ -n $e ]] || { echo "-"; return; }
  echo $(( ( $(date -d "$e" +%s) - $(date +%s) ) / 86400 ))
}
cert_label() { [[ $(cf CERT_CLIENT) == self ]] && echo "самоподписанный (тест)" || echo "Let's Encrypt · $([[ $(cf CERT_CLIENT) == certbot ]] && echo certbot || echo acme.sh)"; }
cert_issue() { # вывод — в журнал
  local d args=() em cdir rc=0
  cdir=$(cert_dir)
  for d in "$(srv_domain)" ${CFG[DECOY_DOMAIN]:+"${CFG[DECOY_DOMAIN]}"}; do args+=(-d "$d"); done
  install -d -m 700 "$ETC/certs" "$cdir"
  cert_hook_write
  if [[ $(cf ACME_CLIENT acme) == certbot ]]; then
    em=(--register-unsafely-without-email); [[ -n $(cf EMAIL) ]] && em=(-m "$(cf EMAIL)")
    "$(certbot_bin)" certonly --webroot -w "$ACME_ROOT" "${args[@]}" --cert-name "$(srv_domain)" --expand --keep-until-expiring \
      --non-interactive --agree-tos "${em[@]}" --deploy-hook "$LIB/cert-hook.sh" || return 1
    RENEWED_LINEAGE=/etc/letsencrypt/live/$(srv_domain) sh "$LIB/cert-hook.sh"
  else
    "$ACME_BIN" --home "$ACME_HOME" --issue --server letsencrypt "${args[@]}" -w "$ACME_ROOT" || rc=$?
    [[ $rc -eq 0 || $rc -eq 2 ]] || return 1   # 2 — сертификат ещё действителен
    "$ACME_BIN" --home "$ACME_HOME" --install-cert -d "$(srv_domain)" --fullchain-file "$cdir/fullchain.pem" \
      --key-file "$cdir/privkey.pem" --reloadcmd "$LIB/cert-hook.sh" || return 1
  fi
  [[ -s $cdir/fullchain.pem && -s $cdir/privkey.pem ]] && chmod 600 "$cdir/privkey.pem"
}
cert_self() {
  local cdir san
  san="DNS:$(srv_domain)"
  cdir=$(cert_dir)
  [[ -n ${CFG[DECOY_DOMAIN]:-} ]] && san+=",DNS:${CFG[DECOY_DOMAIN]}"
  install -d -m 700 "$ETC/certs" "$cdir"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 90 -subj "/CN=$(srv_domain)" \
    -addext "subjectAltName=$san" -keyout "$cdir/privkey.pem" -out "$cdir/fullchain.pem" && chmod 600 "$cdir/privkey.pem"
  cert_hook_write
}
cert_renew_check() { if [[ $(cf CERT_CLIENT) == certbot ]]; then "$(certbot_bin)" renew; else "$ACME_BIN" --home "$ACME_HOME" --cron; fi; }
cert_renew_force() { if [[ $(cf CERT_CLIENT) == certbot ]]; then "$(certbot_bin)" renew --force-renewal; else "$ACME_BIN" --home "$ACME_HOME" --renew -d "$(srv_domain)" --force; fi; }

# ── пользователи, ссылки, ключ шлюза ─────────────────────────────────────────
tt_link() {
  local out l args=("$TT_DIR/vpn.toml" "$TT_DIR/hosts.toml" -c "$1" -a "$(srv_domain):$(srv_port)" --name "$(srv_domain)" --format deeplink)
  [[ -n $(cf APP_DNS) ]] && args+=(--dns-upstream "$(cf APP_DNS)")
  out=$(cd "$TT_DIR" && ./trusttunnel_endpoint "${args[@]}" 2>/dev/null) || return 1
  while IFS= read -r l; do [[ $l == tt://* ]] && { printf '%s\n' "$l"; return 0; }; done <<<"$out"   # без конвейера: SIGPIPE
  return 1
}
tt_export() { (cd "$TT_DIR" && ./trusttunnel_endpoint "$TT_DIR/vpn.toml" "$TT_DIR/hosts.toml" -c "$1" -a "$(srv_domain):$(srv_port)" --format toml 2>/dev/null); }
gw_key() { tt_export "$1" | py key-encode; }
show_user() {
  local n=$1 l
  l=$(tt_link "$n") && [[ -n $l ]] || { err "Не удалось сформировать ссылку для $n"; return 1; }
  card "Пользователь $n"
  KV_W=9 kv "Сервер" "$(srv_domain):$(srv_port)"
  KV_W=9 kv "Логин" "$n"
  KV_W=9 kv "Пароль" "$(creds get "$n" 2>/dev/null)"
  card_end
  printf '\n  %s\n' "$l"
  command -v qrencode >/dev/null 2>&1 && { echo; qrencode -t ansiutf8 -m 2 "$l" 2>/dev/null | sed 's/^/  /'; }
  note "Приложение TrustTunnel или AdGuard VPN: «Добавить по ссылке» или отсканируйте QR-код."
}
show_key() {
  local k; k=$(gw_key "$1") || { err "Не удалось сформировать ключ"; return 1; }
  card "Ключ подключения шлюза · $1"
  card_line "На шлюзе запустите установку и вставьте эту строку, когда она спросит"
  card_line "«Ключ подключения» (на готовом шлюзе: hytr endpoint)."
  card_end
  printf '\n%s\n\n' "$k"
  note "В ключе пароль — не публикуйте его. Показать снова: hytr key $1"
}
pick_user() { local -a us; mapfile -t us < <(user_names); pick_from "$1" "${2:-Пользователь}" "${us[@]}"; }
users_table() { C_OK="$c_ok" C_DIM="$c_dim" C_0="$c_0" py users; }

u_add() {
  local n=${1:-} p=${2:-} b
  if [[ -z $n ]]; then
    note "Латиница, цифры, точка, _ и -. Для шлюза удобно отдельное имя, например gw."
    ask n "Имя нового пользователя" "" "$NAME_RE" "До 32 символов: латиница, цифры, . _ -"
  fi
  creds exists "$n" 2>/dev/null && die "Пользователь $n уже есть"
  b=$(creds_backup) || { warn "Не удалось сохранить пользователей"; return 1; }
  creds add "$n" "$p" >/dev/null || return 1
  srv_restart_checked "$b" || return 1
  ok "Пользователь $n добавлен"
  show_user "$n"
}
u_del() {
  local n=${1:-} b
  [[ -n $n ]] || { pick_user n "Кого удалить" && yesno "Удалить $n? Его устройства отключатся" n; } || return 0
  creds exists "$n" 2>/dev/null || die "Пользователя «$n» нет"
  b=$(creds_backup) || { warn "Не удалось сохранить пользователей"; return 1; }
  creds del "$n" || return 1
  srv_restart_checked "$b" && ok "Пользователь $n удалён"
}
u_pass() {
  local n=${1:-} p=${2:-} b
  [[ -n $n ]] || pick_user n "Чей пароль сменить" || return 1
  creds exists "$n" 2>/dev/null || die "Пользователя «$n» нет"
  b=$(creds_backup) || { warn "Не удалось сохранить пользователей"; return 1; }
  creds passwd "$n" "$p" >/dev/null || return 1
  srv_restart_checked "$b" || return 1
  ok "Пароль $n изменён — прежние ссылки больше не работают"
  show_user "$n"
}
u_limits() {
  local n h2 h3 b
  pick_user n "Кому задать лимит" || return 1
  note "Сколько одновременных подключений разрешено (0 — без ограничений)."
  ask h2 "HTTP/2 (TCP)" "0" '^[0-9]{1,4}$' "Число от 0 до 1000"
  ask h3 "HTTP/3 (QUIC)" "0" '^[0-9]{1,4}$' "Число от 0 до 1000"
  b=$(creds_backup) || { warn "Не удалось сохранить пользователей"; return 1; }
  creds limits "$n" "$h2" "$h3" || return 1
  srv_restart_checked "$b" && ok "Лимиты $n заданы"
}

# ── настройки ────────────────────────────────────────────────────────────────
srv_set() { settings_transaction srv_apply "$@"; }
s_dns() {
  dns_explain_app; note "Сейчас: $(dns_name "$(cf APP_DNS)")"
  APP_DNS=$(cf APP_DNS); pick_app_dns
  [[ $APP_DNS == "$(cf APP_DNS)" ]] && { note "Без изменений"; return 0; }
  conf_set APP_DNS "$APP_DNS"
  ok "DNS для приложений: $(dns_name "$APP_DNS")"
  note "Он попадает в ссылки: отправьте пользователям новые (пункт «Ссылка и QR-код»)."
}
s_theme() {
  local t
  section "Сайт-заглушка" "Его видит любой, кто откроет https://$(cf DECOY_DOMAIN "$(srv_domain)")$(srv_port_suffix "$(srv_port)") в браузере." "Сейчас: $(theme_name "$(cf THEME)")"
  choose_theme t "$(cf THEME random)"
  conf_set THEME "$t"
  srv_decoy && ok "Сайт обновлён: $(theme_name "$t")"
}
s_authcode() {
  local v
  section "Ответ на чужие запросы" "Что сервер отвечает на попытку подключиться без пароля (в том числе CONNECT)." \
    "404 выглядит как обычный сайт; 407 — стандартный ответ прокси, он выдаёт VPN." "Сейчас: $(cf AUTH_CODE 404)"
  choose v "" "$(cf AUTH_CODE 404)" \
    "404|404 Not Found|как у обычного сайта · рекомендуется" \
    "403|403 Forbidden|доступ запрещён" \
    "405|405 Method Not Allowed|метод не поддерживается" \
    "407|407 Proxy Auth Required|только если старое приложение не подключается"
  [[ $v == "$(cf AUTH_CODE 404)" ]] && { note "Без изменений"; return 0; }
  run "Применение" srv_set AUTH_CODE "$v" && ok "Ответ на чужие запросы: $v"
}
deny_list() { grep -vE '^\s*(#|$)' "$ETC/deny.list" 2>/dev/null || true; }
s_deny() {
  local c a
  while :; do
    section "Запрещённые адреса" "Сети, куда пользователи VPN не смогут подключаться (например, локальная сеть сервера)." \
      "Служебные 169.254.0.0/16 и fe80::/10 запрещены всегда."
    if [[ -n $(deny_list) ]]; then deny_list | sed 's/^/    /'; else note "  своих запретов нет"; fi
    echo; MI_W=28
    mi 1 "Запретить сеть или адрес"; mi 2 "Снять запрет"; mi 0 "Назад"
    mpick c
    case $c in
      1) a=; ask a "Сеть или адрес (например 192.168.0.0/16)" "" '^[0-9a-fA-F:.]+(/[0-9]{1,3})?$' "Нужен IP-адрес или сеть"
         grep -qxF "$a" "$ETC/deny.list" 2>/dev/null || echo "$a" >>"$ETC/deny.list"
         run "Применение" srv_apply && ok "Запрещено: $a" ;;
      2) a=; ask a "Какой запрет снять" "" '^[0-9a-fA-F:./]+$' "Введите адрес из списка"
         grep -qxF "$a" "$ETC/deny.list" 2>/dev/null || { warn "Такой записи нет"; continue; }
         grep -vxF "$a" "$ETC/deny.list" >"$ETC/deny.list.new"; mv -f "$ETC/deny.list.new" "$ETC/deny.list"
         run "Применение" srv_apply && ok "Запрет снят: $a" ;;
      0|"") return 0 ;;
      *) warn "Введите 0, 1 или 2" ;;
    esac
  done
}
s_cert() {
  section "Сертификат" "$(cert_label) · $(srv_domain)${CFG[DECOY_DOMAIN]:+, ${CFG[DECOY_DOMAIN]}} · осталось $(cert_days) дн." \
    "Продлевается сам (проверка раз в сутки); сервер подхватывает его без разрыва подключений."
  [[ $(cf CERT_CLIENT) == self ]] && { note "Тестовый сертификат не продлевается."; return 0; }
  echo; MI_W=24
  mi 1 "Проверить продление" "продлит, только если пора"
  mi 2 "Перевыпустить сейчас" "расходует квоту Let's Encrypt"
  mi 0 "Назад"
  local c; mpick c
  case $c in
    1) run "Проверка продления сертификата" cert_renew_check ;;
    2) yesno "Перевыпустить? У Let's Encrypt лимит — 5 одинаковых сертификатов в неделю" n && run "Перевыпуск сертификата" cert_renew_force ;;
  esac
  return 0
}

# ── состояние, обновление, удаление ──────────────────────────────────────────
srv_status() {
  local c d ip dnsip
  section "Сервер $(srv_domain)"
  KV_W=16
  kv "TrustTunnel" "$(dot_state trusttunnel) · $(bin_version "$TT_DIR")"
  kv "Адрес" "$(srv_domain):$(srv_port) (TCP + UDP)"
  kv "Пользователи" "$(creds count) · онлайн $(py users --online)"
  kv "DNS приложений" "$(dns_name "$(cf APP_DNS)")"
  kv "Сертификат" "$(cert_label) · $(cert_days) дн."
  kv "IPv6 на выходе" "$([[ $(cf IPV6_EGRESS 0) == 1 ]] && echo включён || echo 'выключен (сайты открываются по IPv4)')"
  section "Проверки"
  chk() { if eval "$2"; then ok "$1"; else err "$1"; fi; }
  chk "TrustTunnel работает" 'systemctl is-active --quiet trusttunnel'
  chk "Порт $(srv_port): TCP (HTTP/2) и UDP (HTTP/3)" 'ss -Hlnt "sport = :$(srv_port)" | grep -q . && ss -Hlnu "sport = :$(srv_port)" | grep -q .'
  chk "nginx работает (сайт и продление сертификата)" 'systemctl is-active --quiet nginx'
  for d in "$(srv_domain)" ${CFG[DECOY_DOMAIN]:+"${CFG[DECOY_DOMAIN]}"}; do
    c=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 8 --resolve "$d:$(srv_port):127.0.0.1" "https://$d:$(srv_port)/" 2>/dev/null || true)
    chk "https://$d$(srv_port_suffix "$(srv_port)") открывается как обычный сайт" '[[ $c == 200 ]]'
  done
  if [[ $(cf CERT_CLIENT) != self ]]; then
    ip=$(public_ip)
    for d in "$(srv_domain)" ${CFG[DECOY_DOMAIN]:+"${CFG[DECOY_DOMAIN]}"}; do
      dnsip=$(resolve4 "$d")
      chk "DNS: $d → ${dnsip:-нет записи}" '[[ -n $ip && $dnsip == "$ip" ]]'
    done
  fi
  section "Подключения"; users_table
}
# shellcheck disable=SC2120  # необязательный аргумент — версия
srv_update() {
  local cur want
  cur=$(bin_version "$TT_DIR"); want=${1:-$(gh_latest TrustTunnel/TrustTunnel)}
  section "Обновление TrustTunnel" "Установлено: $cur · последняя стабильная: ${want:-не удалось узнать}"
  [[ -n $want ]] || return 1
  want="v${want#v}"
  [[ $want == "$cur" ]] && { ok "Уже последняя версия"; return 0; }
  local bk; bk=$(mktemp -d) || return 1
  snapshot_files "$bk" "$TT_DIR" trusttunnel_endpoint trusttunnel_endpoint.sig VERSION && [[ -f $bk/trusttunnel_endpoint ]] || { rm -rf "${bk:?}"; warn "Не удалось сохранить сервер"; return 1; }
  if run "Загрузка и проверка подписи $want" bin_install server "$want" && systemctl restart trusttunnel >>"$LOG" 2>&1 && srv_health && conf_set TT_VERSION "$want"; then
    rm -rf "${bk:?}"; ok "TrustTunnel обновлён: $cur → $want"; return 0
  fi
  if restore_files "$bk" "$TT_DIR" trusttunnel_endpoint trusttunnel_endpoint.sig VERSION && systemctl restart trusttunnel >>"$LOG" 2>&1 && srv_health; then
    rm -rf "${bk:?}"; warn "Версия $want не заработала — возвращена $cur"
  else warn "Откат сервера не подтверждён; копия: $bk"; fi
  return 1
}
srv_uninstall() {
  local b
  section "Удаление сервера" "Будут остановлены и удалены TrustTunnel, сайт-заглушка и настройки tt." \
    "Копия настроек, пользователей и сертификата останется в /root."
  yesno "Удалить сервер TrustTunnel с этого VPS?" n || return 0
  b=/root/tt-backup-$(date +%Y%m%d-%H%M%S); install -d -m 700 "$b"
  cp -a "$ETC" "$b/etc-tt" 2>/dev/null; cp -a "$TT_DIR/credentials.toml" "$b/" 2>/dev/null
  systemctl disable --now trusttunnel tt-cert.timer >>"$LOG" 2>&1 || true
  rm -f /etc/systemd/system/trusttunnel.service /etc/systemd/system/tt-cert.service /etc/systemd/system/tt-cert.timer
  systemctl daemon-reload
  [[ -f $ETC/nginx.conf.orig ]] && cp -a "$ETC/nginx.conf.orig" /etc/nginx/nginx.conf && { nginx -t >>"$LOG" 2>&1 && systemctl reload-or-restart nginx >>"$LOG" 2>&1 || true; }
  fw_close "$(srv_port)/tcp" "$(srv_port)/udp" 80/tcp || return 1
  rm -rf "${TT_DIR:?}" "${DECOY_ROOT:?}" "${ACME_ROOT:?}" "${ETC:?}" "${STATE:?}" "${LIB:?}"
  ok "Сервер удалён. Копия настроек: $b"
  note "acme.sh/certbot и nginx оставлены (могут использоваться другими сайтами). Команда tt удалится последней."
  rm -f "$BIN"
}

# ── установка ────────────────────────────────────────────────────────────────
srv_preflight_ports() {
  local p who svc
  for p in 80 "$PORT"; do
    who=$(port_users tcp "$p")
    [[ -z $who || $who == *nginx* || $who == *trusttunnel* ]] && continue
    warn "Порт $p/tcp занят: $who"
    svc=; case $who in *apache2*) svc=apache2 ;; *httpd*) svc=httpd ;; esac
    if [[ -n $svc ]] && yesno "Остановить и отключить $svc? Порты 80 и $PORT нужны серверу" n; then
      systemctl disable --now "$svc" >>"$LOG" 2>&1 || true; sleep 1
      [[ -z $(port_users tcp "$p") ]] && { ok "$svc остановлен и отключён"; continue; }
    fi
    yesno "Продолжить с занятым портом? Сервер может не запуститься" n || die "Освободите порт $p и запустите установку снова"
  done
  who=$(port_users udp "$PORT")
  [[ -n $who && $who != *trusttunnel* ]] && warn "Порт $PORT/udp занят ($who) — HTTP/3 работать не будет"
  ok "Проверка портов 80/tcp и $PORT tcp+udp завершена"
}
norm_domain() { local d=${1,,}; d=${d//[[:space:]]/}; d=${d#http://}; d=${d#https://}; d=${d%%/*}; d=${d%%:*}; printf '%s' "${d%.}"; }
v_domain() { [[ $(norm_domain "$1") =~ $DOMAIN_RE ]]; }
v_domain_or_dash() { [[ $1 == - ]] || v_domain "$1"; }
v_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
v_users() { local n seen=" "; for n in $1; do [[ $n =~ $NAME_RE && $seen != *" $n "* ]] || return 1; seen+="$n "; done; [[ $seen != " " ]]; }

srv_questions() {
  local ip r existing t dd ac
  ip=$(public_ip)
  section "Домен" \
    "Создайте у регистратора A-запись: домен → ${ip:-IP этого сервера}." \
    "По этому имени подключается VPN, а посторонние видят обычный сайт." \
    "Лучше нейтральное имя: www, cdn, mail. В Cloudflare — режим «DNS only»."
  DOMAIN=${DOMAIN:-}; [[ -n $DOMAIN ]] || DOMAIN=
  ask DOMAIN "Домен сервера" "$(cf DOMAIN)" "" "Нужно доменное имя, например www.example.com" v_domain
  DOMAIN=$(norm_domain "$DOMAIN")
  r=$(resolve4 "$DOMAIN")
  if [[ -n $r && $r == "$ip" ]]; then ok "$DOMAIN → $r"
  else warn "$DOMAIN пока указывает ${r:+на $r}${r:-в никуда}. Создайте запись — проверю ещё раз перед выпуском сертификата."; fi

  EMAIL=${EMAIL:-}
  if [[ ${CERT_SELF_SIGNED:-0} != 1 ]]; then
    section "E-mail" "Let's Encrypt напишет, если с сертификатом что-то пойдёт не так. Можно пропустить."
    ask EMAIL "E-mail" "$(cf EMAIL)" '^([^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+)?$' "Похоже, в адресе ошибка"
  fi

  existing=$(user_names | tr '\n' ' ' | sed 's/ $//')
  if [[ -n $existing ]]; then
    USERS=; section "Пользователи"; ok "Сохраняются: $existing"
  else
    section "Пользователи" "Имена через пробел — каждому своя ссылка и пароль." \
      "Для шлюза заведите отдельного пользователя, например gw."
    USERS=${USERS:-}; ask USERS "Пользователи" "phone gw" "" "Латиница, цифры, . _ - (до 32 символов), без повторов" v_users
  fi

  dns_explain_app
  if [[ -n ${APP_DNS:-} ]]; then ok "DNS: $(dns_name "$APP_DNS")"
  else APP_DNS=$(cf APP_DNS); [[ -f $CONF ]] || APP_DNS=; pick_app_dns cloudflare; fi

  THEME=${THEME:-$(cf THEME random)}; ACME_CLIENT=${ACME_CLIENT:-$(cf ACME_CLIENT acme)}
  DECOY_DOMAIN=${DECOY_DOMAIN:-$(cf DECOY_DOMAIN)}
  echo
  if yesno "Дополнительные параметры (сайт-заглушка, сертификаты)?" n; then
    section "Сайт-заглушка" "Его видит любой, кто откроет домен в браузере."
    t=$THEME; THEME=; choose_theme THEME "$t"
    section "Второе имя для сайта" "Обычно не нужно: сайт открывается по тому же домену." \
      "Если указать второе имя, оба попадут в сертификат. «-» — не нужно."
    dd=${DECOY_DOMAIN:--}; DECOY_DOMAIN=; ask DECOY_DOMAIN "Второе имя" "$dd" "" "Доменное имя или «-»" v_domain_or_dash
    if [[ ${CERT_SELF_SIGNED:-0} != 1 ]]; then
      section "Программа для сертификатов"
      ac=$ACME_CLIENT; ACME_CLIENT=
      choose ACME_CLIENT "" "$ac" "acme|acme.sh|лёгкая, без лишних пакетов · рекомендуется" "certbot|certbot|официальный клиент Let's Encrypt"
    fi
  fi
  [[ $DECOY_DOMAIN == - ]] && DECOY_DOMAIN=
  DECOY_DOMAIN=$(norm_domain "$DECOY_DOMAIN"); [[ $DECOY_DOMAIN == "$DOMAIN" ]] && DECOY_DOMAIN=
  [[ $PORT == 443 ]] || warn "Порт $PORT: проверка Let's Encrypt всё равно идёт через 80/tcp"

  card "Проверьте настройки"
  kv "Сервер" "$DOMAIN:$PORT  (TCP + UDP)"
  kv "Сайт-заглушка" "https://${DECOY_DOMAIN:-$DOMAIN}$(srv_port_suffix "$PORT") · тема: $(theme_name "$THEME")"
  if [[ ${CERT_SELF_SIGNED:-0} == 1 ]]; then kv "Сертификат" "самоподписанный (тестовый стенд)"
  else kv "Сертификат" "Let's Encrypt · $([[ $ACME_CLIENT == certbot ]] && echo certbot || echo acme.sh)${EMAIL:+ · $EMAIL}"; fi
  kv "Пользователи" "${USERS:-$existing}"
  kv "DNS приложений" "$(dns_name "$APP_DNS")"
  kv "TrustTunnel" "${TT_VERSION:-последняя стабильная версия}"
  card_end
  echo
  yesno "Начать установку?" y || die "Отменено — ничего не изменено"
}

srv_install() {
  steps 7
  step "Проверка системы"
  ok "$(sys_line)"
  arch >/dev/null || die "Процессор $(uname -m) не поддерживается: нужен x86_64 или aarch64"
  if hytr_is_link; then
    PORT=$(cf LINK_TT_PORT)
    srv_valid_port "$PORT" || die "Некорректный порт пары"
    note "TrustTunnel port: $PORT (TCP + UDP, from pairing)"
  else srv_select_port; fi
  srv_preflight_ports
  srv_questions
  conf_set ROLE server DOMAIN "$DOMAIN" DECOY_DOMAIN "$DECOY_DOMAIN" PORT "$PORT" EMAIL "$EMAIL" ACME_CLIENT "$ACME_CLIENT" \
    THEME "$THEME" APP_DNS "$APP_DNS" AUTH_CODE "$(cf AUTH_CODE 404)" \
    IPV6_EGRESS "$(cf IPV6_EGRESS 0)"

  step "Подготовка системы"
  ensure_swap
  run "Установка пакетов (nginx, python3, openssl, gnupg)" srv_pkgs || die "Пакеты не установились"
  [[ -f $ETC/nginx.conf.orig || ! -f /etc/nginx/nginx.conf ]] || cp -a /etc/nginx/nginx.conf "$ETC/nginx.conf.orig"
  if [[ ${CERT_SELF_SIGNED:-0} != 1 ]]; then
    if [[ $ACME_CLIENT == certbot ]]; then run "Установка certbot" certbot_install || die "Не удалось установить certbot"
    else run "Установка acme.sh" acme_install || die "Не удалось установить acme.sh (нет доступа к github.com?)"; fi
  fi

  step "TrustTunnel"
  local ver=${TT_VERSION:-}
  if [[ -x $TT_DIR/trusttunnel_endpoint && -z $ver ]]; then ok "Уже установлен: $(bin_version "$TT_DIR") (обновление — hytr components)"
  else
    [[ -n $ver ]] || ver=$(gh_latest TrustTunnel/TrustTunnel)
    if [[ -n $ver ]]; then ok "Версия: ${ver}"; else ver=$TT_PINNED; warn "GitHub не ответил — ставлю проверенную $ver"; fi
    run "Загрузка и проверка подписи" bin_install server "v${ver#v}" || die "Не удалось установить TrustTunnel"
    conf_set TT_VERSION "v${ver#v}"
  fi

  step "Сайт-заглушка"
  install -d -m 755 "$STATE" "$ACME_ROOT"
  srv_decoy || die "Не удалось создать сайт"
  ok "Сайт «${DECOY_INFO#* }» готов — $(theme_name "${DECOY_INFO%% *}")"
  local s; s=$(mktemp -d); srv_nginx_main >"$s/nginx.conf"
  apply_manifest "$s" "nginx.conf|/etc/nginx/nginx.conf|644|root:root|nginx" true || die "nginx не принял настройки. Журнал: $LOG"
  rm -rf "${s:?}"
  case $(fw_kind) in
    none) if hytr_is_link; then note "80/tcp ACME; TrustTunnel — private overlay (nft guard)"; else note "Файрвол не включён — проверьте, что у хостера открыты 80/tcp и $PORT tcp+udp"; fi ;;
    *) if hytr_is_link; then fw_open 80/tcp || die "ACME firewall"; ok "80/tcp ACME; TrustTunnel — private overlay"; else fw_open 80/tcp "$PORT/tcp" "$PORT/udp" || die "Не удалось открыть порты"; ok "Файрвол: открыты 80/tcp и $PORT tcp+udp"; fi ;;
  esac

  step "Сертификат"
  if [[ ${CERT_SELF_SIGNED:-0} == 1 ]]; then
    if [[ $(cf CERT_CLIENT) != self ]] || ! cert_names_ok; then run "Самоподписанный сертификат" cert_self || die "Не удалось создать сертификат"; else cert_hook_write; fi
    conf_set CERT_CLIENT self
    warn "Тестовый режим: самоподписанный сертификат (уходит в ссылки и ключ шлюза)"
  elif [[ $(cf CERT_CLIENT) == "$ACME_CLIENT" ]] && cert_names_ok && (( $(cert_days) > 20 )); then
    cert_hook_write; ok "Действующий сертификат: ещё $(cert_days) дн. — Let's Encrypt не трогаю"
  else
    local ip r bad d
    ip=$(public_ip)
    while :; do
      bad=0
      for d in "$DOMAIN" ${DECOY_DOMAIN:+"$DECOY_DOMAIN"}; do
        r=$(resolve4 "$d")
        if [[ -n $r && $r == "$ip" ]]; then ok "DNS: $d → $r"; else err "DNS: $d → ${r:-нет записи} (нужно $ip)"; bad=1; fi
      done
      (( bad )) || break
      note "  Let's Encrypt проверит домен по этой записи. Обычно она появляется за 1–10 минут."
      yesno "Проверить ещё раз?" y || die "Создайте A-запись и запустите установку снова"
    done
    until run "Выпуск сертификата Let's Encrypt" cert_issue; do
      note "  Частые причины: закрыт 80/tcp у хостера, домен за CDN-прокси, запись ещё не обновилась."
      yesno "Попробовать ещё раз?" y || die "Без сертификата сервер не запустится. Исправьте и запустите установку снова"
    done
    conf_set CERT_CLIENT "$ACME_CLIENT"
    ok "Сертификат на $(cert_days) дн., продлевается сам"
  fi

  step "Запуск сервера"
  local u
  for u in $USERS; do creds exists "$u" 2>/dev/null || { creds add "$u" >/dev/null && ok "Пользователь $u создан"; }; done
  [[ $(creds count) -gt 0 ]] || die "Нет ни одного пользователя"
  run "Настройка и запуск TrustTunnel" srv_apply || die "Сервер не запустился. Журнал: $LOG"
  systemctl enable trusttunnel >>"$LOG" 2>&1
  [[ -f /etc/systemd/system/tt-cert.timer ]] && systemctl enable --now tt-cert.timer >>"$LOG" 2>&1
  ok "TrustTunnel слушает $PORT: HTTP/2 (TCP) и HTTP/3 (QUIC)"

  step "Проверка"
  srv_status >/dev/null 2>&1 || true
  srv_health && ok "Сервер отвечает, сайт-заглушка открывается" || warn "Проверьте состояние: hytr status"

  printf '\n  %s✓ Сервер TrustTunnel готов%s\n' "$c_ok$c_b" "$c_0"
  card "Сервер"
  kv "Адрес" "$DOMAIN:$PORT"
  kv "Сайт" "https://${DECOY_DOMAIN:-$DOMAIN}$(srv_port_suffix "$PORT") — обычный сайт для посторонних"
  kv "Сертификат" "$(cert_label)"
  kv "Управление" "hytr"
  kv "Журнал" "$LOG"
  card_end
  note "Маскировка: сервер выглядит как обычный сайт, но при пристальном анализе (объём и время трафика,"
  note "отпечаток TLS) VPN можно распознать. Это свойство любого VPN, а не настройки."
  local gw=''
  for u in $(user_names); do
    case $u in gw|gateway|router) gw=$u; continue ;; esac
    show_user "$u"
  done
  if [[ -n $gw ]]; then show_key "$gw"; else echo; note "Для шлюза: hytr key ИМЯ — ключ подключения одной строкой."; fi
}
srv_pkgs() {
  case $PM in
    apt) pkg_install curl tar gnupg ca-certificates nginx python3 openssl iproute2; pkg_install qrencode || return 1 ;;
    dnf) pkg_install epel-release || true
         pkg_install curl tar gnupg2 ca-certificates nginx python3 openssl iproute; pkg_install qrencode policycoreutils-python-utils || true ;;
  esac
  local m; for m in nginx python3 openssl curl gpg ss; do command -v "$m" >/dev/null 2>&1 || { echo "нет $m"; return 1; }; done
}

# ── меню ─────────────────────────────────────────────────────────────────────
srv_settings_menu() {
  local c
  while :; do
    cls; banner "TrustTunnel" "настройки · $(srv_domain)"
    MI_W=32
    mi 1 "DNS для приложений" "$(dns_name "$(cf APP_DNS)")"
    mi 2 "Сайт-заглушка" "$(theme_name "$(cf THEME)")"
    mi 3 "Ответ на чужие запросы" "$(cf AUTH_CODE 404)"
    mi 4 "Лимит подключений пользователя"
    mi 5 "Запрещённые адреса" "$(deny_list | wc -l)"
    mi 6 "Сертификат" "$(cert_days) дн."
    mi 0 "Назад"
    mpick c
    case $c in
      1) (s_dns) ;; 2) (s_theme) ;; 3) (s_authcode) ;; 4) (u_limits) ;;
      5) (s_deny); conf_load; continue ;; 6) (s_cert) ;;
      0|"") return 0 ;;
      *) warn "Введите число от 0 до 6"; sleep 1; continue ;;
    esac
    conf_load; pause
  done
}
srv_menu() {
  local c n
  while :; do
    cls; banner "TrustTunnel" "сервер · $(srv_domain)"
    printf '  %s  %s%s · %s польз. · онлайн %s · сертификат %s дн.%s\n' "$(dot_state trusttunnel)" "$c_dim" \
      "$(bin_version "$TT_DIR")" "$(creds count)" "$(py users --online)" "$(cert_days)" "$c_0"
    MI_W=26
    mhead "Пользователи"
    mi 1 "Список и подключения"; mi 2 "Добавить"; mi 3 "Ссылка и QR-код"; mi 4 "Ключ для шлюза"
    mi 5 "Сменить пароль"; mi 6 "Удалить"
    mhead "Сервер"
    mi 7 "Проверка состояния"; mi 8 "Настройки" "DNS, сайт, сертификат ›"; mi 9 "Обслуживание" "обновления, журнал ›"
    mi 0 "Выход"
    mpick c
    case $c in
      1) echo; users_table ;;
      2) (u_add) ;;
      3) pick_user n "Чью ссылку показать" && (show_user "$n") ;;
      4) note "Ключ переносит на шлюз адрес сервера, логин и пароль одной строкой."; pick_user n "Для какого пользователя" && (show_key "$n") ;;
      5) (u_pass) ;;
      6) (u_del) ;;
      7) srv_status ;;
      8) srv_settings_menu; continue ;;
      9) maint_menu; continue ;;
      0|q|Q) echo; exit 0 ;;
      *) warn "Введите число от 0 до 9"; sleep 1; continue ;;
    esac
    conf_load; pause
  done
}

onoff() { [[ ${1:-0} == 1 ]] && echo "да" || echo "нет"; }

ep_host() { py ep host 2>/dev/null || echo "?"; }

ep_info() { py ep info 2>/dev/null || echo "?"; }

doh_name() {
  case ${1:-cloudflare} in
    cloudflare) echo "Cloudflare" ;; quad9) echo "Quad9" ;; google) echo "Google" ;; opendns) echo "OpenDNS" ;;
    custom) [[ ${2:-} == https://dns.nextdns.io/* ]] && echo "NextDNS" || echo "${2:-свой}" ;; *) echo "$1" ;;
  esac
}

ru_dns_name() {
  case ${1:-yandex} in
    yandex) echo "Яндекс" ;; yandex-doh) echo "Яндекс DoH" ;; system) echo "DNS хостера" ;;
    cloudflare-doh) echo "Cloudflare DoH" ;; quad9-doh) echo "Quad9 DoH" ;; google-doh) echo "Google DoH" ;;
    opendns-doh) echo "OpenDNS DoH" ;; custom) echo "${2:-свой}" ;; *) echo "$1" ;;
  esac
}

dns_explain_tunnel() {
  section "DNS для зарубежных и заблокированных сайтов" \
    "Через него узнаются адреса всех сайтов, которые идут через TrustTunnel." \
    "Запросы шифруются и уходят через туннель — ни провайдер, ни хостер шлюза их не видят."
}

dns_explain_ru() {
  section "DNS для российских сайтов" \
    "Только для доменов из российских списков (банки, Госуслуги, маркетплейсы…)." \
    "Запросы идут напрямую с этого сервера, чтобы сайты отдавали российские адреса и открывались быстро." \
    "Зарубежные домены сюда не попадают никогда."
}

pick_doh() { # → DOH DOH_URL
  local k='' def=${DOH:-cloudflare} url
  [[ $def == custom && ${DOH_URL:-} == https://dns.nextdns.io/* ]] && def=nextdns
  choose k "" "$def" \
    "cloudflare|Cloudflare|1.1.1.1 · самый быстрый" \
    "quad9|Quad9|9.9.9.9 · блокирует вредоносные сайты" \
    "google|Google|8.8.8.8" \
    "opendns|OpenDNS|208.67.222.222 · Cisco" \
    "nextdns|NextDNS|ваш профиль с фильтрами" \
    "custom|Свой DoH|https://…"
  case $k in
    nextdns) url=; [[ ${DOH_URL:-} == https://dns.nextdns.io/* ]] && url=$DOH_URL; DOH_URL=
             note "Адрес профиля — в настройках NextDNS (my.nextdns.io), вида https://dns.nextdns.io/abc123"
             ask DOH_URL "Адрес профиля NextDNS" "$url" '^https://dns\.nextdns\.io/[A-Za-z0-9]+$' "Нужен адрес вида https://dns.nextdns.io/abc123"
             DOH=custom ;;
    custom) url=${DOH_URL:-}; DOH_URL=; ask DOH_URL "Адрес DoH" "$url" "$RE_DOH_URL" "Нужен адрес вида https://dns.example/dns-query"; DOH=custom ;;
    *) DOH=$k; DOH_URL= ;;
  esac
}

v_ru_custom() { [[ $1 =~ $RE_IPV4 || $1 =~ $RE_DOH_URL ]]; }

pick_ru_dns() { # → RU_DNS RU_DNS_CUSTOM
  local k='' c
  choose k "" "${RU_DNS:-yandex}" \
    "yandex|Яндекс|77.88.8.8 · российский · рекомендуется" \
    "yandex-doh|Яндекс DoH|российский, шифрованный" \
    "system|DNS хостера|настройки этого сервера" \
    "cloudflare-doh|Cloudflare DoH|1.1.1.1 · зарубежный, шифрованный" \
    "quad9-doh|Quad9 DoH|9.9.9.9 · зарубежный, шифрованный" \
    "google-doh|Google DoH|8.8.8.8 · зарубежный, шифрованный" \
    "opendns-doh|OpenDNS DoH|208.67.222.222 · зарубежный, шифрованный" \
    "custom|Свой|IPv4 или https://…"
  RU_DNS=$k; RU_DNS_CUSTOM=
  if [[ $k == custom ]]; then c=$(cf RU_DNS_CUSTOM); ask RU_DNS_CUSTOM "IPv4 или адрес DoH" "$c" "" "Нужен IPv4-адрес или https://…" v_ru_custom; fi
}

gw_exit_ip() { curl -q -fsS --noproxy '' -m 15 -x "socks5h://127.0.0.1:$TEST_PORT" https://api.ipify.org 2>/dev/null; }

gw_apply() {
  local s m rc=0
  [[ $(cf RU_DIRECT 0) == 1 ]] || true
  s=$(mktemp -d) || return 1
  m=$(gw_stage "$s") || { rm -rf "${s:?}"; return 1; }
  apply_manifest "$s" "$m" gw_reconcile || rc=1
  rm -rf "${s:?}"
  (( rc == 0 )) || return "$rc"
  if [[ $(cf RU_DIRECT 0) == 1 ]]; then systemctl enable --now tt-ru.timer >>"$LOG" 2>&1 || warn "Не удалось запустить таймер списков"; else systemctl disable --now tt-ru.timer >>"$LOG" 2>&1 || warn "Не удалось остановить таймер списков"; fi
  return "$rc"
}

gw_set() { settings_transaction gw_apply "$@"; }

gw_guard() {
  local data kind addr port endpoints='' dns='' a='' link_oif=''
  conf_load
  if hytr_is_link; then link_oif='oifname "wg-hytr" '; fi
  data=$(py guard-targets "$TTC_DIR/trusttunnel_client.toml") || return 1
  while read -r kind addr port; do
    [[ -n $kind ]] || continue
    case $kind in
      endpoint) endpoints+="${endpoints:+, }$addr . $port" ;;
      dns) dns+="${dns:+, }$addr" ;;
      *) return 1 ;;
    esac
  done <<<"$data"
  if [[ -n $endpoints ]]; then
    a+="meta skuid ttclient ${link_oif}ip daddr . tcp dport { $endpoints } accept"$'\n'
    a+="meta skuid ttclient ${link_oif}ip daddr . udp dport { $endpoints } accept"$'\n'
  else
    warn "hytr guard: нет разрешённых адресов сервера"
  fi
  if [[ -n $dns ]] && ! hytr_is_link; then
    a+="meta skuid ttclient ip daddr { $dns } udp dport 53 accept"$'\n'
    a+="meta skuid ttclient ip daddr { $dns } tcp dport 53 accept"$'\n'
  fi
  nft -f - <<NFT
table inet tt_guard
delete table inet tt_guard
table inet tt_guard {
  chain output {
    type filter hook output priority filter; policy accept;
    meta skuid ttclient oifname "lo" ct state established,related accept
    $a
    meta skuid ttclient counter reject
  }
  chain input {
    type filter hook input priority filter; policy accept;
    iifname != "lo" tcp dport $SOCKS_PORT drop
    iifname != "lo" udp dport $SOCKS_PORT drop
  }
}
NFT
}

ru_count() { # kind, SRS file → number of validated entries
  local decoded count
  decoded=$(mktemp) || return 1
  if ! timeout 60 "$SB_BIN" rule-set decompile --output "$decoded" "$2" >>"$LOG" 2>&1 ||
     ! count=$(py rule-count "$1" "$decoded" 2>>"$LOG"); then
    rm -f "$decoded"; return 1
  fi
  rm -f "$decoded"
  [[ $count =~ ^[1-9][0-9]*$ ]] || return 1
  printf '%s\n' "$count"
}

ru_fetch() { # url file kind — verify complete SRS, not just its header
  local i count
  for i in 1 2 3 4 5; do
    if curl -q -fsSL --proto '=https' --proto-redir '=https' --noproxy '' --connect-timeout 20 -m 180 --max-filesize 67108864 -x "socks5h://127.0.0.1:$TEST_PORT" -o "$2" "$1" 2>>"$LOG" &&
       count=$(ru_count "$3" "$2"); then
      printf '%s\n' "$count"; return 0
    fi
    echo "$(date '+%F %T') список: попытка $i не удалась ($1)" >>"$LOG"
    (( i < 5 )) && sleep $((i * 3))
  done
  return 1
}

ru_active_dir() {
  local gen
  gen=$(cf RU_GENERATION)
  if [[ -z $gen ]]; then printf '%s\n' "$RULES_DIR"
  elif [[ $gen =~ ^gen-[0-9]{14}-[a-zA-Z0-9]{6}$ ]]; then printf '%s\n' "$RULES_DIR/$gen"
  else return 1; fi
}

ru_gc() { # keep recent generations and every generation referenced by rollback/config
  local dir rc active
  active=$(ru_active_dir) || return 1
  while IFS= read -r dir; do
    [[ -n $dir && $dir != "$active" ]] || continue
    grep -RFq -- "$dir/" "$BK_DIR" /etc/sing-box/config.json 2>/dev/null; rc=$?
    if (( rc == 1 )); then rm -rf -- "$dir"; fi
  done < <(find "$RULES_DIR" -mindepth 1 -maxdepth 1 -type d -name 'gen-*' | sort -r | tail -n +13)
  return 0
}

ru_download() { # effective policy overrides (pairs), one immutable generation
  local kind tag url dst new old stage sets gen active validation fail=0 batch_changed=0
  RU_CHANGED=0
  install -d -m 755 "$RULES_DIR" || return 1
  py sets-init || return 1
  sets=$(py sets "$@") || return 1
  [[ -n $sets ]] || return 1
  active=$(ru_active_dir) || return 1
  stage=$(mktemp -d "$RULES_DIR/gen-$(date +%Y%m%d%H%M%S)-XXXXXX") || return 1
  gen=${stage##*/}
  printf '%s\n' "$sets" >"$stage/sources.conf" || { rm -rf "${stage:?}"; return 1; }
  files_equal "$stage/sources.conf" "$active/sources.conf" || batch_changed=1
  while read -r kind tag url; do
    [[ $tag =~ ^[a-z0-9][a-z0-9-]{0,80}$ && $url == https://* ]] || { fail=1; break; }
    dst=$active/$tag.srs
    if ! new=$(ru_fetch "$url" "$stage/$tag.srs" "$kind"); then
      warn "Не удалось скачать или проверить $tag (подробности: $LOG)"; fail=1; continue
    fi
    if ! files_equal "$stage/$tag.srs" "$dst"; then
      batch_changed=1
      if [[ -f $dst ]] && old=$(ru_count "$kind" "$dst"); then
        if (( new * 2 < old )); then
          warn "Список $tag уменьшился больше чем вдвое ($old → $new записей)"; fail=1; continue
        fi
      fi
    fi
    note "  ↓ $tag ($new записей, проверен)"
  done <<<"$sets"
  if (( fail )); then
    rm -rf "${stage:?}"; warn "Пакет отклонён, рабочее поколение не изменено"; return 1
  fi
  chmod 755 "$stage" && chmod 644 "$stage"/*.srs "$stage/sources.conf" || { rm -rf "${stage:?}"; return 1; }
  validation=$(mktemp -d) || { rm -rf "${stage:?}"; return 1; }
  if ! TT_SB_VERSION="$(sb_version)" py render singbox "$validation" RU_GENERATION "$gen" RU_DIRECT 1 "$@" ||
     ! "$SB_BIN" check -c "$validation/config.json" >>"$LOG" 2>&1; then
    rm -rf "${stage:?}" "${validation:?}"; warn "Новый набор не прошёл sing-box check"; return 1
  fi
  rm -rf "${validation:?}"
  if (( ! batch_changed )); then
    rm -rf "${stage:?}"
    if (( $# )); then gw_set "$@"; else gw_apply; fi
    return $?
  fi
  command -v restorecon >/dev/null 2>&1 && restorecon -R "$stage" 2>/dev/null || true
  # Only the config points to the new generation; the running instance sees no mixed batch.
  if gw_set RU_GENERATION "$gen" "$@"; then
    RU_CHANGED=1
    ru_gc
    return 0
  fi
  warn "Поколение не активировано; сохранено для диагностики: $stage"
  return 1
}

ru_update() {
  [[ $(cf RU_DIRECT 0) == 1 ]] || { note "Режим «российские сайты напрямую» выключен — обновлять нечего"; return 0; }
  ru_download || { warn "Обновление списков не выполнено"; return 1; }
  if (( RU_CHANGED )); then ok "Новое поколение списков проверено и применено"; else ok "Списки актуальны"; fi
}

ru_enable() {
  systemctl is-active --quiet sing-box || die "sing-box не запущен: списки скачиваются через туннель"
  note "Загружаю списки через туннель…"
  ru_download RU_DIRECT 1 || die "Режим не включён — прежняя конфигурация сохранена"
  ok "Российские сайты идут напрямую · DNS: $(ru_dns_name "$(cf RU_DNS yandex)" "$(cf RU_DNS_CUSTOM)") · списки обновляются раз в неделю"
}

ru_disable() { gw_set RU_DIRECT 0 && ok "Режим выключен: весь трафик идёт через TrustTunnel (списки и исключения сохранены)"; }

norm_dom() { py domain-normalize "$1"; }

ru_exc_change() {
  local kind=$1 d=$2 bk
  bk=$(mktemp -d) || return 1
  snapshot_files "$bk" "$ETC" ru-direct.list ru-proxy.list || { rm -rf "${bk:?}"; return 1; }
  if py domain-change "$kind" "$d" &&
     { [[ $(cf RU_DIRECT 0) != 1 ]] || gw_apply >>"$LOG" 2>&1; }; then
    rm -rf "${bk:?}"; return 0
  fi
  if restore_files "$bk" "$ETC" ru-direct.list ru-proxy.list &&
     { [[ $(cf RU_DIRECT 0) != 1 ]] || gw_apply >>"$LOG" 2>&1; }; then
    rm -rf "${bk:?}"; warn "Прежние исключения восстановлены"
  else
    warn "Откат исключений не подтверждён; копия: $bk"
  fi
  return 1
}

ru_exc_add() {
  local kind=$1 d=${2:-}
  [[ -n $d ]] || ask d "Домен (поддомены тоже)" "" "" ""
  d=$(norm_dom "$d") || return 1
  ru_exc_change "$kind" "$d" || return 1
  ok "$d и поддомены: $([[ $kind == direct ]] && echo напрямую || echo 'через туннель')$([[ $(cf RU_DIRECT 0) == 1 ]] || echo ' (после включения режима РФ)')"
}

ru_exc_del() {
  local d=${1:-}
  [[ -n $d ]] || { ru_exc_list; echo; ask d "Какой домен убрать" "" "" ""; }
  d=$(norm_dom "$d") || return 1
  ru_exc_change del "$d" || return 1
  ok "$d убран из исключений"
}

ru_exc_list() {
  section "Исключения"
  printf '  %sВсегда напрямую%s\n' "$c_dim" "$c_0"; if [[ -s $EXC_D ]]; then sed 's/^/    /' "$EXC_D"; else note "    —"; fi
  printf '  %sВсегда через туннель%s\n' "$c_dim" "$c_0"; if [[ -s $EXC_P ]]; then sed 's/^/    /' "$EXC_P"; else note "    —"; fi
}

ru_status() {
  section "Российские сайты напрямую"; KV_W=23
  if [[ $(cf RU_DIRECT 0) == 1 ]]; then kv "Режим" "${c_ok}●${c_0} включён"; else kv "Режим" "${c_dim}○${c_0} выключен — всё идёт через туннель"; fi
  kv "DNS российских сайтов" "$(ru_dns_name "$(cf RU_DNS yandex)" "$(cf RU_DNS_CUSTOM)") · напрямую"
  kv "Домены .ru .su .рф" "$(onoff "$(cf RU_SUFFIX 1)")"
  kv "IP-адреса России" "$(onoff "$(cf RU_GEOIP 0)")"
  kv "Защита заблокированных" "$(onoff "$(cf RU_GUARD 1)")"
  local directory
  directory=$(ru_active_dir) || return 1
  if compgen -G "$directory/*.srs" >/dev/null; then
    kv "Поколение" "${directory##*/}"
    kv "Списки" "$(find "$directory" -maxdepth 1 -name '*.srs' | wc -l) шт., обновлены $(date -r "$directory" '+%d.%m %H:%M') · раз в неделю"
  fi
  return 0
}

tunnel_alive() { # по IP, без DNS: любой HTTP-ответ — туннель работает
  local u c
  for u in https://1.1.1.1/cdn-cgi/trace https://9.9.9.9/; do
    c=$(curl -q -s --noproxy '' -o /dev/null -w '%{http_code}' -m 12 -x "socks5h://127.0.0.1:$SOCKS_PORT" "$u" 2>/dev/null)
    [[ -n $c && $c != 000 ]] && return 0
  done
  return 1
}

watchdog() { # раз в минуту по таймеру: туннель жив? нет — перезапуск клиента и уведомление
  local st=$STATE/watchdog fails=0 since=0 now
  now=$(date +%s)
  [[ -r $st ]] && read -r fails since <"$st"
  if tunnel_alive; then
    if (( fails >= 3 )); then
      tg_send "✅ Туннель снова работает (простой $(( (now - since) / 60 )) мин)"
      echo "$(date '+%F %T') туннель восстановлен" >>"$LOG"
    fi
    echo "0 0" >"$st"; return 0
  fi
  fails=$((fails + 1)); (( since )) || since=$now
  echo "$fails $since" >"$st"
  echo "$(date '+%F %T') сторож: туннель не отвечает (попытка $fails)" >>"$LOG"
  (( fails == 2 || fails % 10 == 0 )) && systemctl restart trusttunnel-client
  (( fails == 3 )) && tg_send "⚠️ Туннель TrustTunnel не работает с $(date -d "@$since" '+%H:%M'). Перезапуск клиента не помог; устройства без интернета."
  return 0
}

endpoint_rollback() {
  local bk=$1
  if restore_files "$bk" "$ETC" endpoint.json endpoint.ip && gw_apply >>"$LOG" 2>&1; then
    rm -rf "${bk:?}"; warn "Прежний сервер и IP восстановлены"
  else
    warn "Откат не подтверждён; резервная копия: $bk"
  fi
  return 1
}

gw_repin() {
  [[ $(cf PIN_MODE pin) == pin ]] || { warn "Закрепление IP выключено"; return 1; }
  local bk; bk=$(mktemp -d) || return 1
  snapshot_files "$bk" "$ETC" endpoint.json endpoint.ip || { rm -rf "${bk:?}"; return 1; }
  if py ep pin >>"$LOG" 2>&1 && run "Переподключение" gw_apply; then
    rm -rf "${bk:?}"; ok "IP сервера закреплён заново: $(cat "$ETC/endpoint.ip" | tr '\n' ' ')"; return 0
  fi
  endpoint_rollback "$bk"
}

udp_works() { py udp-test "$SOCKS_PORT"; }

gw_udp() { # auto|tunnel|block
  local m=${1:-auto}
  case $m in auto|tunnel|block) ;; *) die "Режим UDP: auto, tunnel или block" ;; esac
  if [[ $m == auto ]]; then if udp_works; then m=tunnel; else m=block; fi; fi
  gw_set UDP_MODE "$m" || die "Не удалось применить"
  ok "Режим UDP: $m — $([[ $m == tunnel ]] && echo 'UDP идёт через туннель' || echo 'UDP наружу не выпускается, браузеры переходят на TCP')"
}

sb_install() {
  local v=${1#v} a tmp name digest actual
  [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  case $(uname -m) in x86_64) a=amd64 ;; aarch64) a=arm64 ;; *) echo "процессор не поддерживается"; return 1 ;; esac
  name=sing-box-$v-linux-$a.tar.gz
  case $v:$a in
    1.14.6:amd64) digest=273e16c1c7881bee94d71e2e38f5bbb5e14971995fd8dd4e145394bf6d23311b ;;
    1.14.6:arm64) digest=7c38264607307de3d2d715f231833b329d84720da4cfd820400ff7ec7ca0d5ea ;;
    *) digest=$(curl -q -fsS --proto '=https' --max-time 30 "https://api.github.com/repos/SagerNet/sing-box/releases/tags/v$v" |
      python3 -c 'import json,sys; print(next(a.get("digest","") for a in json.load(sys.stdin)["assets"] if a["name"]==sys.argv[1]))' "$name") || return 1
      digest=${digest#sha256:} ;;
  esac
  [[ $digest =~ ^[a-f0-9]{64}$ ]] || { warn "Нет проверяемой SHA256 для sing-box $v"; return 1; }
  tmp=$(mktemp -d) || return 1
  if ! fetch "https://github.com/SagerNet/sing-box/releases/download/v$v/$name" "$tmp/sb.tgz" ||
     ! actual=$(sha256sum "$tmp/sb.tgz") || [[ ${actual%% *} != "$digest" ]] ||
     ! tar -xzf "$tmp/sb.tgz" -C "$tmp" ||
     ! install -m 0755 "$tmp"/sing-box-*/sing-box "$SB_BIN.new" ||
     ! "$SB_BIN.new" version >/dev/null ||
     ! mv -f "$SB_BIN.new" "$SB_BIN"; then
    rm -f "$SB_BIN.new"; rm -rf "${tmp:?}"; return 1
  fi
  rm -rf "${tmp:?}"
  command -v restorecon >/dev/null 2>&1 && restorecon -F "$SB_BIN" || true
  return 0
}

sb_version() { "$SB_BIN" version 2>/dev/null | awk 'NR==1{print "v"$3}'; }

gw_update_client() {
  local cur want bk
  cur=$(bin_version "$TTC_DIR"); want=${1:-$(gh_latest TrustTunnel/TrustTunnelClient)}
  section "Клиент TrustTunnel" "Установлен: $cur · последний: ${want:-не удалось узнать}"
  [[ -n $want ]] || return 1; want="v${want#v}"
  [[ $want == "$cur" ]] && { ok "Уже последняя версия"; return 0; }
  bk=$(mktemp -d) || return 1
  snapshot_files "$bk" "$TTC_DIR" trusttunnel_client trusttunnel_client.sig VERSION && [[ -f $bk/trusttunnel_client ]] || { rm -rf "${bk:?}"; warn "Не удалось сохранить клиент"; return 1; }
  if run "Загрузка и проверка подписи $want" bin_install client "$want" && systemctl restart trusttunnel-client >>"$LOG" 2>&1 && gw_health && conf_set TTC_VERSION "$want"; then
    rm -rf "${bk:?}"; ok "Клиент обновлён: $cur → $want"; return 0
  fi
  if restore_files "$bk" "$TTC_DIR" trusttunnel_client trusttunnel_client.sig VERSION && systemctl restart trusttunnel-client >>"$LOG" 2>&1 && gw_health; then
    rm -rf "${bk:?}"; warn "Версия $want не заработала — возвращена $cur"
  else warn "Откат клиента не подтверждён; копия: $bk"; fi
  return 1
}

gw_update_singbox() {
  local cur want bk
  cur=$(sb_version); want=${1:-$(gh_latest SagerNet/sing-box)}
  section "sing-box" "Установлен: $cur · последний: ${want:-не удалось узнать}"
  [[ -n $want ]] || return 1; want="v${want#v}"
  [[ $want == "$cur" ]] && { ok "Уже последняя версия"; return 0; }
  bk=$(mktemp) || return 1
  cp -a "$SB_BIN" "$bk" || { rm -f "$bk"; warn "Не удалось сохранить sing-box"; return 1; }
  run "Загрузка sing-box $want" sb_install "$want" || { rm -f "$bk"; warn "Не удалось — оставлен $cur"; return 1; }
  if gw_apply && systemctl restart sing-box && gw_health; then
    rm -f "$bk"; ok "sing-box обновлён: $cur → $want"; return 0
  fi
  if install -m 0755 "$bk" "$SB_BIN.new" && mv -f "$SB_BIN.new" "$SB_BIN" && gw_apply && systemctl restart sing-box >>"$LOG" 2>&1 && gw_health; then
    rm -f "$bk"; warn "sing-box $want не заработал — возвращён $cur"
  else warn "Откат sing-box не подтверждён; копия: $bk"; fi
  return 1
}

# shellcheck shell=bash
# Separate edition entry point. Shared service paths are deliberately exclusive.
RULES_DIR=$STATE/rulesets
EXC_D=$ETC/ru-direct.list
EXC_P=$ETC/ru-proxy.list
RE_DOH_URL='^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~%/-]*)?$'
RE_IPV4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
HY_CONFIG=/etc/sing-box/config.json
FW_LEDGER=$ETC/hytr-firewall
HY_MARK=0x54544832
# 1 — изменение не затрагивает туннель: его недоступность не должна откатывать результат.
HY_TUNNEL_OPTIONAL=0

# Port ownership: never close a rule that was already present before installation.
fw_open() {
  local p kind zone iface
  kind=$(fw_kind)
  case $kind in
    firewalld)
      iface=$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}')
      zone=$(firewall-cmd --get-zone-of-interface="$iface" 2>/dev/null) || zone=
      [[ -n $zone && $zone != "no zone" ]] || zone=$(firewall-cmd --get-default-zone) || return 1
      [[ $zone =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
      for p in "$@"; do
        [[ $p =~ ^[0-9]{1,5}/(tcp|udp)$ ]] || return 1
        if ! firewall-cmd --permanent --zone="$zone" --query-port="$p" >/dev/null 2>&1; then
          firewall-cmd --permanent --zone="$zone" --add-port="$p" >>"$LOG" 2>&1 || return 1
          printf 'firewalld-perm %s %s\n' "$zone" "$p" >>"$FW_LEDGER" || { firewall-cmd --permanent --zone="$zone" --remove-port="$p" >>"$LOG" 2>&1; return 1; }
        fi
        if ! firewall-cmd --zone="$zone" --query-port="$p" >/dev/null 2>&1; then
          firewall-cmd --zone="$zone" --add-port="$p" >>"$LOG" 2>&1 || return 1
          printf 'firewalld-runtime %s %s\n' "$zone" "$p" >>"$FW_LEDGER" || { firewall-cmd --zone="$zone" --remove-port="$p" >>"$LOG" 2>&1; return 1; }
        fi
      done ;;
    ufw)
      for p in "$@"; do
        [[ $p =~ ^[0-9]{1,5}/(tcp|udp)$ ]] || return 1
        # The comment identifies the exact rule owned by this edition.
        if LC_ALL=C ufw status | grep -Eq "^$p[[:space:]]+ALLOW"; then continue; fi
        ufw allow "$p" comment "hytr-${p//\//-}" >>"$LOG" 2>&1 || return 1
        printf 'ufw - %s\n' "$p" >>"$FW_LEDGER" || return 1
      done ;;
    none)
      note "Нет активного UFW/firewalld; существующий nftables не изменяется. Проверьте входные правила и firewall хостера." ;;
  esac
}
fw_close() {
  local kind zone p requested n tmp rc=0
  [[ -f $FW_LEDGER ]] || return 0
  tmp=$(mktemp "$ETC/.firewall.XXXXXX") || return 1
  while read -r kind zone p; do
    requested=0
    for n in "$@"; do [[ $n == "$p" ]] && requested=1; done
    if (( ! requested )); then printf '%s %s %s\n' "$kind" "$zone" "$p" >>"$tmp"; continue; fi
    case $kind in
      firewalld-perm)
        if systemctl is-active --quiet firewalld; then
          if firewall-cmd --permanent --zone="$zone" --query-port="$p" >/dev/null 2>&1; then
            firewall-cmd --permanent --zone="$zone" --remove-port="$p" >>"$LOG" 2>&1 || requested=0
          fi
        else requested=0; fi ;;
      firewalld-runtime)
        if systemctl is-active --quiet firewalld; then
          if firewall-cmd --zone="$zone" --query-port="$p" >/dev/null 2>&1; then
            firewall-cmd --zone="$zone" --remove-port="$p" >>"$LOG" 2>&1 || requested=0
          fi
        else requested=0; fi ;;
      ufw)
        if command -v ufw >/dev/null; then
          # Delete numbered rules from highest to lowest, only with our comment.
          while read -r n; do
            [[ -n $n ]] || continue
            ufw --force delete "$n" >>"$LOG" 2>&1 || requested=0
          done < <(LC_ALL=C ufw status numbered | awk -v tag="hytr-${p//\//-}" '$0 ~ ("# " tag "$") {x=$0; sub(/^\[[[:space:]]*/,"",x);sub(/\].*/,"",x);print x}' | sort -rn)
          if ! LC_ALL=C ufw status | grep -q '^Status: active'; then requested=0; fi
        else requested=0; fi ;;
      *) requested=0 ;;
    esac
    if (( ! requested )); then printf '%s %s %s\n' "$kind" "$zone" "$p" >>"$tmp"; rc=1; fi
  done <"$FW_LEDGER"
  mv -f "$tmp" "$FW_LEDGER" || return 1
  return "$rc"
}

hy_cert_check() {
  local host=$1 cert=$2 key=$3 ca pub1 pub2
  ca=/etc/ssl/certs/ca-certificates.crt
  [[ -r $ca ]] || ca=/etc/pki/tls/certs/ca-bundle.crt
  [[ -r $cert && -r $key && -r $ca ]] || return 1
  openssl x509 -in "$cert" -noout -checkend 3600 >/dev/null || return 1
  openssl verify -purpose sslserver -verify_hostname "$host" -CAfile "$ca" -untrusted "$cert" "$cert" >/dev/null || return 1
  pub1=$(openssl x509 -in "$cert" -pubkey -noout) && pub2=$(openssl pkey -in "$key" -passin pass: -pubout) || return 1
  [[ -n $pub1 && $pub1 == "$pub2" ]]
}
# Port hopping: клиент меняет UDP-порт назначения, nftables перенаправляет весь диапазон на порт Hysteria2.
# Диапазон не пересекается с эфемерными портами ядра: там живут исходящие сокеты самих служб.
hy_ephemeral() { cat /proc/sys/net/ipv4/ip_local_port_range 2>/dev/null || echo "32768 60999"; }
hy_hop_range() {
  local a b lo hi
  [[ $1 =~ ^([1-9][0-9]{3,4})-([1-9][0-9]{3,4})$ ]] || return 1
  a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]}
  (( a >= 1024 && a < b && b <= 65535 )) || return 1
  read -r lo hi < <(hy_ephemeral)
  (( b < lo || a > hi ))
}
v_hop() { [[ $1 == - || $1 == off ]] || hy_hop_range "$1"; }
hy_hop_help() { local lo hi; read -r lo hi < <(hy_ephemeral); echo "Нужен диапазон A-B в пределах 1024–65535 вне $lo-$hi, например 20000-30000"; }
hy_hop_busy() { # диапазон порт-Hysteria → чужие UDP-службы внутри диапазона
  local list
  list=$(ss -H -lun) || return 1
  awk -v a="${1%-*}" -v b="${1#*-}" -v main="$2" '
    $4 !~ /^(127\.|\[::1\])/ { p=$4; sub(/.*:/,"",p); p+=0; if (p>=a && p<=b && p!=main) print p }' <<<"$list" |
    sort -un | tr '\n' ' '
}
hy_hop_check() { # диапазон порт-Hysteria
  local busy
  hy_hop_range "$1" || { err "$(hy_hop_help)"; return 1; }
  busy=$(hy_hop_busy "$1" "$2") || { err "Не удалось проверить занятые порты"; return 1; }
  [[ -z $busy ]] || { err "В диапазоне $1 уже слушают другие UDP-службы: $busy"; return 1; }
}
hy_guard() {
  local dns uid hop port table=''
  uid=$(id -u sing-box) || return 1
  dns=$(python3 -I - "$HY_CONFIG" <<'PY'
import ipaddress,json,sys
for s in json.load(open(sys.argv[1]))["dns"]["servers"]:
    if s.get("tag")!="dns-ru": continue
    if s.get("type")=="local":
        print("ip daddr 127.0.0.0/8 tcp dport 53 accept")
        print("ip daddr 127.0.0.0/8 udp dport 53 accept")
    else:
        try: ip=ipaddress.IPv4Address(s["server"])
        except (ValueError,KeyError): continue
        p=int(s.get("server_port",53 if s.get("type")=="udp" else 443))
        assert 1<=p<=65535
        if s.get("type") in ("udp","tcp","https","tls"):
            proto="udp" if s["type"]=="udp" else "tcp"
            print(f"ip daddr {ip} {proto} dport {p} accept")
PY
) || return 1
  hop=$(cf HY_HOP); port=$(cf HY_PORT 4433)
  if [[ -n $hop ]]; then
    # Revalidate on every apply and service restart, not only in the interactive command.
    hy_valid_port "$port" || { err "Недопустимый порт Hysteria2"; return 1; }
    port=$((10#$port))
    hy_hop_check "$hop" "$port" || return 1
    table="table ip hytr_hop {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    iifname != \"lo\" fib daddr type local udp dport $hop counter redirect to :$port
  }
}"
  fi
  # Всё применяется одной транзакцией; при выключенном port hopping таблицы hytr_hop не остаётся.
  nft -f - <<NFT
table ip hytr_hop
delete table ip hytr_hop
$table
table inet hytr_guard
delete table inet hytr_guard
table inet hytr_guard {
  chain output {
    type filter hook output priority filter; policy accept;
    meta skuid != $uid return
    ct state established,related accept
    meta mark $HY_MARK ip daddr 127.0.0.1 tcp dport $SOCKS_PORT accept
    meta mark $HY_MARK ip daddr 127.0.0.1 meta l4proto udp accept
    meta mark $HY_MARK counter reject
    $dns
    meta nfproto ipv6 counter reject
    fib daddr type local counter reject
    ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4 } counter reject
  }
  chain input {
    type filter hook input priority filter; policy accept;
    iifname != "lo" tcp dport $TEST_PORT counter drop
    iifname != "lo" udp dport $TEST_PORT counter drop
  }
}
NFT
}
gw_units() {
  local d=$1
  cat >"$d/trusttunnel-client.service" <<EOF
[Unit]
Description=TrustTunnel client (hytr)
After=network-online.target firewalld.service
Wants=network-online.target
[Service]
User=ttclient
Group=ttclient
WorkingDirectory=$TTC_DIR
ExecStartPre=+$BIN guard
ExecStart=$TTC_DIR/trusttunnel_client --config $TTC_DIR/trusttunnel_client.toml
Restart=always
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
[Install]
WantedBy=multi-user.target
EOF
  cat >"$d/sing-box.service" <<EOF
[Unit]
Description=Hysteria2 ingress and TrustTunnel routing (hytr)
After=network-online.target trusttunnel-client.service firewalld.service
Wants=network-online.target trusttunnel-client.service
[Service]
User=sing-box
Group=sing-box
StateDirectory=sing-box
WorkingDirectory=/var/lib/sing-box
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
ExecStartPre=+$BIN guard-sb
ExecStartPre=$SB_BIN check -c $HY_CONFIG
ExecStart=$SB_BIN -D /var/lib/sing-box -c $HY_CONFIG run
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true
PrivateTmp=true
[Install]
WantedBy=multi-user.target
EOF
  printf '[Unit]\nDescription=hytr watchdog\n[Service]\nType=oneshot\nExecStart=%s watchdog\n' "$BIN" >"$d/tt-watchdog.service"
  printf '[Timer]\nOnActiveSec=1min\nOnUnitInactiveSec=1min\n[Install]\nWantedBy=timers.target\n' >"$d/tt-watchdog.timer"
  printf '[Service]\nType=oneshot\nExecStart=%s ru update\n' "$BIN" >"$d/tt-ru.service"
  printf '[Timer]\nOnCalendar=weekly\nRandomizedDelaySec=1h\nPersistent=true\n[Install]\nWantedBy=timers.target\n' >"$d/tt-ru.timer"
  printf '[Service]\nType=oneshot\nExecStart=%s renew\n' "$BIN" >"$d/hytr-cert.service"
  printf '[Timer]\nOnActiveSec=2min\nOnUnitInactiveSec=10min\n[Install]\nWantedBy=timers.target\n' >"$d/hytr-cert.timer"
}
gw_stage() {
  local s=$1
  hy_cert_check "$(cf HY_HOST)" "$(cf HY_CERT)" "$(cf HY_KEY)" || { err "TLS-сертификат не прошёл проверку"; return 1; }
  py render client "$s" && TT_SB_VERSION="$(sb_version)" py render singbox "$s" || return 1
  "$SB_BIN" check -c "$s/config.json" >>"$LOG" 2>&1 || return 1
  gw_units "$s" || return 1
  cat <<EOF
trusttunnel-client.service|/etc/systemd/system/trusttunnel-client.service|644|root:root|daemon
sing-box.service|/etc/systemd/system/sing-box.service|644|root:root|daemon
tt-watchdog.service|/etc/systemd/system/tt-watchdog.service|644|root:root|daemon
tt-watchdog.timer|/etc/systemd/system/tt-watchdog.timer|644|root:root|daemon
tt-ru.service|/etc/systemd/system/tt-ru.service|644|root:root|daemon
tt-ru.timer|/etc/systemd/system/tt-ru.timer|644|root:root|daemon
hytr-cert.service|/etc/systemd/system/hytr-cert.service|644|root:root|daemon
hytr-cert.timer|/etc/systemd/system/hytr-cert.timer|644|root:root|daemon
trusttunnel_client.toml|$TTC_DIR/trusttunnel_client.toml|640|root:ttclient|restart:trusttunnel-client
config.json|$HY_CONFIG|640|root:sing-box|restart:sing-box
EOF
}
gw_health() {
  local i ip=""
  unit_up trusttunnel-client 10 && unit_up sing-box 8 || return 1
  ss -H -lunp "sport = :$(cf HY_PORT)" | grep -Fq 'sing-box' || return 1
  nft list table inet tt_guard >/dev/null && nft list table inet hytr_guard >/dev/null || return 1
  if [[ -n $(cf HY_HOP) ]]; then
    nft list table ip hytr_hop | grep -F "redirect to :$(cf HY_PORT)" >/dev/null || { err "Port hopping не включился"; return 1; }
  fi
  for i in {1..4}; do
    ip=$(gw_exit_ip) && [[ -n $ip ]] && return 0
    (( HY_TUNNEL_OPTIONAL )) && break
    sleep 2
  done
  if (( HY_TUNNEL_OPTIONAL )); then warn "TrustTunnel сейчас не отвечает; изменение, не касающееся туннеля, применено"; return 0; fi
  journalctl -u trusttunnel-client -u sing-box -n 40 --no-pager >>"$LOG" 2>&1 || true
  err "Нет выхода через TrustTunnel"; return 1
}
hy_set_optional() { # команда подкоманда
  HY_TUNNEL_OPTIONAL=0
  case $1:${2:-} in
    add:*|del:*|remove:*|revoke:*|obfs:*|hop:*|renew:*|cert:*|enable:*|udp:tunnel|udp:block|ru:add-direct|ru:add-proxy|ru:del|ru:disable)
      HY_TUNNEL_OPTIONAL=1 ;;
    # apply (в том числе после обновления): не требуем туннель, только если он не работал и до изменения
    apply:*) tunnel_alive || HY_TUNNEL_OPTIONAL=1 ;;
  esac
}
gw_reconcile() {
  { ! hytr_is_link || hytr_link_check; } && gw_guard && hy_guard && gw_health
}
hy_valid_port() {
  v_port "$1" && (( 10#$1 != 443 ))
}
hy_pkgs() {
  case $PM in
    apt) pkg_install python3 python3-venv openssl ca-certificates curl tar gnupg nftables iproute2 qrencode util-linux || return 1 ;;
    dnf) pkg_install epel-release || true
         pkg_install python3 openssl ca-certificates tar gnupg2 nftables iproute qrencode util-linux policycoreutils || return 1 ;;
    *) return 1 ;;
  esac
  command -v curl >/dev/null || pkg_install curl || return 1
  local m; for m in python3 openssl curl gpg nft ss ip flock qrencode; do command -v "$m" >/dev/null || return 1; done
}
hy_import() {
  local key=${TT_KEY:-} address=${TT_HOST:-} user=${TT_USER:-} pass=${TT_PASS:-} proto=${TT_PROTO:-} p=${TT_PORT:-$(cf LINK_TT_PORT 443)}
  if [[ -n $key ]]; then
    if printf '%s' "$key" | py ep import -; then return 0; fi
    [[ -t 0 ]] || return 1
    key=
  fi
  while :; do
    if [[ -z $address ]]; then
      [[ -t 0 ]] || { err "Задайте TT_KEY или TT_HOST, TT_USER, TT_PASS"; return 1; }
      note "На зарубежном сервере: hytr key ИМЯ или tt key ИМЯ."
      note "Вставьте ttgw:, tt:// или путь к TOML. Enter без ключа — ручной ввод. Ctrl+C — выход."
      IFS= read -r -s -n 65536 -p "$(ui_prompt 'Ключ подключения TrustTunnel')" key || return 1
      echo
      if [[ -n $key ]]; then
        if printf '%s' "$key" | py ep import -; then return 0; fi
        warn "Ключ не принят. Повторите ввод или нажмите Enter для ручной настройки."
        key=
        continue
      fi
      ask address "Адрес TrustTunnel (домен или IPv4, с портом)" "" '^[A-Za-z0-9.-]+(:[0-9]{1,5})?$' "Пример: vpn.example.com:443"
    fi
    if [[ $address == *:* ]]; then p=${address##*:}; address=${address%:*}; fi
    if ! v_port "$p"; then warn "Некорректный порт"; [[ -t 0 ]] || return 1; address=; p=$(cf LINK_TT_PORT 443); continue; fi
    ask user "Логин TrustTunnel" "" '^[^[:space:]]+$' "Логин без пробелов"
    ask_secret pass "Пароль TrustTunnel (не отображается)"
    choose proto "Протокол TrustTunnel" http2 "http2|HTTP/2|TCP" "http3|HTTP/3|UDP"
    if TT_HOST="$address" TT_PORT="$((10#$p))" TT_USER="$user" TT_PASS="$pass" TT_PROTO="$proto" py ep set; then return 0; fi
    [[ -t 0 ]] || return 1
    address=; user=; pass=; proto=; p=$(cf LINK_TT_PORT 443)
  done
}
hy_links() { # в stdout только ссылки, пояснения — в stderr
  local uri alt
  uri=$(py hy uri "$1") || return 1
  printf '%s\n' "$uri"
  [[ -n $(cf HY_HOP) ]] || return 0
  alt=$(py hy uri-ports "$1") || return 1
  note "Выше — ссылка с параметром mport: приложение без его поддержки подключится на основной порт без прыжков." >&2
  note "Ниже — для официального клиента Hysteria (диапазон на месте порта):" >&2
  printf '%s\n' "$alt"
}
hy_show() {
  local uri
  hy_links "$1" || return 1
  uri=$(py hy uri "$1") || return 1
  if [[ -t 1 ]]; then printf '%s' "$uri" | qrencode -t ANSIUTF8 -l M -m 2 || warn "QR не выведен"; fi
}
hy_user_change() {
  local action=$1 name=$2 bk
  bk=$(mktemp -d) || return 1
  snapshot_files "$bk" "$ETC" hy-users.json || return 1
  if ! py hy "$action" "$name"; then rm -rf "$bk"; return 1; fi
  if gw_apply; then
    rm -rf "$bk"
    if [[ $action == add ]]; then hy_show "$name"; else ok "Клиент удалён"; fi
    return
  fi
  if restore_files "$bk" "$ETC" hy-users.json && gw_apply; then rm -rf "$bk"; else warn "Откат не подтверждён: $bk"; fi
  return 1
}
gw_hop() { # [A-B|off]
  local r=${1:-}
  if [[ -n $r ]]; then
    if [[ $r == off || $r == - ]]; then r=
    else hy_hop_check "$r" "$(cf HY_PORT)" || return 1; fi
    gw_set HY_HOP "$r" || return 1
  fi
  r=$(cf HY_HOP)
  if [[ -z $r ]]; then ok "Port hopping выключен · клиенты используют UDP/$(cf HY_PORT)"; return 0; fi
  ok "Port hopping: UDP $r → $(cf HY_PORT)"
  note "Откройте UDP $r в firewall хостера и заново выдайте клиентам ссылки (hytr show ИМЯ)."
}
gw_install() {
  local host port mode names='' cert key cmode=external hop tp_source='' existing=0
  [[ ! -f $HY_CONFIG ]] || existing=1
  section "1. Вход Hysteria2" "Порт 443 зарезервирован для Teleport. По умолчанию UDP/4433."
  host=${HY_HOST:-}; port=${HY_PORT:-}; mode=${HY_MODE:-}; hop=${HY_HOP:-}
  # Saved values are defaults, not automatic answers. On resume the user can correct them.
  # Без терминала неверный диапазон — ошибка, а не молчаливое выключение.
  if [[ -n $hop && ! -t 0 ]] && ! v_hop "$hop"; then die "$(hy_hop_help)"; fi
  ask host "Домен Hysteria2-шлюза" "$(cf HY_HOST)" "" "Требуется FQDN" v_domain
  v_domain "$host" || die "Некорректный FQDN"
  host=$(norm_domain "$host") || die "Некорректный FQDN"
  if (( existing )); then
    port=${port:-$(cf HY_PORT)}
    hy_valid_port "$port" && [[ $((10#$port)) == "$(cf HY_PORT)" ]] || die "Изменение порта существующей установки не поддерживается"
  else
    ask port "UDP-порт (443 зарезервирован)" "$(cf HY_PORT 4433)" "" "Допустимый порт кроме 443" hy_valid_port
  fi
  hy_valid_port "$port" || die "Порт 443 запрещён"
  if hytr_is_link && [[ $(hytr_link_get listener) == True && $((10#$port)) == "$(hytr_link_get port)" ]]; then die "Ingress UDP port conflicts with interserver link"; fi
  port=$((10#$port))
  choose mode "Обфускация" "$(cf HY_MODE salamander)" "salamander|Salamander|" "none|Без обфускации|"
  [[ $mode == salamander || $mode == none ]] || die "Неверный режим"
  if (( existing )) && [[ $(cf HY_PORT) != "$port" ]]; then die "Изменение порта существующей установки не поддерживается"; fi
  if [[ -n $(ss -H -lun "sport = :$port") ]] && [[ $(cf HY_PORT) != "$port" ]]; then die "UDP/$port занят"; fi
  note "Port hopping (по желанию): клиент меняет UDP-порт внутри диапазона; UDP/$port продолжает работать."
  ask hop "Диапазон port hopping, например 20000-30000 (- — выключен)" "$(cf HY_HOP -)" "" "$(hy_hop_help)" v_hop
  [[ $hop == - || $hop == off ]] && hop=
  if [[ ! -f $ETC/hy-users.json ]]; then
    names=${HY_CLIENTS:-}
    ask names "Клиенты через пробел" phone "" "Латиница, цифры, . _ -" v_users
  fi
  section "2. Подготовка системы"
  ensure_swap
  run "Установка зависимостей" hy_pkgs || die "Не удалось установить зависимости"
  if [[ -n $hop ]]; then hy_hop_check "$hop" "$port" || die "Port hopping не настроен"; fi
  section "3. Сервер TrustTunnel" "Используйте готовый зарубежный сервер, tt или hytr."
  if hytr_is_link; then note "Private link: 10.77.0.2:$(cf LINK_TT_PORT); TLS hostname remains unchanged."; fi
  # Конфиг sing-box есть только после успешного запуска. Пока его нет, сохранённый ключ можно заменить.
  if [[ -f $ETC/endpoint.json && -f $HY_CONFIG ]]; then
    [[ -z ${TT_KEY:-}${TT_HOST:-} ]] || die "Для смены сервера используйте hytr endpoint"
  elif [[ -f $ETC/endpoint.json && -z ${TT_KEY:-}${TT_HOST:-} ]] && yesno "Оставить сохранённый сервер TrustTunnel ($(ep_info))?" y; then
    ok "Сервер: $(ep_info)"
  else hy_import || die "Некорректный ключ"; fi
  # Endpoint pinning is mandatory, only the configured TrustTunnel IPv4 addresses are allowed.
  py ep pin || die "Не удалось определить IPv4 сервера"
  section "4. Сертификат Hysteria2" "Можно использовать сертификат Teleport без повторного выпуска."
  while ! hy_cert_select "$host"; do
    [[ -t 0 ]] || die "Не удалось подготовить сертификат"
    yesno "Вернуться к выбору сертификата?" y || die "Установка прервана; повторите hytr install gateway"
    unset HY_CERT HY_KEY HY_CERT_MODE HY_TP_SOURCE
  done
  section "5. Компоненты"
  getent group sing-box >/dev/null || groupadd -r sing-box || die "groupadd sing-box"
  id sing-box >/dev/null 2>&1 || useradd -r -g sing-box -d /var/lib/sing-box -s /sbin/nologin -M sing-box || die "useradd sing-box"
  getent group ttclient >/dev/null || groupadd -r ttclient || die "groupadd ttclient"
  id ttclient >/dev/null 2>&1 || useradd -r -g ttclient -d /nonexistent -s /sbin/nologin -M ttclient || die "useradd ttclient"
  if [[ ! -x $SB_BIN ]]; then sb_install "$SB_PINNED" || die "sing-box не установлен"; fi
  [[ $(id -gn sing-box) == sing-box && $(id -gn ttclient) == ttclient ]] || die "Неверные группы сервисных пользователей"
  if [[ ! -x $TTC_DIR/trusttunnel_client ]]; then bin_install client "$TTC_PINNED" || die "TrustTunnel client не установлен"; fi
  # Повторный install сохраняет ранее выбранные настройки.
  section "6. DNS и маршрутизация"
  if [[ -z ${DOH:-} && $existing == 0 && -z $(cf DOH) && -t 0 ]]; then
    DOH=quad9; DOH_URL=; dns_explain_tunnel; pick_doh
  else DOH=${DOH:-$(cf DOH quad9)}; DOH_URL=${DOH_URL:-$(cf DOH_URL)}; fi
  if [[ -z ${RU_ENABLE:-} && $existing == 0 ]]; then
    if yesno "Российские ресурсы напрямую, остальное через TrustTunnel?" y; then RU_ENABLE=1; else RU_ENABLE=0; fi
  fi
  if [[ -z ${RU_DNS:-} && $existing == 0 && -z $(cf RU_DNS) && ${RU_ENABLE:-1} == 1 && -t 0 ]]; then
    RU_DNS=yandex-doh; RU_DNS_CUSTOM=; dns_explain_ru; pick_ru_dns
  else RU_DNS=${RU_DNS:-$(cf RU_DNS yandex-doh)}; RU_DNS_CUSTOM=${RU_DNS_CUSTOM:-$(cf RU_DNS_CUSTOM)}; fi
  local install_backup=''
  if (( existing )); then
    install_backup=$(mktemp -d) || die "Не удалось создать резервную копию"
    snapshot_files "$install_backup" "$ETC" tt.conf || die "Не удалось сохранить прежние настройки"
  fi
  conf_set ROLE gateway HY_HOST "$host" HY_PORT "$port" HY_MODE "$mode" HY_CERT "$cert" HY_KEY "$key" HY_CERT_MODE "$cmode" HY_TP_SOURCE "$tp_source" PIN_MODE pin DOH "$DOH" DOH_URL "$DOH_URL" RU_DNS "$RU_DNS" RU_DNS_CUSTOM "$RU_DNS_CUSTOM" HY_HOP "$hop" RU_DIRECT "$(cf RU_DIRECT 0)" RU_GUARD "$(cf RU_GUARD 1)" RU_GEOIP "$(cf RU_GEOIP 0)" RU_SUFFIX "$(cf RU_SUFFIX 1)" UDP_MODE "$(cf UDP_MODE tunnel)" LOG_LEVEL "$(cf LOG_LEVEL warn)" || die "Не удалось сохранить настройки"
  # shellcheck disable=SC2086
  py hy init $names || die "Не удалось создать клиентов"
  systemctl is-active --quiet sing-box || { if [[ -f $HY_CONFIG ]]; then systemctl start trusttunnel-client sing-box || die "Не удалось возобновить службы"; fi; }
  section "7. Запуск и проверка"
  if ! gw_apply; then
    if [[ -n $install_backup ]]; then
      if restore_files "$install_backup" "$ETC" tt.conf && conf_load && gw_apply; then rm -rf "$install_backup"; else warn "Проверьте откат настроек: $install_backup"; fi
    fi
    die "Шлюз не запустился; журнал $LOG. После исправления запустите install снова"
  fi
  [[ -z $install_backup ]] || rm -rf "$install_backup"
  fw_open "$port/udp" || { systemctl stop sing-box; die "Не удалось открыть UDP/$port"; }
  systemctl enable --now tt-watchdog.timer hytr-cert.timer || die "Таймеры не запустились"
  # Только первое включение: после «hytr ru disable» повторный install его не отменяет.
  if [[ $(cf RU_DIRECT 0) != 1 && -z $(cf RU_GENERATION) && $existing == 0 && ${RU_ENABLE:-1} == 1 ]]; then
    # В подоболочке: ru_enable завершается через die, а ссылки клиентов нужно показать в любом случае.
    ( ru_enable ) || warn "Списки не активированы: пока весь трафик идёт через TrustTunnel. Повторите: hytr ru enable"
    conf_load
  fi
  ok "Hysteria2 $host:$port/UDP · $mode; 443 не изменялся"
  [[ -z $hop ]] || gw_hop
  local n clients
  clients=$(py hy list) && [[ -n $clients ]] || die "Не удалось получить список клиентов; проверьте hytr list"
  while read -r n; do hy_show "$n" || return 1; done <<<"$clients"
  note "Управление: hytr (меню); hytr status — состояние."
}
gw_renew() {
  if [[ $(cf HY_CERT_MODE) == certbot ]]; then
    "$(certbot_bin)" renew --cert-name "$(cf HY_HOST)" --quiet || return 1
  fi
  if [[ $(cf HY_CERT_MODE) == teleport ]]; then hy_tp_sync
  elif hy_cert_config_matches "$(cf HY_CERT)" "$(cf HY_KEY)" && hy_cert_check "$(cf HY_HOST)" "$(cf HY_CERT)" "$(cf HY_KEY)" 2>/dev/null; then ok "Сертификат не изменился"
  else gw_apply; fi
}
gw_status() {
  kv "Вход" "$(cf HY_HOST):$(cf HY_PORT)/UDP · $(cf HY_MODE)"
  kv "TrustTunnel" "$(ep_info)"
  kv "Port hopping" "$(cf HY_HOP выключен)"
  systemctl is-active sing-box trusttunnel-client tt-watchdog.timer hytr-cert.timer || true
  ss -lunp "sport = :$(cf HY_PORT)"
  ru_status
  kv "Выход через туннель" "$(gw_exit_ip || echo недоступен)"
}
role_apply() { case $(role) in server) srv_apply ;; gateway) gw_apply ;; *) return 1 ;; esac; }
self_update() {
  local tmp ver current=$SELF_VERSION sum expected
  SELF_UPDATED=0
  tmp=$(mktemp -d) || return 1
  if ! fetch "https://raw.githubusercontent.com/$TT_REPO/hytr-dev/hytr/VERSION" "$tmp/version"; then rm -rf "$tmp"; return 1; fi
  ver=$(cat "$tmp/version")
  if [[ ! $ver =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then rm -rf "$tmp"; return 1; fi
  if [[ $ver == "$current" ]]; then rm -rf "$tmp"; ok "Актуальная версия $ver"; return 0; fi
  [[ $(printf '%s\n' "$current" "$ver" | sort -V | tail -1) == "$ver" ]] || { rm -rf "$tmp"; return 1; }
  if ! fetch "https://raw.githubusercontent.com/$TT_REPO/hytr-dev/hytr/hytr.sh" "$tmp/hytr.sh" ||
     ! fetch "https://raw.githubusercontent.com/$TT_REPO/hytr-dev/hytr/hytr.sh.sha256" "$tmp/hytr.sh.sha256"; then
    rm -rf "$tmp"; warn "Релиз $ver недоступен или ещё не опубликован; установленный скрипт не изменён"; return 1
  fi
  sum=$(cat "$tmp/hytr.sh.sha256")
  if [[ ! $sum =~ ^([a-f0-9]{64})[[:blank:]]{2}hytr\.sh$ ]]; then rm -rf "$tmp"; return 1; fi
  expected=${BASH_REMATCH[1]}
  sum=$(sha256sum "$tmp/hytr.sh")
  if [[ ${sum%% *} != "$expected" || $(sed -n 's/^SELF_VERSION=//p' "$tmp/hytr.sh") != "$ver" ]] || ! bash -n "$tmp/hytr.sh"; then rm -rf "$tmp"; return 1; fi
  cp -a "$BIN" "$tmp/old" && install -m 755 "$tmp/hytr.sh" "$BIN.new" && mv -f "$BIN.new" "$BIN" || { rm -rf "$tmp"; return 1; }
  if ! hy_installed || { [[ $(role) == gateway ]] && ! systemctl is-active --quiet sing-box; }; then
    rm -rf "$tmp"; SELF_UPDATED=1; ok "Обновлено: $ver · продолжите install или enable"; return 0
  fi
  if HYTR_INHERITED_LOCK=1 "$BIN" apply; then
    if [[ $(role) == gateway ]] && systemctl is-active --quiet hytr-cert.timer; then systemctl restart hytr-cert.timer || warn "Проверьте hytr-cert.timer"; fi
    rm -rf "$tmp"; SELF_UPDATED=1; ok "Обновлено: $ver"; return 0
  fi
  if install -m 755 "$tmp/old" "$BIN.new" && mv -f "$BIN.new" "$BIN" && py_install && conf_load && role_apply; then
    rm -rf "$tmp"; warn "Обновление не применилось, откат подтверждён"
  else warn "Откат не подтверждён; резервная копия $tmp"; fi
  return 1
}
hytr_endpoint() {
  local bk
  bk=$(mktemp -d) || return 1
  snapshot_files "$bk" "$ETC" endpoint.json endpoint.ip || return 1
  if hy_import && py ep pin && gw_apply; then rm -rf "$bk"; return 0; fi
  endpoint_rollback "$bk"
}
hytr_usage() {
  cat <<EOF
hytr $SELF_VERSION · Hysteria2 + TrustTunnel
  install [server|gateway]   установка на свободном VPS
  hytr без параметров — меню (при установленной роли); без терминала — справка.
  menu | status | apply | update | components | version | logs | speedtest | doctor
  cert [status|select|renew]   сертификаты и источник Teleport
  dns [remote|direct]          настройки DNS
  server: add NAME | del NAME | users | key NAME | link NAME
  gateway: add NAME | del NAME | list | show NAME | qr NAME
           obfs salamander|none | hop [A-B|off] | endpoint | repin | ru status|update|enable|disable
           ru add-direct DOMAIN | add-proxy DOMAIN | del DOMAIN | exceptions
           udp auto|tunnel|block | disable | enable | renew
EOF
}
need_role() { [[ $(role) == "$1" ]] || die "Команда для роли $1"; }
hytr_original_main() {
  local cmd=${1:-} r=${2:-}
  [[ $cmd == version || $cmd == --version ]] && { echo "hytr $SELF_VERSION"; return; }
  [[ $cmd == help || $cmd == --help || $cmd == -h ]] && { hytr_usage; return; }
  # A noninteractive invocation without arguments is informational, never an installer.
  if [[ -z $cmd || $cmd == menu ]] && [[ ! -t 0 || ! -t 1 ]]; then
    hytr_usage; return 0
  fi
  [[ $EUID == 0 ]] || die "Нужны права root"
  conf_load
  if [[ -z $cmd ]]; then
    # Presence of configuration, not service health, selects management.
    if [[ -e $CONF || -L $CONF ]]; then cmd=menu; else cmd=install; fi
  fi
  if [[ $cmd == menu ]]; then
    [[ $(cf EDITION) == hytr ]] || die "Нет конфигурации HYTR. Для новой установки: hytr install. Чужие данные не изменены."
    case $(role) in server|gateway) ;; *) die "Некорректная роль в $CONF; проверьте настройки. Автоматическая установка запрещена." ;; esac
    [[ -x $BIN ]] || die "Управляющий файл $BIN отсутствует; используйте проверенный установщик с install."
    # Read-only menu entry: no package manager, Python installation, or global lock.
    # Each selected command obtains its own lock and checks ownership again.
    hy_menu; return
  fi
  # Shared paths are intentional. Never adopt or overwrite existing tt/mods implicitly.
  if [[ $cmd == guard || $cmd == guard-sb ]]; then :
  else
  if [[ $cmd == apply && ${HYTR_INHERITED_LOCK:-0} == 1 && /proc/self/fd/9 -ef /run/hytr.lock ]]; then
    flock -n 9 || return 1
  else
    exec 9>/run/hytr.lock
    if [[ $cmd == watchdog ]]; then flock -n 9 || return 0; else flock -w 120 9 || die "hytr занят"; fi
  fi
  fi
  conf_load
  if [[ $(cf EDITION) != hytr ]]; then
    [[ ! -e $CONF && ! -e /usr/local/sbin/tt && ! -e /usr/local/sbin/tt-hy2 && ! -e /usr/local/sbin/tt-ovpn &&
       ! -e /etc/tt-hy2 && ! -e /etc/sing-box/config.json && ! -e /etc/systemd/system/trusttunnel.service &&
       ! -e /etc/systemd/system/trusttunnel-client.service && ! -e $TT_DIR && ! -e $TTC_DIR ]] ||
       die "Обнаружена прежняя установка tt/другой шлюз. hytr предназначен для отдельного чистого VPS; существующая установка не изменена."
    [[ $cmd == install ]] || { hytr_usage; return 1; }
  fi
  case $cmd in
    guard) [[ $(role) == gateway && $(cf EDITION) == hytr ]] && gw_guard; return ;;
    guard-sb) [[ $(role) == gateway && $(cf EDITION) == hytr ]] && hy_guard; return ;;
  esac
  os_detect
  install -d -m 700 "$ETC" && install -d -m 755 "$STATE" && touch "$LOG" && chmod 600 "$LOG" || die "Не удалось подготовить каталоги"
  if [[ $cmd == install ]]; then
    case $(role) in ""|server|gateway) ;; *) die "Некорректная сохранённая роль; установка не выполняется" ;; esac
    [[ -d /run/systemd/system ]] || die "Требуется systemd"
    [[ -n $PM ]] || die "Требуется Debian/Ubuntu или Rocky Linux"
    hy_welcome
    pkg_install python3 ca-certificates || die "Не удалось установить базовые зависимости"
    command -v curl >/dev/null || pkg_install curl || die "Не удалось установить curl"
    if [[ -z $(role) ]]; then
      choose r "Роль VPS" server "server|TrustTunnel сервер за рубежом|устанавливается первым" "gateway|Hysteria2 шлюз|устанавливается вторым" "exit|Выход|"
      [[ $r != exit ]] || return 0
      [[ $r == server || $r == gateway ]] || die "Неверная роль"
      conf_set EDITION hytr ROLE "$r" || die "Не удалось сохранить роль"
    elif [[ -n $r && $r != "$(role)" ]]; then die "Смена роли не поддерживается"; fi
    if [[ ! ${BASH_SOURCE[0]} -ef $BIN ]]; then install -m 755 "${BASH_SOURCE[0]}" "$BIN.new" && mv -f "$BIN.new" "$BIN" || die "Не удалось установить hytr"; fi
  fi
  py_install || die "Не удалось установить Python-модуль"
  conf_load
  if hytr_is_link && [[ $cmd == install ]]; then
    hytr_link_pkgs && hytr_link_apply || die "Link setup failed; retry install or use transport repair"
  fi
  if [[ $cmd == transport ]]; then hytr_transport_cmd "$r"; return; fi
  if [[ $(role) == gateway && $cmd != install && $cmd != enable && $cmd != disable && $cmd != status && $cmd != list && $cmd != show && $cmd != qr && $cmd != help && $cmd != cert && $cmd != update && $cmd != logs && $cmd != doctor && $cmd != notify ]]; then
    systemctl is-active --quiet sing-box || die "Шлюз остановлен; сначала hytr enable"
  fi
  [[ $(role) != gateway ]] || hy_set_optional "$cmd" "$r"
  case $cmd in
    install) if [[ $(role) == server ]]; then srv_install; else gw_install; fi ;;
    status) if [[ $(role) == server ]]; then srv_status; else gw_status; fi ;;
    cert) hy_cert_cmd "$r" ;;
    dns) if [[ $(role) == server ]]; then s_dns; else hy_dns_cmd "$r"; fi ;;
    passwd) need_role server; u_pass "$r" ;;
    logs) tail -n 60 "$LOG" ;;
    speedtest) hy_speedtest ;;
    doctor) hy_diagnostics ;;
    notify) need_role gateway; tg_setup ;;
    settings) need_role server; srv_settings_menu ;;
    apply) role_apply ;;
    update) self_update ;;
    components) if [[ $(role) == server ]]; then srv_update; else gw_update_client && gw_update_singbox; fi ;;
    users) need_role server; users_table ;;
    key) need_role server; creds exists "$r" || die "Нет пользователя"; gw_key "$r" ;;
    link) need_role server; show_user "$r" ;;
    add) if [[ $(role) == server ]]; then u_add "$r"; else need_role gateway; hy_user_change add "$r"; fi ;;
    del|remove|revoke) if [[ $(role) == server ]]; then [[ $(creds count) -gt 1 ]] || die "Нельзя удалить последнего пользователя"; u_del "$r"; else need_role gateway; hy_user_change del "$r"; fi ;;
    list) need_role gateway; py hy list ;;
    show) need_role gateway; hy_links "$r" ;;
    qr) need_role gateway; local uri; uri=$(py hy uri "$r") || return 1; printf '%s' "$uri" | qrencode -t ANSIUTF8 -l M -m 2 ;;
    obfs) need_role gateway; [[ $r == salamander || $r == none ]] || die "obfs salamander|none"; gw_set HY_MODE "$r" ;;
    hop) need_role gateway; gw_hop "$r" ;;
    endpoint) need_role gateway; hytr_endpoint ;;
    repin) need_role gateway; gw_repin ;;
    udp) need_role gateway; gw_udp "${r:-auto}" ;;
    ru) need_role gateway
      case ${r:-status} in
        status) ru_status ;; update) ru_update ;; enable) ru_enable ;; disable) ru_disable ;;
        add-direct) ru_exc_add direct "${3:-}" ;; add-proxy) ru_exc_add proxy "${3:-}" ;;
        del) ru_exc_del "${3:-}" ;; exceptions) ru_exc_list ;;
        suffix|geoip) [[ ${3:-} == 0 || ${3:-} == 1 ]] || die "Укажите 0 или 1"
          if [[ $r == suffix ]]; then gw_set RU_SUFFIX "$3"; else gw_set RU_GEOIP "$3"; fi ;;
        *) die "Неизвестная команда ru" ;;
      esac ;;
    watchdog) need_role gateway; watchdog ;;
    renew) need_role gateway; gw_renew ;;
    disable) need_role gateway; systemctl disable --now tt-watchdog.timer tt-ru.timer hytr-cert.timer sing-box trusttunnel-client && { nft delete table ip hytr_hop 2>/dev/null || true; } && fw_close "$(cf HY_PORT)/udp" ;;
    enable) need_role gateway; systemctl enable --now trusttunnel-client sing-box && gw_apply && fw_open "$(cf HY_PORT)/udp" && systemctl enable --now tt-watchdog.timer hytr-cert.timer ;;
    help|--help|-h) hytr_usage ;;
    *) hytr_usage; return 1 ;;
  esac
}

# shellcheck shell=bash
# Teleport owns and renews its ACME certificate. HYTR only reads a cache snapshot.
hy_tp_default() { printf '/var/lib/teleport/acme/%s\n' "$1"; }
hy_tp_stage() (
  set -e
  umask 077
  local host=$1 source=$2 base="$ETC/hytr-certs" stage
  [[ $source == /* && -f $source && ! -L $source && $(stat -c %u "$source") == 0 ]] || { err "Не найден защищённый файл ACME Teleport"; exit 1; }
  install -d -m 700 "$base" || exit 1
  stage=$(mktemp -d "$base/gen-XXXXXXXX") || exit 1
  trap 'rm -rf -- "$stage"' EXIT
  # Read once: the cache may be atomically replaced by Teleport during renewal.
  python3 -I - "$source" "$stage/cache" <<'PY' || exit 1
import os,stat,sys
fd=os.open(sys.argv[1],os.O_RDONLY|os.O_NOFOLLOW)
with os.fdopen(fd,"rb") as f:
    s=os.fstat(f.fileno())
    if not stat.S_ISREG(s.st_mode) or s.st_uid!=0 or s.st_mode&0o077:
        raise SystemExit("ACME cache must be root-owned and private")
    data=f.read(1048577)
    if not data or len(data)>1048576: raise SystemExit("Invalid ACME cache size")
with open(sys.argv[2],"xb") as f: f.write(data)
PY
  awk '/^-----BEGIN CERTIFICATE-----$/,/^-----END CERTIFICATE-----$/' "$stage/cache" >"$stage/fullchain.pem" || exit 1
  openssl pkey -in "$stage/cache" -passin pass: -out "$stage/privkey.pem" 2>/dev/null || exit 1
  rm -f "$stage/cache" || exit 1
  chmod 600 "$stage/fullchain.pem" "$stage/privkey.pem" || exit 1
  hy_cert_check "$host" "$stage/fullchain.pem" "$stage/privkey.pem" >&2 || exit 1
  trap - EXIT
  printf '%s\n' "$stage"
)
hy_tp_sync() {
  local host source stage oldcert oldkey
  host=$(cf HY_HOST); source=$(cf HY_TP_SOURCE "$(hy_tp_default "$host")")
  if ! stage=$(hy_tp_stage "$host" "$source"); then
    warn "Сертификат Teleport не прочитан или не прошёл проверку; действующая конфигурация сохранена"
    return 1
  fi
  oldcert=$(cf HY_CERT); oldkey=$(cf HY_KEY)
  if files_equal "$stage/fullchain.pem" "$oldcert" && files_equal "$stage/privkey.pem" "$oldkey"; then
    rm -rf -- "$stage"
    if hy_cert_config_matches "$oldcert" "$oldkey"; then ok "Сертификат Teleport не изменился"; return 0; fi
    HY_TUNNEL_OPTIONAL=1; gw_apply; return
  fi
  # Generation paths are switched through the existing rollback-aware settings transaction.
  HY_TUNNEL_OPTIONAL=1
  if gw_set HY_CERT "$stage/fullchain.pem" HY_KEY "$stage/privkey.pem"; then
    ok "Новый сертификат Teleport применён в Hysteria2"; return 0
  fi
  warn "Синхронизация не применена; предыдущие настройки возвращены либо требуется проверка журнала"
  return 1
}
hy_cert_select() {
  # Returns cert/key/cmode/tp_source through Bash dynamic scope.
  local h=$1 default=$(cf HY_CERT_MODE certbot) source stage chosen=${HY_CERT_MODE:-}
  cert=${HY_CERT:-}; key=${HY_KEY:-}; tp_source=
  if [[ -n $cert || -n $key ]]; then
    [[ -n $cert && -n $key ]] || { err "Нужны оба HY_CERT и HY_KEY"; return 1; }
    chosen=external
  fi
  source=${HY_TP_SOURCE:-$(cf HY_TP_SOURCE "$(hy_tp_default "$h")")}
  if [[ -z $(cf HY_CERT_MODE) && -f $source ]]; then default=teleport; fi
  if [[ -n $chosen && $chosen != teleport && $chosen != external && $chosen != certbot ]]; then err "HY_CERT_MODE: teleport, external или certbot"; return 1; fi
  choose chosen "Источник TLS-сертификата" "$default" \
    "teleport|Teleport ACME|использовать сертификат Teleport и автоматически обновлять копию" \
    "external|Готовые PEM-файлы|внешнее продление" \
    "certbot|Let's Encrypt (Certbot)|новый выпуск через TCP/80 только при необходимости"
  cmode=$chosen
  case $cmode in
    teleport)
      tp_source=$source
      if [[ ! -f $tp_source && -t 0 ]]; then tp_source=; ask tp_source "Файл ACME-кэша Teleport" "$source" '^/[^[:cntrl:]]+$' "Абсолютный путь"; fi
      stage=$(hy_tp_stage "$h" "$tp_source") || { err "Не удалось получить сертификат Teleport; проверьте домен и путь"; return 1; }
      cert=$stage/fullchain.pem; key=$stage/privkey.pem ;;
    external)
      if [[ -z $cert ]]; then ask cert "Файл полной цепочки сертификатов" "$(cf HY_CERT)" '^/[^[:cntrl:]]+$' "Абсолютный путь"; fi
      if [[ -z $key ]]; then ask key "Файл приватного ключа" "$(cf HY_KEY)" '^/[^[:cntrl:]]+$' "Абсолютный путь"; fi ;;
    certbot)
      cert=/etc/letsencrypt/live/$h/fullchain.pem
      key=/etc/letsencrypt/live/$h/privkey.pem
      if ! hy_cert_check "$h" "$cert" "$key" 2>/dev/null; then
        [[ -z $(ss -H -ltn 'sport = :80') ]] || { err "TCP/80 занят — выберите Teleport или готовые PEM-файлы"; return 1; }
        certbot_install || { err "Не удалось установить Certbot"; return 1; }
        fw_open 80/tcp || return 1
        # Do not retry issuance automatically; Certbot prints the actual ACME error and retry-after.
        if ! "$(certbot_bin)" certonly --standalone --non-interactive --agree-tos --register-unsafely-without-email --cert-name "$h" -d "$h"; then
          err "Certbot завершился ошибкой ACME (см. сообщение выше и /var/log/letsencrypt/letsencrypt.log). Можно выбрать другой источник сертификата."
          return 1
        fi
      fi ;;
    *) return 1 ;;
  esac
  [[ $cert == /* && $key == /* ]] && hy_cert_check "$h" "$cert" "$key" || { err "TLS: проверьте цепочку, домен, срок и соответствие ключа"; return 1; }
}
# Both roles have different persisted certificate-source keys.
hy_cert_source() {
  local mode
  case $(role) in
    gateway) mode=$(cf HY_CERT_MODE external) ;;
    server) mode=$(cf CERT_CLIENT) ;;
    *) mode= ;;
  esac
  case $mode in
    external|teleport|certbot) printf '%s\n' "$mode" ;;
    acme) printf '%s\n' 'acme.sh' ;;
    self) printf '%s\n' 'self (тестовый)' ;;
    *) printf '%s\n' 'не указан' ;;
  esac
}
hy_cert_cmd() {
  local action=${1:-status} cert key cmode tp_source
  if [[ $(role) == server ]]; then
    case $action in
      status) kv "Источник" "$(hy_cert_source)"; openssl x509 -in "$(cert_dir)/fullchain.pem" -noout -subject -issuer -dates ;;
      renew) if [[ $(cf CERT_CLIENT) == self ]]; then note "Тестовый самоподписанный сертификат не продлевается"; return 0; fi; cert_renew_check ;;
      *) note "На зарубежном сервере источник выбирается при установке (hytr install server)"; return 1 ;;
    esac
    return
  fi
  need_role gateway
  case $action in
    status) kv "Источник" "$(hy_cert_source)"
      [[ $(cf HY_CERT_MODE) != teleport ]] || kv "ACME-кэш" "$(cf HY_TP_SOURCE)"
      openssl x509 -in "$(cf HY_CERT)" -noout -subject -issuer -dates || return 1
      systemctl list-timers hytr-cert.timer --no-pager ;;
    select) systemctl is-active --quiet sing-box || { err "Шлюз не запущен — продолжите hytr install gateway"; return 1; }
      hy_cert_select "$(cf HY_HOST)" || return 1
      gw_set HY_CERT_MODE "$cmode" HY_CERT "$cert" HY_KEY "$key" HY_TP_SOURCE "$tp_source" &&
        systemctl enable --now hytr-cert.timer ;;
    renew) systemctl is-active --quiet sing-box || { err "Шлюз остановлен"; return 1; }; gw_renew ;;
    *) err "cert status|select|renew"; return 1 ;;
  esac
}

hy_cert_config_matches() {
  python3 -I - "$HY_CONFIG" "$1" "$2" <<'PY'
import json,sys
try:
    with open(sys.argv[1]) as f: cfg=json.load(f)
    tls=next(x["tls"] for x in cfg["inbounds"] if x.get("tag")=="hy2-in")
    with open(sys.argv[2]) as c,open(sys.argv[3]) as k:
        sys.exit(0 if tls["certificate"]==c.read().splitlines() and tls["key"]==k.read().splitlines() else 1)
except (OSError,ValueError,KeyError,StopIteration,TypeError):
    sys.exit(1)
PY
}

# shellcheck shell=bash
hy_installed() {
  # Completion is a filesystem check, never a service-liveness check.
  case $(role) in server) [[ -s $TT_DIR/vpn.toml && -s $TT_DIR/hosts.toml && -x $TT_DIR/trusttunnel_endpoint && -s /etc/systemd/system/trusttunnel.service ]] ;;
    gateway) [[ -s $HY_CONFIG && -s $ETC/hy-users.json && -s $ETC/endpoint.json && -s $ETC/endpoint.ip &&
                 -x $SB_BIN && -x $TTC_DIR/trusttunnel_client && -s /etc/systemd/system/sing-box.service &&
                 -s /etc/systemd/system/trusttunnel-client.service ]] ;;
    *) return 1 ;;
  esac
}
hy_welcome() {
  banner "Hysteria2 + TrustTunnel" "hytr $SELF_VERSION"
  note "Клиенты → Hysteria2 → шлюз → TrustTunnel → зарубежный сервер → Интернет"
  section "Порядок установки" \
    "1. Зарубежный сервер TrustTunnel (server). Если он уже работает, переустановка не нужна." \
    "2. Получите ключ: tt key ИМЯ или hytr key ИМЯ, либо штатную ссылку tt://." \
    "3. Внутренний шлюз (gateway): домен, UDP/4433, TLS, клиенты; порт 443 не изменяется." \
    "4. Если Teleport уже установлен, выберите его сертификат вместо нового выпуска." \
    "5. Управление после установки: hytr без параметров."
}
hy_dns_cmd() {
  case ${1:-remote} in
    remote) DOH=$(cf DOH quad9); DOH_URL=$(cf DOH_URL); dns_explain_tunnel; pick_doh
      gw_set DOH "$DOH" DOH_URL "$DOH_URL" ;;
    direct) RU_DNS=$(cf RU_DNS yandex-doh); RU_DNS_CUSTOM=$(cf RU_DNS_CUSTOM); dns_explain_ru; pick_ru_dns
      gw_set RU_DNS "$RU_DNS" RU_DNS_CUSTOM "$RU_DNS_CUSTOM" ;;
    *) return 1 ;;
  esac
}
hy_speedtest() {
  local url=https://speed.cloudflare.com/__down?bytes=25000000
  if [[ $(role) == gateway ]]; then
    curl -q --noproxy '' -fsS -o /dev/null -m 40 -x "socks5h://127.0.0.1:$TEST_PORT" -w 'Through tunnel: %{speed_download} bytes/s\n' "$url" || return 1
  fi
  curl -q -fsS -o /dev/null -m 40 -w 'Direct: %{speed_download} bytes/s\n' "$url"
}
# Read the validated client registry without running a mutating command or taking the apply lock.
hy_delete_menu() {
  local names answer n i
  local -a clients=()
  if ! names=$(py hy list); then warn "Не удалось получить список клиентов"; return 1; fi
  if [[ -z $names ]]; then note "Список клиентов пуст"; return 0; fi
  mapfile -t clients <<<"$names"
  section "Удаление клиента Hysteria2" "Всего клиентов: ${#clients[@]}"
  for i in "${!clients[@]}"; do
    mi "$((i+1))" "${clients[i]}"
  done
  mi 0 "Назад"
  if (( ${#clients[@]} == 1 )); then
    note "Последнего клиента нельзя удалить; используйте hytr disable"
    return 0
  fi
  while :; do
    mpick answer
    case $answer in 0|q|Q|"") return 0;; esac
    if [[ $answer =~ ^[0-9]{1,6}$ ]] && (( 10#$answer >= 1 && 10#$answer <= ${#clients[@]} )); then
      n=${clients[10#$answer-1]}
      break
    fi
    warn "Выберите номер клиента из списка или 0 для отмены"
  done
  # The existing locked delete command revalidates the name and last-client guard.
  if yesno "Удалить $n?" n; then "$BIN" del "$n"; else return 0; fi
}
hy_menu() {
  local c n value
  while :; do
    conf_load
    [[ $(cf EDITION) == hytr ]] || { warn "Конфигурация HYTR больше недоступна"; return 1; }
    case $(role) in server|gateway) ;; *) err "Некорректная роль HYTR"; return 1 ;; esac
    cls; banner "HYTR" "$SELF_VERSION · $(role)"
    if ! hy_installed; then
      note "Установка не завершена или отсутствуют компоненты. Автоматической переустановки нет."
      mi 1 "Продолжить установку"; mi 2 "Обновить скрипт"; mi 3 "Журнал"; mi 4 "Межсерверный транспорт"; mi 0 "Выход"; mpick c
      case $c in
        1) "$BIN" install "$(role)" ;;
        2) if "$BIN" update; then exec "$BIN" menu; fi ;;
        3) "$BIN" logs ;; 4) hytr_transport_menu ;;
        0|q|Q|"") return ;;
        *) warn "Неизвестный пункт" ;;
      esac
      pause; continue
    fi
    if [[ $(role) == gateway ]]; then
      kv "Hysteria2" "$(dot_state sing-box) · $(cf HY_HOST):$(cf HY_PORT)"
      kv "TrustTunnel" "$(dot_state trusttunnel-client)"
      kv "Транспорт" "$(cf LINK_MODE direct-tt)"
      mhead "Клиенты"; mi 1 "Список"; mi 2 "Добавить"; mi 3 "Ссылка / QR"; mi 4 "Удалить"
      mhead "Шлюз"; mi 5 "Состояние"; mi 6 "Сменить сервер TrustTunnel"; mi 7 "Обновить закреплённый IP"
      mi 8 "Обфускация" "$(cf HY_MODE)"; mi 9 "Port hopping" "$(cf HY_HOP off)"
      mi 10 "DNS через туннель"; mi 11 "DNS напрямую"; mi 12 "Маршрутизация и списки"
      mi 13 "Сертификаты" "$(hy_cert_source)"
      mhead "Обслуживание"; mi 14 "Обновить HYTR"; mi 15 "Обновить компоненты"; mi 16 "Журнал"; mi 17 "Тест скорости"; mi 18 "Остановить"; mi 19 "Запустить"; mi 20 "Применить"; mi 21 "Диагностика"; mi 22 "Уведомления Telegram"; mi 23 "Межсерверный транспорт"; mi 0 "Выход"
      mpick c
      case $c in
        1) "$BIN" list ;;
        2|3) n=; ask n "Имя клиента" "" "$NAME_RE" "Некорректное имя"
          case $c in 2) "$BIN" add "$n" ;; 3) "$BIN" show "$n" && "$BIN" qr "$n" ;; esac ;;
        4) hy_delete_menu ;;
        5) "$BIN" status ;; 6) "$BIN" endpoint ;; 7) "$BIN" repin ;;
        8) value=; choose value "Обфускация" "$(cf HY_MODE)" "salamander|Salamander|" "none|Без обфускации|"; "$BIN" obfs "$value" ;;
        9) value=; ask value "Диапазон или off" "$(cf HY_HOP off)" "" "$(hy_hop_help)" v_hop; "$BIN" hop "$value" ;;
        10) "$BIN" dns remote ;; 11) "$BIN" dns direct ;;
        12) hy_ru_menu ;; 13) hy_cert_menu ;;
        14) if "$BIN" update; then exec "$BIN" menu; fi ;; 15) "$BIN" components ;; 16) "$BIN" logs ;; 17) "$BIN" speedtest ;;
        18) yesno "Остановить шлюз?" n && "$BIN" disable ;; 19) "$BIN" enable ;; 20) "$BIN" apply ;;
        21) "$BIN" doctor ;; 22) "$BIN" notify ;; 23) hytr_transport_menu ;;
        0|q|Q|"") return ;; *) warn "Неизвестный пункт" ;;
      esac
    else
      kv "TrustTunnel" "$(dot_state trusttunnel) · $(srv_domain):$(srv_port)"
      kv "Транспорт" "$(cf LINK_MODE direct-tt)"
      mhead "Пользователи"; mi 1 "Список"; mi 2 "Добавить"; mi 3 "Ссылка"; mi 4 "Ключ для шлюза"; mi 5 "Сменить пароль"; mi 6 "Удалить"
      mhead "Сервер"; mi 7 "Состояние"; mi 8 "DNS приложений"; mi 9 "Сертификаты" "$(hy_cert_source)"
      mhead "Обслуживание"; mi 10 "Обновить HYTR"; mi 11 "Обновить TrustTunnel"; mi 12 "Журнал"; mi 13 "Тест скорости"; mi 14 "Применить"; mi 15 "Настройки сервера"; mi 16 "Диагностика"; mi 17 "Межсерверный транспорт"; mi 0 "Выход"
      mpick c
      case $c in
        1) "$BIN" users ;;
        2|3|4|5|6) n=; ask n "Имя пользователя" "" "$NAME_RE" "Некорректное имя"
          case $c in 2) "$BIN" add "$n" ;; 3) "$BIN" link "$n" ;; 4) "$BIN" key "$n" ;; 5) yesno "Сменить пароль $n?" n && "$BIN" passwd "$n" ;; 6) yesno "Удалить $n?" n && "$BIN" del "$n" ;; esac ;;
        7) "$BIN" status ;; 8) "$BIN" dns ;; 9) hy_cert_menu ;;
        10) if "$BIN" update; then exec "$BIN" menu; fi ;; 11) "$BIN" components ;; 12) "$BIN" logs ;; 13) "$BIN" speedtest ;; 14) "$BIN" apply ;; 15) "$BIN" settings ;; 16) "$BIN" doctor ;; 17) hytr_transport_menu ;;
        0|q|Q|"") return ;; *) warn "Неизвестный пункт" ;;
      esac
    fi
    pause
  done
}
hy_ru_menu() {
  local c d
  while :; do
    conf_load; banner "Маршрутизация" ""; mi 1 "Состояние"; mi 2 "Включить"; mi 3 "Выключить"; mi 4 "Обновить списки"
    mi 5 "Исключение direct"; mi 6 "Исключение proxy"; mi 7 "Удалить исключение"; mi 8 "Список исключений"; mi 9 "UDP: auto/tunnel/block"; mi 10 "Доменные суффиксы .ru/.su/.рф" "$(cf RU_SUFFIX 1)"; mi 11 "GeoIP при неизвестном домене" "$(cf RU_GEOIP 0)"; mi 0 "Назад"; mpick c
    case $c in
      1) "$BIN" ru status ;; 2) "$BIN" ru enable ;; 3) "$BIN" ru disable ;; 4) "$BIN" ru update ;;
      5|6|7) d=; ask d "Домен" "" "" ""; case $c in 5) "$BIN" ru add-direct "$d" ;; 6) "$BIN" ru add-proxy "$d" ;; 7) "$BIN" ru del "$d" ;; esac ;;
      8) "$BIN" ru exceptions ;;
      9) d=; choose d "UDP" "$(cf UDP_MODE tunnel)" "auto|Проверить|" "tunnel|Туннель|" "block|Блокировать|"; "$BIN" udp "$d" ;;
      10|11) d=; local default
        if [[ $c == 10 ]]; then default=$(cf RU_SUFFIX 1); else default=$(cf RU_GEOIP 0); fi
        choose d "Режим" "$default" "0|Выключить|" "1|Включить|"; if [[ $c == 10 ]]; then "$BIN" ru suffix "$d"; else "$BIN" ru geoip "$d"; fi ;;
      0|q|Q|"") return ;; *) warn "Неизвестный пункт" ;;
    esac
    pause
  done
}
hy_cert_menu() {
  local c
  while :; do
    conf_load; banner "Сертификаты" "$(hy_cert_source)"; mi 1 "Состояние"
    [[ $(role) != gateway ]] || mi 2 "Выбрать источник" "Teleport / PEM / Certbot"
    mi 3 "Проверить / синхронизировать"; mi 0 "Назад"; mpick c
    case $c in 1) "$BIN" cert status ;; 2) [[ $(role) != gateway ]] || "$BIN" cert select ;; 3) "$BIN" cert renew ;; 0|q|Q|"") return ;; esac
    pause
  done
}

hy_diagnostics() {
  section "Диагностика HYTR" "$(sys_line)"
  local u
  if [[ $(role) == gateway ]]; then
    for u in sing-box trusttunnel-client hytr-cert.timer tt-watchdog.timer tt-ru.timer; do kv "$u" "$(systemctl is-active "$u" 2>/dev/null || true)"; done
    if "$SB_BIN" check -c "$HY_CONFIG" >/dev/null 2>&1; then ok "sing-box check"; else err "sing-box check"; fi
    if hy_cert_check "$(cf HY_HOST)" "$(cf HY_CERT)" "$(cf HY_KEY)" >/dev/null 2>&1; then ok "TLS-сертификат"; else err "TLS-сертификат"; fi
    for u in hytr_guard tt_guard; do if nft list table inet "$u" >/dev/null 2>&1; then ok "nft: $u"; else err "nft: $u"; fi; done
    kv "Выход через туннель" "$(gw_exit_ip || echo недоступен)"
  else srv_status; fi
  if hytr_is_link; then hytr_link_status; fi
  note "Журнал: hytr logs. Не публикуйте ключи и необработанные журналы."
}

py_source() {
  cat <<'HYTR_PY_EOF'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""tt.py — генераторы конфигураций и служебные операции для tt (сервер и шлюз TrustTunnel).

Все настройки берутся из /etc/tt/tt.conf (единственный источник правды). Генераторы ничего
не меняют в системе: они пишут файлы в указанный каталог, а bash-часть (tt apply) сравнивает,
проверяет и атомарно подменяет рабочие конфиги с откатом при сбое.

Совместимо с Python 3.9+ (Rocky Linux 9) и без сторонних модулей.
"""
import base64
import hashlib
import html
import ipaddress
import json
import os
import random
import re
import secrets
import shutil
import socket
import string
import struct
import sys
import tempfile
import time
import zlib
from urllib.parse import urlsplit

ETC = os.environ.get("TT_ETC", "/etc/tt")
CONF = os.path.join(ETC, "tt.conf")
TT_DIR = "/opt/trusttunnel"
TTC_DIR = "/opt/trusttunnel_client"
RULES_DIR = "/var/lib/tt/rulesets"
RULE_SOURCES = os.path.join(ETC, "ru-sets.conf")
EP_FILE = os.path.join(ETC, "endpoint.json")
PIN_FILE = os.path.join(ETC, "endpoint.ip")
PEERS_DIR = os.path.join(ETC, "peers")
EXC_DIRECT = os.path.join(ETC, "ru-direct.list")
EXC_PROXY = os.path.join(ETC, "ru-proxy.list")
DENY_LIST = os.path.join(ETC, "deny.list")
TEST_PORT = 18080
SOCKS_PORT = 1080
METRICS_PORT = 1987
DECOY_PORT = 8008          # входит в http_port_t (SELinux на Rocky)
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$")
HOST_RE = re.compile(r"^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$")


# ── общее ─────────────────────────────────────────────────────────────────────
def die(msg, code=1):
    sys.stderr.write("Ошибка: %s\n" % msg)
    sys.exit(code)


def warn(msg):
    sys.stderr.write("Предупреждение: %s\n" % msg)


def load_conf(path=CONF):
    """KEY="value" построчно; кавычки и экранирование — как пишет tt (без подстановок shell)."""
    conf = {}
    try:
        with open(path, encoding="utf-8") as fh:
            for raw in fh:
                line = raw.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                v = v.strip()
                if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                    v = v[1:-1]
                conf[k.strip()] = v
    except OSError:
        pass
    return conf


def read_text(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def is_ip(text):
    try:
        ipaddress.ip_address(str(text).strip("[]"))
        return True
    except ValueError:
        return False


def write_file(path, text, mode=0o644):
    d = os.path.dirname(path) or "."
    os.makedirs(d, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".tt.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def toml_val(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, str):
        return json.dumps(v, ensure_ascii=False)
    if isinstance(v, list):
        return "[" + ", ".join(toml_val(x) for x in v) + "]"
    die("неподдерживаемое значение: %r" % (v,))


def toml_loads(text):
    """TOML: стандартный tomllib (3.11+) либо упрощённый разбор для экспорта TrustTunnel
    (ключ = строка / многострочная строка / число / true|false / массив строк, таблицы [x])."""
    try:
        import tomllib  # noqa: WPS433
        return tomllib.loads(text)
    except ImportError:
        pass
    data, cur = {}, None
    cur = data
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i].strip()
        i += 1
        if not line or line.startswith("#"):
            continue
        if line.startswith("["):
            name = line.strip("[]").strip()
            cur = data.setdefault(name, {})
            continue
        if "=" not in line:
            raise ValueError("строка %d: ожидалось ключ = значение" % i)
        k, v = line.split("=", 1)
        k, v = k.strip(), v.strip()
        if v.startswith('"""') or v.startswith("'''"):
            q = v[:3]
            body = v[3:]
            if body.startswith("\n"):
                body = body[1:]
            buf = []
            if q in body:
                cur[k] = body.split(q, 1)[0]
                continue
            if body:
                buf.append(body)
            while i < len(lines):
                ln = lines[i]
                i += 1
                if q in ln:
                    buf.append(ln.split(q, 1)[0])
                    break
                buf.append(ln)
            cur[k] = "\n".join(buf)
            continue
        if v.startswith('"'):
            end = 1
            while end < len(v):
                if v[end] == "\\":
                    end += 2
                    continue
                if v[end] == '"':
                    break
                end += 1
            cur[k] = json.loads(v[: end + 1])
        elif v.startswith("'"):
            cur[k] = v[1: v.index("'", 1)]
        elif v.startswith("["):
            body = v.split("#", 1)[0].strip()
            cur[k] = json.loads(body.replace("'", '"')) if body != "[]" else []
        else:
            v = v.split("#", 1)[0].strip()
            if v in ("true", "false"):
                cur[k] = v == "true"
            elif re.fullmatch(r"[+-]?\d+", v):
                cur[k] = int(v)
            else:
                cur[k] = v
    return data


def human(n):
    n = float(n)
    for u in ("Б", "КБ", "МБ", "ГБ", "ТБ"):
        if n < 1024:
            return ("%.0f %s" if u == "Б" else "%.1f %s") % (n, u)
        n /= 1024.0
    return "%.1f ПБ" % n


def colors():
    e = os.environ
    return e.get("C_OK", ""), e.get("C_DIM", ""), e.get("C_0", "")


# ══ СЕРВЕР ═══════════════════════════════════════════════════════════════════
# connection_establishment_timeout_secs = 10 (у TrustTunnel по умолчанию 30): сервер берёт ПЕРВЫЙ адрес сайта
# и не пробует остальные — если этот адрес недоступен из сети хостера, соединение висит до тайм-аута.
# 10 с с запасом хватает нормальному соединению, а неудачная попытка быстрее уступает повтору браузера.
BASE_VPN = """# Создано tt. Не правьте вручную: изменения делаются через tt и /etc/tt/tt.conf.
tls_handshake_timeout_secs = 10
client_listener_timeout_secs = 600
connection_establishment_timeout_secs = 10
tcp_connections_timeout_secs = 604800
udp_connections_timeout_secs = 300

[listen_protocols.http1]

[listen_protocols.http2]

[listen_protocols.quic]

[forward_protocol]
direct = {}
"""
DEFAULT_DENY = ["169.254.0.0/16", "fe80::/10"]


def cert_dir(conf):
    return os.path.join(ETC, "certs", conf.get("DOMAIN", ""))


def render_server(out):
    c = load_conf()
    dom = c.get("DOMAIN", "")
    if not dom:
        die("в tt.conf не задан DOMAIN")
    port = int(c.get("PORT", "443") or 443)
    code = c.get("AUTH_CODE", "404")
    code = code if code in ("403", "404", "405", "407") else "404"
    head = [
        'listen_address = "0.0.0.0:%d"' % port,
        "ipv6_available = %s" % ("true" if c.get("IPV6_EGRESS") == "1" else "false"),   # по умолчанию выкл.
        "allow_private_network_connections = false",
        'credentials_file = "%s/credentials.toml"' % TT_DIR,
        'rules_file = "%s/rules.toml"' % TT_DIR,
        "speedtest_enable = false",
        "ping_enable = false",
        # 404 и для CONNECT: стандартный 407 «Proxy Authentication Required» сразу выдаёт прокси
        "non_connect_auth_failure_status_code = %s" % code,
        "auth_failure_status_code = %s" % code,
    ]
    tail = (
        '\n[reverse_proxy]\nserver_address = "127.0.0.1:%d"\npath_mask = "/"\nh3_backward_compatibility = true\n'
        '\n[metrics]\naddress = "127.0.0.1:%d"\nrequest_timeout_secs = 3\nper_client_metrics = true\n'
        % (DECOY_PORT, METRICS_PORT)
    )
    lines = BASE_VPN.splitlines()
    vpn = "\n".join(lines[:1] + head + lines[1:]).rstrip("\n") + "\n" + tail
    write_file(os.path.join(out, "vpn.toml"), vpn, 0o600)

    cd = cert_dir(c)
    hosts = '[[main_hosts]]\nhostname = "%s"\ncert_chain_path = "%s/fullchain.pem"\nprivate_key_path = "%s/privkey.pem"\n' % (dom, cd, cd)
    dd = c.get("DECOY_DOMAIN", "")
    if dd and dd != dom:
        hosts += '\n[[reverse_proxy_hosts]]\nhostname = "%s"\ncert_chain_path = "%s/fullchain.pem"\nprivate_key_path = "%s/privkey.pem"\n' % (dd, cd, cd)
    write_file(os.path.join(out, "hosts.toml"), hosts, 0o600)

    seen, rules = set(), []
    for net in DEFAULT_DENY + read_cidrs(DENY_LIST):
        if net not in seen:
            seen.add(net)
            rules.append('[[rule]]\ncidr = "%s"\naction = "deny"\n' % net)
    write_file(os.path.join(out, "rules.toml"),
               "# Создано tt: сети, недоступные пользователям VPN (tt → Настройки → Запрещённые адреса).\n\n"
               + "\n".join(rules), 0o600)


def read_cidrs(path):
    res = []
    try:
        with open(path, encoding="utf-8") as fh:
            for raw in fh:
                s = raw.split("#", 1)[0].strip()
                if not s:
                    continue
                try:
                    res.append(str(ipaddress.ip_network(s, strict=False)))
                except ValueError:
                    warn("пропущен некорректный адрес в %s: %s" % (path, s))
    except OSError:
        pass
    return res


# ── пользователи (credentials.toml TrustTunnel) ──────────────────────────────
CREDS = os.path.join(TT_DIR, "credentials.toml")


def creds_load():
    if not os.path.exists(CREDS):
        return []
    clients, cur = [], None
    for raw in read_text(CREDS).splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.split("#", 1)[0].strip() == "[[client]]":
            cur = {}
            clients.append(cur)
            continue
        if line.startswith("["):
            cur = None
            continue
        m = re.match(r"^([A-Za-z0-9_]+)\s*=\s*(.+)$", line)
        if cur is not None and m:
            v = m.group(2).strip()
            if v.startswith('"'):
                v = json.loads(v[: v.rindex('"') + 1])
            elif v.startswith("'"):
                v = v[1: v.index("'", 1)]
            else:
                v = v.split("#", 1)[0].strip()
            cur[m.group(1)] = v
    return [c for c in clients if "username" in c and "password" in c]


def creds_save(clients):
    out = []
    for c in clients:
        out += ["[[client]]", "username = %s" % json.dumps(c["username"]), "password = %s" % json.dumps(c["password"])]
        for k, v in c.items():
            if k not in ("username", "password"):
                out.append("%s = %s" % (k, v))
        out.append("")
    write_file(CREDS, "\n".join(out), 0o600)


def gen_password(n=24):
    return "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(n))


def creds_cmd(args):
    if not args:
        die("creds: list|count|exists|get|add|del|passwd|limits")
    cmd, rest = args[0], args[1:]
    cl = creds_load()
    find = lambda n: next((c for c in cl if c["username"] == n), None)  # noqa: E731
    if cmd == "list":
        for c in cl:
            print("%s\t%s\t%s" % (c["username"], c.get("max_http2_conns", "-"), c.get("max_http3_conns", "-")))
        return 0
    if cmd == "count":
        print(len(cl))
        return 0
    if not rest:
        die("укажите имя пользователя")
    name = rest[0]
    if cmd == "exists":
        return 0 if find(name) else 1
    if cmd == "get":
        c = find(name) or die("пользователя «%s» нет" % name)
        print(c["password"])
        return 0
    if cmd in ("add", "passwd"):
        pw = rest[1] if len(rest) > 1 and rest[1] else gen_password()
        if not re.fullmatch(r"[A-Za-z0-9._~!@#%^*()+=-]{8,128}", pw):
            die("пароль: 8–128 символов (латиница, цифры, . _ ~ ! @ # % ^ * ( ) + = -)")
        if cmd == "add":
            if not NAME_RE.match(name):
                die("имя: латиница, цифры, точка, _ и - (до 32 символов)")
            if find(name):
                die("пользователь «%s» уже есть" % name)
            cl.append({"username": name, "password": pw})
        else:
            (find(name) or die("пользователя «%s» нет" % name))["password"] = pw
        creds_save(cl)
        print(pw)
        return 0
    if cmd == "del":
        c = find(name) or die("пользователя «%s» нет" % name)
        if len(cl) == 1:
            die("нельзя удалить последнего пользователя")
        cl.remove(c)
        creds_save(cl)
        return 0
    if cmd == "limits":
        c = find(name) or die("пользователя «%s» нет" % name)
        if len(rest) != 3:
            die("limits ИМЯ H2 H3 (0 — без ограничений)")
        for key, val in (("max_http2_conns", rest[1]), ("max_http3_conns", rest[2])):
            if val in ("0", "-", ""):
                c.pop(key, None)
            elif val.isdigit() and int(val) <= 1000:
                c[key] = str(int(val))
            else:
                die("лимит — число от 0 до 1000")
        creds_save(cl)
        return 0
    die("creds: неизвестная команда %s" % cmd)


# ── ключ подключения шлюза ───────────────────────────────────────────────────
EP_KEYS = ("hostname", "custom_sni", "addresses", "username", "password", "upstream_protocol",
           "skip_verification", "certificate", "client_random", "client_random_auth_key", "anti_dpi", "tls_profile", "dns_upstreams")


def endpoint_from_toml(text):
    data = toml_loads(text)
    src = data.get("endpoint") if isinstance(data.get("endpoint"), dict) else data
    src = dict(src)
    if src.get("client_random_prefix") and not src.get("client_random"):
        src["client_random"] = src["client_random_prefix"]   # у сервера и клиента ключ называется по-разному
    ep = {}
    for k in EP_KEYS:
        v = src.get(k)
        if isinstance(v, str):
            v = v.strip()
        if v in (None, "", []):
            continue
        ep[k] = v
    return ep


def key_encode(args):
    """stdin: экспорт сервера (TOML) → ключ ttgw:… (сжатый JSON одной строкой)."""
    ep = endpoint_from_toml(sys.stdin.read())
    if not ep.get("hostname") or not ep.get("password"):
        die("в экспорте нет адреса или пароля")
    raw = json.dumps(ep, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    print("ttgw:" + base64.urlsafe_b64encode(zlib.compress(raw, 9)).decode().rstrip("="))
    return 0


# ── сайт-заглушка ────────────────────────────────────────────────────────────
THEMES = {
    "studio": dict(
        tag="Small design & web studio",
        intro="We help small teams ship clear, fast and accessible websites. No buzzwords, just careful work.",
        nav=("Work", "Services", "About", "Contact"),
        items=[("Brand refresh", "A new identity for a regional bakery chain: logo, palette and packaging."),
               ("Booking portal", "A lightweight reservation system for a family-run guesthouse."),
               ("Docs redesign", "Restructured documentation for an open-source library, cutting search time in half."),
               ("Landing pages", "Fast static landing pages with measurable conversion goals.")],
        about="%s is a two-person studio. We keep projects small on purpose, so every client works directly with the people doing the work."),
    "blog": dict(
        tag="Notes on software, cycling and coffee",
        intro="A personal notebook. Occasional posts about things I build, break and eventually fix.",
        nav=("Posts", "Archive", "About", "Contact"),
        items=[("Rebuilding my home network", "Why I replaced three routers with one and what I learned about VLANs."),
               ("A week with a fixed-gear bike", "Fewer gears, more thinking. Notes after 400 km."),
               ("Backups you will actually restore", "A boring checklist that has saved me twice."),
               ("Espresso on a budget", "What matters, what does not, and what to skip entirely.")],
        about="Hi, I'm the person behind %s. I write when I have something worth saying, which is not often."),
    "workshop": dict(
        tag="Handmade furniture and restoration",
        intro="Custom tables, shelves and restored classics, made to order in a small local workshop.",
        nav=("Projects", "Process", "About", "Contact"),
        items=[("Oak dining table", "Solid oak, hand-cut joinery, finished with natural oil."),
               ("Restored bookcase", "A 1960s bookcase brought back from the brink, original hardware kept."),
               ("Walnut shelving", "Floating shelves sized to the room, delivered and installed."),
               ("Repairs", "Chairs, drawers and veneer repairs. Send a photo for an estimate.")],
        about="%s started in a garage and moved to a proper workshop five years ago. Every piece is built to be repaired, not replaced."),
}
CSS = """*{box-sizing:border-box}body{margin:0;font:16px/1.6 system-ui,-apple-system,Segoe UI,Roboto,sans-serif;color:#222;background:#fafafa}
header,main,footer{max-width:760px;margin:0 auto;padding:1.2rem}header{display:flex;justify-content:space-between;align-items:baseline;border-bottom:1px solid #e5e5e5}
header a.brand{font-weight:700;font-size:1.2rem;color:#111;text-decoration:none}nav a{margin-left:1rem;color:#444;text-decoration:none}nav a:hover{text-decoration:underline}
h1{font-size:2rem;line-height:1.2}.card{background:#fff;border:1px solid #e8e8e8;border-radius:8px;padding:1rem 1.2rem;margin:1rem 0}
.card h3{margin:.2rem 0}footer{color:#777;font-size:.85rem;border-top:1px solid #e5e5e5;margin-top:2rem}a{color:#0b5cad}
"""


def decoy(args):
    """decoy КАТАЛОГ ДОМЕН ТЕМА — статический сайт; печатает «тема бренд»."""
    root, domain, theme = args[0], args[1], (args[2] if len(args) > 2 else "random")
    parts = [p for p in domain.split(".") if p != "www"]
    brand = (parts[-2] if len(parts) >= 2 else parts[0]).replace("-", " ").title()
    rnd = random.Random(int(hashlib.sha256(domain.encode()).hexdigest(), 16))
    if theme not in THEMES:
        theme = rnd.choice(sorted(THEMES))
    t = THEMES[theme]
    year = time.gmtime().tm_year
    mail = ".".join(parts[-2:])

    def page(title, body):
        navl = "".join('<a href="/%s">%s</a>' % ("" if i == 0 else n.lower() + ".html", n) for i, n in enumerate(t["nav"]))
        return ('<!doctype html>\n<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'
                '<title>%s</title><meta name="description" content="%s"><link rel="icon" href="/favicon.svg"><link rel="stylesheet" href="/style.css"></head><body>'
                '<header><a class="brand" href="/">%s</a><nav>%s</nav></header><main>%s</main>'
                "<footer>&copy; %d %s. All rights reserved.</footer></body></html>\n"
                % (html.escape(title), html.escape(t["tag"]), html.escape(brand), navl, body, year, html.escape(brand)))

    cards = "".join('<div class="card"><h3>%s</h3><p>%s</p></div>' % (html.escape(a), html.escape(b)) for a, b in t["items"])
    _, n1, n2, n3 = t["nav"]
    files = {
        "index.html": page(brand, "<h1>%s</h1><p>%s</p>%s" % (html.escape(t["tag"]), html.escape(t["intro"]), cards)),
        n1.lower() + ".html": page(n1 + " — " + brand, "<h1>%s</h1>%s" % (n1, cards)),
        n2.lower() + ".html": page(n2 + " — " + brand, "<h1>%s</h1><p>%s</p>" % (n2, html.escape(t["about"] % brand))),
        n3.lower() + ".html": page(n3 + " — " + brand, '<h1>%s</h1><p>The best way to reach us is by email: <a href="mailto:hello@%s">hello@%s</a>. '
                                   "We usually reply within two working days.</p>" % (n3, html.escape(mail), html.escape(mail))),
        "404.html": page("Page not found — " + brand, '<h1>404</h1><p>The page you are looking for does not exist.</p><p><a href="/">Back to the home page</a></p>'),
        "style.css": CSS,
        "favicon.svg": '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" rx="6" fill="#%06x"/>'
                       '<text x="16" y="22" font-size="18" text-anchor="middle" fill="#fff" font-family="sans-serif">%s</text></svg>\n'
                       % (rnd.randrange(0x224466, 0x995533), html.escape(brand[0])),
        "robots.txt": "User-agent: *\nAllow: /\n",
    }
    new, old = root.rstrip("/") + ".new", root.rstrip("/") + ".old"
    shutil.rmtree(new, ignore_errors=True)
    os.makedirs(new)
    for name, data in files.items():
        write_file(os.path.join(new, name), data, 0o644)
    os.chmod(new, 0o755)
    shutil.rmtree(old, ignore_errors=True)
    if os.path.exists(root):
        os.rename(root, old)
    os.rename(new, root)
    shutil.rmtree(old, ignore_errors=True)
    print("%s %s" % (theme, brand))
    return 0


# ── подключения пользователей ([metrics] TrustTunnel) ───────────────────────
def users_table(args):
    ok, dim, z = colors()
    try:
        import urllib.request
        rows = json.loads(urllib.request.urlopen("http://127.0.0.1:%d/clients" % METRICS_PORT, timeout=2).read())
    except Exception:
        rows = []
    if args and args[0] == "--online":
        print(len({r["username"] for r in rows if r.get("username") and r.get("sessions", 0) > 0}))
        return 0
    live = [r for r in rows if r.get("username") and r.get("sessions", 0) > 0]
    anon = sum(r.get("sessions", 0) for r in rows if not r.get("username"))
    users = [c["username"] for c in creds_load()]
    w = max([len(u) for u in users] + [12])
    print("    %s  %-*s  %-7s %-16s %s%s" % (dim, w, "ПОЛЬЗОВАТЕЛЬ", "СЕССИИ", "IP", "ТРАФИК ↓ / ↑", z))
    for u in users:
        mine = [r for r in live if r["username"] == u]
        if not mine:
            print("    %s○%s %-*s  %s—%s" % (dim, z, w, u, dim, z))
        for i, r in enumerate(mine):
            print("    %s●%s %-*s  %-7s %-16s %s / %s" % (ok, z, w, u if i == 0 else "", r.get("sessions", 0),
                                                      r.get("ip") or "-", human(r.get("inbound", 0)), human(r.get("outbound", 0))))
    if anon:
        print("    %s  + подключений без трафика: %d (имя появится с первым запросом)%s" % (dim, anon, z))
    print("    %s  трафик — с последнего запуска службы%s" % (dim, z))
    return 0


# ══ ШЛЮЗ ═════════════════════════════════════════════════════════════════════
# Наборы списков для режима «российские сайты напрямую». Скачиваются раз в неделю через туннель.
#   domain — домены РФ напрямую; ip — IP-адреса РФ напрямую (переключатель geoip);
#   guard  — заблокированные в РФ: всегда через туннель (приоритет выше).
# category-ru (v2fly) включает банки, маркетплейсы (Ozon, Wildberries, Avito…), ритейл, госсайты,
# операторов связи (МТС, МегаФон, Билайн, T2, Ростелеком…), Яндекс, VK, Mail.ru; остальные — страховка.
SG = "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/"
RU_SETS = [
    ("domain", "geosite-category-ru", SG + "geosite-category-ru.srs"),
    ("domain", "geosite-yandex", SG + "geosite-yandex.srs"),
    ("domain", "geosite-vk", SG + "geosite-vk.srs"),
    ("domain", "geosite-category-gov-ru", SG + "geosite-category-gov-ru.srs"),
    ("domain", "geosite-2gis", SG + "geosite-2gis.srs"),
    ("ip", "geoip-ru", "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-ru.srs"),
    ("guard", "ru-blocked", "https://github.com/itdoginfo/allow-domains/releases/latest/download/russia_inside.srs"),
]

DOH_PRESETS = {   # DNS через туннель: (адрес, SNI, путь)
    "cloudflare": ("1.1.1.1", "cloudflare-dns.com", "/dns-query"),
    "quad9": ("9.9.9.9", "dns.quad9.net", "/dns-query"),
    "google": ("8.8.8.8", "dns.google", "/dns-query"),
    "opendns": ("208.67.222.222", "doh.opendns.com", "/dns-query"),
}
RU_DNS_PRESETS = {   # DNS для российских сайтов (напрямую)
    "yandex-doh": ("77.88.8.8", "common.dot.dns.yandex.net", "/dns-query"),   # IP есть в сертификате
    "cloudflare-doh": ("1.1.1.1", "cloudflare-dns.com", "/dns-query"),
    "google-doh": ("8.8.8.8", "dns.google", "/dns-query"),
    "quad9-doh": ("9.9.9.9", "dns.quad9.net", "/dns-query"),
    "opendns-doh": ("208.67.222.222", "doh.opendns.com", "/dns-query"),
}
GOV_SUFFIX = ["gosuslugi.ru", "government.ru", "kremlin.ru", "gov.ru", "nalog.ru", "sfr.gov.ru", "pfr.gov.ru",
              "fssp.gov.ru", "sudrf.ru", "arbitr.ru", "rosreestr.ru", "xn--b1aew.xn--p1ai", "mos.ru", "mosreg.ru",
              "pravo.gov.ru", "customs.gov.ru", "cbr.ru"]
PUBLIC_DOH = ["cloudflare-dns.com", "one.one.one.one", "dns.google", "dns.quad9.net", "dns.nextdns.io",
              "dns.adguard-dns.com", "dns.adguard.com", "common.dns.yandex.net", "safe.dns.yandex.net",
              "family.dns.yandex.net", "common.dot.dns.yandex.net", "safe.dot.dns.yandex.net", "family.dot.dns.yandex.net",
              "doh.opendns.com", "doh.cleanbrowsing.org", "dns.mullvad.net"]
YANDEX_DNS_IPS = [x + "/32" for x in ("77.88.8.8", "77.88.8.1", "77.88.8.88", "77.88.8.2", "77.88.8.7", "77.88.8.3")]
PRIVATE_CIDRS = ["0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
                 "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16"]


def parse_sources(path):
    out, tags = [], set()
    for line in read_text(path).splitlines():
        parts = line.split("#", 1)[0].split()
        if not parts:
            continue
        if len(parts) != 3:
            die("некорректная строка в " + path)
        kind, tag, url = parts
        u = urlsplit(url)
        if (kind not in ("domain", "ip", "guard") or not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,80}", tag)
                or tag in tags or u.scheme != "https" or not u.hostname or u.username or u.password):
            die("некорректный источник SRS: " + tag)
        tags.add(tag)
        out.append((kind, tag, url))
    return out


def rule_dir(c):
    generation = c.get("RU_GENERATION", "")
    if not generation:
        return RULES_DIR
    if not re.fullmatch(r"gen-[0-9]{14}-[a-zA-Z0-9]{6}", generation):
        die("некорректное поколение SRS")
    return os.path.join(RULES_DIR, generation)


def select_sets(sources, c):
    selected = [(kind, tag, url) for kind, tag, url in sources
                if kind == "domain" or kind == "ip" and c.get("RU_GEOIP", "0") == "1"
                or kind == "guard" and c.get("RU_GUARD", "1") == "1"]
    kinds = {kind for kind, _, _ in selected}
    if "domain" not in kinds or (c.get("RU_GUARD", "1") == "1" and "guard" not in kinds) or (
            c.get("RU_GEOIP", "0") == "1" and "ip" not in kinds):
        die("нет обязательного источника SRS для выбранной политики")
    return selected


def config_overrides(c, args):
    if len(args) % 2:
        die("ожидались пары ключ значение")
    for key, value in zip(args[::2], args[1::2]):
        if key in ("RU_DIRECT", "RU_SUFFIX", "RU_GEOIP", "RU_GUARD") and value in ("0", "1"):
            c[key] = value
        elif key == "RU_GENERATION" and re.fullmatch(r"gen-[0-9]{14}-[a-zA-Z0-9]{6}", value):
            c[key] = value
        else:
            die("некорректный параметр " + key)
    return c


def wanted_sets(args):
    """Desired sources (not the active manifest), filtered by effective policy."""
    c = load_conf()
    if args and args[0] == "--all":
        c.update(RU_GEOIP="1", RU_GUARD="1")
        args = args[1:]
    config_overrides(c, args)
    sources = parse_sources(RULE_SOURCES) if os.path.exists(RULE_SOURCES) else RU_SETS
    for kind, tag, url in select_sets(sources, c):
        print("%s %s %s" % (kind, tag, url))
    return 0


def init_sources(args):
    if not os.path.exists(RULE_SOURCES):
        write_file(RULE_SOURCES, "# kind tag HTTPS-url; changes become active after hytr ru update\n" +
                   "".join("%s %s %s\n" % row for row in RU_SETS), 0o600)
    return 0


def rule_count(args):
    """Count entries in a decompiled domain/geoip list; reject unexpected selectors."""
    if len(args) != 2 or args[0] not in ("domain", "guard", "ip"):
        die("rule-count: domain|guard|ip FILE")
    kind, path = args
    keys = {"ip_cidr"} if kind == "ip" else {"domain", "domain_suffix", "domain_keyword", "domain_regex"}
    try:
        data = json.loads(read_text(path))
        rules = data["rules"]
        if not isinstance(rules, list) or not rules:
            raise ValueError("empty rule set")
        entries = set()
        for rule in rules:
            if not isinstance(rule, dict) or rule.get("type", "default") != "default" or rule.get("invert", False):
                raise ValueError("unexpected rule type or inversion")
            if set(rule) - keys - {"type", "invert"} or not keys & set(rule):
                raise ValueError("unexpected or empty selector")
            for key in keys & set(rule):
                values = rule[key]
                if isinstance(values, str):
                    values = [values]
                if not isinstance(values, list) or not values:
                    raise ValueError("empty selector")
                for val in values:
                    if not isinstance(val, str) or not val.strip():
                        raise ValueError("invalid entry")
                    if key == "ip_cidr":
                        net = ipaddress.ip_network(val, strict=False)
                        if net.prefixlen == 0:
                            raise ValueError("default route in geoip")
                        val = str(net)
                    entries.add((key, val))
        if not entries:
            raise ValueError("no entries")
    except (OSError, ValueError, TypeError, KeyError) as exc:
        die("некорректный набор правил: %s" % exc)
    print(len(entries))
    return 0


def split_hostport(addr, default=443):
    addr = addr.strip()
    if addr.startswith("["):
        end = addr.find("]")
        host, rest = addr[1:end], addr[end + 1:]
        return host, int(rest[1:]) if rest[1:].isdigit() else default
    if addr.count(":") == 1:
        h, p = addr.rsplit(":", 1)
        if p.isdigit():
            return h, int(p)
    return addr, default


def validate_endpoint(ep):
    if not isinstance(ep, dict):
        die("некорректные параметры сервера")
    for key in ("hostname", "username", "password"):
        if not isinstance(ep.get(key), str) or not ep[key]:
            die("отсутствует поле " + key)
    if not (HOST_RE.fullmatch(ep["hostname"]) or is_ip(ep["hostname"])):
        die("некорректное имя сервера")
    if ep.get("upstream_protocol", "http2") not in ("http2", "http3"):
        die("протокол: http2 или http3")
    if ep.get("skip_verification", False) is not False:
        die("проверка сертификата обязательна; для собственного CA передайте certificate")
    if not isinstance(ep.get("addresses"), list) or not ep["addresses"]:
        die("нет адресов сервера")
    for addr in ep["addresses"]:
        if not isinstance(addr, str):
            die("некорректный адрес сервера")
        host, port = split_hostport(addr)
        if not 1 <= port <= 65535 or not (HOST_RE.fullmatch(host) or is_ip(host)):
            die("некорректный адрес сервера: " + addr)
        if is_ip(host) and ipaddress.ip_address(host).version != 4:
            die("шлюз использует IPv4 для подключения к серверу")


def guard_targets(args):
    """Emit validated IPv4/port pairs and DNS resolvers from the deployed config."""
    if len(args) != 1:
        die("guard-targets: FILE")
    ep = toml_loads(read_text(args[0])).get("endpoint", {})
    validate_endpoint(ep)
    tuples, names = set(), False
    for addr in ep["addresses"]:
        host, port = split_hostport(addr)
        if is_ip(host):
            tuples.add((str(ipaddress.IPv4Address(host)), port))
        else:
            names = True
            try:
                for info in socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_STREAM):
                    tuples.add((info[4][0], port))
            except OSError:
                continue
    for ip, port in sorted(tuples):
        print("endpoint %s %d" % (ip, port))
    if names:
        for line in read_text("/etc/resolv.conf").splitlines():
            parts = line.split()
            if len(parts) >= 2 and parts[0] == "nameserver":
                try:
                    ip = ipaddress.IPv4Address(parts[1])
                except ValueError:
                    continue
                print("dns %s 53" % ip)
    return 0


def ep_save(ep):
    for k in ("hostname", "addresses", "username", "password"):
        if not ep.get(k):
            die("в параметрах сервера нет поля %s" % k)
    if not isinstance(ep["addresses"], list):
        ep["addresses"] = [ep["addresses"]]
    validate_endpoint(ep)
    ep["has_ipv6"] = False   # IPv6 через шлюз не пропускается
    write_file(EP_FILE, json.dumps(ep, ensure_ascii=False, indent=2), 0o600)


def ep_load():
    try:
        return json.loads(read_text(EP_FILE))
    except (OSError, ValueError) as exc:
        die("нет параметров сервера TrustTunnel (%s)" % exc)


def ep_describe(ep):
    _, port = split_hostport(ep["addresses"][0])
    return "%s:%d · %s · %s" % (ep["hostname"], port, ep.get("username", "?"),
                                "HTTP/3" if ep.get("upstream_protocol") == "http3" else "HTTP/2")


def ep_cmd(args):
    if not args:
        die("ep: import|set|info|host|pin")
    cmd = args[0]
    if cmd == "import":
        src = (sys.stdin.read(65537) if len(args) > 1 and args[1] == "-" else (args[1] if len(args) > 1 else "")).strip()
        if len(src) > 65536: die("Слишком длинный ключ")
        if src.startswith("ttgw:"):
            raw = src[5:]
            try:
                dec = zlib.decompressobj()
                data = dec.decompress(base64.urlsafe_b64decode(raw + "=" * (-len(raw) % 4)), 262145).decode("utf-8")
                if not dec.eof or dec.unused_data or len(data) > 262144: raise ValueError("invalid key size")
            except Exception:
                die("ключ повреждён — скопируйте строку ttgw:… целиком (на сервере: hytr key ИМЯ)")
            ep = json.loads(data) if data.lstrip().startswith("{") else endpoint_from_toml(data)   # v2: TOML
        elif src.startswith("tt://"):
            ep = hy_decode_deeplink(src)
        else:
            try:
                ep = endpoint_from_toml(read_text(src))
            except OSError as exc:
                die("не удалось прочитать экспорт: %s" % exc.strerror)
            except ValueError as exc:
                die("файл не является экспортом TrustTunnel")
        if not isinstance(ep, dict): die("некорректные параметры сервера")
        ep = {k: v for k, v in ep.items() if k in EP_KEYS}
        if "hostname" not in ep and ep.get("addresses"):
            ep["hostname"] = split_hostport(ep["addresses"][0])[0]
        if not (ep.get("hostname") and ep.get("password")):
            die("в ключе нет адреса или пароля сервера")
        ep_save(ep)
        print(ep_describe(ep))
        return 0
    if cmd == "set":   # из окружения TT_HOST TT_PORT TT_USER TT_PASS [TT_PROTO]
        e = os.environ
        host, port = e.get("TT_HOST", ""), int(e.get("TT_PORT") or 443)
        proto = e.get("TT_PROTO") or "http2"
        if proto not in ("http2", "http3"):
            die("протокол: http2 или http3")
        ep = {"hostname": host, "addresses": ["%s:%d" % (host if ":" not in host else "[%s]" % host, port)],
              "username": e.get("TT_USER", ""), "password": e.get("TT_PASS", ""), "upstream_protocol": proto}
        ep_save(ep)
        print(ep_describe(ep))
        return 0
    ep = ep_load()
    if cmd == "info":
        print(ep_describe(ep))
    elif cmd == "host":
        print(ep["hostname"])
    elif cmd == "pin":
        config = load_conf()
        if config.get("LINK_MODE") in ("direct-hy2","reverse-hy2"):
            port = int(config["LINK_TT_PORT"])
            if any(split_hostport(a)[1] != port for a in ep["addresses"]):
                die("TrustTunnel port does not match pairing configuration")
            write_file(PIN_FILE, "10.77.0.2:%d\n" % port, 0o600)
            print("10.77.0.2:%d (private link)" % port)
            return 0
        ips = []
        for a in ep["addresses"]:
            host, port = split_hostport(a)
            if is_ip(host):
                ips.append("%s:%d" % (host if ":" not in host else "[%s]" % host, port))
                continue
            try:
                infos = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_STREAM)
            except OSError as exc:
                die("не удалось узнать IP %s: %s" % (host, exc))
            for inf in infos:
                s = "%s:%d" % (inf[4][0], port)
                if s not in ips:
                    ips.append(s)
        if not ips:
            die("адрес сервера не определился")
        write_file(PIN_FILE, "\n".join(ips) + "\n", 0o600)
        print(", ".join(ips))
    else:
        die("ep: неизвестная команда %s" % cmd)
    return 0


def render_client(out):
    c = load_conf()
    ep = dict(ep_load())
    if c.get("PIN_MODE", "pin") == "pin":
        if not os.path.exists(PIN_FILE):
            die("нет закреплённого IP; выполните hytr repin")
        pins = [x.strip() for x in read_text(PIN_FILE).splitlines() if x.strip()]
        if not pins or any(not is_ip(split_hostport(addr)[0]) for addr in pins):
            die("некорректный закреплённый IP; выполните hytr repin")
        ep["addresses"] = pins
    validate_endpoint(ep)
    ep["skip_verification"] = False
    ep["has_ipv6"] = False
    lines = ["# Создано tt. Не правьте вручную: tt → Сервер TrustTunnel.",
             'loglevel = "info"', 'vpn_mode = "general"', "killswitch_enabled = true", "exclusions = []", "", "[endpoint]"]
    order = ["hostname", "addresses", "username", "password", "upstream_protocol"]
    for k in order + [k for k in ep if k not in order]:
        if k in ep:
            lines.append("%s = %s" % (k, toml_val(ep[k])))
    lines += ["", "[listener.socks]", 'address = "127.0.0.1:%d"' % SOCKS_PORT, ""]
    write_file(os.path.join(out, "trusttunnel_client.toml"), "\n".join(lines), 0o640)


# ── sing-box ─────────────────────────────────────────────────────────────────
def parse_doh_url(url):
    u = urlsplit(url)
    if u.scheme != "https" or not u.hostname:
        die("некорректный адрес DoH: %s" % url)
    path = (u.path or "/dns-query") + ("?" + u.query if u.query else "")
    return u.hostname, u.hostname, path, u.port or 443


def make_doh(tag, host, sni, path, port, detour=None):
    """С detour домен DoH-сервера уходит в туннель как есть; без detour резолвится через dns-tunnel-boot."""
    srv = {"type": "https", "tag": tag, "server": host, "server_port": port, "path": path,
           "tls": {"enabled": True, "server_name": sni}}
    boot = False
    if detour:
        srv["detour"] = detour
    elif not is_ip(host):
        srv["domain_resolver"] = {"server": "dns-tunnel-boot", "strategy": "ipv4_only"}
        boot = True
    return srv, boot


def normalize_domain(raw):
    item = raw.strip().lower()
    if "://" in item:
        parsed = urlsplit(item)
        if parsed.scheme not in ("http", "https") or parsed.username or parsed.password or not parsed.hostname:
            raise ValueError("invalid URL")
        item = parsed.hostname
    item = item.lstrip(".").rstrip(".")
    item = item.encode("idna").decode("ascii")
    labels = item.split(".")
    if len(item) > 253 or not all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label) for label in labels):
        raise ValueError("invalid domain")
    if is_ip(item):
        raise ValueError("IP address is not a domain")
    return item


def domain_normalize(args):
    try:
        if len(args) != 1:
            raise ValueError("expected one domain")
        print(normalize_domain(args[0]))
    except (ValueError, UnicodeError):
        die("некорректный домен")
    return 0


def read_domains(path):
    out = []
    try:
        lines = read_text(path).splitlines()
    except FileNotFoundError:
        return out
    for raw in lines:
        item = raw.split("#", 1)[0].strip()
        if not item:
            continue
        try:
            item = normalize_domain(item)
        except (ValueError, UnicodeError):
            warn("некорректный домен в %s" % path)
            continue
        if item not in out:
            out.append(item)
    return out


def domain_change(args):
    if len(args) != 2 or args[0] not in ("direct", "proxy", "del"):
        die("domain-change: direct|proxy|del DOMAIN")
    try:
        kind, dom = args[0], normalize_domain(args[1])
        for name, path in (("direct", EXC_DIRECT), ("proxy", EXC_PROXY)):
            items = [item for item in read_domains(path) if item != dom]
            if kind == name:
                items.append(dom)
            write_file(path, "".join(item + "\n" for item in items), 0o600)
    except (OSError, ValueError, UnicodeError) as exc:
        die("не удалось изменить исключения: %s" % exc)
    return 0


def build_base_singbox(c):
    tproxy_port = int(c.get("TPROXY_PORT", "14205") or 14205)
    udp_mode = c.get("UDP_MODE", "tunnel")
    if udp_mode not in ("tunnel", "block"):
        die("некорректный UDP_MODE: %s" % udp_mode)
    block = udp_mode == "block"
    proxy = {"type": "socks", "tag": "proxy", "server": "127.0.0.1", "server_port": SOCKS_PORT, "version": "5"}
    if block:
        proxy["network"] = "tcp"
    direct = {"type": "direct", "tag": "direct"}

    name = c.get("DOH", "cloudflare")
    if name in DOH_PRESETS:
        host, sni, path = DOH_PRESETS[name]
        port = 443
    elif name == "custom" and c.get("DOH_URL"):
        host, sni, path, port = parse_doh_url(c["DOH_URL"])
    else:
        die("неизвестный DNS для туннеля: %s" % name)
    servers = [make_doh("dns-remote", host, sni, path, port, "proxy")[0]]
    dns_rules, rule_sets = [], []
    rules = [
        {"inbound": ["test-in"], "action": "route", "outbound": "proxy"},   # самопроверка — всегда через туннель
        {"port": 53, "action": "hijack-dns"},
        {"action": "sniff"},
        {"protocol": "dns", "action": "hijack-dns"},
        {"ip_cidr": PRIVATE_CIDRS, "action": "reject"},
    ]
    pnet = {"network": "tcp"} if block else {}

    def proxy_rule(match):
        if block:
            rules.append(dict(match, network="udp", action="reject"))
        rules.append(dict(match, action="route", outbound="proxy", **pnet))

    # Client-selected encrypted DNS must not follow domestic IP/domain rules.
    proxy_rule({"port": 853})
    proxy_rule({"ip_cidr": YANDEX_DNS_IPS, "port": 443})
    proxy_rule({"domain_suffix": PUBLIC_DOH})
    if c.get("RU_DIRECT") == "1":
        dns_rules.append({"domain_suffix": PUBLIC_DOH, "action": "route", "server": "dns-remote"})

    if c.get("RU_DIRECT") == "1":
        suffix = c.get("RU_SUFFIX", "1") == "1"
        directory = rule_dir(c)
        manifest = os.path.join(directory, "sources.conf")
        sources = parse_sources(manifest) if c.get("RU_GENERATION") else RU_SETS
        selected = select_sets(sources, c)
        dom = [tag for kind, tag, _ in selected if kind == "domain"]
        ipt = [tag for kind, tag, _ in selected if kind == "ip"]
        grd = [tag for kind, tag, _ in selected if kind == "guard"]
        for tag in dom + ipt + grd:
            p = os.path.join(directory, tag + ".srs")
            if not os.path.isfile(p):
                die("нет списка %s — обновите списки: hytr ru update" % tag)
            rule_sets.append({"type": "local", "tag": tag, "format": "binary", "path": p})
        rname = c.get("RU_DNS", "yandex")
        boot = False
        if rname == "yandex":
            ru = {"type": "udp", "tag": "dns-ru", "server": "77.88.8.8", "server_port": 53}
        elif rname == "system":
            ru = {"type": "local", "tag": "dns-ru"}
        elif rname in RU_DNS_PRESETS:
            ru, boot = make_doh("dns-ru", *RU_DNS_PRESETS[rname], 443)
        elif rname == "custom" and c.get("RU_DNS_CUSTOM", "").startswith("https://"):
            ru, boot = make_doh("dns-ru", *parse_doh_url(c["RU_DNS_CUSTOM"]))
        elif rname == "custom" and is_ip(c.get("RU_DNS_CUSTOM", "")):
            ru = {"type": "udp", "tag": "dns-ru", "server": c["RU_DNS_CUSTOM"], "server_port": 53}
        else:
            die("неизвестный DNS для российских сайтов: %s" % rname)
        servers.append(ru)
        if boot:
            servers.append({"type": "https", "tag": "dns-tunnel-boot", "server": "1.1.1.1", "server_port": 443,
                            "path": "/dns-query", "tls": {"enabled": True, "server_name": "cloudflare-dns.com"},
                            "detour": "proxy"})
        direct["domain_resolver"] = {"server": "dns-ru", "strategy": "ipv4_only"}
        exc_p, exc_d = read_domains(EXC_PROXY), read_domains(EXC_DIRECT)
        # Приоритет: исключения «через туннель» > заблокированные в РФ > исключения «напрямую» > российские
        if exc_p:
            dns_rules.append({"domain_suffix": exc_p, "action": "route", "server": "dns-remote"})
            proxy_rule({"domain_suffix": exc_p})
        if grd:
            dns_rules.append({"rule_set": grd, "action": "route", "server": "dns-remote"})
            proxy_rule({"rule_set": grd})
        if exc_d:
            dns_rules.append({"domain_suffix": exc_d, "action": "route", "server": "dns-ru"})
            rules.append({"domain_suffix": exc_d, "action": "route", "outbound": "direct"})
        dns_rules.append({"domain_suffix": GOV_SUFFIX, "action": "route", "server": "dns-ru"})
        rules.append({"domain_suffix": GOV_SUFFIX, "action": "route", "outbound": "direct"})
        dns_rules.append({"rule_set": dom, "action": "route", "server": "dns-ru"})
        rules.append({"rule_set": dom, "action": "route", "outbound": "direct"})
        if suffix:
            tld = ["ru", "su", "xn--p1ai"]
            dns_rules.append({"domain_suffix": tld, "action": "route", "server": "dns-ru"})
            rules.append({"domain_suffix": tld, "action": "route", "outbound": "direct"})
        if ipt:
            rules.append({"type": "logical", "mode": "and", "rules": [
                {"rule_set": ipt}, {"domain_regex": [".+"], "invert": True}],
                "action": "route", "outbound": "direct"})
    if block:   # UDP вне правил «напрямую» отбрасывается — браузеры откатываются на TCP
        rules.append({"network": "udp", "action": "reject"})

    dns = {"servers": servers, "final": "dns-remote", "strategy": "ipv4_only"}
    if dns_rules:
        dns["rules"] = dns_rules
        version = re.fullmatch(r"v?(\d+)\.(\d+)\.\d+", os.environ.get("TT_SB_VERSION", ""))
        if version and tuple(map(int, version.groups())) < (1, 14):
            dns["independent_cache"] = True
    route = {"rules": rules, "final": "proxy",
             "default_domain_resolver": {"server": "dns-remote", "strategy": "ipv4_only"}}
    if rule_sets:
        route["rule_set"] = rule_sets
    return {
        "log": {"level": c.get("LOG_LEVEL", "warn"), "timestamp": True},
        "dns": dns,
        "inbounds": [
            {"type": "tproxy", "tag": "tproxy-in", "listen": "0.0.0.0", "listen_port": tproxy_port},
            {"type": "mixed", "tag": "test-in", "listen": "127.0.0.1", "listen_port": TEST_PORT},
        ],
        "outbounds": [proxy, direct],
        "route": route,
    }


# ── WireGuard ────────────────────────────────────────────────────────────────
def peers():
    """[(имя, ip, pubkey, psk)] по возрастанию адреса."""
    res = []
    if os.path.isdir(PEERS_DIR):
        for f in sorted(os.listdir(PEERS_DIR)):
            if not f.endswith(".peer"):
                continue
            d = {}
            for line in read_text(os.path.join(PEERS_DIR, f)).splitlines():
                if "=" in line:
                    k, v = line.split("=", 1)
                    d[k.strip()] = v.strip()
            if d.get("PublicKey") and d.get("Address"):
                res.append((f[:-5], d["Address"], d["PublicKey"], d.get("PresharedKey", "")))
    res.sort(key=lambda p: ipaddress.ip_address(p[1]))
    return res


def render_wg(out):
    c = load_conf()
    base = c.get("WG_BASE", "10.11.42")
    key = read_text(os.path.join(ETC, "wg.key")).strip()
    lines = ["# Создано tt. Клиенты: tt → Клиенты WireGuard.", "[Interface]", "Address = %s.1/24" % base,
             "ListenPort = %s" % c.get("WG_PORT", "51820"), "PrivateKey = %s" % key,
             "# TPROXY port: %s" % c.get("TPROXY_PORT", "14205"), "# policy: v3.1",
             "PreUp = /usr/local/sbin/tt rules up", "PostDown = /usr/local/sbin/tt rules down", ""]
    for name, ip, pub, psk in peers():
        lines += ["# %s" % name, "[Peer]", "PublicKey = %s" % pub]
        if psk:
            lines.append("PresharedKey = %s" % psk)
        lines += ["AllowedIPs = %s/32" % ip, ""]
    write_file(os.path.join(out, "wg0.conf"), "\n".join(lines), 0o600)


def next_ip(args):
    base = load_conf().get("WG_BASE", "10.11.42")
    used = {p[1] for p in peers()}
    for n in range(2, 255):
        ip = "%s.%d" % (base, n)
        if ip not in used:
            print(ip)
            return 0
    die("свободные адреса в %s.0/24 закончились" % base)


def clients_table(args):
    ok, dim, z = colors()
    dump = {}
    for line in os.environ.get("WG_DUMP", "").splitlines():
        f = line.split("\t")
        if len(f) >= 7:
            dump[f[0]] = (int(f[4] or 0), int(f[5] or 0), int(f[6] or 0))
    rows = peers()
    if not rows:
        print("    %sклиентов нет — добавьте: tt add ИМЯ%s" % (dim, z))
        return 0

    def ago(t):
        if not t:
            return "ещё не подключался"
        s = int(time.time()) - t
        if s < 60:
            return "только что"
        if s < 3600:
            return "%d мин назад" % (s // 60)
        if s < 86400:
            return "%d ч назад" % (s // 3600)
        return "%d дн. назад" % (s // 86400)

    w = max(len(r[0]) for r in rows + [("КЛИЕНТ",)])
    print("    %s  %-*s  %-14s %-19s %s%s" % (dim, w, "КЛИЕНТ", "АДРЕС", "СВЯЗЬ", "ТРАФИК ↓ / ↑", z))
    for name, ip, pub, _ in rows:
        hs, rx, tx = dump.get(pub, (0, 0, 0))
        mark = ("%s●%s" % (ok, z)) if hs and time.time() - hs < 180 else ("%s○%s" % (dim, z))
        print("    %s %-*s  %-14s %-19s %s" % (mark, w, name, ip, ago(hs), ("%s / %s" % (human(tx), human(rx))) if hs else ""))
    return 0


# ── проверка UDP через SOCKS5 (UDP ASSOCIATE) ────────────────────────────────
def udp_test(args):
    port = int(args[0]) if args and args[0].isdigit() else TEST_PORT
    dns_q = b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01"
    probes = [("1.1.1.1", 53, dns_q, lambda d: len(d) > 12 and d[:2] == b"\x12\x34"),
              ("8.8.8.8", 53, dns_q, lambda d: len(d) > 12 and d[:2] == b"\x12\x34"),
              ("162.159.200.1", 123, b"\x1b" + b"\x00" * 47, lambda d: len(d) >= 48)]
    for addr, dport, payload, check in probes:
        try:
            tcp = socket.create_connection(("127.0.0.1", port), timeout=5)
        except OSError:
            return 1
        try:
            tcp.settimeout(5)
            tcp.sendall(b"\x05\x01\x00")
            if tcp.recv(2) != b"\x05\x00":
                continue
            tcp.sendall(b"\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00")
            rep = tcp.recv(10)
            if len(rep) < 10 or rep[1] != 0 or rep[3] != 1:
                continue
            raddr = socket.inet_ntoa(rep[4:8])
            raddr = "127.0.0.1" if raddr == "0.0.0.0" else raddr
            rport = struct.unpack(">H", rep[8:10])[0]
            udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            udp.settimeout(4)
            pkt = b"\x00\x00\x00\x01" + socket.inet_aton(addr) + struct.pack(">H", dport) + payload
            for _ in range(3):
                udp.sendto(pkt, (raddr, rport))
                try:
                    data, _src = udp.recvfrom(4096)
                except socket.timeout:
                    continue
                if len(data) > 10 and check(data[10:]):
                    return 0
        except OSError:
            continue
        finally:
            tcp.close()
    return 1


# ══ CLI ══════════════════════════════════════════════════════════════════════
def render(args):
    if len(args) < 2:
        die("render server|client|singbox|wg КАТАЛОГ")
    what, out = args[0], args[1]
    if what == "server":
        render_server(out)
    elif what == "client":
        render_client(out)
    elif what == "singbox":
        c = config_overrides(load_conf(), args[2:])
        write_file(os.path.join(out, "config.json"), json.dumps(build_singbox(c), indent=2, ensure_ascii=False) + "\n", 0o640)
    elif what == "wg":
        render_wg(out)
    else:
        die("render: неизвестная цель %s" % what)
    return 0


# Hysteria2 edition: only ingress and local egress restrictions differ.
HY_USERS = os.path.join(ETC, "hy-users.json")
HY_MARK = 0x54544832

def hy_load():
    data = json.loads(read_text(HY_USERS))
    if not isinstance(data.get("users"), dict) or not data["users"]:
        die("нет клиентов Hysteria2")
    if not re.fullmatch(r"[a-f0-9]{64}", data.get("obfs", "")):
        die("некорректный пароль Salamander")
    for n, p in data["users"].items():
        if not NAME_RE.fullmatch(n) or not isinstance(p, str) or not re.fullmatch(r"[a-f0-9]{64}", p) or p == data["obfs"]:
            die("некорректная запись клиента")
    if len(set(data["users"].values())) != len(data["users"]):
        die("повтор паролей")
    return data

def hy_port(c):
    try:
        p = int(c.get("HY_PORT", "4433"))
        if p == 443 or not 1 <= p <= 65535: raise ValueError()
        return p
    except (ValueError, TypeError):
        die("неверный порт Hysteria2 (443 зарезервирован)")

def hy_mode(c):
    m = c.get("HY_MODE", "salamander")
    if m not in ("salamander", "none"):
        die("режим: salamander или none")
    return m

def hy_hop(c):
    v = c.get("HY_HOP", "")
    if v:
        m = re.fullmatch(r"([1-9][0-9]{3,4})-([1-9][0-9]{3,4})", v)
        if not m or not 1024 <= int(m.group(1)) < int(m.group(2)) <= 65535:
            die("некорректный диапазон port hopping")
    return v

def hy_cmd(args):
    from urllib.parse import quote, urlencode
    if not args: die("hy init|add|del|list|uri|uri-ports")
    action = args[0]
    if action == "init":
        if os.path.exists(HY_USERS):
            hy_load()
            return 0
        names = args[1:]
        if not names or len(set(names)) != len(names) or not all(NAME_RE.fullmatch(n) for n in names):
            die("некорректные имена клиентов")
        data = {"obfs": secrets.token_hex(32), "users": {n: secrets.token_hex(32) for n in names}}
        write_file(HY_USERS, json.dumps(data)+"\n",0o600)
        return 0
    data = hy_load()
    u = data["users"]
    if action == "list":
        print("\n".join(sorted(u)))
        return 0
    name = args[1] if len(args)>1 else ""
    if not NAME_RE.fullmatch(name): die("некорректное имя клиента")
    if action == "add":
        if name in u: die("клиент существует")
        u[name] = secrets.token_hex(32)
    elif action == "del":
        if name not in u: die("нет клиента")
        if len(u)==1: die("последнего клиента нельзя удалить; используйте disable")
        del u[name]
    elif action in ("uri", "uri-ports"):
        if name not in u: die("нет клиента")
        c = load_conf()
        host = c["HY_HOST"]
        if not HOST_RE.fullmatch(host) or "." not in host or is_ip(host):
            die("некорректное имя шлюза")
        q = {"sni":host,"insecure":"0"}
        if hy_mode(c)=="salamander":
            q.update({"obfs":"salamander","obfs-password":data["obfs"]})
        port, hop = str(hy_port(c)), hy_hop(c)
        if action == "uri-ports":
            if not hop: die("port hopping выключен")
            port = hop                      # формат официального клиента: диапазон на месте порта
        elif hop:
            q["mport"] = hop                # формат сторонних приложений: основной порт + диапазон
        print("hysteria2://%s@%s:%s/?%s#%s" % (quote(u[name],safe=""),host,port,urlencode(q),quote(name,safe="")))
        return 0
    else: die("неизвестная команда")
    write_file(HY_USERS,json.dumps(data)+"\n",0o600)
    return 0

def build_singbox(c):
    import subprocess
    data = hy_load()
    mode = hy_mode(c)
    cfg = build_base_singbox(c)
    tls = {"enabled":True,"min_version":"1.3",
           "certificate":read_text(c["HY_CERT"]).splitlines(),
           "key":read_text(c["HY_KEY"]).splitlines()}
    inbound = {"type":"hysteria2","tag":"hy2-in","listen":"0.0.0.0","listen_port":hy_port(c),
               "users":[{"name":n,"password":p} for n,p in sorted(data["users"].items())],"tls":tls}
    if mode=="salamander":
        inbound["obfs"]={"type":"salamander","password":data["obfs"]}
    cfg["inbounds"] = [inbound, next(i for i in cfg["inbounds"] if i["tag"]=="test-in")]
    proxy = next(o for o in cfg["outbounds"] if o["tag"]=="proxy")
    proxy["routing_mark"] = HY_MARK
    rules = cfg["route"]["rules"]
    idx = next(i for i,r in enumerate(rules) if r.get("ip_cidr") and r.get("action")=="reject")
    local = []
    for iface in json.loads(subprocess.check_output(["ip","-j","address","show"],text=True)):
        for addr in iface.get("addr_info",[]):
            if addr.get("family")=="inet": local.append(str(ipaddress.IPv4Address(addr["local"]))+"/32")
    rules[idx]["ip_cidr"] = sorted(set(rules[idx]["ip_cidr"]+local+["224.0.0.0/4","240.0.0.0/4"]))
    rules.insert(idx,{"ip_version":6,"action":"reject"})
    return cfg


def hy_decode_deeplink(uri):
    """TrustTunnel DEEP_LINK.md v2; static endpoints only, no subscription fetch."""
    import ssl
    def varint(buf, pos):
        if pos >= len(buf): raise ValueError()
        size = 1 << (buf[pos] >> 6)
        if pos + size > len(buf): raise ValueError()
        return int.from_bytes(buf[pos:pos+size], "big") & ((1 << (size*8-2))-1), pos+size
    def chain(raw):
        result = []
        while raw:
            if len(raw)<2 or raw[0]!=48: raise ValueError()
            n=raw[1]
            if n<128: header=2
            else:
                size=n&127
                if not 1<=size<=4 or len(raw)<2+size: raise ValueError()
                header=2+size
                n=int.from_bytes(raw[2:header],"big")
            if n==0 or header+n>len(raw): raise ValueError()
            result.append(ssl.DER_cert_to_PEM_cert(raw[:header+n]))
            raw=raw[header+n:]
        if not result: raise ValueError()
        return "".join(result)
    try:
        payload=uri[6:] if uri.startswith("tt://?") else uri[5:]
        if not re.fullmatch(r"[A-Za-z0-9_-]+={0,2}",payload): raise ValueError()
        buf=base64.b64decode(payload+"="*(-len(payload)%4),altchars=b"-_",validate=True)
        if not buf or len(buf)>49152: raise ValueError()
        ep={"addresses":[],"upstream_protocol":"http2"}
        pos=0
        version=0
        subscription=False
        strings={1:"hostname",3:"custom_sni",5:"username",6:"password",11:"client_random",15:"client_random_auth_key"}
        profiles=("chrome","chrome_canary","safari","firefox","okhttp","openssl","boringssl")
        while pos<len(buf):
            tag,pos=varint(buf,pos)
            length,pos=varint(buf,pos)
            if pos+length>len(buf): raise ValueError()
            raw=buf[pos:pos+length]
            pos+=length
            if tag==0:
                version,end=varint(raw,0)
                if end!=len(raw): raise ValueError()
            elif tag==2: ep["addresses"].append(raw.decode("utf-8"))
            elif tag in strings:
                value=raw.decode("utf-8")
                if any(ord(ch)<32 or ord(ch)==127 for ch in value): raise ValueError()
                ep[strings[tag]]=value
            elif tag in (4,7,10):
                if raw not in (b"\x00",b"\x01"): raise ValueError()
                if tag!=4: ep[{7:"skip_verification",10:"anti_dpi"}[tag]]=raw==b"\x01"
            elif tag==8: ep["certificate"]=chain(raw)
            elif tag==9:
                if raw not in (b"\x01",b"\x02"): raise ValueError()
                ep["upstream_protocol"]="http2" if raw==b"\x01" else "http3"
            elif tag==13:
                # The gateway has an independent DNS policy; validate but do not import app DNS.
                p=0
                while p<len(raw):
                    n,p=varint(raw,p)
                    if p+n>len(raw): raise ValueError()
                    raw[p:p+n].decode("utf-8")
                    p+=n
            elif tag==14:
                if not raw.decode("utf-8").startswith("https://"): raise ValueError()
                subscription=True
            elif tag==16:
                if len(raw)!=1 or raw[0]>=len(profiles): raise ValueError()
                ep["tls_profile"]=profiles[raw[0]]
        if version>2: die("неподдерживаемая версия tt://")
        if not all(ep.get(k) for k in ("hostname","addresses","username","password")):
            if subscription: die("ссылки только с подпиской не поддерживаются; экспортируйте статический endpoint")
            raise ValueError()
        if subscription: print("Примечание: импортируются статические параметры; подписка не обновляется.",file=sys.stderr)
        return ep
    except (ValueError,TypeError,UnicodeError,IndexError):
        die("некорректная ссылка tt://; скопируйте её целиком")


COMMANDS = {
    'hy': hy_cmd,
    "render": render, "creds": creds_cmd, "key-encode": key_encode, "decoy": decoy, "users": users_table,
    "ep": ep_cmd, "sets": wanted_sets, "sets-init": init_sources, "rule-count": rule_count,
    "domain-normalize": domain_normalize, "domain-change": domain_change, "guard-targets": guard_targets, "next-ip": next_ip, "clients": clients_table, "udp-test": udp_test,
}


def main(argv):
    if len(argv) < 2 or argv[1] not in COMMANDS:
        die("команды: " + ", ".join(sorted(COMMANDS)))
    return COMMANDS[argv[1]](argv[2:]) or 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
HYTR_PY_EOF
}

gpg_key() {
  cat <<'HYTR_GPG_EOF'
-----BEGIN PGP PUBLIC KEY BLOCK-----
Comment: 2864 5AC9 776E C4C0 0BCE  2AFC 0FE6 41E7 235E 2EC6
Comment: AdGuard <devteam@adguard.com>

xsFNBGL6U+sBEADioS75Q1os2oY8OCxk8QLu2vgiu0VnfFP8T/q3JN70WgG+abdh
iRgExwjwfs77xJBBUKdKmyjt2m59WoWrk7mBGgs0KSikiQvJoamobutqrtAqIh9R
SE7LEY0Le8evP51mJkpT9A/lweAFNSHLXtX17rljv+4L/iF5nGvKw7PEqupapJ6l
hpuNg2WcutyqGyLupe3+osMlvH694hn/pq8u2haAWci+0jC3Tyrt4Ka3m7JPKI7r
xzIQtH1rr08wMMPueIShwhra++H0a4IJqiw4u2g0xj6UiDHbbEPcnOEzl6raGMui
YviPnPbxB1LD7gvIPQDrZpshhxdwnsm7sSQCvdmjN48K8Nu2Kh0vMxZHVH6IL1sK
BPsMGpmT8K5OuStvd/mFp+LJXAyOY1/88kRexs7XP8Zbl52Ivd9wbdvWc6tJCjt7
qRP4loxeRoI67OCNxI/NYPmtHvOiVAsun5SvKNLdSCZuNGqW2vf2y31e5u9gd6EN
6ou1bLz+U5s7Qd95wrVVc4t+deI+ieoV2HFWxTgE5Y8G9jNyOfVjoQSqcvcJkVZz
+PvS1jnwbYs3SCf2D3AZ+RuAGzQH6zro5Aoh9RkrnhCjNMidoAlLOhHZxSJDAwY/
4em54oykixd5HuF/D9AcLPJcQ0RKsKquivRg8/fqVwah550uVjfl/LjF0wARAQAB
zR1BZEd1YXJkIDxkZXZ0ZWFtQGFkZ3VhcmQuY29tPsLBjgQTAQoAOBYhBChkWsl3
bsTAC84q/A/mQecjXi7GBQJi+lPrAhsDBQsJCAcCBhUKCQgLAgQWAgMBAh4BAheA
AAoJEA/mQecjXi7GNWMP/1vuUBv3Dn7qQ85APdoIk5UC9t1H/tCS0W+l0iNoBuuR
MV3/XR6cRg7G/gerSGJhgtPYatSWK+nKEuItQdK+Glf68ncKNUgtfuV5/O9QjXpq
e58MvDC43opZomXHAXl+Q4Iz2EEPBkTB+NCEkigrHsq5Kis801h34B9pISLDzisZ
pp71EUs46/05biMGDnnrNG3+z3IWz5Ndmf6tYdOt2LQusrML6vb79VeNpMyNtxai
Y592XrkkdpGHntVGNRPe3PoVQqAAjc+IqkUGZZmUb8XZPpV04QihWewYG1VxzZzG
Q8VcfF4t/lYw0LbXCu3Lgnrv2LPdkb+pnZZMVfGUNKae64ojgbvfWW1yIehZiU4S
uExgN2pHGMjigNSZdSdrZqsqAUv696UNg+nIKlSK2JOyqQGSwxP9lzWcMpM+XBQ3
VuR9XoX/b8t3Iy7DKR/gsBrayZVkOmq+C5UO7paDBUyuQ26z+o3VJYEZMIZmRhKg
ZNXbQFXjw+DTAD/jX4RyaiGvW7Z+shkZgY8I0yle9btjIGqO+dJ7T4t9XBNm4iym
uDtw1l0AydCHkc/Jir/7x6dMGB5w014ZEkZDTIhNCPlAoz5A89KXH8BpN78Pih7l
zmiQj//KMrxohefDoF7wphXUHA++i+apHKPmd+hx/squi772qNyPtOm97Huagx1p
zsFNBGL6U+sBEAC8AcdpKYbOboJXw1QalCilK1vZXY1tgXWD2ivt3n2eyx0QZgW3
5xY6KVoPGGIXdkfPu8rdfdBt8ZvyeWB3zqNY2TBakyvCa/HnkRCcF21Ul3RnFVk1
epjDHEybLwGRLlRmFUUL7rSm3/c0Zr/uBeDwuYRsjd3ZdwASayDVReYjFPpP1nbn
reyra30Q/KLpu4kpH4uQ6s7zohMFH3CBOL7SircJt1sgLogim9B+sNhSFz3wln3q
X3g3I0Qm1z8CqJWGs4609cQj85V7ZPJvjR3bMcgQUrDb0KrjJDUmJz3V0WKcnJ4P
e/Lo6KrcFnswvMuoKPkEM6CO57VD5+rL63Vew+HuhGxGiuZWtSusIYqgmfq0F7Iz
qTiNRTERnlhfU384Gxr/GGmBrHceQvyiHGUcFeA0sYelPujlEAGWH0MXXucuLMPE
gfBmpJO+FBYGwUDW1jhwi7i7nCJh7FTuRvUyIRag15If1aYvsxsBGKztCAZZgup7
jhLZ1Nzk8RRl7va3G7WeQ1yeulybUzdARpc41K1p7MTxknmZImfuhuXKnybg8XRp
7khMJQ9W2Zwv370LlQVXp89jyCTYmFe92slaGDbWhP/CY6P24HXcCA/19jpn6jiF
pRSnu4a20M7GXVjlHtWsWYs3Ztsmc41qq8tuECKCEtOHDRpKMR5LDqQwZwARAQAB
wsF2BBgBCgAgFiEEKGRayXduxMALzir8D+ZB5yNeLsYFAmL6U+sCGwwACgkQD+ZB
5yNeLsbPBhAArJ7zJRs1xPMb/oOcThkWJEoAszITLEq6EZWi05dQD0cobP8pgjxo
OWT3VN0qq7Fx+gZFuB/CeYzFM1HUxsNOVgr2gnICY2rMfRMi4ohDoJX5LfshGNuL
lryNYRgVE9Q9xZOvV6+9HMskt0oyXnwZeMBVk/S6Lt02ILB2290Z004uGeAI99eD
PcNBoy5LVmMT4UwD6Pr9Q6eqzgKi8Hfp7U+DYEE7Ai6L2m1TmzMDq+fiPKMDXm+L
zNggCZb108AYEvBIKCuKqJHLHEdT3dpjpr5Vk2wlL/J1eLBooVj3Phbt08JbZAKX
RrczbhekhealfF5i4JYqqF8ahF5sYUeGR2w1nS5Tpd2FSpfNnhLD0c4btZ4JiR1s
cEY604NASKAW7Du+cCjm0dhsLH8zwv4ByPw5XwpejEG+83MgreDE4lXmK8w8en+O
mnqCpKIPr1l0JdJ/bTw+yK9Dv0yqbPcTYBxqFcd9l20iap8O2x6+i7yZl+gi+Shq
JCXPZqchxRVE1I1gdVVhXubPlzA/cW4yRcHfnhlTZ1eOJpY9Slyz+TgxmvWW7SHR
7UBbgCFP4P/HDmLmLpNRmKH3SiTwLYxj8ePB09sGZme3DiIoTvimdwheJNPbFfbn
xrE0o8D3Rt0rPUTPW8HihQbZfeLKgjGccL6fWUKSsQ+SN/U0tWpzrXE=
=Bsad
-----END PGP PUBLIC KEY BLOCK-----
HYTR_GPG_EOF
}

# HYTR transport integration, experimental; shared HYT paths are exclusive.
HYTR_LINK=/etc/hytr-link
hytr_is_link() { [[ $(cf LINK_MODE) == direct-hy2 || $(cf LINK_MODE) == reverse-hy2 ]]; }
hytr_link_get() { python3 -c 'import json,sys; print(json.load(open("/etc/hytr-link/meta.json"))[sys.argv[1]])' "$1"; }
hytr_link_check() { [[ -s $HYTR_LINK/meta.json ]] && systemctl is-active --quiet wg-quick@wg-hytr && systemctl is-active --quiet hytr-transport && nft list table inet hytr_link >/dev/null; }
hytr_link_binary() {
  local a url tmp h actual
  case $(uname -m) in x86_64) a=amd64;; aarch64) a=arm64;; *) return 1;; esac
  url=https://github.com/apernet/hysteria/releases/download/app%2Fv2.8.2
  tmp=$(mktemp -d) || return 1
  if ! fetch "$url/hashes.txt" "$tmp/hashes" || ! fetch "$url/hysteria-linux-$a" "$tmp/bin"; then rm -rf "$tmp"; return 1; fi
  h=$(awk -v n="hysteria-linux-$a" '{f=$2;sub(/^.*\//,"",f);if(f==n)print tolower($1)}' "$tmp/hashes")
  actual=$(sha256sum "$tmp/bin"); actual=${actual%% *}
  if [[ ! $h =~ ^[a-f0-9]{64}$ || $actual != "$h" ]]; then rm -rf "$tmp"; return 1; fi
  install -m 755 "$tmp/bin" /usr/local/bin/hytr-hysteria || { rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  /usr/local/bin/hytr-hysteria version >/dev/null
}
hytr_link_pkgs() {
  os_detect
  hy_pkgs && pkg_install wireguard-tools || return 1
  command -v wg >/dev/null && command -v wg-quick >/dev/null || return 1
  getent group hytr-link >/dev/null || groupadd -r hytr-link || return 1
  id hytr-link >/dev/null 2>&1 || useradd -r -M -g hytr-link -s /sbin/nologin hytr-link || return 1
  [[ $(id -u hytr-link) != 0 && $(id -gn hytr-link) == hytr-link ]] || return 1
  [[ -x /usr/local/bin/hytr-hysteria ]] || hytr_link_binary || return 1
  return 0
}
hytr_link_preflight() {
  local p=$1
  [[ ! -e /etc/wireguard/wg-hytr.conf && ! -e /etc/systemd/system/hytr-transport.service ]] || return 1
  local busy q
  for q in 51820 51821 $p; do
    [[ $q != 0 ]] || continue
    busy=$(ss -H -lun "sport = :$q") && [[ -z $busy ]] || return 1
  done
  ip -j -4 route show table main | python3 -c 'import ipaddress as i,json,sys; n=i.ip_network("10.77.0.0/30"); sys.exit(any(r.get("dst") not in (None,"default") and i.ip_network(r["dst"],strict=False).overlaps(n) for r in json.load(sys.stdin)))'
}
hytr_overlay_firewall() {
  local port=$1 zone proto rule
  case $(fw_kind) in
    ufw)
      for proto in tcp udp; do
        ufw allow in on wg-hytr from 10.77.0.1 to 10.77.0.2 port "$port" proto "$proto" comment hytr-overlay >>"$LOG" 2>&1 || return 1
      done ;;
    firewalld)
      zone=$(firewall-cmd --get-zone-of-interface=wg-hytr 2>/dev/null) || zone=
      [[ -n $zone && $zone != "no zone" ]] || zone=$(firewall-cmd --get-default-zone) || return 1
      [[ $zone =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
      for proto in tcp udp; do
        rule="rule family=\"ipv4\" source address=\"10.77.0.1/32\" destination address=\"10.77.0.2/32\" port port=\"$port\" protocol=\"$proto\" accept"
        local scope
        for scope in runtime permanent; do
          local -a opts=(--zone="$zone")
          [[ $scope != permanent ]] || opts+=(--permanent)
          if ! firewall-cmd "${opts[@]}" --query-rich-rule="$rule" >/dev/null 2>&1; then
            firewall-cmd "${opts[@]}" --add-rich-rule="$rule" >>"$LOG" 2>&1 || return 1
            printf '%s|%s|%s\n' "$scope" "$zone" "$rule" >>"$HYTR_LINK/firewall" || return 1
          fi
        done
      done ;;
  esac
}
hytr_link_apply() {
  local listener r port tt_port action nftbin
  [[ $(hytr_link_get schema) == 2 ]] || return 1
  listener=$(hytr_link_get listener) && r=$(hytr_link_get role) && port=$(hytr_link_get port) && tt_port=$(hytr_link_get tt_port) || return 1
  [[ $listener == True || $listener == False ]] || return 1
  [[ $r == "$(role)" && $tt_port == "$(cf LINK_TT_PORT)" ]] || return 1
  [[ $port =~ ^[0-9]{4,5}$ ]] || return 1
  action=client; [[ $listener != True ]] || action=server
  nftbin=$(command -v nft) || return 1
  chmod 751 "$HYTR_LINK" || return 1
  chown root:hytr-link "$HYTR_LINK/hysteria.json" && chmod 640 "$HYTR_LINK/hysteria.json" || return 1
  if [[ $listener == True ]]; then
    chown root:hytr-link "$HYTR_LINK/cert.pem" "$HYTR_LINK/key.pem" && chmod 640 "$HYTR_LINK/cert.pem" "$HYTR_LINK/key.pem" || return 1
  fi
  install -d -m 700 /etc/wireguard
  install -m 600 "$HYTR_LINK/wg.conf" /etc/wireguard/wg-hytr.conf || return 1
  install -d -m 755 /etc/systemd/system/wg-quick@wg-hytr.service.d || return 1
  cat >/etc/systemd/system/hytr-link-guard.service <<EOF
[Unit]
Description=HYTR private link firewall
Before=wg-quick@wg-hytr.service hytr-transport.service
After=firewalld.service ufw.service
[Service]
Type=oneshot
ExecStart=$nftbin -f $HYTR_LINK/guard.nft
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
  cat >/etc/systemd/system/wg-quick@wg-hytr.service.d/10-hytr.conf <<EOF
[Unit]
Requires=hytr-link-guard.service
After=hytr-link-guard.service
EOF
  cat >/etc/systemd/system/hytr-transport.service <<EOF
[Unit]
Description=HYTR Hysteria2 link
Wants=network-online.target
Requires=wg-quick@wg-hytr.service hytr-link-guard.service
After=network-online.target wg-quick@wg-hytr.service hytr-link-guard.service
[Service]
User=hytr-link
Group=hytr-link
Environment=HYSTERIA_DISABLE_UPDATE_CHECK=1
ExecStart=/usr/local/bin/hytr-hysteria $action -c $HYTR_LINK/hysteria.json
Restart=always
RestartSec=3
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
EOF
  "$nftbin" -c -f "$HYTR_LINK/guard.nft" || return 1
  systemctl daemon-reload && systemctl enable --now hytr-link-guard.service && systemctl restart hytr-link-guard.service || return 1
  systemctl enable --now wg-quick@wg-hytr.service || return 1
  if [[ $listener == True ]]; then fw_open "$port/udp" || return 1; fi
  if [[ $r == server ]]; then hytr_overlay_firewall "$tt_port" || return 1; fi
  systemctl enable --now hytr-transport.service || return 1
  unit_up hytr-transport 10 && hytr_link_check
}
hytr_code() {
  [[ -s $HYTR_LINK/code && -t 1 ]] || { warn "Код доступен только на узле-слушателе в терминале."; return 1; }
  note "Секретный код для второго VPS (не публикуйте):"
  cat "$HYTR_LINK/code"
}
hytr_link_status() {
  section "Межсерверный транспорт" "$(cf LINK_MODE direct-tt) · $(role)"
  if ! hytr_is_link; then kv "TrustTunnel" "$(if [[ $(role) == server ]]; then dot_state trusttunnel; else dot_state trusttunnel-client; fi)"; return; fi
  kv "Обфускация" "$(hytr_link_get obfs)"
  kv "Внешний UDP" "$(hytr_link_get ip):$(hytr_link_get port)"
  kv "TrustTunnel" "10.77.0.2:$(cf LINK_TT_PORT)"
  local u
  for u in hytr-link-guard wg-quick@wg-hytr hytr-transport; do kv "$u" "$(dot_state "$u")"; done
  if nft list table inet hytr_link >/dev/null 2>&1; then ok "Link guard"; else err "Link guard missing"; fi
  wg show wg-hytr latest-handshakes || true
  wg show wg-hytr transfer || true
  if [[ $(role) == gateway && -s $HY_CONFIG ]]; then kv "Выход через туннель" "$(gw_exit_ip || echo недоступен)"; fi
}
hytr_transport_cmd() {
  local c=${1:-status}
  case $c in status|doctor) hytr_link_status; return;; esac
  hytr_is_link || { note "Direct TrustTunnel: используйте основные пункты HYTR."; return 1; }
  case $c in
    code) hytr_code;;
    restart) systemctl restart hytr-transport;;
    enable|repair) hytr_link_pkgs && hytr_link_apply;;
    stop) systemctl disable --now hytr-transport;;
    logs) journalctl -u hytr-transport -u wg-quick@wg-hytr -u hytr-link-guard -n 60 --no-pager;;
    components) /usr/local/bin/hytr-hysteria version; wg --version;;
    *) err "transport status|doctor|code|restart|enable|stop|repair|logs|components"; return 1;;
  esac
}
hytr_transport_menu() {
  local c
  while :; do
    conf_load; banner "Межсерверный транспорт" "$(cf LINK_MODE direct-tt)"
    mi 1 "Состояние и диагностика"
    if hytr_is_link; then
      mi 2 "Код подключения (слушатель)"
      mi 3 "Перезапустить транспорт"
      mi 4 "Запустить / восстановить"
      mi 5 "Остановить транспорт"
      mi 6 "Журнал транспорта"
      mi 7 "Версии компонентов"
    fi
    mi 0 "Назад"; mpick c
    case $c in
      0|q|Q|"") return 0;;
      1) "$BIN" transport status;;
      2) "$BIN" transport code;;
      3) "$BIN" transport restart;;
      4) "$BIN" transport repair;;
      5) yesno "Остановить межсерверный транспорт?" n && "$BIN" transport stop;;
      6) "$BIN" transport logs;;
      7) "$BIN" transport components;;
      *) warn "Неизвестный пункт";;
    esac
    pause
  done
}
hytr_outer_port() { v_port "$1" && (( 10#$1 >= 1024 && 10#$1 != 4433 && 10#$1 != 51820 && 10#$1 != 51821 )); }
hytr_inner_port() { srv_valid_port "$1" && (( 10#$1 != 51820 && 10#$1 != 51821 && 10#$1 != outer_port )); }
hytr_link_prepare() {
  local action=$1 mode= obfs= ip= outer_port= tt_port= code= r
  [[ $EUID == 0 ]] || die "Нужны права root"
  [[ ! -e $CONF && ! -e $HYTR_LINK && ! -e /etc/rp && ! -e /usr/local/sbin/rp && ! -e /usr/local/sbin/hytr && ! -e /usr/local/sbin/hyt && ! -e /usr/local/sbin/tt && ! -e /usr/local/sbin/tt-hy2 && ! -e /usr/local/sbin/tt-ovpn && ! -e /etc/sing-box/config.json && ! -e $TT_DIR && ! -e $TTC_DIR ]] || die "Требуется чистый VPS (Teleport допускается)"
  [[ -d /run/systemd/system ]] || die "Требуется systemd"
  exec 8>/run/hytr-link-setup.lock
  flock -n 8 || die "Настройка уже выполняется"
  [[ ! -e $CONF && ! -e $HYTR_LINK ]] || die "Установка уже существует"
  os_detect
  [[ -n $PM ]] || die "Нужен apt или dnf"
  install -d -m 700 "$ETC" && install -d -m 755 "$STATE" && touch "$LOG" && chmod 600 "$LOG" || die "Каталоги"
  pkg_install python3 ca-certificates curl util-linux || die "Базовые зависимости"
  if [[ $action == join ]]; then
    IFS= read -r -s -p "Pairing code (H2-...): " code || return 1; echo
    printf '%s' "$code" | python3 -c "$(hytr_link_python)" inspect >/dev/null || die "Неверный код"
    outer_port=0
  else
    mode=$action
    choose obfs "Межсерверная обфускация" none "none|Без обфускации|" "salamander|Salamander|"
    ask ip "Публичный IPv4 этого VPS" "$(public_ip)" '^[0-9.]+$' "IPv4"
    ask outer_port "UDP-порт межсерверного транспорта" 4444 "" "1024-65535, кроме 4433/51820/51821" hytr_outer_port
    outer_port=$((10#$outer_port))
    ask tt_port "Порт TrustTunnel на VPS-2 (TCP + UDP)" 8443 "" "Допустимый свободный порт, отличный от порта транспорта" hytr_inner_port
    tt_port=$((10#$tt_port))
  fi
  hytr_link_pkgs || die "Компоненты HYTR не установлены"
  hytr_link_preflight "$outer_port" || die "Конфликт портов, сети 10.77.0.0/30 или существующего WG"
  if [[ $action == join ]]; then
    printf '%s' "$code" | python3 -c "$(hytr_link_python)" join || die "Не удалось создать конфигурацию"
    unset code
  else
    python3 -c "$(hytr_link_python)" listen "$mode" "$obfs" "$ip" "$outer_port" "$tt_port" || die "Не удалось создать конфигурацию"
  fi
  r=$(hytr_link_get role) && mode=$(hytr_link_get mode) && tt_port=$(hytr_link_get tt_port) || die "Метаданные"
  if [[ ! ${BASH_SOURCE[0]} -ef $BIN ]]; then install -m 755 "${BASH_SOURCE[0]}" "$BIN.new" && mv -f "$BIN.new" "$BIN" || die "Установка команды"; fi
  conf_set EDITION hytr ROLE "$r" LINK_SCHEMA 2 LINK_MODE "$mode" LINK_TT_PORT "$tt_port" || die "Сохранение параметров"
  hytr_link_apply || die "Транспорт не запущен. Для повторной попытки: hytr install"
  ok "Службы транспорта запущены; сквозная связь ещё не подтверждена."
  if [[ $action != join ]]; then hytr_code; note "Второй VPS: пункт 4 или bash hytr.sh join"; fi
  exec 8>&-
  if [[ $r == server || $action == join ]]; then
    hytr_original_main install "$r"
  else
    note "После установки VPS-2: hytr install (полный мастер HYT)."
  fi
}
main() {
  local c cmd=${1:-}
  case $cmd in version|--version|help|--help|-h) hytr_original_main "$@"; return;; esac
  conf_load
  if [[ $(cf EDITION) == hytr ]]; then
    if hytr_is_link && [[ $(cf LINK_SCHEMA) != 2 ]]; then die "Старая alpha.1 несовместима с новой схемой; требуется чистая установка обоих VPS."; fi
    hytr_original_main "$@"; return
  fi
  if [[ -e $CONF || -e /usr/local/sbin/hyt || -e /etc/rp || -e /usr/local/sbin/rp || -e $HYTR_LINK ]]; then die "Обнаружена существующая установка. HYTR требует отдельный VPS."; fi
  if [[ $cmd == join ]]; then
    [[ -t 0 ]] || die "Pairing requires a terminal"
    hytr_link_prepare join; return
  fi
  if [[ $cmd == install || ( -z $cmd && -t 0 && -t 1 ) ]]; then
    [[ $EUID == 0 ]] || die "Нужны права root"
    if [[ -t 0 && -z ${2:-} ]]; then
      banner "Hysteria2 + TrustTunnel + Reverse" "HYTR $SELF_VERSION · experimental"
      mi 1 "Direct TrustTunnel" "HYT: VPS-2 first"
      mi 2 "Reverse interserver link" "VPS-1 first"
      mi 3 "Direct interserver link" "VPS-2 first"
      mi 4 "Join by pairing code" "second VPS"
      mi 0 "Exit"
      mpick c
      case $c in
        1|"") hytr_original_main install;;
        2) hytr_link_prepare reverse-hy2;;
        3) hytr_link_prepare direct-hy2;;
        4) hytr_link_prepare join;;
        0|q|Q) return 0;;
        *) err "Invalid choice"; return 1;;
      esac
    else hytr_original_main "$@"; fi
  else hytr_original_main "$@"; fi
}

hytr_link_python() {
  cat <<'HYTR_LINK_PY_EOF'
#!/usr/bin/env python3
"""HYTR v2 pairing and private transport, no application-proxy replacement."""
import base64, hashlib, hmac, ipaddress, json, os, pathlib, re, secrets, struct, subprocess, sys, uuid
D = pathlib.Path("/etc/hytr-link")
NET = ipaddress.IPv4Network("10.77.0.0/30")
GW, EXIT = "10.77.0.1", "10.77.0.2"
PORT, WG, FWD = 19080, 51821, 51820
PRIVATE = ["0.0.0.0/8","10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16","172.16.0.0/12","192.0.0.0/24","192.168.0.0/16","198.18.0.0/15","224.0.0.0/4","240.0.0.0/4"]

def address(s):
    a=ipaddress.IPv4Address(s)
    if not a.is_global or a.is_multicast:
        raise ValueError("A public IPv4 listener address is required")
    return a

def encode(mode, obfs, ip, port, seed, pin, tt_port=8443):
    if mode not in ("direct-hy2","reverse-hy2") or obfs not in ("none","salamander"):
        raise ValueError("Invalid mode")
    if type(port) is not int or not 1024<=port<=65535 or port in (4433,PORT,WG,FWD):
        raise ValueError("Invalid transport port")
    if type(tt_port) is not int or not 1<=tt_port<=65535 or tt_port in (80,8008,1987,WG,FWD,port): raise ValueError("Invalid TrustTunnel port")
    if len(seed)!=16 or len(pin)!=32: raise ValueError("Invalid key size")
    flags=4+(mode=="reverse-hy2")+2*(obfs=="salamander")
    raw=struct.pack("!B4sH16s32sH",flags,address(ip).packed,port,seed,pin,tt_port)
    # Detect accidental transcription errors; this is not authentication.
    raw+=hashlib.sha256(raw).digest()[:2]
    return "H2-"+base64.urlsafe_b64encode(raw).decode().rstrip("=")

def decode(token):
    if not re.fullmatch(r"H2-[A-Za-z0-9_-]{79}",token): raise ValueError("Invalid pairing code")
    raw=base64.b64decode(token[3:]+"=",altchars=b"-_",validate=True)
    if len(raw)!=59 or hashlib.sha256(raw[:-2]).digest()[:2]!=raw[-2:]:
        raise ValueError("Pairing code checksum mismatch")
    f,ip,p,seed,pin,tt_port=struct.unpack("!B4sH16s32sH",raw[:-2])
    if f not in range(4,8): raise ValueError("Unsupported code version")
    result=("reverse-hy2" if f&1 else "direct-hy2","salamander" if f&2 else "none",str(ipaddress.IPv4Address(ip)),p,seed,pin,tt_port)
    if encode(*result)!=token: raise ValueError("Invalid pairing code")
    return result

def material(seed,label):
    return hmac.digest(seed,("hytr-v2/"+label).encode(),"sha256")

def key(seed,label):
    return base64.b64encode(material(seed,label)).decode()

def pub(k):
    return subprocess.check_output(["wg","pubkey"],input=k+"\n",text=True).strip()

def render(token,listener):
    mode,obfs,ip,port,seed,pin,tt_port=decode(token)
    role=("gateway" if mode=="reverse-hy2" else "server") if listener else ("server" if mode=="reverse-hy2" else "gateway")
    local,peer=(GW,EXIT) if role=="gateway" else (EXIT,GW)
    other="server" if role=="gateway" else "gateway"
    mykey,peerkey=key(seed,"wg/"+role),key(seed,"wg/"+other)
    wg=f"[Interface]\nAddress = {local}/30\nListenPort = {WG}\nPrivateKey = {mykey}\nMTU = 1280\nTable = off\n\n[Peer]\nPublicKey = {pub(peerkey)}\nPresharedKey = {key(seed,'wg/psk')}\nAllowedIPs = {peer}/32\n"
    auth=material(seed,"hy2/auth").hex()
    if listener:
        hy={"listen":f"0.0.0.0:{port}","tls":{"cert":str(D/"cert.pem"),"key":str(D/"key.pem")},
            "auth":{"type":"password","password":auth},"disableUDP":False,"udpIdleTimeout":"120s",
            "acl":{"inline":[f"direct(127.0.0.1, udp/{WG})","reject(all)"]}}
    else:
        wg+=f"Endpoint = 127.0.0.1:{FWD}\nPersistentKeepalive = 25\n"
        hy={"server":f"{ip}:{port}","auth":auth,"tls":{"sni":"hytr.local","insecure":True,
            "pinSHA256":":".join(f"{b:02X}" for b in pin)},"transport":{"type":"udp"},
            "udpForwarding":[{"listen":f"127.0.0.1:{FWD}","remote":f"127.0.0.1:{WG}","timeout":"120s"}]}
    if obfs=="salamander": hy["obfs"]={"type":"salamander","salamander":{"password":material(seed,"hy2/obfs").hex()}}
    guard=f"""table inet hytr_link
delete table inet hytr_link
table inet hytr_link {{
 chain input {{
  type filter hook input priority -10; policy accept;
  iifname != "lo" udp dport {{ {WG}, {FWD} }} drop
"""
    if role=="server":
        # Public TT traffic is not required in link mode. Preserve loopback health checks.
        guard+=f'''  iifname != {{ "lo", "wg-hytr" }} tcp dport {tt_port} drop
  iifname != {{ "lo", "wg-hytr" }} udp dport {tt_port} drop
  iifname "wg-hytr" ip saddr {peer} ip daddr {local} tcp dport {tt_port} accept
  iifname "wg-hytr" ip saddr {peer} ip daddr {local} udp dport {tt_port} accept
'''
    guard+=f'  iifname "wg-hytr" ip saddr {peer} ip daddr {local} ct state established,related accept\n'
    guard+='  iifname "wg-hytr" drop\n }\n chain forward {\n  type filter hook forward priority -10; policy accept;\n  iifname "wg-hytr" drop\n  oifname "wg-hytr" drop\n }\n}\n'
    return dict(schema=2,mode=mode,obfs=obfs,role=role,listener=listener,ip=ip,port=port,tt_port=tt_port,local=local,peer=peer),wg,hy,guard

def write(p,s):
    p.write_text(s,encoding="utf-8")
    p.chmod(0o600)

def main():
    os.umask(0o077)
    action=sys.argv[1]
    if action=="inspect":
        v=decode(sys.stdin.read().strip())
        print(json.dumps({"mode":v[0],"obfs":v[1],"ip":v[2],"port":v[3],"tt_port":v[6]}));return
    if D.exists(): raise ValueError("Existing HYTR link state; refusing to overwrite")
    stage=pathlib.Path(str(D)+".new")
    stage.mkdir(mode=0o700)
    try:
        if action=="listen":
            mode,obfs,ip,port,tt_port=sys.argv[2:7]
            subprocess.run(["openssl","req","-new","-x509","-newkey","ec","-pkeyopt","ec_paramgen_curve:prime256v1",
              "-nodes","-days","1825","-subj","/CN=hytr.local","-addext","subjectAltName=DNS:hytr.local",
              "-keyout",str(stage/"key.pem"),"-out",str(stage/"cert.pem")],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            der=subprocess.check_output(["openssl","x509","-in",str(stage/"cert.pem"),"-outform","DER"])
            token=encode(mode,obfs,ip,int(port),secrets.token_bytes(16),hashlib.sha256(der).digest(),int(tt_port))
            listener=True
        elif action=="join":
            token=sys.stdin.read().strip();decode(token);listener=False
        else: raise ValueError("Invalid operation")
        meta,wg,hy,guard=render(token,listener)
        write(stage/"meta.json",json.dumps(meta))
        write(stage/"wg.conf",wg)
        write(stage/"hysteria.json",json.dumps(hy,indent=2))
        write(stage/"guard.nft",guard)
        if listener: write(stage/"code",token+"\n")
        stage.rename(D)
    except BaseException:
        import shutil
        shutil.rmtree(stage,ignore_errors=True)
        raise

if __name__=="__main__":
    try: main()
    except (ValueError,OSError,subprocess.CalledProcessError) as e:
        print("HYTR link error:",type(e).__name__,file=sys.stderr);sys.exit(1)
HYTR_LINK_PY_EOF
}
main "$@"
