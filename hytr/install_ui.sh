# HYTR-specific installation interface. No interactive input is recorded.
HYTR_INSTALL_LOG=
hytr_event() {
  [[ -n $HYTR_INSTALL_LOG ]] || return 0
  printf '%s [%s] %s\n' "$(date -Is)" "$1" "$2" >>"$HYTR_INSTALL_LOG"
}
hytr_install_start() {
  [[ -z $HYTR_INSTALL_LOG ]] || return 0
  local base=/var/log/hytr/install
  install -d -m 700 "$base" || die "Не удалось создать каталог журналов"
  HYTR_INSTALL_LOG=$(umask 077; mktemp "$base/$(date +%Y%m%d-%H%M%S)-XXXXXX.log") || die "Не удалось создать журнал установки"
  chmod 600 "$HYTR_INSTALL_LOG" || die "Не удалось защитить журнал установки"
  LOG=$HYTR_INSTALL_LOG
  hytr_event INFO "HYTR $SELF_VERSION: начало установки"
  hytr_event INFO "Система: $(uname -m)"
  trap 'rc=$?; hytr_event INFO "Завершение процесса, код $rc"; if (( rc )); then printf "\n  Установка не завершена. Журнал: %s\n" "$HYTR_INSTALL_LOG" >&2; fi' EXIT
  note "Журнал этого запуска: $HYTR_INSTALL_LOG"
}
hytr_install_intro() {
  local mode=$1 action=$2
  section "Порядок установки"
  case $mode in
    reverse-hy2)
      note "1. VPS-1: подготовьте транспорт и получите код сопряжения."
      note "2. VPS-2: выберите пункт 4, введите код, установите TrustTunnel и получите ключ."
      note "3. VPS-1: выполните hytr install и введите ключ TrustTunnel." ;;
    direct-hy2)
      note "1. VPS-2: подготовьте транспорт и получите код сопряжения, установите TrustTunnel."
      note "2. VPS-1: выберите пункт 4, введите код и ключ TrustTunnel, настройте шлюз." ;;
    *)
      note "1. VPS-2: установите TrustTunnel и получите ключ для шлюза (hytr key ИМЯ)."
      note "2. VPS-1: bash hytr.sh install → пункт 1 → роль шлюза; введите ключ TrustTunnel." ;;
  esac
  note "Текущий этап: $action"
  hytr_event INFO "Режим: $mode; этап: $action"
}
hytr_welcome() {
  local r
  r=$(role); r=${r:-${1:-}}
  # Link preparation already printed its own scenario; do not repeat it.
  if [[ ${HYTR_INTRO_SHOWN:-0} == 1 ]]; then
    section "Настройка приложения" "Роль: $(if [[ $r == server ]]; then echo 'VPS-2 — TrustTunnel'; else echo 'VPS-1 — Hysteria2'; fi)"
  elif [[ -n $(role) ]] && hy_installed; then
    section "Повторная настройка HYTR $SELF_VERSION" "Сохранённая роль: $(if [[ $r == server ]]; then echo "VPS-2 — TrustTunnel"; else echo "VPS-1 — Hysteria2"; fi)" "Существующие параметры используются как значения по умолчанию."
  elif [[ $r == server ]]; then
    hytr_install_intro "$(cf LINK_MODE direct-tt)" "VPS-2 — настройка TrustTunnel"
  elif [[ $r == gateway ]]; then
    hytr_install_intro "$(cf LINK_MODE direct-tt)" "VPS-1 — настройка Hysteria2"
  else
    hytr_install_intro direct-tt "Выбор роли VPS"
  fi
}
hytr_initial_menu() {
  banner "HYTR $SELF_VERSION" "Hysteria2 · TrustTunnel · Reverse Proxy"
  section "Мастер установки" "VPS-1 — входной шлюз; VPS-2 — зарубежный выход." "Важно: выберите режим до начала работ на первом VPS."
  mhead "Новая установка"
  mi 1 "Direct TrustTunnel"
  note "     Прямое соединение без дополнительного транспорта"
  note "     Начните с VPS-2"
  note "     VPS-2 (п. 1, сервер) → VPS-1 (п. 1, шлюз)"
  mi 2 "Reverse interserver link"
  note "     Обратное межсерверное соединение"
  note "     Начните с VPS-1" 
  note "     VPS-1 (п. 2) → VPS-2 (п. 4) → VPS-1 (hytr install)"
  mi 3 "Direct interserver link"
  note "     Прямое соединение через межсерверный транспорт"
  note "     Начните с VPS-2"
  note "     VPS-2 (п. 3) → VPS-1 (п. 4)"
  mhead "Продолжение установки"
  mi 4 "Join by pairing code"
  note "     Подключить второй VPS по полученному коду"
  echo
  mi 0 "Выход"
  rule
}
hytr_install_memo() {
  section "Что делать дальше"
  case $(role) in
    gateway)
      if [[ ${1:-} == pairing ]]; then
        ok "ЭТАП 1/3 ЗАВЕРШЁН: транспорт VPS-1 подготовлен."
        note "ПЕРЕЙДИТЕ НА VPS-2: bash hytr.sh install → пункт 4 → код сопряжения."
        note "На VPS-2 установите TrustTunnel и сохраните ключ шлюза."
        note "ЗАТЕМ ВЕРНИТЕСЬ НА VPS-1 и выполните: hytr install"
        note "Введите ключ TrustTunnel для завершения этапа 3/3."
        note "Код сопряжения можно показать повторно: hytr transport code"
      else
        ok "Установка шлюза завершена. Проверьте сквозной доступ с клиентского устройства."
        note "Импортируйте ссылку Hysteria2 в клиентское приложение и проверьте доступ."
        note "hytr list — список клиентов; hytr show ИМЯ — ссылка клиента"
      fi ;;
    server)
      note "Сохраните ключ TrustTunnel для VPS-1: hytr key ИМЯ"
      case $(cf LINK_MODE direct-tt) in
        direct-hy2)
          ok "ЭТАП 1/2 ЗАВЕРШЁН: VPS-2 готов."
          note "ПЕРЕЙДИТЕ НА VPS-1: bash hytr.sh install → пункт 4."
          note "Введите код сопряжения и ключ TrustTunnel."
          note "Если серверы уже сопряжены, повторять сопряжение не нужно."
          note "Показать код снова: hytr transport code" ;;
        reverse-hy2)
          ok "ЭТАП 2/3 ЗАВЕРШЁН: VPS-2 готов."
          note "ВЕРНИТЕСЬ НА VPS-1 и выполните: hytr install"
          note "Введите ключ TrustTunnel и завершите настройку шлюза (этап 3/3)." ;;
        *)
          ok "ЭТАП 1/2 ЗАВЕРШЁН: VPS-2 готов."
          note "ПЕРЕЙДИТЕ НА VPS-1: bash hytr.sh install → пункт 1 → роль шлюза."
          note "Введите ключ TrustTunnel; если HYTR уже установлен, используйте hytr install." ;;
      esac
      note "hytr users — пользователи; hytr key ИМЯ — ключ шлюза" ;;
  esac
  note "hytr — меню; hytr status — состояние; hytr doctor — диагностика"
  note "hytr logs — текущий журнал; hytr logs install — последний журнал установки"
  note "hytr cert status — сертификат"
  note "hytr perf — параметры сети и UDP; hytr speedtest — тест загрузки"
  if hytr_is_link; then note "hytr transport status — состояние межсерверного транспорта"; fi
  if [[ -n $HYTR_INSTALL_LOG ]]; then note "Журнал установки: $HYTR_INSTALL_LOG"; fi
  hytr_event INFO "Этап завершён: $(role); ${1:-application}"
}

