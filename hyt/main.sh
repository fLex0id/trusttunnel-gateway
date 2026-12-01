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
    table="table ip hyt_hop {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    iifname != \"lo\" fib daddr type local udp dport $hop counter redirect to :$port
  }
}"
  fi
  # Всё применяется одной транзакцией; при выключенном port hopping таблицы hyt_hop не остаётся.
  nft -f - <<NFT
table ip hyt_hop
delete table ip hyt_hop
$table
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
  printf '[Timer]\nOnActiveSec=2min\nOnUnitInactiveSec=10min\n[Install]\nWantedBy=timers.target\n' >"$d/hyt-cert.timer"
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
  if [[ -n $(cf HY_HOP) ]]; then
    nft list table ip hyt_hop | grep -F "redirect to :$(cf HY_PORT)" >/dev/null || { err "Port hopping не включился"; return 1; }
  fi
  for i in {1..4}; do
    ip=$(gw_exit_ip) && [[ -n $ip ]] && return 0
    (( HY_TUNNEL_OPTIONAL )) && break
    sleep 2
  done
  if (( HY_TUNNEL_OPTIONAL )); then warn "TrustTunnel сейчас не отвечает; изменение, не касающееся туннеля, применено"; return 0; fi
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
  local key=${TT_KEY:-} address=${TT_HOST:-} user=${TT_USER:-} pass=${TT_PASS:-} proto=${TT_PROTO:-} p=${TT_PORT:-443}
  if [[ -n $key ]]; then
    if printf '%s' "$key" | py ep import -; then return 0; fi
    [[ -t 0 ]] || return 1
    key=
  fi
  while :; do
    if [[ -z $address ]]; then
      [[ -t 0 ]] || { err "Задайте TT_KEY или TT_HOST, TT_USER, TT_PASS"; return 1; }
      note "На зарубежном сервере: hyt key ИМЯ или tt key ИМЯ."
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
    if ! v_port "$p"; then warn "Некорректный порт"; [[ -t 0 ]] || return 1; address=; p=443; continue; fi
    ask user "Логин TrustTunnel" "" '^[^[:space:]]+$' "Логин без пробелов"
    ask_secret pass "Пароль TrustTunnel (не отображается)"
    choose proto "Протокол TrustTunnel" http2 "http2|HTTP/2|TCP" "http3|HTTP/3|UDP"
    if TT_HOST="$address" TT_PORT="$((10#$p))" TT_USER="$user" TT_PASS="$pass" TT_PROTO="$proto" py ep set; then return 0; fi
    [[ -t 0 ]] || return 1
    address=; user=; pass=; proto=; p=443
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
  note "Откройте UDP $r в firewall хостера и заново выдайте клиентам ссылки (hyt show ИМЯ)."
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
  section "3. Сервер TrustTunnel" "Используйте готовый зарубежный сервер, tt или hyt."
  # Конфиг sing-box есть только после успешного запуска. Пока его нет, сохранённый ключ можно заменить.
  if [[ -f $ETC/endpoint.json && -f $HY_CONFIG ]]; then
    [[ -z ${TT_KEY:-}${TT_HOST:-} ]] || die "Для смены сервера используйте hyt endpoint"
  elif [[ -f $ETC/endpoint.json && -z ${TT_KEY:-}${TT_HOST:-} ]] && yesno "Оставить сохранённый сервер TrustTunnel ($(ep_info))?" y; then
    ok "Сервер: $(ep_info)"
  else hy_import || die "Некорректный ключ"; fi
  # Endpoint pinning is mandatory, only the configured TrustTunnel IPv4 addresses are allowed.
  py ep pin || die "Не удалось определить IPv4 сервера"
  section "4. Сертификат Hysteria2" "Можно использовать сертификат Teleport без повторного выпуска."
  while ! hy_cert_select "$host"; do
    [[ -t 0 ]] || die "Не удалось подготовить сертификат"
    yesno "Вернуться к выбору сертификата?" y || die "Установка прервана; повторите hyt install gateway"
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
  systemctl enable --now tt-watchdog.timer hyt-cert.timer || die "Таймеры не запустились"
  # Только первое включение: после «hyt ru disable» повторный install его не отменяет.
  if [[ $(cf RU_DIRECT 0) != 1 && -z $(cf RU_GENERATION) && $existing == 0 && ${RU_ENABLE:-1} == 1 ]]; then
    # В подоболочке: ru_enable завершается через die, а ссылки клиентов нужно показать в любом случае.
    ( ru_enable ) || warn "Списки не активированы: пока весь трафик идёт через TrustTunnel. Повторите: hyt ru enable"
    conf_load
  fi
  ok "Hysteria2 $host:$port/UDP · $mode; 443 не изменялся"
  [[ -z $hop ]] || gw_hop
  local n clients
  clients=$(py hy list) && [[ -n $clients ]] || die "Не удалось получить список клиентов; проверьте hyt list"
  while read -r n; do hy_show "$n" || return 1; done <<<"$clients"
  note "Управление: hyt (меню); hyt status — состояние."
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
     ! fetch "https://github.com/$TT_REPO/releases/download/hyt-v$ver/hyt.sh.sha256" "$tmp/hyt.sh.sha256"; then
    rm -rf "$tmp"; warn "Релиз $ver недоступен или ещё не опубликован; установленный скрипт не изменён"; return 1
  fi
  sum=$(cat "$tmp/hyt.sh.sha256")
  if [[ ! $sum =~ ^([a-f0-9]{64})[[:blank:]]{2}hyt\.sh$ ]]; then rm -rf "$tmp"; return 1; fi
  expected=${BASH_REMATCH[1]}
  sum=$(sha256sum "$tmp/hyt.sh")
  if [[ ${sum%% *} != "$expected" || $(sed -n 's/^SELF_VERSION=//p' "$tmp/hyt.sh") != "$ver" ]] || ! bash -n "$tmp/hyt.sh"; then rm -rf "$tmp"; return 1; fi
  cp -a "$BIN" "$tmp/old" && install -m 755 "$tmp/hyt.sh" "$BIN.new" && mv -f "$BIN.new" "$BIN" || { rm -rf "$tmp"; return 1; }
  if ! hy_installed || { [[ $(role) == gateway ]] && ! systemctl is-active --quiet sing-box; }; then
    rm -rf "$tmp"; SELF_UPDATED=1; ok "Обновлено: $ver · продолжите install или enable"; return 0
  fi
  if HYT_INHERITED_LOCK=1 "$BIN" apply; then
    if [[ $(role) == gateway ]] && systemctl is-active --quiet hyt-cert.timer; then systemctl restart hyt-cert.timer || warn "Проверьте hyt-cert.timer"; fi
    rm -rf "$tmp"; SELF_UPDATED=1; ok "Обновлено: $ver"; return 0
  fi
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
  hyt без параметров — меню (при установленной роли); без терминала — справка.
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
main() {
  local cmd=${1:-} r=${2:-}
  [[ $cmd == version || $cmd == --version ]] && { echo "hyt $SELF_VERSION"; return; }
  [[ $cmd == help || $cmd == --help || $cmd == -h ]] && { hyt_usage; return; }
  # A noninteractive invocation without arguments is informational, never an installer.
  if [[ -z $cmd || $cmd == menu ]] && [[ ! -t 0 || ! -t 1 ]]; then
    hyt_usage; return 0
  fi
  [[ $EUID == 0 ]] || die "Нужны права root"
  conf_load
  if [[ -z $cmd ]]; then
    # Presence of configuration, not service health, selects management.
    if [[ -e $CONF || -L $CONF ]]; then cmd=menu; else cmd=install; fi
  fi
  if [[ $cmd == menu ]]; then
    [[ $(cf EDITION) == hyt ]] || die "Нет конфигурации HYT. Для новой установки: hyt install. Чужие данные не изменены."
    case $(role) in server|gateway) ;; *) die "Некорректная роль в $CONF; проверьте настройки. Автоматическая установка запрещена." ;; esac
    [[ -x $BIN ]] || die "Управляющий файл $BIN отсутствует; используйте проверенный установщик с install."
    # Read-only menu entry: no package manager, Python installation, or global lock.
    # Each selected command obtains its own lock and checks ownership again.
    hy_menu; return
  fi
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
      conf_set EDITION hyt ROLE "$r" || die "Не удалось сохранить роль"
    elif [[ -n $r && $r != "$(role)" ]]; then die "Смена роли не поддерживается"; fi
    if [[ ! ${BASH_SOURCE[0]} -ef $BIN ]]; then install -m 755 "${BASH_SOURCE[0]}" "$BIN.new" && mv -f "$BIN.new" "$BIN" || die "Не удалось установить hyt"; fi
  fi
  py_install || die "Не удалось установить Python-модуль"
  conf_load
  if [[ $(role) == gateway && $cmd != install && $cmd != enable && $cmd != disable && $cmd != status && $cmd != list && $cmd != show && $cmd != qr && $cmd != help && $cmd != cert && $cmd != update && $cmd != logs && $cmd != doctor && $cmd != notify ]]; then
    systemctl is-active --quiet sing-box || die "Шлюз остановлен; сначала hyt enable"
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
    endpoint) need_role gateway; hyt_endpoint ;;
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
    disable) need_role gateway; systemctl disable --now tt-watchdog.timer tt-ru.timer hyt-cert.timer sing-box trusttunnel-client && { nft delete table ip hyt_hop 2>/dev/null || true; } && fw_close "$(cf HY_PORT)/udp" ;;
    enable) need_role gateway; systemctl enable --now trusttunnel-client sing-box && gw_apply && fw_open "$(cf HY_PORT)/udp" && systemctl enable --now tt-watchdog.timer hyt-cert.timer ;;
    help|--help|-h) hyt_usage ;;
    *) hyt_usage; return 1 ;;
  esac
}
