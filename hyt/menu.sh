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
  banner "Hysteria2 + TrustTunnel" "hyt $SELF_VERSION"
  note "Клиенты → Hysteria2 → шлюз → TrustTunnel → зарубежный сервер → Интернет"
  section "Порядок установки" \
    "1. Зарубежный сервер TrustTunnel (server). Если он уже работает, переустановка не нужна." \
    "2. Получите ключ: tt key ИМЯ или hyt key ИМЯ, либо штатную ссылку tt://." \
    "3. Внутренний шлюз (gateway): домен, UDP/4433, TLS, клиенты; порт 443 не изменяется." \
    "4. Если Teleport уже установлен, выберите его сертификат вместо нового выпуска." \
    "5. Управление после установки: hyt без параметров."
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
    note "Последнего клиента нельзя удалить; используйте hyt disable"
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
    [[ $(cf EDITION) == hyt ]] || { warn "Конфигурация HYT больше недоступна"; return 1; }
    case $(role) in server|gateway) ;; *) err "Некорректная роль HYT"; return 1 ;; esac
    cls; banner "HYT" "$SELF_VERSION · $(role)"
    if ! hy_installed; then
      note "Установка не завершена или отсутствуют компоненты. Автоматической переустановки нет."
      mi 1 "Продолжить установку"; mi 2 "Обновить скрипт"; mi 3 "Журнал"; mi 0 "Выход"; mpick c
      case $c in
        1) "$BIN" install "$(role)" ;;
        2) if "$BIN" update; then exec "$BIN" menu; fi ;;
        3) "$BIN" logs ;;
        0|q|Q|"") return ;;
        *) warn "Неизвестный пункт" ;;
      esac
      pause; continue
    fi
    if [[ $(role) == gateway ]]; then
      kv "Hysteria2" "$(dot_state sing-box) · $(cf HY_HOST):$(cf HY_PORT)"
      kv "TrustTunnel" "$(dot_state trusttunnel-client)"
      mhead "Клиенты"; mi 1 "Список"; mi 2 "Добавить"; mi 3 "Ссылка / QR"; mi 4 "Удалить"
      mhead "Шлюз"; mi 5 "Состояние"; mi 6 "Сменить сервер TrustTunnel"; mi 7 "Обновить закреплённый IP"
      mi 8 "Обфускация" "$(cf HY_MODE)"; mi 9 "Port hopping" "$(cf HY_HOP off)"
      mi 10 "DNS через туннель"; mi 11 "DNS напрямую"; mi 12 "Маршрутизация и списки"
      mi 13 "Сертификаты" "$(hy_cert_source)"
      mhead "Обслуживание"; mi 14 "Обновить HYT"; mi 15 "Обновить компоненты"; mi 16 "Журнал"; mi 17 "Тест скорости"; mi 18 "Остановить"; mi 19 "Запустить"; mi 20 "Применить"; mi 21 "Диагностика"; mi 22 "Уведомления Telegram"; mi 0 "Выход"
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
        21) "$BIN" doctor ;; 22) "$BIN" notify ;;
        0|q|Q|"") return ;; *) warn "Неизвестный пункт" ;;
      esac
    else
      kv "TrustTunnel" "$(dot_state trusttunnel) · $(srv_domain)"
      mhead "Пользователи"; mi 1 "Список"; mi 2 "Добавить"; mi 3 "Ссылка"; mi 4 "Ключ для шлюза"; mi 5 "Сменить пароль"; mi 6 "Удалить"
      mhead "Сервер"; mi 7 "Состояние"; mi 8 "DNS приложений"; mi 9 "Сертификаты" "$(hy_cert_source)"
      mhead "Обслуживание"; mi 10 "Обновить HYT"; mi 11 "Обновить TrustTunnel"; mi 12 "Журнал"; mi 13 "Тест скорости"; mi 14 "Применить"; mi 15 "Настройки сервера"; mi 16 "Диагностика"; mi 0 "Выход"
      mpick c
      case $c in
        1) "$BIN" users ;;
        2|3|4|5|6) n=; ask n "Имя пользователя" "" "$NAME_RE" "Некорректное имя"
          case $c in 2) "$BIN" add "$n" ;; 3) "$BIN" link "$n" ;; 4) "$BIN" key "$n" ;; 5) yesno "Сменить пароль $n?" n && "$BIN" passwd "$n" ;; 6) yesno "Удалить $n?" n && "$BIN" del "$n" ;; esac ;;
        7) "$BIN" status ;; 8) "$BIN" dns ;; 9) hy_cert_menu ;;
        10) if "$BIN" update; then exec "$BIN" menu; fi ;; 11) "$BIN" components ;; 12) "$BIN" logs ;; 13) "$BIN" speedtest ;; 14) "$BIN" apply ;; 15) "$BIN" settings ;; 16) "$BIN" doctor ;;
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
  section "Диагностика HYT" "$(sys_line)"
  local u
  if [[ $(role) == gateway ]]; then
    for u in sing-box trusttunnel-client hyt-cert.timer tt-watchdog.timer tt-ru.timer; do kv "$u" "$(systemctl is-active "$u" 2>/dev/null || true)"; done
    if "$SB_BIN" check -c "$HY_CONFIG" >/dev/null 2>&1; then ok "sing-box check"; else err "sing-box check"; fi
    if hy_cert_check "$(cf HY_HOST)" "$(cf HY_CERT)" "$(cf HY_KEY)" >/dev/null 2>&1; then ok "TLS-сертификат"; else err "TLS-сертификат"; fi
    for u in hyt_guard tt_guard; do if nft list table inet "$u" >/dev/null 2>&1; then ok "nft: $u"; else err "nft: $u"; fi; done
    kv "Выход через туннель" "$(gw_exit_ip || echo недоступен)"
  else srv_status; fi
  note "Журнал: hyt logs. Не публикуйте ключи и необработанные журналы."
}
