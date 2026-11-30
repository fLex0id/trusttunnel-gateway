# shellcheck shell=bash
# ── Роль «шлюз»: WireGuard → TPROXY → sing-box → клиент TrustTunnel ─────────

RULES_DIR=$STATE/rulesets
EXC_D=$ETC/ru-direct.list
EXC_P=$ETC/ru-proxy.list
TPROXY_MARK=1
TPROXY_TABLE=100
RE_DOH_URL='^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~%/-]*)?$'
RE_IPV4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'

onoff() { [[ ${1:-0} == 1 ]] && echo "да" || echo "нет"; }
ep_host() { py ep host 2>/dev/null || echo "?"; }
ep_info() { py ep info 2>/dev/null || echo "?"; }

# ── DNS ──────────────────────────────────────────────────────────────────────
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

# ── сборка конфигурации ──────────────────────────────────────────────────────
gw_units() { # каталог
  local d=$1
  cat >"$d/trusttunnel-client.service" <<EOF
[Unit]
Description=TrustTunnel (клиент шлюза, SOCKS5 127.0.0.1:$SOCKS_PORT)
After=network-online.target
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
Description=sing-box (шлюз TrustTunnel)
After=network-online.target trusttunnel-client.service firewalld.service
Wants=network-online.target trusttunnel-client.service

[Service]
User=sing-box
Group=sing-box
StateDirectory=sing-box
WorkingDirectory=/var/lib/sing-box
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
ExecStartPre=+$BIN rules up
ExecStartPre=$SB_BIN check -c /etc/sing-box/config.json
ExecStart=$SB_BIN -D /var/lib/sing-box -c /etc/sing-box/config.json run
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true

[Install]
WantedBy=multi-user.target
EOF
  printf '[Unit]\nAfter=network-online.target firewalld.service\nWants=network-online.target\n' >"$d/wg-dropin.conf"
  printf '[Unit]\nDescription=TrustTunnel: сторож туннеля\n[Service]\nType=oneshot\nExecStart=%s watchdog\n' "$BIN" >"$d/tt-watchdog.service"
  printf '[Unit]\nDescription=TrustTunnel: проверка туннеля раз в минуту\n[Timer]\nOnBootSec=2min\nOnUnitActiveSec=1min\n[Install]\nWantedBy=timers.target\n' >"$d/tt-watchdog.timer"
  printf '[Unit]\nDescription=TrustTunnel: обновление списков РФ\nAfter=sing-box.service\n[Service]\nType=oneshot\nNice=10\nExecStart=%s ru update\n' "$BIN" >"$d/tt-ru.service"
  printf '[Unit]\nDescription=TrustTunnel: еженедельное обновление списков РФ\n[Timer]\nOnCalendar=weekly\nRandomizedDelaySec=12h\nPersistent=true\n[Install]\nWantedBy=timers.target\n' >"$d/tt-ru.timer"
  {
    echo "net.ipv4.ip_forward = 0"
    echo "net.ipv6.conf.all.forwarding = 0"
    echo "net.ipv6.conf.default.forwarding = 0"
    echo "net.core.rmem_max = 7500000"
    echo "net.core.wmem_max = 7500000"
    if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || modprobe tcp_bbr 2>/dev/null; then
      echo "net.core.default_qdisc = fq"; echo "net.ipv4.tcp_congestion_control = bbr"
    fi
  } >"$d/99-tt.conf"
}
gw_stage() { # каталог → манифест (порядок важен: клиент → sing-box → WireGuard)
  local s=$1
  py render client "$s" && TT_SB_VERSION="$(sb_version)" py render singbox "$s" && py render wg "$s" || return 1
  "$SB_BIN" check -c "$s/config.json" >>"$LOG" 2>&1 || { err "sing-box отверг новую конфигурацию (журнал: $LOG)"; return 1; }
  gw_units "$s"
  cat <<EOF
99-tt.conf|/etc/sysctl.d/99-tt.conf|644|root:root|sysctl
trusttunnel-client.service|/etc/systemd/system/trusttunnel-client.service|644|root:root|daemon
sing-box.service|/etc/systemd/system/sing-box.service|644|root:root|daemon
wg-dropin.conf|/etc/systemd/system/wg-quick@$WG_IF.service.d/10-tt.conf|644|root:root|daemon
tt-watchdog.service|/etc/systemd/system/tt-watchdog.service|644|root:root|daemon
tt-watchdog.timer|/etc/systemd/system/tt-watchdog.timer|644|root:root|daemon
tt-ru.service|/etc/systemd/system/tt-ru.service|644|root:root|daemon
tt-ru.timer|/etc/systemd/system/tt-ru.timer|644|root:root|daemon
trusttunnel_client.toml|$TTC_DIR/trusttunnel_client.toml|640|root:ttclient|restart:trusttunnel-client
config.json|/etc/sing-box/config.json|640|root:sing-box|restart:sing-box
wg0.conf|/etc/wireguard/$WG_IF.conf|600|root:root|wg
EOF
}
wg_sync() { # пиры и ключи — без разрыва; смена адреса подсети — перезапуск интерфейса
  local base
  base=$(wg_config_base) || return 1
  systemctl enable "wg-quick@$WG_IF" >>"$LOG" 2>&1 || return 1
  if ip link show "$WG_IF" >/dev/null 2>&1 && ip -4 addr show "$WG_IF" | grep -Fq " $base.1/24"; then
    wg syncconf "$WG_IF" <(wg-quick strip "$WG_IF") >>"$LOG" 2>&1 && gw_rules up
  else
    systemctl restart "wg-quick@$WG_IF" >>"$LOG" 2>&1
  fi
}
gw_exit_ip() { curl -q -fsS --noproxy '' -m 15 -x "socks5h://127.0.0.1:$TEST_PORT" https://api.ipify.org 2>/dev/null; }
gw_health() {
  local i ip=''
  unit_up trusttunnel-client 10 || { err "Клиент TrustTunnel не запустился"; journalctl -u trusttunnel-client -n 15 --no-pager >>"$LOG" 2>&1; return 1; }
  unit_up sing-box 8 || { err "sing-box не запустился"; journalctl -u sing-box -n 15 --no-pager >>"$LOG" 2>&1; return 1; }
  for i in 1 2 3 4 5 6; do ip=$(gw_exit_ip) && [[ -n $ip ]] && break; sleep 2; done
  [[ -n $ip ]] || { err "Через туннель нет выхода в интернет (адрес, логин, пароль сервера?)"; journalctl -u trusttunnel-client -n 15 --no-pager >>"$LOG" 2>&1; return 1; }
  GW_EXIT_IP=$ip
  ip link show "$WG_IF" >/dev/null 2>&1 || { err "WireGuard не поднялся"; return 1; }
  [[ $(sysctl -n net.ipv4.ip_forward) == 0 ]] || { err "IPv4 forwarding должен быть выключен"; return 1; }
  nft list table ip tt_tproxy >/dev/null 2>&1 && nft list table ip6 tt_block6 >/dev/null 2>&1 && nft list table inet tt_guard >/dev/null 2>&1 ||
    { err "Не найдены защитные таблицы nftables"; return 1; }
}
gw_reconcile() {
  sysctl -q -p /etc/sysctl.d/99-tt.conf >>"$LOG" 2>&1 && gw_rules up && gw_guard && gw_health
}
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

# ── правила перехвата (PostUp/PostDown интерфейса wg0) ───────────────────────
wg_config_base() {
  local base
  base=$(sed -n 's/^Address = \([0-9.]*\)\.1\/24$/\1/p' "${WG_CONF_PATH:-/etc/wireguard/$WG_IF.conf}") || return 1
  v_base "$base" || return 1
  printf '%s\n' "$base"
}
gw_rules() {
  local base port existing
  case ${1:-} in
    down)
      # PostDown runs after removal of wg0. If the interface is still present, keep the protection.
      if ip link show "$WG_IF" >/dev/null 2>&1; then warn "WireGuard ещё активен — защитные правила оставлены"; return 1; fi
      while ip rule del fwmark "$TPROXY_MARK" lookup "$TPROXY_TABLE" priority 100 2>/dev/null; do :; done
      ip route flush table "$TPROXY_TABLE" 2>/dev/null || true
      # Keep input protection while sing-box is still listening, even with WG down.
      return 0 ;;
    up) ;;
    *) return 1 ;;
  esac
  # Read the deployed files, not the pending tt.conf (including during rollback).
  base=$(wg_config_base) || return 1
  port=$(python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); print(next(i["listen_port"] for i in c["inbounds"] if i.get("tag")=="tproxy-in"))' "${SB_CONF_PATH:-/etc/sing-box/config.json}") || return 1
  v_port "$port" || return 1
  # Both tables are replaced in a single nft transaction, preserving the old ones on error.
  nft -f - <<NFT || return 1