# Only safe headings and operation labels are duplicated. The input stream,
# show_user/show_key, QR codes and pairing output are deliberately not captured.
section() {
  hytr_event INFO "$1"
  hytr_original_section "$@"
}
run() {
  local label=$1 rc=0
  hytr_event INFO "Начало: $label"
  hytr_original_run "$@" || rc=$?
  if (( rc == 0 )); then hytr_event OK "$label"; else hytr_event ERROR "$label (код $rc)"; fi
  return "$rc"
}
die() {
  hytr_event ERROR "$*"
  hytr_original_die "$@"
}
pkg_install() {
  if [[ -z $HYTR_INSTALL_LOG ]]; then hytr_original_pkg_install "$@"; return; fi
  local rc=0
  note "Проверка и установка системных пакетов..."
  hytr_event INFO "Пакеты: $*"
  hytr_original_pkg_install "$@" >>"$LOG" 2>&1 || rc=$?
  if (( rc == 0 )); then
    hytr_event OK "Системные пакеты готовы"
    ok "Системные пакеты готовы"
  else
    hytr_event ERROR "Пакетный менеджер завершился с кодом $rc"
    err "Не удалось установить пакеты; журнал: $LOG"
  fi
  return "$rc"
}

hytr_install_log_latest() {
  local latest
  latest=$(find /var/log/hytr/install -maxdepth 1 -type f -name '*.log' -printf '%T@ %p\n' 2>/dev/null | sort -nr | sed -n '1p' | cut -d' ' -f2-) || true
  [[ -n $latest && -f $latest ]] || { note "Журналов установки пока нет"; return 0; }
  note "Журнал: $latest"
  note "Полный файл: less $latest"
  tail -n 120 -- "$latest"
}
