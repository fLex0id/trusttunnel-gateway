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
  # Refuse to install a guard over an existing unrelated listener.
  if [[ $r == server ]]; then
    local protocol users
    hytr_inner_port_fixed "$tt_port" "$port" || return 1
    for protocol in tcp udp; do
      users=$(ss -H -l"${protocol:0:1}"np "sport = :$tt_port") || return 1
      if [[ -n $users ]] && grep -vE 'users:\(\("trusttunnel' <<<"$users" | grep -q .; then
        err "TCP/UDP $tt_port is used by another service; no link firewall changes"
        return 1
      fi
    done
  fi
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
ExecStart=$nftbin -f $HYTR_LINK/guard-active.nft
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
ExecStartPre=+$BIN tune-udp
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
  local active_guard
  active_guard=$(mktemp "$HYTR_LINK/guard.XXXXXX") || return 1
  if [[ $r == server && $(cf LINK_PUBLIC_TT 0) == 1 ]]; then
    grep -vF 'iifname != { "lo", "wg-hytr" }' "$HYTR_LINK/guard.nft" >"$active_guard" || { rm -f "$active_guard"; return 1; }
  else cp "$HYTR_LINK/guard.nft" "$active_guard" || { rm -f "$active_guard"; return 1; }; fi
  "$nftbin" -c -f "$active_guard" && mv -f "$active_guard" "$HYTR_LINK/guard-active.nft" || { rm -f "$active_guard"; return 1; }
  systemctl daemon-reload && systemctl enable --now hytr-link-guard.service && systemctl restart hytr-link-guard.service || return 1
  systemctl enable --now wg-quick@wg-hytr.service || return 1
  if [[ $listener == True ]]; then fw_open "$port/udp" || return 1; fi
  if [[ $r == server ]]; then
    hytr_overlay_firewall "$tt_port" || return 1
    if [[ $(cf LINK_PUBLIC_TT 0) == 1 ]]; then fw_open "$tt_port/tcp" "$tt_port/udp" || return 1
    else fw_close "$tt_port/tcp" "$tt_port/udp" || return 1; fi
  fi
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
  if [[ $(role) == server ]]; then kv "Public native TT" "$(cf LINK_PUBLIC_TT 0)"; fi
  local u
  for u in hytr-link-guard wg-quick@wg-hytr hytr-transport; do kv "$u" "$(dot_state "$u")"; done
  if nft list table inet hytr_link >/dev/null 2>&1; then ok "Link guard"; else err "Link guard missing"; fi
  wg show wg-hytr latest-handshakes || true
  wg show wg-hytr transfer || true
  if [[ $(role) == gateway && -s $HY_CONFIG ]]; then kv "Выход через туннель" "$(gw_exit_ip || echo недоступен)"; fi
}
hytr_public_tt() {
  need_role server
  local current new=
  current=$(cf LINK_PUBLIC_TT 0)
  choose new "Публичный порт TrustTunnel" "$current" "0|Private overlay only|" "1|Private overlay + native public clients|"
  [[ $new == 0 || $new == 1 ]] || return 1
  if [[ $new == 1 ]]; then yesno "Разрешить публичные TCP и UDP подключения TrustTunnel?" n || return 0; fi
  [[ $current != "$new" ]] || return 0
  if conf_set LINK_PUBLIC_TT "$new" && hytr_link_apply; then ok "Public native TT: $new"; return 0; fi
  conf_set LINK_PUBLIC_TT "$current" && hytr_link_apply || warn "Rollback incomplete; use transport repair"
  return 1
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
    public) hytr_public_tt;;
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
      if [[ $(role) == server ]]; then mi 8 "Публичный доступ TrustTunnel" "$(cf LINK_PUBLIC_TT 0)"; fi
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
      8) "$BIN" transport public;;
      *) warn "Неизвестный пункт";;
    esac
    pause
  done
}
hytr_outer_port() { v_port "$1" && (( 10#$1 >= 1024 && 10#$1 != 1080 && 10#$1 != 1987 && 10#$1 != 4433 && 10#$1 != 8008 && 10#$1 != 18080 && 10#$1 != 19080 && 10#$1 != 51820 && 10#$1 != 51821 )); }
hytr_inner_port() { srv_valid_port "$1" && (( 10#$1 != 22 && 10#$1 != 443 && 10#$1 != 51820 && 10#$1 != 51821 && 10#$1 != outer_port )); }
hytr_inner_port_fixed() { local outer_port=$2; hytr_inner_port "$1"; }

# Separate immutable executable; never overwrite the GPG-verified upstream client.
hytr_client_path() {
  if hytr_is_link; then printf '%s\n' "$TTC_DIR/trusttunnel_client-hytr-1.3.0-r1"
  else printf '%s\n' "$TTC_DIR/trusttunnel_client"; fi
}
hytr_client_prepare() {
  local a expected target actual tmp name
  hytr_is_link || return 0
  a=$(arch) || return 1
  case $a in
    x86_64) expected=$HYTR_TTC_HASH_X86_64;;
    aarch64) expected=$HYTR_TTC_HASH_AARCH64;;
    *) return 1;;
  esac
  [[ $expected =~ ^[a-f0-9]{64}$ ]] || { err "Нет проверенной сборки HYTR для $a; официальный SOCKS-клиент не поддерживает bound_if"; return 1; }
  target=$(hytr_client_path) || return 1
  if [[ -f $target && ! -L $target && -x $target ]]; then
    actual=$(sha256sum "$target") || return 1
    [[ ${actual%% *} != "$expected" ]] || return 0
  fi
  name=trusttunnel_client-hytr-1.3.0-r1-$a
  tmp=$(mktemp -d) || return 1
  if ! fetch "https://github.com/$HYTR_RELEASE_REPO/releases/download/hytr-client-v1.3.0-r1/$name" "$tmp/bin"; then
    rm -rf "$tmp"; err "Проверенный компонент HYTR недоступен"; return 1
  fi
  actual=$(sha256sum "$tmp/bin") || { rm -rf "$tmp"; return 1; }
  if [[ ${actual%% *} != "$expected" ]]; then rm -rf "$tmp"; err "SHA256 клиента HYTR не совпадает"; return 1; fi
  install -d -m 755 "$TTC_DIR" || { rm -rf "$tmp"; return 1; }
  if ! install -m 0755 "$tmp/bin" "$target.new" || ! mv -fT "$target.new" "$target"; then
    rm -f "$target.new"; rm -rf "$tmp"; return 1
  fi
  rm -rf "$tmp"
  if command -v restorecon >/dev/null 2>&1; then restorecon "$target" >>"$LOG" 2>&1 || true; fi
  if command -v chcon >/dev/null 2>&1 && [[ $(getenforce 2>/dev/null) == Enforcing ]]; then chcon -t bin_t "$target" >>"$LOG" 2>&1 || true; fi
  "$target" --version >>"$LOG" 2>&1 || { err "Не удалось запустить сборку HYTR на этой ОС"; return 1; }
}

hytr_link_prepare() {
  local action=$1 mode= obfs= ip= outer_port= tt_port= code= r HYTR_LINK_PREPARED=0
  [[ $EUID == 0 ]] || die "Нужны права root"
  hytr_install_start
  [[ ! -e $CONF && ! -e $HYTR_LINK && ! -e /etc/rp && ! -e /usr/local/sbin/rp && ! -e /usr/local/sbin/hytr && ! -e /usr/local/sbin/hyt && ! -e /usr/local/sbin/tt && ! -e /usr/local/sbin/tt-hy2 && ! -e /usr/local/sbin/tt-ovpn && ! -e /etc/sing-box/config.json && ! -e $TT_DIR && ! -e $TTC_DIR ]] || die "Требуется чистый VPS (Teleport допускается)"
  [[ -d /run/systemd/system ]] || die "Требуется systemd"
  exec 8>/run/hytr-link-setup.lock
  flock -n 8 || die "Настройка уже выполняется"
  [[ ! -e $CONF && ! -e $HYTR_LINK ]] || die "Установка уже существует"
  os_detect
  [[ -n $PM ]] || die "Нужен apt или dnf"
  install -d -m 700 "$ETC" && install -d -m 755 "$STATE" && touch "$LOG" && chmod 600 "$LOG" || die "Каталоги"
  section "Подготовка системы" "Проверка базовых зависимостей."
  pkg_install python3 ca-certificates curl util-linux || die "Базовые зависимости"
  if [[ $action == join ]]; then
    section "Сопряжение серверов" "Введите код H2-..., полученный на первом VPS. Это не ключ TrustTunnel."
    IFS= read -r -s -p "Код сопряжения (H2-...): " code || return 1; echo
    printf '%s' "$code" | python3 -c "$(hytr_link_python)" inspect >/dev/null || die "Неверный код"
    outer_port=0
  else
    mode=$action
    hytr_install_intro "$mode" "$(if [[ $mode == reverse-hy2 ]]; then echo "VPS-1 — подготовка транспорта"; else echo "VPS-2 — подготовка транспорта"; fi)"
    HYTR_INTRO_SHOWN=1
    section "Параметры межсерверного транспорта"
    choose obfs "Межсерверная обфускация" none "none|Без обфускации|" "salamander|Salamander|"
    ask ip "Публичный IPv4 этого VPS" "$(public_ip)" '^[0-9.]+$' "IPv4"
    ask outer_port "UDP-порт межсерверного транспорта" 4444 "" "1024-65535, исключая системные и внутренние порты HYTR" hytr_outer_port
    outer_port=$((10#$outer_port))
    ask tt_port "Порт TrustTunnel на VPS-2 (TCP + UDP)" 8443 "" "Свободный порт, кроме 22/80/443/8008/1987/51820/51821 и порта транспорта" hytr_inner_port
    tt_port=$((10#$tt_port))
  fi
  section "Подготовка компонентов транспорта"
  hytr_link_pkgs || die "Компоненты HYTR не установлены"
  hytr_link_preflight "$outer_port" || die "Конфликт портов, сети 10.77.0.0/30 или существующего WG"
  if [[ $action == join ]]; then
    printf '%s' "$code" | python3 -c "$(hytr_link_python)" join || die "Не удалось создать конфигурацию"
    unset code
  else
    python3 -c "$(hytr_link_python)" listen "$mode" "$obfs" "$ip" "$outer_port" "$tt_port" || die "Не удалось создать конфигурацию"
  fi
  r=$(hytr_link_get role) && mode=$(hytr_link_get mode) && tt_port=$(hytr_link_get tt_port) || die "Метаданные"
  if [[ $action == join ]]; then
    hytr_install_intro "$mode" "$(if [[ $r == server ]]; then echo "VPS-2 — второй сервер"; else echo "VPS-1 — второй сервер"; fi)"
    HYTR_INTRO_SHOWN=1
  fi
  if [[ ! ${BASH_SOURCE[0]} -ef $BIN ]]; then install -m 755 "${BASH_SOURCE[0]}" "$BIN.new" && mv -f "$BIN.new" "$BIN" || die "Установка команды"; fi
  conf_set EDITION hytr ROLE "$r" LINK_SCHEMA 2 LINK_MODE "$mode" LINK_TT_PORT "$tt_port" || die "Сохранение параметров"
  section "Запуск межсерверного транспорта"
  hytr_link_apply >>"$LOG" 2>&1 || die "Транспорт не запущен. Для повторной попытки: hytr install"
  HYTR_LINK_PREPARED=1
  hytr_event OK "Службы транспорта запущены"
  ok "Службы транспорта запущены; сквозная связь ещё не подтверждена."
  if [[ $action != join ]]; then hytr_code; note "На втором VPS выберите пункт 4 или выполните bash hytr.sh join"; fi
  exec 8>&-
  if [[ $r == server || $action == join ]]; then
    hytr_original_main install "$r"
  else
    hytr_install_memo pairing
  fi
}
main() {
  local c cmd=${1:-}
  case $cmd in version|--version|help|--help|-h) hytr_original_main "$@"; return;; esac
  conf_load
  if [[ $(cf EDITION) == hytr ]]; then
    if hytr_is_link && [[ $(cf LINK_SCHEMA) != 2 ]]; then die "Старая alpha.1 несовместима с новой схемой; требуется чистая установка обоих VPS."; fi
    if [[ $cmd == perf ]]; then
      [[ $EUID == 0 ]] || die "Нужны права root"
      hytr_perf; return
    fi
    if [[ $cmd == tune-udp ]]; then
      [[ $EUID == 0 ]] || die "Нужны права root"
      hytr_is_link || die "Настройка UDP-буферов предназначена для межсерверного Hysteria2"
      if [[ $(cf HYTR_UDP_TUNE 1) == 0 ]]; then note "Автоматическая настройка UDP отключена"; return 0; fi
      hytr_udp_buffers; return
    fi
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
      hytr_initial_menu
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
