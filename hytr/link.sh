# HYTR transport integration, experimental; shared HYT paths are exclusive.
HYTR_LINK=/etc/hytr-link
hytr_is_hy2() { [[ $(cf LINK_MODE) == direct-hy2 || $(cf LINK_MODE) == reverse-hy2 ]]; }
hytr_unit() { if hytr_is_hy2; then echo hytr-transport; else echo trusttunnel-client; fi; }
hytr_guard_table() { if hytr_is_hy2; then echo hytr_link; else echo tt_guard; fi; }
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
  getent group hytr-exit >/dev/null || groupadd -r hytr-exit || return 1
  id hytr-exit >/dev/null 2>&1 || useradd -r -M -g hytr-exit -s /sbin/nologin hytr-exit || return 1
  [[ $(id -u hytr-link) != 0 && $(id -u hytr-exit) != 0 && $(id -gn hytr-link) == hytr-link && $(id -gn hytr-exit) == hytr-exit ]] || return 1
  [[ -x /usr/local/bin/hytr-hysteria ]] || hytr_link_binary || return 1
  [[ -x $SB_BIN ]] || sb_install "$SB_PINNED" || return 1
}
hytr_link_preflight() {
  local p=$1
  [[ ! -e /etc/wireguard/wg-hytr.conf && ! -e /etc/systemd/system/hytr-transport.service ]] || return 1
  local busy q
  busy=$(ss -H -lnt 'sport = :19080') && [[ -z $busy ]] || return 1
  for q in 51820 51821 $p; do
    [[ $q != 0 ]] || continue
    busy=$(ss -H -lun "sport = :$q") && [[ -z $busy ]] || return 1
  done
  ip -j -4 route show table main | python3 -c 'import ipaddress as i,json,sys; n=i.ip_network("10.77.0.0/30"); sys.exit(any(r.get("dst") not in (None,"default") and i.ip_network(r["dst"],strict=False).overlaps(n) for r in json.load(sys.stdin)))'
}
hytr_link_apply() {
  local listener role port action nftbin
  listener=$(hytr_link_get listener) && role=$(hytr_link_get role) && port=$(hytr_link_get port) || return 1
  [[ $listener == True || $listener == False ]] || return 1
  [[ $role == "$(role)" ]] || return 1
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
Before=wg-quick@wg-hytr.service hytr-transport.service hytr-exit.service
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
  if [[ $role == server ]]; then
    chown root:hytr-exit "$HYTR_LINK/exit.json" && chmod 640 "$HYTR_LINK/exit.json" || return 1
    "$SB_BIN" check -c "$HYTR_LINK/exit.json" || return 1
    cat >/etc/systemd/system/hytr-exit.service <<EOF
[Unit]
Description=HYTR private egress
Requires=wg-quick@wg-hytr.service hytr-link-guard.service
After=wg-quick@wg-hytr.service hytr-link-guard.service
[Service]
User=hytr-exit
Group=hytr-exit
StateDirectory=hytr-exit
WorkingDirectory=/var/lib/hytr-exit
ExecStart=$SB_BIN -D /var/lib/hytr-exit run -c $HYTR_LINK/exit.json
Restart=always
RestartSec=3
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
EOF
  fi
  systemctl daemon-reload && systemctl enable --now hytr-link-guard.service && systemctl restart hytr-link-guard.service || return 1
  systemctl enable --now wg-quick@wg-hytr.service || return 1
  if [[ $listener == True ]]; then fw_open "$port/udp" || return 1; fi
  if [[ $role == server ]]; then
    # Narrow overlay allowance in addition to the mandatory independent nft guard.
    case $(fw_kind) in
      ufw) ufw allow in on wg-hytr from 10.77.0.1 to 10.77.0.2 port 19080 proto tcp comment hytr-overlay >>"$LOG" 2>&1 || return 1;;
      firewalld)
        local zone rule
        zone=$(firewall-cmd --get-zone-of-interface=wg-hytr 2>/dev/null) || zone=
        [[ -n $zone && $zone != "no zone" ]] || zone=$(firewall-cmd --get-default-zone) || return 1
        rule='rule family="ipv4" source address="10.77.0.1/32" destination address="10.77.0.2/32" port port="19080" protocol="tcp" accept'
        firewall-cmd --permanent --zone="$zone" --query-rich-rule="$rule" >/dev/null 2>&1 || firewall-cmd --permanent --zone="$zone" --add-rich-rule="$rule" >>"$LOG" 2>&1 || return 1
        firewall-cmd --zone="$zone" --query-rich-rule="$rule" >/dev/null 2>&1 || firewall-cmd --zone="$zone" --add-rich-rule="$rule" >>"$LOG" 2>&1 || return 1;;
    esac
    systemctl enable --now hytr-exit.service || return 1
  fi
  systemctl enable --now hytr-transport.service || return 1
  unit_up hytr-transport 10 || return 1
  if [[ $role == server ]]; then unit_up hytr-exit 10 || return 1; fi
  hytr_link_check
}
hytr_code() {
  [[ -s $HYTR_LINK/code && -t 1 ]] || { warn "Код доступен только на узле-слушателе в терминале."; return 1; }
  note "Секретный код для второго VPS (не публикуйте):"
  cat "$HYTR_LINK/code"
}
hytr_link_status() {
  section "HYTR transport" "$(cf LINK_MODE) · $(role) · $(hytr_link_get obfs)"
  systemctl is-active hytr-link-guard wg-quick@wg-hytr hytr-transport || true
  [[ $(role) != server ]] || systemctl is-active hytr-exit || true
  wg show wg-hytr latest-handshakes || true
  wg show wg-hytr transfer || true
  if [[ $(role) == gateway && -s $HY_CONFIG ]]; then kv "Выход через туннель" "$(gw_exit_ip || echo недоступен)"; fi
}
hytr_link_prepare() {
  local action=$1 mode= obfs= ip= port= code= r
  [[ $EUID == 0 ]] || die "Нужны права root"
  [[ ! -e $CONF && ! -e $HYTR_LINK && ! -e /etc/rp && ! -e /usr/local/sbin/rp && ! -e /usr/local/sbin/hyt && ! -e /usr/local/sbin/tt && ! -e /usr/local/sbin/tt-hy2 && ! -e /usr/local/sbin/tt-ovpn && ! -e /etc/sing-box/config.json && ! -e $TT_DIR && ! -e $TTC_DIR ]] || die "Требуется чистый VPS (Teleport допускается)"
  [[ -d /run/systemd/system ]] || die "Требуется systemd"
  exec 8>/run/hytr-link-setup.lock
  flock -n 8 || die "Настройка уже выполняется"
  [[ ! -e $CONF && ! -e $HYTR_LINK ]] || die "Установка уже существует"
  os_detect
  [[ -n $PM ]] || die "Нужен apt или dnf"
  install -d -m 700 "$ETC" && install -d -m 755 "$STATE" && touch "$LOG" && chmod 600 "$LOG" || die "Каталоги"
  pkg_install python3 ca-certificates curl util-linux || die "Базовые зависимости"
  if [[ $action == join ]]; then
    IFS= read -r -s -p "Pairing code: " code || return 1; echo
    printf '%s' "$code" | python3 -c "$(hytr_link_python)" inspect >/dev/null || die "Неверный код"
    port=0
  else
    mode=$action
    choose obfs "Межсерверная обфускация" none "none|Без обфускации|" "salamander|Salamander|"
    ask ip "Публичный IPv4 этого VPS" "$(public_ip)" '^[0-9.]+$' "IPv4"
    ask port "UDP-порт транспорта" 4444 "" "1024-65535, кроме 4433/19080/51820/51821" v_port
    port=$((10#$port))
    (( port >= 1024 && port != 4433 && port != 19080 && port != 51820 && port != 51821 )) || die "Недопустимый порт"
  fi
  hytr_link_pkgs || die "Компоненты HYTR не установлены"
  hytr_link_preflight "$port" || die "Конфликт портов, сети 10.77.0.0/30 или существующего WG"
  if [[ $action == join ]]; then
    printf '%s' "$code" | python3 -c "$(hytr_link_python)" join || die "Не удалось создать конфигурацию"
    unset code
  else
    python3 -c "$(hytr_link_python)" listen "$mode" "$obfs" "$ip" "$port" || die "Не удалось создать конфигурацию"
  fi
  r=$(hytr_link_get role) && mode=$(hytr_link_get mode) || die "Метаданные"
  install -m 755 "${BASH_SOURCE[0]}" "$BIN.new" && mv -f "$BIN.new" "$BIN" || die "Установка команды"
  conf_set EDITION hytr ROLE "$r" LINK_MODE "$mode" LINK_UUID "$(hytr_link_get uuid)" || die "Сохранение параметров"
  if ! hytr_link_apply; then die "Транспорт не запущен. Для повторной попытки: hytr install"; fi
  printf '\nHYTR: link services started. This does not prove end-to-end connectivity.\n'
  if [[ $action != join ]]; then hytr_code; printf 'Second VPS: select 4 (Join by pairing code), or run bash hytr.sh join.\n'; fi
  if [[ $r == gateway ]]; then printf 'After both VPS are ready: hytr install\n'; else printf 'Management: hytr\n'; fi
}
hytr_exit_menu() {
  local c
  while :; do
    cls; printf '\nHYTR %s | exit | %s\n--------------------------------------------------\n' "$SELF_VERSION" "$(cf LINK_MODE)"
    printf '1. Status\n2. Restart link\n3. Pairing code (listener only)\n4. Logs\n5. Stop\n6. Start / recover\n7. Component versions\n0. Exit\n'
    IFS= read -r -p "Select: " c || return 0
    case $c in
      1) "$BIN" status;; 2) "$BIN" restart-link;; 3) "$BIN" code;; 4) "$BIN" logs;;
      5) IFS= read -r -p "Stop egress? [y/N] " c; [[ $c != y && $c != Y ]] || "$BIN" disable;; 6) "$BIN" enable;; 7) "$BIN" components;;
      0|q|Q|"") return 0;; *) warn "Неизвестный пункт";;
    esac
    pause
  done
}
hytr_exit_main() {
  [[ $EUID == 0 ]] || die "Нужны права root"
  case ${1:-menu} in
    menu) [[ -t 0 && -t 1 ]] && hytr_exit_menu || hytr_link_status;;
    status|doctor) hytr_link_status;;
    code) hytr_code;;
    install|enable|apply) hytr_link_pkgs && hytr_link_apply || die "Не удалось применить транспорт";;
    restart-link) systemctl restart hytr-transport hytr-exit;;
    disable) systemctl disable --now hytr-exit hytr-transport;;
    logs) journalctl -u hytr-transport -u hytr-exit -n 40 --no-pager;;
    components) /usr/local/bin/hytr-hysteria version; "$SB_BIN" version; wg --version;;
    *) die "Команды выхода: status, install, enable, disable, restart-link, code, logs, components";;
  esac
}
main() {
  local c cmd=${1:-}
  case $cmd in version|--version|help|--help|-h) hytr_original_main "$@"; return;; esac
  conf_load
  if [[ $(cf EDITION) == hytr ]]; then
    if hytr_is_hy2; then
      if [[ $(role) == server ]]; then hytr_exit_main "$@"; return; fi
      case $cmd in
        code) hytr_code; return;;
        restart-link|repin) systemctl restart hytr-transport; return;;
        endpoint) hytr_code; return;;
        install) hytr_link_pkgs && hytr_link_apply || die "Не удалось запустить транспорт";;
      esac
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
    if [[ -t 0 ]]; then
      printf '\nHYTR %s | EXPERIMENTAL\n--------------------------------------------------\n' "$SELF_VERSION"
      printf '1. Direct TrustTunnel (H2/H3)   - VPS-2 first\n2. Reverse Hysteria2           - VPS-1 first\n3. Direct Hysteria2            - VPS-2 first\n4. Join by pairing code         - second VPS\n0. Exit\n'
      IFS= read -r -p "Select [1]: " c || return 0
      case $c in ""|1) c=direct-tt;; 2) c=reverse-hy2;; 3) c=direct-hy2;; 4) c=join;; 0) c=exit;; esac
      case $c in
        direct-tt) hytr_original_main install "${2:-}";;
        reverse-hy2|direct-hy2|join) hytr_link_prepare "$c";;
        exit) return 0;;
        *) return 1;;
      esac
    else
      hytr_original_main "$@"
    fi
  else hytr_original_main "$@"; fi
}