table ip tt_tproxy
delete table ip tt_tproxy
table ip6 tt_block6
delete table ip6 tt_block6
table ip tt_tproxy {
  chain prerouting {
    type filter hook prerouting priority mangle; policy accept;
    iifname != "$WG_IF" return
    tcp dport 53 meta mark set $TPROXY_MARK tproxy to :$port accept
    udp dport 53 meta mark set $TPROXY_MARK tproxy to :$port accept
    ip daddr $base.0/24 return
    fib daddr type local return
    fib daddr type broadcast return
    fib daddr type multicast return
    tcp dport != 0 meta mark set $TPROXY_MARK tproxy to :$port accept
    udp dport != 0 meta mark set $TPROXY_MARK tproxy to :$port accept
  }
  chain input {
    type filter hook input priority filter; policy accept;
    iifname != "$WG_IF" tcp dport $port drop
    iifname != "$WG_IF" udp dport $port drop
    iifname != "$WG_IF" return
    meta mark $TPROXY_MARK accept
    ip protocol icmp accept
    counter drop
  }
  chain forward {
    type filter hook forward priority filter; policy accept;
    iifname "$WG_IF" counter drop
    oifname "$WG_IF" counter drop
  }
}
table ip6 tt_block6 {
  chain input { type filter hook input priority filter; policy accept; iifname "$WG_IF" counter drop; }
  chain forward { type filter hook forward priority filter; policy accept; iifname "$WG_IF" counter drop; oifname "$WG_IF" counter drop; }
}
NFT
  ip route replace local 0.0.0.0/0 dev lo table "$TPROXY_TABLE" || return 1
  existing=$(ip rule show fwmark "$TPROXY_MARK" lookup "$TPROXY_TABLE") || return 1
  if ! grep -Eq '^100:' <<<"$existing"; then
    ip rule add fwmark "$TPROXY_MARK" lookup "$TPROXY_TABLE" priority 100 || return 1
  fi
}

