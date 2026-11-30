# shellcheck shell=bash
# Separate edition entry point. Shared service paths are deliberately exclusive.
RULES_DIR=$STATE/rulesets
EXC_D=$ETC/ru-direct.list
EXC_P=$ETC/ru-proxy.list
RE_DOH_URL='^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~%/-]*)?$'
RE_IPV4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
HY_CONFIG=/etc/sing-box/config.json
FW_LEDGER=$ETC/hyt-firewall
HY_MARK=0x54544832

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
        ufw allow "$p" comment "hyt-${p//\//-}" >>"$LOG" 2>&1 || return 1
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
          done < <(LC_ALL=C ufw status numbered | awk -v tag="hyt-${p//\//-}" '$0 ~ ("# " tag "$") {x=$0; sub(/^\[[[:space:]]*/,"",x);sub(/\].*/,"",x);print x}' | sort -rn)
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
hy_guard() {
  local dns uid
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
  nft -f - <<NFT
table inet hyt_guard
delete table inet hyt_guard
table inet hyt_guard {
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
Description=TrustTunnel client (hyt)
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
Description=Hysteria2 ingress and TrustTunnel routing (hyt)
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
  printf '[Unit]\nDescription=hyt watchdog\n[Service]\nType=oneshot\nExecStart=%s watchdog\n' "$BIN" >"$d/tt-watchdog.service"
  printf '[Timer]\nOnActiveSec=1min\nOnUnitInactiveSec=1min\n[Install]\nWantedBy=timers.target\n' >"$d/tt-watchdog.timer"
  printf '[Service]\nType=oneshot\nExecStart=%s ru update\n' "$BIN" >"$d/tt-ru.service"
  printf '[Timer]\nOnCalendar=weekly\nRandomizedDelaySec=1h\nPersistent=true\n[Install]\nWantedBy=timers.target\n' >"$d/tt-ru.timer"
  printf '[Service]\nType=oneshot\nExecStart=%s renew\n' "$BIN" >"$d/hyt-cert.service"
  printf '[Timer]\nOnCalendar=hourly\nRandomizedDelaySec=10min\nPersistent=true\n[Install]\nWantedBy=timers.target\n' >"$d/hyt-cert.timer"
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
hyt-cert.service|/etc/systemd/system/hyt-cert.service|644|root:root|daemon
hyt-cert.timer|/etc/systemd/system/hyt-cert.timer|644|root:root|daemon
trusttunnel_client.toml|$TTC_DIR/trusttunnel_client.toml|640|root:ttclient|restart:trusttunnel-client
config.json|$HY_CONFIG|640|root:sing-box|restart:sing-box
EOF
}
gw_health() {
  local i ip=""
  unit_up trusttunnel-client 10 && unit_up sing-box 8 || return 1
  ss -H -lunp "sport = :$(cf HY_PORT)" | grep -Fq 'sing-box' || return 1
  nft list table inet tt_guard >/dev/null && nft list table inet hyt_guard >/dev/null || return 1
  for i in {1..4}; do ip=$(gw_exit_ip) && [[ -n $ip ]] && break; sleep 2; done
  [[ -n $ip ]] || { err "Нет выхода через TrustTunnel"; return 1; }
}
gw_reconcile() {
  gw_guard && hy_guard && gw_health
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
  local key=${TT_KEY:-}
  if [[ -z $key ]]; then
    note "Вставьте строку ttgw: из команды hyt key ИМЯ на зарубежном сервере."
    ask_secret key "Ключ подключения TrustTunnel"
  fi
  printf '%s' "$key" | py ep import -
}
hy_show() {
  local uri
  uri=$(py hy uri "$1") || return 1
  printf '%s\n' "$uri"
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
gw_install() {
  local host port mode names cert key cmode=external v
  host=$(cf HY_HOST); port=$(cf HY_PORT 4433); mode=$(cf HY_MODE)
  host=${HY_HOST:-$host}; port=${HY_PORT:-$port}; mode=${HY_MODE:-$mode}
  ask host "Домен Hysteria2-шлюза" "" "" "Требуется FQDN" v_domain
  host=$(norm_domain "$host")
  ask port "UDP-порт (443 зарезервирован)" 4433 "" "Допустимый порт кроме 443" hy_valid_port
  hy_valid_port "$port" || die "Порт 443 запрещён"
  port=$((10#$port))
  choose mode "Обфускация" salamander "salamander|Salamander|" "none|Без обфускации|"
  [[ $mode == salamander || $mode == none ]] || die "Неверный режим"
  if [[ -n $(cf HY_PORT) && $(cf HY_PORT) != "$port" ]]; then die "Изменение порта существующей установки не поддерживается"; fi
  if [[ -n $(ss -H -lun "sport = :$port") ]] && [[ $(cf HY_PORT) != "$port" ]]; then die "UDP/$port занят"; fi
  names=${HY_CLIENTS:-}
  ask names "Клиенты через пробел" phone "" "Латиница, цифры, . _ -" v_users
  hy_pkgs || die "Не удалось установить зависимости"
  if [[ -f $ETC/endpoint.json ]]; then
    [[ -z ${TT_KEY:-} ]] || die "Для смены сервера используйте hyt endpoint"
  else hy_import || die "Некорректный ключ"; fi
  # Endpoint pinning is mandatory, only the configured TrustTunnel IPv4 addresses are allowed.
  py ep pin || die "Не удалось определить IPv4 сервера"
  cert=${HY_CERT:-$(cf HY_CERT "/etc/letsencrypt/live/$host/fullchain.pem")}
  key=${HY_KEY:-$(cf HY_KEY "/etc/letsencrypt/live/$host/privkey.pem")}
  cmode=$(cf HY_CERT_MODE external)
  [[ $cert == /* && $key == /* ]] || die "Укажите абсолютные пути сертификата и ключа"
  if [[ ! -r $cert || ! -r $key ]]; then
    [[ -z ${HY_CERT:-} && -z ${HY_KEY:-} ]] || die "Не найден указанный сертификат/ключ"
    [[ -z $(ss -H -ltn 'sport = :80') ]] || die "TCP/80 занят — укажите HY_CERT и HY_KEY существующего сертификата"
    certbot_install || die "Не удалось установить certbot"
    fw_open 80/tcp || die "Не удалось открыть ACME TCP/80"
    "$(certbot_bin)" certonly --standalone --non-interactive --agree-tos --register-unsafely-without-email --cert-name "$host" -d "$host" || die "ACME не выдал сертификат; проверьте DNS и TCP/80"
    cmode=certbot
  fi
  hy_cert_check "$host" "$cert" "$key" || die "TLS-сертификат не прошёл проверку"
  getent group sing-box >/dev/null || groupadd -r sing-box || die "groupadd sing-box"
  id sing-box >/dev/null 2>&1 || useradd -r -g sing-box -d /var/lib/sing-box -s /sbin/nologin -M sing-box || die "useradd sing-box"
  getent group ttclient >/dev/null || groupadd -r ttclient || die "groupadd ttclient"
  id ttclient >/dev/null 2>&1 || useradd -r -g ttclient -d /nonexistent -s /sbin/nologin -M ttclient || die "useradd ttclient"
  if [[ ! -x $SB_BIN ]]; then sb_install "$SB_PINNED" || die "sing-box не установлен"; fi
  [[ $(id -gn sing-box) == sing-box && $(id -gn ttclient) == ttclient ]] || die "Неверные группы сервисных пользователей"
  if [[ ! -x $TTC_DIR/trusttunnel_client ]]; then bin_install client "$TTC_PINNED" || die "TrustTunnel client не установлен"; fi
  DOH=${DOH:-quad9}; DOH_URL=${DOH_URL:-}; RU_DNS=${RU_DNS:-yandex-doh}; RU_DNS_CUSTOM=${RU_DNS_CUSTOM:-}
  conf_set ROLE gateway HY_HOST "$host" HY_PORT "$port" HY_MODE "$mode" HY_CERT "$cert" HY_KEY "$key" HY_CERT_MODE "$cmode" PIN_MODE pin DOH "$DOH" DOH_URL "$DOH_URL" RU_DNS "$RU_DNS" RU_DNS_CUSTOM "$RU_DNS_CUSTOM" RU_DIRECT "$(cf RU_DIRECT 0)" RU_GUARD 1 RU_GEOIP 0 RU_SUFFIX 1 UDP_MODE tunnel LOG_LEVEL warn || die "Не удалось сохранить настройки"
  # shellcheck disable=SC2086
  py hy init $names || die "Не удалось создать клиентов"
  systemctl is-active --quiet sing-box || { if [[ -f $HY_CONFIG ]]; then systemctl start trusttunnel-client sing-box || die "Не удалось возобновить службы"; fi; }
  gw_apply || die "Шлюз не запустился; журнал $LOG"
  fw_open "$port/udp" || { systemctl stop sing-box; die "Не удалось открыть UDP/$port"; }
  systemctl enable --now tt-watchdog.timer hyt-cert.timer || die "Таймеры не запустились"
  if [[ $(cf RU_DIRECT 0) != 1 && ${RU_ENABLE:-1} == 1 ]]; then
    ru_enable || die "Списки не активированы; шлюз остаётся в режиме всё через TrustTunnel"
  fi
  ok "Hysteria2 $host:$port/UDP · $mode; 443 не изменялся"
  local n
  while read -r n; do hy_show "$n"; done < <(py hy list)
}
gw_renew() {
  if [[ $(cf HY_CERT_MODE) == certbot ]]; then
    "$(certbot_bin)" renew --cert-name "$(cf HY_HOST)" --quiet || return 1
  fi
  gw_apply
}
gw_status() {
  kv "Вход" "$(cf HY_HOST):$(cf HY_PORT)/UDP · $(cf HY_MODE)"
  kv "TrustTunnel" "$(ep_info)"
  systemctl is-active sing-box trusttunnel-client tt-watchdog.timer hyt-cert.timer || true
  ss -lunp "sport = :$(cf HY_PORT)"
  ru_status
  kv "Выход через туннель" "$(gw_exit_ip || echo недоступен)"
}
role_apply() { case $(role) in server) srv_apply ;; gateway) gw_apply ;; *) return 1 ;; esac; }
self_update() {
  local tmp ver current=$SELF_VERSION sum expected
  SELF_UPDATED=0
  tmp=$(mktemp -d) || return 1
  if ! fetch "https://raw.githubusercontent.com/$TT_REPO/main/hyt/VERSION" "$tmp/version"; then rm -rf "$tmp"; return 1; fi
  ver=$(cat "$tmp/version")
  if [[ ! $ver =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then rm -rf "$tmp"; return 1; fi
  if [[ $ver == "$current" ]]; then rm -rf "$tmp"; ok "Актуальная версия $ver"; return 0; fi
  [[ $(printf '%s\n' "$current" "$ver" | sort -V | tail -1) == "$ver" ]] || { rm -rf "$tmp"; return 1; }
  if ! fetch "https://github.com/$TT_REPO/releases/download/hyt-v$ver/hyt.sh" "$tmp/hyt.sh" ||
     ! fetch "https://github.com/$TT_REPO/releases/download/hyt-v$ver/hyt.sh.sha256" "$tmp/hyt.sh.sha256"; then rm -rf "$tmp"; return 1; fi
  sum=$(cat "$tmp/hyt.sh.sha256")
  if [[ ! $sum =~ ^([a-f0-9]{64})[[:blank:]]{2}hyt\.sh$ ]]; then rm -rf "$tmp"; return 1; fi
  expected=${BASH_REMATCH[1]}
  sum=$(sha256sum "$tmp/hyt.sh")
  if [[ ${sum%% *} != "$expected" || $(sed -n 's/^SELF_VERSION=//p' "$tmp/hyt.sh") != "$ver" ]] || ! bash -n "$tmp/hyt.sh"; then rm -rf "$tmp"; return 1; fi
  cp -a "$BIN" "$tmp/old" && install -m 755 "$tmp/hyt.sh" "$BIN.new" && mv -f "$BIN.new" "$BIN" || { rm -rf "$tmp"; return 1; }
  if HYT_INHERITED_LOCK=1 "$BIN" apply; then rm -rf "$tmp"; SELF_UPDATED=1; ok "Обновлено: $ver"; return 0; fi
  if install -m 755 "$tmp/old" "$BIN.new" && mv -f "$BIN.new" "$BIN" && py_install && conf_load && role_apply; then
    rm -rf "$tmp"; warn "Обновление не применилось, откат подтверждён"
  else warn "Откат не подтверждён; резервная копия $tmp"; fi
  return 1
}
hyt_endpoint() {
  local bk
  bk=$(mktemp -d) || return 1
  snapshot_files "$bk" "$ETC" endpoint.json endpoint.ip || return 1
  if hy_import && py ep pin && gw_apply; then rm -rf "$bk"; return 0; fi
  endpoint_rollback "$bk"
}
hyt_usage() {
  cat <<EOF
hyt $SELF_VERSION · Hysteria2 + TrustTunnel
  install [server|gateway]   установка на свободном VPS
  status | apply | update | components | version
  server: add NAME | del NAME | users | key NAME | link NAME
  gateway: add NAME | del NAME | list | show NAME | qr NAME
           obfs salamander|none | endpoint | repin | ru status|update|enable|disable
           ru add-direct DOMAIN | add-proxy DOMAIN | del DOMAIN | exceptions
           udp auto|tunnel|block | disable | enable | renew
EOF
}
need_role() { [[ $(role) == "$1" ]] || die "Команда для роли $1"; }
main() {
  local cmd=${1:-install} r=${2:-}
  [[ $cmd == version || $cmd == --version ]] && { echo "hyt $SELF_VERSION"; return; }
  [[ $cmd == help || $cmd == --help || $cmd == -h ]] && { hyt_usage; return; }
  [[ $EUID == 0 ]] || die "Нужны права root"
  # Shared paths are intentional. Never adopt or overwrite existing tt/mods implicitly.
  if [[ $cmd == guard || $cmd == guard-sb ]]; then :
  else
  if [[ $cmd == apply && ${HYT_INHERITED_LOCK:-0} == 1 && /proc/self/fd/9 -ef /run/hyt.lock ]]; then
    flock -n 9 || return 1
  else
    exec 9>/run/hyt.lock
    if [[ $cmd == watchdog ]]; then flock -n 9 || return 0; else flock -w 120 9 || die "hyt занят"; fi
  fi
  fi
  conf_load
  if [[ $(cf EDITION) != hyt ]]; then
    [[ ! -e $CONF && ! -e /usr/local/sbin/tt && ! -e /usr/local/sbin/tt-hy2 && ! -e /usr/local/sbin/tt-ovpn &&
       ! -e /etc/tt-hy2 && ! -e /etc/sing-box/config.json && ! -e /etc/systemd/system/trusttunnel.service &&
       ! -e /etc/systemd/system/trusttunnel-client.service && ! -e $TT_DIR && ! -e $TTC_DIR ]] ||
       die "Обнаружена прежняя установка tt/другой шлюз. hyt предназначен для отдельного чистого VPS; существующая установка не изменена."
    [[ $cmd == install ]] || { hyt_usage; return 1; }
  fi
  case $cmd in
    guard) [[ $(role) == gateway && $(cf EDITION) == hyt ]] && gw_guard; return ;;
    guard-sb) [[ $(role) == gateway && $(cf EDITION) == hyt ]] && hy_guard; return ;;
  esac
  os_detect
  install -d -m 700 "$ETC" && install -d -m 755 "$STATE" && touch "$LOG" && chmod 600 "$LOG" || die "Не удалось подготовить каталоги"
  if [[ $cmd == install ]]; then
    [[ -d /run/systemd/system ]] || die "Требуется systemd"
    [[ -n $PM ]] || die "Требуется Debian/Ubuntu или Rocky Linux"
    pkg_install python3 ca-certificates || die "Не удалось установить базовые зависимости"
    command -v curl >/dev/null || pkg_install curl || die "Не удалось установить curl"
    if [[ -z $(role) ]]; then
      choose r "Роль VPS" server "server|TrustTunnel сервер за рубежом|" "gateway|Hysteria2 шлюз|"
      [[ $r == server || $r == gateway ]] || die "Неверная роль"
      conf_set EDITION hyt ROLE "$r" || die "Не удалось сохранить роль"
    elif [[ -n $r && $r != "$(role)" ]]; then die "Смена роли не поддерживается"; fi
    if [[ ! ${BASH_SOURCE[0]} -ef $BIN ]]; then install -m 755 "${BASH_SOURCE[0]}" "$BIN.new" && mv -f "$BIN.new" "$BIN" || die "Не удалось установить hyt"; fi
  fi
  py_install || die "Не удалось установить Python-модуль"
  conf_load
  if [[ $(role) == gateway && $cmd != install && $cmd != enable && $cmd != disable && $cmd != status && $cmd != list && $cmd != show && $cmd != qr && $cmd != help ]]; then
    systemctl is-active --quiet sing-box || die "Шлюз остановлен; сначала hyt enable"
  fi
  case $cmd in
    install) if [[ $(role) == server ]]; then srv_install; else gw_install; fi ;;
    status) if [[ $(role) == server ]]; then srv_status; else gw_status; fi ;;
    apply) role_apply ;;
    update) self_update ;;
    components) if [[ $(role) == server ]]; then srv_update; else gw_update_client && gw_update_singbox; fi ;;
    users) need_role server; users_table ;;
    key) need_role server; creds exists "$r" || die "Нет пользователя"; gw_key "$r" ;;
    link) need_role server; show_user "$r" ;;
    add) if [[ $(role) == server ]]; then u_add "$r"; else need_role gateway; hy_user_change add "$r"; fi ;;
    del|remove|revoke) if [[ $(role) == server ]]; then [[ $(creds count) -gt 1 ]] || die "Нельзя удалить последнего пользователя"; u_del "$r"; else need_role gateway; hy_user_change del "$r"; fi ;;
    list) need_role gateway; py hy list ;;
    show) need_role gateway; py hy uri "$r" ;;
    qr) need_role gateway; py hy uri "$r" | qrencode -t ANSIUTF8 -l M -m 2 ;;
    obfs) need_role gateway; [[ $r == salamander || $r == none ]] || die "obfs salamander|none"; gw_set HY_MODE "$r" ;;
    endpoint) need_role gateway; hyt_endpoint ;;
    repin) need_role gateway; gw_repin ;;
    udp) need_role gateway; gw_udp "${r:-auto}" ;;
    ru) need_role gateway
      case ${r:-status} in
        status) ru_status ;; update) ru_update ;; enable) ru_enable ;; disable) ru_disable ;;
        add-direct) ru_exc_add direct "${3:-}" ;; add-proxy) ru_exc_add proxy "${3:-}" ;;
        del) ru_exc_del "${3:-}" ;; exceptions) ru_exc_list ;; *) die "Неизвестная команда ru" ;;
      esac ;;
    watchdog) need_role gateway; watchdog ;;
    renew) need_role gateway; gw_renew ;;
    disable) need_role gateway; systemctl disable --now tt-watchdog.timer tt-ru.timer hyt-cert.timer sing-box trusttunnel-client && fw_close "$(cf HY_PORT)/udp" ;;
    enable) need_role gateway; systemctl enable --now trusttunnel-client sing-box && gw_apply && fw_open "$(cf HY_PORT)/udp" && systemctl enable --now tt-watchdog.timer hyt-cert.timer ;;
    help|--help|-h) hyt_usage ;;
    *) hyt_usage; return 1 ;;
  esac
}