# Защита от утечки: при недоступном сервере клиент TrustTunnel в режиме SOCKS выпускает
# соединения напрямую (killswitch на SOCKS не действует — проверено). Поэтому процессу клиента
# (пользователь ttclient) разрешены только адреса сервера; остальное отклоняется сразу.
# Ставится перед каждым запуском клиента (ExecStartPre), поэтому переживает перезагрузку и смену сервера.
gw_guard() {
  local data kind addr port endpoints='' dns='' a=''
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
    a+="meta skuid ttclient ip daddr . tcp dport { $endpoints } accept"$'\n'
    a+="meta skuid ttclient ip daddr . udp dport { $endpoints } accept"$'\n'
  else
    warn "tt guard: нет разрешённых адресов сервера"
  fi
  if [[ -n $dns ]]; then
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

# ── клиенты WireGuard ────────────────────────────────────────────────────────
client_names() { local f; for f in "$ETC"/peers/*.peer; do [[ -f $f ]] && basename "$f" .peer; done; }
valid_client() { [[ ${1:-} =~ ^[A-Za-z0-9_-]{1,32}$ ]]; }
cl_add() { # имя [тихо]
  local n=${1:-} ip priv pub psk ep
  if [[ -z $n ]]; then ask n "Имя клиента" "" '^[A-Za-z0-9_-]{1,32}$' "Латиница, цифры, _ и - (до 32 символов)"; fi
  valid_client "$n" || die "Имя: латиница, цифры, _ и - (до 32 символов)"
  [[ -f $ETC/peers/$n.peer ]] && die "Клиент $n уже есть"
  ip=$(py next-ip) || return 1
  priv=$(wg genkey); pub=$(wg pubkey <<<"$priv"); psk=$(wg genpsk)
  ep=$(cf ENDPOINT); [[ $ep == *:* && $ep != \[* ]] && ep="[$ep]"
  install -d -m 700 "$ETC/peers" "$ETC/clients"
  (umask 077
   printf 'Address=%s\nPublicKey=%s\nPresharedKey=%s\n' "$ip" "$pub" "$psk" >"$ETC/peers/$n.peer"
   printf '[Interface]\nPrivateKey = %s\nAddress = %s/32\nDNS = %s\n\n[Peer]\nPublicKey = %s\nPresharedKey = %s\nEndpoint = %s:%s\nAllowedIPs = 0.0.0.0/0, ::/0\nPersistentKeepalive = 25\n' \
     "$priv" "$ip" "$(cf CLIENT_DNS '1.1.1.1, 1.0.0.1')" "$(cat "$ETC/wg.pub")" "$psk" "$ep" "$(cf WG_PORT)" >"$ETC/clients/$n.conf")
  if [[ ${2:-} != quiet ]]; then
    gw_apply >>"$LOG" 2>&1 || { rm -f "$ETC/peers/$n.peer" "$ETC/clients/$n.conf"; die "Не удалось добавить клиента (журнал: $LOG)"; }
  fi
  ok "Клиент $n добавлен: $ip"
  [[ ${2:-} == quiet ]] || cl_show "$n"
}
cl_show() {
  local n=$1 f=$ETC/clients/$1.conf
  valid_client "$n" || die "Некорректное имя клиента"
  [[ -f $f ]] || die "Клиента «$n» нет"
  card "WireGuard · $n"
  KV_W=8 kv "Адрес" "$(awk -F' *= *' '/^Address/{print $2}' "$f")"
  KV_W=8 kv "Шлюз" "$(cf ENDPOINT):$(cf WG_PORT)"
  KV_W=8 kv "Файл" "$f"
  card_end
  echo; sed "s/^/    $c_dim/; s/\$/$c_0/" "$f"
  if command -v qrencode >/dev/null 2>&1; then echo; qrencode -t ansiutf8 -m 2 <"$f" | sed 's/^/  /'
    note "Приложение WireGuard: «+» → «Сканировать QR-код» или импорт файла."
  fi
}
cl_remove() {
  local n=${1:-}
  if [[ -z $n ]]; then
    local -a cs; mapfile -t cs < <(client_names)
    pick_from n "Кого удалить" "${cs[@]}" || return 1
    yesno "Удалить $n? Устройство больше не подключится" n || return 0
  fi
  valid_client "$n" || die "Некорректное имя клиента"
  [[ -f $ETC/peers/$n.peer ]] || die "Клиента «$n» нет"
  mv -f "$ETC/peers/$n.peer" "$STATE/$n.peer.removed" || return 1
  if gw_apply >>"$LOG" 2>&1; then rm -f "$ETC/clients/$n.conf" "$STATE/$n.peer.removed"; ok "Клиент $n удалён"
  else mv -f "$STATE/$n.peer.removed" "$ETC/peers/$n.peer"; die "Не удалось удалить клиента (журнал: $LOG)"; fi
}
cl_list() { echo; C_OK="$c_ok" C_DIM="$c_dim" C_0="$c_0" WG_DUMP="$(wg show "$WG_IF" dump 2>/dev/null | tail -n +2)" py clients; }

# ── российские сайты напрямую ────────────────────────────────────────────────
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
ru_toggle() {
  local k=$1 v default=1
  [[ $k == RU_GEOIP ]] && default=0
  v=$([[ $(cf "$k" "$default") == 1 ]] && echo 0 || echo 1)
  [[ $k == RU_GUARD && $v == 0 ]] && warn "Защитный набор выключается по явному запросу"
  if [[ $(cf RU_DIRECT 0) != 1 ]]; then
    conf_set "$k" "$v" || return 1
  elif [[ $v == 1 && $k != RU_SUFFIX ]]; then
    ru_download "$k" "$v" || die "Нужный список не скачался или не применился"
  else
    gw_set "$k" "$v" || die "Не удалось применить"
  fi
  ok "Готово"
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

# ── сторож туннеля и Telegram ────────────────────────────────────────────────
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

# ── сервер TrustTunnel, UDP, обновления ─────────────────────────────────────
v_tt_addr() { local h=${1#https://}; h=${h%%/*}; [[ $h =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?$ ]]; }
ep_collect() { # ключ ttgw:… / файл / вручную → endpoint.json; описание → EP_INFO
  local src def='' a
  if [[ -f $ETC/endpoint.json && -z ${TT_KEY:-}${TT_HOST:-} && ${EP_FORCE:-0} != 1 ]]; then
    EP_INFO=$(ep_info)
    yesno "Оставить сервер $EP_INFO?" y && { ok "Сервер: $EP_INFO"; return 0; }
  fi
  while :; do
    src=${TT_KEY:-}
    if [[ -z $src && -z ${TT_HOST:-} ]]; then
      note "Ключ подключения — строка ttgw:…, её показывает сервер (tt → Ключ для шлюза)."
      note "Можно указать путь к файлу экспорта или оставить пустым и ввести адрес, логин и пароль."
      for def in /root/gw.toml ""; do [[ -z $def || -f $def ]] && break; done
      ask src "Ключ подключения" "$def" "" ""
    fi
    if [[ -n $src ]]; then
      EP_INFO=$(py ep import "$src" 2>&1) && { ok "Сервер: $EP_INFO"; return 0; }
      warn "${EP_INFO#Ошибка: }"; TT_KEY=; continue
    fi
    ask TT_HOST "Адрес сервера" "" "" "Домен или IPv4, можно с портом: www.example.com:443" v_tt_addr
    a=${TT_HOST#https://}; a=${a%%/*}
    if [[ $a == *:* ]]; then TT_PORT=${a##*:}; a=${a%:*}; fi
    TT_HOST=$a
    ask TT_USER "Логин" "" '^[^[:space:]]+$' "Логин без пробелов"
    ask_secret TT_PASS "Пароль (не отображается)"
    EP_INFO=$(TT_HOST=$TT_HOST TT_PORT=${TT_PORT:-443} TT_USER=$TT_USER TT_PASS=$TT_PASS TT_PROTO=${TT_PROTO:-http2} py ep set 2>&1) \
      && { ok "Сервер: $EP_INFO"; return 0; }
    warn "${EP_INFO#Ошибка: }"; TT_HOST=; TT_USER=; TT_PASS=
  done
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
gw_endpoint() { # [ключ|файл]
  local bk; bk=$(mktemp -d) || return 1
  snapshot_files "$bk" "$ETC" endpoint.json endpoint.ip || { rm -rf "${bk:?}"; return 1; }
  if [[ -n ${1:-} ]]; then
    EP_INFO=$(py ep import "$1" 2>&1) || { warn "${EP_INFO#Ошибка: }"; endpoint_rollback "$bk"; return 1; }
  else
    section "Сервер TrustTunnel" "Сейчас: $(ep_info)"
    if ! (TT_KEY=; TT_HOST=; EP_FORCE=1 ep_collect); then endpoint_rollback "$bk"; return 1; fi
    EP_INFO=$(ep_info)
  fi
  if [[ $(cf PIN_MODE pin) == pin ]]; then
    py ep pin >>"$LOG" 2>&1 || { warn "IP нового сервера не определён"; endpoint_rollback "$bk"; return 1; }
  else
    rm -f "$ETC/endpoint.ip" || { endpoint_rollback "$bk"; return 1; }
  fi
  if run "Подключение к $EP_INFO" gw_apply; then rm -rf "${bk:?}"; ok "Сервер сменён · выход в интернет: $(gw_exit_ip)"; return 0; fi
  endpoint_rollback "$bk"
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
# shellcheck disable=SC2120  # необязательный аргумент — версия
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
# shellcheck disable=SC2120  # необязательный аргумент — версия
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

# ── состояние ────────────────────────────────────────────────────────────────
gw_state() {
  local s bad=()
  for s in "wg-quick@$WG_IF" trusttunnel-client sing-box; do systemctl is-active --quiet "$s" || bad+=("${s%@*}"); done
  if (( ${#bad[@]} == 0 )); then printf '%s●%s работает' "$c_ok" "$c_0"; else printf '%s●%s остановлено: %s' "$c_err" "$c_0" "${bad[*]}"; fi
}
gw_checks() {
  local ip
  chk() { if eval "$2"; then ok "$1"; else err "$1"; fi; }
  chk "WireGuard принимает подключения · $(cf ENDPOINT):$(cf WG_PORT)/udp" 'systemctl is-active --quiet "wg-quick@$WG_IF"'
  chk "Клиент TrustTunnel на связи с сервером" 'systemctl is-active --quiet trusttunnel-client'
  chk "sing-box распределяет трафик" 'systemctl is-active --quiet sing-box'
  chk "Перехват трафика и DNS (nftables) на месте" 'nft list table ip tt_tproxy >/dev/null 2>&1'
  chk "Клиенту TrustTunnel разрешён только адрес сервера (нет утечки при сбое)" 'nft list table inet tt_guard >/dev/null 2>&1'
  ip=$(gw_exit_ip)
  chk "Выход в интернет через туннель: ${ip:-нет ответа}" '[[ -n $ip ]]'
  if [[ $(cf UDP_MODE tunnel) == block ]]; then note "  UDP наружу не выпускается (режим block): браузеры идут по TCP"
  elif py udp-test >/dev/null 2>&1; then ok "UDP проходит через туннель"
  else warn "UDP через туннель не подтверждён (tt → Режим UDP → Проверить)"; fi
  if [[ $(cf RU_DIRECT 0) == 1 ]]; then note "RU-direct включён (фактические маршруты проверяются с клиента)"; fi
  if systemctl is-active --quiet tt-watchdog.timer; then ok "Сторож туннеля включён$([[ -f $ETC/telegram.conf ]] && echo ' · уведомления в Telegram')"; fi
}
gw_status() {
  section "Шлюз $(cf ENDPOINT)"; KV_W=20
  kv "WireGuard" "$(dot_state "wg-quick@$WG_IF") · $(cf ENDPOINT):$(cf WG_PORT)/udp"
  kv "Клиент TrustTunnel" "$(dot_state trusttunnel-client) · $(bin_version "$TTC_DIR")"
  kv "sing-box" "$(dot_state sing-box) · $(sb_version)"
  kv "Сервер" "$(ep_info)"
  kv "DNS: зарубежные" "$(doh_name "$(cf DOH)" "$(cf DOH_URL)") · через туннель"
  kv "DNS: российские" "$(ru_dns_name "$(cf RU_DNS yandex)" "$(cf RU_DNS_CUSTOM)") · напрямую$([[ $(cf RU_DIRECT 0) == 1 ]] || echo ' (режим выключен)')"
  section "Проверки"; gw_checks
  ru_status
  section "Клиенты"; cl_list
}

# ── удаление ─────────────────────────────────────────────────────────────────
gw_uninstall() {
  local b
  section "Удаление шлюза" "Будут остановлены и удалены WireGuard-сервер, sing-box, клиент TrustTunnel и настройки tt." \
    "Копия настроек и конфигов клиентов останется в /root."
  yesno "Удалить шлюз с этого VPS?" n || return 0
  b=/root/tt-backup-$(date +%Y%m%d-%H%M%S); install -d -m 700 "$b"; cp -a "$ETC" "$b/etc-tt" 2>/dev/null
  systemctl disable --now tt-watchdog.timer tt-ru.timer sing-box trusttunnel-client "wg-quick@$WG_IF" >>"$LOG" 2>&1 || true
  gw_rules down; nft delete table ip tt_tproxy 2>/dev/null; nft delete table ip6 tt_block6 2>/dev/null; nft delete table inet tt_guard 2>/dev/null
  rm -f /etc/systemd/system/{trusttunnel-client,sing-box,tt-watchdog,tt-ru}.service /etc/systemd/system/{tt-watchdog,tt-ru}.timer \
        "/etc/systemd/system/wg-quick@$WG_IF.service.d/10-tt.conf" /etc/sysctl.d/99-tt.conf "/etc/wireguard/$WG_IF.conf" "$SB_BIN"
  systemctl daemon-reload
  fw_close "$(cf WG_PORT)/udp"
  [[ $(fw_kind) == firewalld ]] && { firewall-cmd --permanent --zone=trusted --remove-interface="$WG_IF" >>"$LOG" 2>&1; firewall-cmd --reload >>"$LOG" 2>&1; }
  rm -rf "${TTC_DIR:?}" /etc/sing-box /var/lib/sing-box "${ETC:?}" "${STATE:?}" "${LIB:?}"
  ok "Шлюз удалён. Копия настроек: $b"
  rm -f "$BIN"
}

# ── установка ────────────────────────────────────────────────────────────────
v_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
v_tp_port() { v_port "$1" && (( 10#$1 != 10#${WG_PORT:-0} && 10#$1 != TEST_PORT && 10#$1 != SOCKS_PORT )); }
v_base() { local IFS=. x; local -a o; read -ra o <<<"$1"; (( ${#o[@]} == 3 )) || return 1; for x in "${o[@]}"; do [[ $x =~ ^[0-9]{1,3}$ ]] && (( 10#$x <= 255 )) || return 1; done; }
v_clients() { local n seen=" "; for n in $1; do [[ $n =~ ^[A-Za-z0-9_-]{1,32}$ && $seen != *" $n "* ]] || return 1; seen+="$n "; done; [[ $seen != " " ]]; }

gw_questions() {
  local b
  section "Шлюз" "Адрес, по которому устройства подключаются по WireGuard."
  ENDPOINT=${ENDPOINT:-}; ask ENDPOINT "Адрес шлюза" "$(public_ip)" '^[A-Za-z0-9._:-]+$' "IP-адрес или домен без пробелов"
  WG_PORT=${WG_PORT:-}; ask WG_PORT "Порт WireGuard (UDP)" "$(shuf -i 49152-65535 -n 1)" '^[0-9]{1,5}$' "Число от 1 до 65535" v_port
  WG_PORT=$((10#$WG_PORT))

  section "Сервер TrustTunnel" "Через него идёт всё, кроме российских сайтов."
  install -d -m 700 "$ETC"
  ep_collect

  dns_explain_tunnel
  if [[ -n ${DOH:-} ]]; then ok "DNS: $(doh_name "$DOH" "${DOH_URL:-}")"; else DOH=; DOH_URL=; pick_doh; fi

  section "Российские сайты напрямую" \
    "Банки, Госуслуги, маркетплейсы, операторы связи, Яндекс, VK — с этого сервера, без туннеля:" \
    "быстрее и без проверок «вы за рубежом». Заблокированные в РФ — всегда через туннель." \
    "Списки обновляются раз в неделю."
  if [[ -z ${RU_ENABLE:-} ]]; then if yesno "Включить?" y; then RU_ENABLE=1; else RU_ENABLE=0; fi; fi
  RU_DNS=${RU_DNS:-}; RU_DNS_CUSTOM=${RU_DNS_CUSTOM:-}
  if [[ $RU_ENABLE == 1 ]]; then
    dns_explain_ru
    if [[ -n $RU_DNS ]]; then ok "DNS: $(ru_dns_name "$RU_DNS" "$RU_DNS_CUSTOM")"; else pick_ru_dns; fi
  fi

  section "Клиенты" "Имена устройств через пробел — каждому свой конфиг и QR-код. Потом: tt add ИМЯ."
  CLIENTS=${CLIENTS:-}; ask CLIENTS "Клиенты" "phone" '^[A-Za-z0-9_ -]+$' "Латиница, цифры, _ и - (до 32 символов), без повторов" v_clients

  tg_setup

  WG_BASE=${WG_BASE:-10.11.42}; CLIENT_DNS=${CLIENT_DNS:-1.1.1.1, 1.0.0.1}; TPROXY_PORT=${TPROXY_PORT:-14205}
  RU_SUFFIX=${RU_SUFFIX:-1}; RU_GEOIP=${RU_GEOIP:-$(cf RU_GEOIP 0)}; RU_DNS=${RU_DNS:-yandex}
  PIN_MODE=${PIN_MODE:-pin}; is_ipaddr "$(ep_host)" && PIN_MODE=name
  echo
  if yesno "Дополнительные параметры (подсеть, порты, правила для РФ)?" n; then
    section "Подсеть WireGuard" "Первые три числа; шлюз получит .1, устройства — .2, .3 и далее."
    b=$WG_BASE; WG_BASE=; ask WG_BASE "Подсеть" "$b" '^[0-9]{1,3}(\.[0-9]{1,3}){2}$' "Формат: 10.11.42" v_base
    section "DNS в конфигах устройств" "Формальность: шлюз всё равно перехватывает запросы и решает сам."
    b=$CLIENT_DNS; CLIENT_DNS=; ask CLIENT_DNS "DNS" "$b" '^[0-9a-fA-F:.]+(, ?[0-9a-fA-F:.]+)*$' "IP-адреса через запятую"
    section "Внутренний порт sing-box"
    b=$TPROXY_PORT; TPROXY_PORT=; ask TPROXY_PORT "Порт" "$b" '^[0-9]{1,5}$' "Порт 1–65535, не занятый WireGuard, $SOCKS_PORT и $TEST_PORT" v_tp_port
    TPROXY_PORT=$((10#$TPROXY_PORT))
    if [[ $PIN_MODE == pin ]]; then
      section "Адрес сервера TrustTunnel" "Закрепить IP — шлюз не обращается к DNS за адресом сервера (незаметнее)." "При смене IP сервера: tt repin."
      b=$PIN_MODE; PIN_MODE=; choose PIN_MODE "" "$b" "pin|Закрепить IP|рекомендуется" "name|Спрашивать DNS|через DNS хостера шлюза"
    fi
    if [[ $RU_ENABLE == 1 ]]; then
      section "Правила для российских сайтов"
      if yesno "Считать российскими все домены .ru, .su и .рф?" y; then RU_SUFFIX=1; else RU_SUFFIX=0; fi
      if yesno "Пускать напрямую российские IP, только если домен неизвестен?" n; then RU_GEOIP=1; else RU_GEOIP=0; fi
    fi
  fi
  if ip -4 route show 2>/dev/null | grep -v " dev $WG_IF " | grep -q "^${WG_BASE//./\\.}\."; then
    warn "Подсеть ${WG_BASE}.0/24 уже используется на этом сервере"
    yesno "Продолжить с ней?" n || die "Отменено. Запустите снова и выберите другую подсеть в дополнительных параметрах"
  fi
  if [[ -n $(ss -H -lun "sport = :$WG_PORT" 2>/dev/null) ]] && ! wg show "$WG_IF" listen-port 2>/dev/null | grep -qx "$WG_PORT"; then
    warn "Порт $WG_PORT/udp уже занят"; yesno "Продолжить?" n || die "Отменено — ничего не изменено"
  fi

  card "Проверьте настройки"
  kv "Шлюз" "$ENDPOINT:$WG_PORT/udp · подсеть ${WG_BASE}.0/24"
  kv "Сервер" "$EP_INFO"
  kv "Клиенты" "$CLIENTS"
  if [[ $RU_ENABLE == 1 ]]; then
    kv "Маршруты" "российские сайты — напрямую, остальное — через туннель"
    kv "DNS: зарубежные" "$(doh_name "$DOH" "$DOH_URL") · через туннель"
    kv "DNS: российские" "$(ru_dns_name "$RU_DNS" "$RU_DNS_CUSTOM") · напрямую"
  else
    kv "Маршруты" "весь трафик — через туннель"
    kv "DNS" "$(doh_name "$DOH" "$DOH_URL") · через туннель"
  fi
  kv "Уведомления" "$([[ -f $ETC/telegram.conf ]] && echo "Telegram" || echo "нет")"
  card_end
  echo
  yesno "Начать установку?" y || die "Отменено — ничего не изменено"
}
is_ipaddr() { [[ $1 =~ ^[0-9.]+$ || $1 == *:* ]]; }
gw_pkgs() {
  case $PM in
    dnf) pkg_install epel-release || true
         command -v crb >/dev/null 2>&1 && crb enable || true
         pkg_install wireguard-tools nftables iproute python3 tar gnupg2 curl; pkg_install qrencode || true ;;
    apt) pkg_install wireguard-tools nftables iproute2 python3 tar gnupg curl ca-certificates; pkg_install qrencode || true ;;
  esac
  local m; for m in wg wg-quick nft python3 gpg curl; do command -v "$m" >/dev/null 2>&1 || { echo "нет $m"; return 1; }; done
}
gw_firewall() {
  case $(fw_kind) in
    firewalld) firewall-cmd --permanent --add-port="$WG_PORT/udp" >>"$LOG" 2>&1
               firewall-cmd --permanent --zone=trusted --add-interface="$WG_IF" >>"$LOG" 2>&1
               firewall-cmd --reload >>"$LOG" 2>&1; ok "Файрвол (firewalld): открыт $WG_PORT/udp" ;;
    ufw) ufw allow "$WG_PORT/udp" >>"$LOG" 2>&1; ufw allow in on "$WG_IF" >>"$LOG" 2>&1; ok "Файрвол (ufw): открыт $WG_PORT/udp" ;;
    none) note "Файрвол не включён — защиту от утечек обеспечивают собственные правила nftables шлюза" ;;
  esac
}
gw_install() {
  steps 7
  step "Проверка системы"
  ok "$(sys_line)"
  arch >/dev/null || die "Процессор $(uname -m) не поддерживается: нужен x86_64 или aarch64"
  if [[ -f /etc/tproxy-gw/gw.env || -f /etc/tt-gw/gw.env ]]; then
    warn "На сервере есть другой шлюз (deploy-tproxy.sh или tt-gateway v2) — у них общие wg0 и sing-box"
    yesno "Всё равно продолжить?" n || die "Отменено — ничего не изменено"
  fi
  if [[ -f /etc/wireguard/$WG_IF.conf && $(cf ROLE) != gateway ]]; then
    warn "Интерфейс $WG_IF уже настроен другой программой"
    yesno "Сохранить его копию в /root и установить шлюз вместо него?" n || die "Отменено — ничего не изменено"
    systemctl disable --now "wg-quick@$WG_IF" >>"$LOG" 2>&1 || true
    mv -f "/etc/wireguard/$WG_IF.conf" "/root/$WG_IF.conf.before-tt-$(date +%Y%m%d-%H%M%S)"
  fi
  gw_questions
  conf_set ROLE gateway ENDPOINT "$ENDPOINT" WG_PORT "$WG_PORT" WG_BASE "$WG_BASE" CLIENT_DNS "$CLIENT_DNS" \
    TPROXY_PORT "$TPROXY_PORT" DOH "$DOH" DOH_URL "$DOH_URL" PIN_MODE "$PIN_MODE" UDP_MODE "$(cf UDP_MODE tunnel)" \
    LOG_LEVEL warn RU_DIRECT 0 RU_DNS "$RU_DNS" RU_DNS_CUSTOM "$RU_DNS_CUSTOM" RU_SUFFIX "$RU_SUFFIX" \
    RU_GEOIP "$RU_GEOIP" RU_GUARD 1
  [[ $RU_ENABLE == 1 ]] && UI_STEPS=8

  step "Подготовка системы"
  ensure_swap
  run "Установка пакетов (WireGuard, nftables, python3)" gw_pkgs || die "Пакеты не установились"
  modprobe wireguard 2>/dev/null || die "В ядре нет модуля WireGuard"
  getent group sing-box >/dev/null || groupadd -r sing-box
  id sing-box >/dev/null 2>&1 || useradd -r -g sing-box -d /var/lib/sing-box -s /sbin/nologin -M sing-box
  getent group ttclient >/dev/null || groupadd -r ttclient
  id ttclient >/dev/null 2>&1 || useradd -r -g ttclient -d /nonexistent -s /sbin/nologin -M ttclient
  ok "Системные пользователи sing-box и ttclient"

  step "Программы"
  local v
  if [[ -x $SB_BIN ]]; then ok "sing-box $(sb_version) уже установлен"
  else
    v=${SINGBOX_VERSION:-$(gh_latest SagerNet/sing-box)}; [[ -n $v ]] || { v=$SB_PINNED; warn "GitHub не ответил — ставлю проверенный sing-box $v"; }
    run "Загрузка sing-box ${v}" sb_install "$v" || die "Не удалось установить sing-box"
  fi
  if [[ -x $TTC_DIR/trusttunnel_client && -z ${TTC_VERSION:-} ]]; then ok "Клиент TrustTunnel $(bin_version "$TTC_DIR") уже установлен"
  else
    v=${TTC_VERSION:-$(gh_latest TrustTunnel/TrustTunnelClient)}; [[ -n $v ]] || { v=$TTC_PINNED; warn "GitHub не ответил — ставлю проверенный клиент $v"; }
    run "Загрузка клиента TrustTunnel ${v} и проверка подписи" bin_install client "v${v#v}" || die "Не удалось установить клиент TrustTunnel"
    conf_set TTC_VERSION "v${v#v}"
  fi

  step "Подключение к серверу TrustTunnel"
  if [[ $PIN_MODE == pin ]]; then
    v=$(py ep pin 2>&1) || die "Не удалось узнать IP сервера: ${v#Ошибка: }"
    ok "IP сервера закреплён: $v"
  fi
  if [[ ! -f $ETC/wg.key ]]; then (umask 077; wg genkey >"$ETC/wg.key"); fi
  wg pubkey <"$ETC/wg.key" >"$ETC/wg.pub"
  local n; for n in $CLIENTS; do [[ -f $ETC/peers/$n.peer ]] || cl_add "$n" quiet; done
  run "Запуск туннеля, sing-box и WireGuard" gw_apply || die "Шлюз не запустился. Журнал: $LOG"
  ok "Туннель работает · выход в интернет: $(gw_exit_ip)"
  if [[ $(cf UDP_MODE tunnel) == tunnel ]]; then
    if udp_works; then ok "UDP проходит через туннель"
    else gw_set UDP_MODE block >>"$LOG" 2>&1; warn "UDP через туннель не проходит — режим block: браузеры идут по TCP (проверка: tt udp auto)"; fi
  fi

  step "Защита и сторож"
  gw_firewall
  systemctl enable --now tt-watchdog.timer >>"$LOG" 2>&1 && ok "Сторож проверяет туннель раз в минуту$([[ -f $ETC/telegram.conf ]] && echo ' · уведомления в Telegram')"
  ok "Если туннель упадёт, интернет у устройств пропадёт, а не пойдёт напрямую"

  if [[ $RU_ENABLE == 1 ]]; then
    step "Российские сайты напрямую"
    (ru_enable) || warn "Режим не включён (шлюз работает, всё идёт через туннель). Позже: tt ru enable"
    conf_load
  fi

  step "Проверка"
  gw_checks

  printf '\n  %s✓ Шлюз готов%s\n' "$c_ok$c_b" "$c_0"
  card "Шлюз"
  kv "Устройства" "WireGuard → $ENDPOINT:$WG_PORT/udp"
  kv "Сервер" "$(ep_info)"
  kv "Маршруты" "$([[ $(cf RU_DIRECT 0) == 1 ]] && echo 'российские сайты — напрямую, остальное — через туннель' || echo 'весь трафик — через туннель')"
  kv "Управление" "tt"
  kv "Журнал" "$LOG"
  card_end
  note "Если у хостера есть свой файрвол — откройте в нём $WG_PORT/udp."
  for n in $CLIENTS; do cl_show "$n"; done
  echo
}

# ── меню ─────────────────────────────────────────────────────────────────────
gw_ru_menu() {
  local c
  while :; do
    cls; banner "TrustTunnel" "шлюз · российские сайты напрямую"
    note "Сайты РФ (банки, Госуслуги, маркетплейсы, операторы) идут с этого сервера напрямую,"
    note "всё остальное — через TrustTunnel. Заблокированные в РФ — всегда через туннель."
    MI_W=38
    mhead "Режим"
    if [[ $(cf RU_DIRECT 0) == 1 ]]; then mi 1 "Выключить" "сейчас включён"; else mi 1 "Включить" "сейчас выключен"; fi
    mi 2 "Состояние и списки"
    mi 3 "Обновить списки сейчас" "обычно — сами раз в неделю"
    mhead "Правила"
    mi 4 "Домены .ru .su .рф — напрямую" "$(onoff "$(cf RU_SUFFIX 1)")"
    mi 5 "IP-адреса России — напрямую" "$(onoff "$(cf RU_GEOIP 1)")"
    mi 6 "Заблокированные в РФ — через туннель" "$(onoff "$(cf RU_GUARD 1)")"
    mhead "Исключения"
    mi 7 "Домен — всегда напрямую"; mi 8 "Домен — всегда через туннель"; mi 9 "Убрать домен из исключений"; mi 10 "Показать исключения"
    mi 0 "Назад"
    mpick c
    case $c in
      1) if [[ $(cf RU_DIRECT 0) == 1 ]]; then (ru_disable); else (ru_enable); fi ;;
      2) ru_status ;; 3) (ru_update) ;;
      4) (ru_toggle RU_SUFFIX) ;; 5) (ru_toggle RU_GEOIP) ;; 6) (ru_toggle RU_GUARD) ;;
      7) (ru_exc_add direct) ;; 8) (ru_exc_add proxy) ;; 9) (ru_exc_del) ;; 10) ru_exc_list ;;
      0|q|Q|"") return 0 ;;
      *) warn "Введите число от 0 до 10"; sleep 1; continue ;;
    esac
    conf_load; pause
  done
}
gw_dns_menu() {
  local c
  while :; do
    cls; banner "TrustTunnel" "шлюз · DNS"
    note "У шлюза два DNS: для сайтов через туннель и для российских сайтов."
    note "DNS на устройствах значения не имеет — шлюз перехватывает запросы и решает сам."
    echo; MI_W=32
    mi 1 "Зарубежные и заблокированные" "$(doh_name "$(cf DOH)" "$(cf DOH_URL)") · через туннель"
    mi 2 "Российские сайты" "$(ru_dns_name "$(cf RU_DNS yandex)" "$(cf RU_DNS_CUSTOM)") · напрямую$([[ $(cf RU_DIRECT 0) == 1 ]] || echo ' (режим выключен)')"
    mi 0 "Назад"
    mpick c
    case $c in
      1) (dns_explain_tunnel; note "Сейчас: $(doh_name "$(cf DOH)" "$(cf DOH_URL)")"; DOH=$(cf DOH); DOH_URL=$(cf DOH_URL); pick_doh
          [[ $DOH == "$(cf DOH)" && $DOH_URL == "$(cf DOH_URL)" ]] && { note "Без изменений"; exit 0; }
          run "Применение" gw_set DOH "$DOH" DOH_URL "$DOH_URL" && ok "DNS для зарубежных сайтов: $(doh_name "$DOH" "$DOH_URL")") ;;
      2) (dns_explain_ru; note "Сейчас: $(ru_dns_name "$(cf RU_DNS yandex)" "$(cf RU_DNS_CUSTOM)")"; RU_DNS=$(cf RU_DNS yandex); pick_ru_dns
          run "Применение" gw_set RU_DNS "$RU_DNS" RU_DNS_CUSTOM "$RU_DNS_CUSTOM" && ok "DNS для российских сайтов: $(ru_dns_name "$RU_DNS" "$RU_DNS_CUSTOM")") ;;
      0|"") return 0 ;;
      *) warn "Введите 0, 1 или 2"; sleep 1; continue ;;
    esac
    conf_load; pause
  done
}
gw_udp_menu() {
  local m
  section "UDP через туннель" "tunnel — UDP (звонки, игры, QUIC) идёт через TrustTunnel." \
    "block — UDP наружу не выпускается: браузеры переходят на TCP, DNS работает." "Сейчас: $(cf UDP_MODE tunnel)"
  choose m "" auto "auto|Проверить и выбрать|рекомендуется" "tunnel|tunnel|UDP через туннель" "block|block|UDP наружу не выпускать"
  gw_udp "$m"
}
gw_menu() {
  local c n
  while :; do
    cls; banner "TrustTunnel" "шлюз · $(cf ENDPOINT)"
    printf '  %s  %sсервер %s · клиентов %s · РФ напрямую: %s%s\n' "$(gw_state)" "$c_dim" "$(ep_host)" \
      "$(client_names | wc -l)" "$([[ $(cf RU_DIRECT 0) == 1 ]] && echo вкл || echo выкл)" "$c_0"
    MI_W=28
    mhead "Клиенты WireGuard"
    mi 1 "Список и кто на связи"; mi 2 "Добавить"; mi 3 "Конфиг и QR-код"; mi 4 "Удалить"
    mhead "Маршруты и DNS"
    mi 5 "Российские сайты напрямую" "$([[ $(cf RU_DIRECT 0) == 1 ]] && echo включено || echo выключено) ›"
    mi 6 "DNS" "$(doh_name "$(cf DOH)" "$(cf DOH_URL)") / $(ru_dns_name "$(cf RU_DNS yandex)" "$(cf RU_DNS_CUSTOM)") ›"
    mhead "Сервер TrustTunnel"
    mi 7 "Сменить сервер" "$(ep_host)"; mi 8 "Режим UDP" "$(cf UDP_MODE tunnel)"
    mhead "Шлюз"
    mi 9 "Проверка состояния"; mi 10 "Обслуживание" "обновления, скорость, журнал ›"
    mi 0 "Выход"
    mpick c
    case $c in
      1) cl_list ;;
      2) (cl_add) ;;
      3) { local -a cs; mapfile -t cs < <(client_names); pick_from n "Чей конфиг показать" "${cs[@]}" && (cl_show "$n"); } ;;
      4) (cl_remove) ;;
      5) gw_ru_menu; continue ;;
      6) gw_dns_menu; continue ;;
      7) (gw_endpoint) ;;
      8) (gw_udp_menu) ;;
      9) gw_status ;;
      10) maint_menu; continue ;;
      0|q|Q) echo; exit 0 ;;
      *) warn "Введите число от 0 до 10"; sleep 1; continue ;;
    esac
    conf_load; pause
  done
}
