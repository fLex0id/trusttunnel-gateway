#!/usr/bin/env bash
# Independent OpenVPN TCP ingress for TrustTunnel Gateway v3.1.x.
set -Eeuo pipefail
OVPN_VERSION=1.0.0
REPO=fLex0id/trusttunnel-gateway
BIN=/usr/local/sbin/tt-ovpn
DIR=/etc/openvpn/tt-ovpn
SB_CONF=/etc/sing-box/config.json
TT_CONF=/etc/tt/tt.conf
IFACE=ttovpn0
SUBNET=10.11.43.0/24
MARK=0x5454
TABLE=10443
PRIO=10443
UNIT=tt-ovpn.service
TIMER=tt-ovpn-rules.timer
GROUP=ttovpn
SERVER_CN=tt-ovpn-server
SELF=${BASH_SOURCE[0]}
die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*"; }
valid_name() { [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,47}$ && $1 != DEFAULT && $1 != "$SERVER_CN" ]]; }
valid_host() { python3 -c 'import re,sys; s=sys.argv[1]; sys.exit(not (len(s)<=253 and re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?",s)))' "$1"; }
valid_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
require_root() { [[ $EUID == 0 ]] || die "Запустите от root"; }
conf_value() {
  python3 -c 'import sys; p,k=sys.argv[1:]; print(next((s.split("=",1)[1].strip().strip("\"") for s in open(p) if s.startswith(k+"=")), ""))' "$1" "$2"
}
tproxy_port() {
  python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); p=[i["listen_port"] for i in c["inbounds"] if i.get("tag")=="tproxy-in" and i.get("type")=="tproxy" and i.get("listen")=="0.0.0.0"]; assert len(p)==1 and isinstance(p[0],int) and 1<=p[0]<=65535; print(p[0])' "$SB_CONF"
}
check_base() {
  [[ -f $TT_CONF && $(conf_value "$TT_CONF" ROLE) == gateway ]] || die "Сначала установите шлюз TrustTunnel Gateway 3.1.x (tt.sh)"
  [[ -x /usr/local/sbin/tt && -f $SB_CONF ]] || die "Нет установленного шлюза"
  systemctl is-active --quiet sing-box && systemctl is-active --quiet trusttunnel-client || die "Сначала запустите основной шлюз (sing-box и trusttunnel-client)"
  [[ $(sysctl -n net.ipv4.ip_forward) == 0 ]] || die "Требуется net.ipv4.ip_forward=0 (выделенный TPROXY-шлюз)"
  tproxy_port >/dev/null || die "Не найден совместимый TPROXY inbound"
  nft list table inet tt_guard >/dev/null || die "Нет защитной таблицы TrustTunnel tt_guard"
}
rules() {
  local port existing routes
  port=$(tproxy_port) || return 1
  [[ $(sysctl -n net.ipv4.ip_forward) == 0 ]] || { echo "IPv4 forwarding must be disabled" >&2; return 1; }
  # Separate policy route, never change the WireGuard mark/table.
  existing=$(ip -4 rule show pref "$PRIO") || return 1
  if [[ -n $existing ]] && ! grep -Eq "^$PRIO:[[:space:]]+from all fwmark $MARK lookup $TABLE$" <<<"$existing"; then
    echo "Policy routing priority $PRIO already occupied" >&2; return 1
  fi
  if ! routes=$(ip -j -4 route show table "$TABLE" 2>/dev/null); then
    # iproute2 6.1 emits "[" for a missing table, newer releases emit "[]".
    case $routes in ''|'['|'[]') routes='[]' ;; *) return 1 ;; esac
  fi
  if ! python3 -c 'import json,sys; r=json.loads(sys.argv[1]); sys.exit(not (not r or len(r)==1 and r[0].get("type")=="local" and r[0].get("dst")=="default" and r[0].get("dev")=="lo" and r[0].get("scope")=="host"))' "$routes"; then
    echo "Routing table $TABLE already occupied: $routes" >&2; return 1
  fi
  ip -4 route replace local 0.0.0.0/0 dev lo table "$TABLE" || return 1
  [[ -n $existing ]] || ip -4 rule add pref "$PRIO" fwmark "$MARK" lookup "$TABLE" || return 1
  # The guard is atomic; the independent forward chain also blocks IPv6.
  nft -f - <<NFT
table ip tt_ovpn
delete table ip tt_ovpn
table inet tt_ovpn_filter
delete table inet tt_ovpn_filter
table ip tt_ovpn {
  chain prerouting {
    type filter hook prerouting priority mangle; policy accept;
    iifname != "$IFACE" return
    ip saddr != $SUBNET counter drop
    tcp dport 53 counter meta mark set $MARK tproxy to :$port accept
    udp dport 53 counter meta mark set $MARK tproxy to :$port accept
    fib daddr type local return
    fib daddr type broadcast return
    fib daddr type multicast return
    ip daddr $SUBNET return
    tcp dport != 0 counter meta mark set $MARK tproxy to :$port accept
    udp dport != 0 counter meta mark set $MARK tproxy to :$port accept
  }
}
table inet tt_ovpn_filter {
  chain input {
    type filter hook input priority filter; policy accept;
    iifname != "$IFACE" return
    meta nfproto ipv6 counter drop
    ip saddr != $SUBNET counter drop
    meta mark $MARK counter accept
    ip daddr 10.11.43.1 ip protocol icmp icmp type echo-request accept
    counter drop
  }
  chain forward {
    type filter hook forward priority filter; policy accept;
    iifname "$IFACE" counter drop
    oifname "$IFACE" counter drop
  }
}
NFT
}
pkg_install() {
  if command -v apt-get >/dev/null; then
    apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openvpn openssl
  elif command -v dnf >/dev/null; then
    dnf -y install openvpn openssl
  else
    die "Поддерживаются apt и dnf; для Rocky Linux может потребоваться EPEL"
  fi
}
check_openvpn() {
  local version
  version=$(openvpn --version | sed -n '1s/^OpenVPN \([0-9.]*\).*/\1/p')
  [[ -n $version && $(printf '%s\n' 2.6.0 "$version" | sort -V | head -1) == 2.6.0 ]] ||
    die "Требуется OpenVPN 2.6 или новее"
}
init_pki() {
  # Only fresh directories. Never overwrite an existing CA or key.
  [[ ! -e $DIR ]] || die "Каталог $DIR уже существует; используйте существующую конфигурацию"
  install -d -m 0750 -o root -g "$GROUP" "$DIR"
  install -d -m 0700 "$DIR/pki" "$DIR/profiles"
  install -d -m 0750 -o root -g "$GROUP" "$DIR/ccd"
  umask 077
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -sha256 -days 3650 -subj /CN=tt-ovpn-CA \
    -addext 'basicConstraints=critical,CA:TRUE,pathlen:0' \
    -addext 'keyUsage=critical,keyCertSign,cRLSign' \
    -keyout "$DIR/pki/ca.key" -out "$DIR/pki/ca.crt"
  issue_cert "$SERVER_CN" server
  openvpn --genkey secret "$DIR/pki/tls-crypt.key"
}
issue_cert() {
  local name=$1 type=$2 ext serial days
  [[ ! -e $DIR/pki/$name.key && ! -e $DIR/pki/$name.crt ]] || die "Имя сертификата уже использовалось: $name"
  ext=$(mktemp "$DIR/pki/ext.XXXXXX")
  days=365
  [[ $type == server ]] && days=825
  printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=%sAuth\n' "$type" >"$ext"
  serial=$(openssl rand -hex 16)
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -subj "/CN=$name" -keyout "$DIR/pki/$name.key" -out "$DIR/pki/$name.csr"
  openssl x509 -req -sha256 -in "$DIR/pki/$name.csr" -CA "$DIR/pki/ca.crt" \
    -CAkey "$DIR/pki/ca.key" -set_serial "0x$serial" -days "$days" \
    -extfile "$ext" -out "$DIR/pki/$name.crt"
  rm -f "$ext" "$DIR/pki/$name.csr"
}
render_server() {
  local port=$1
  cat >"$DIR/server.conf" <<EOF
port $port
proto tcp4-server
dev $IFACE
dev-type tun
topology subnet
server 10.11.43.0 255.255.255.0
server-ipv6 fd43:5454:6f76::/64
push "redirect-gateway def1 ipv6"
push "dhcp-option DNS 10.11.43.1"
block-ipv6
ca $DIR/pki/ca.crt
cert $DIR/pki/$SERVER_CN.crt
key $DIR/pki/$SERVER_CN.key
dh none
tls-crypt $DIR/pki/tls-crypt.key
tls-version-min 1.2
remote-cert-tls client
verify-client-cert require
client-config-dir $DIR/ccd
ccd-exclusive
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305
allow-compression no
disable-dco
keepalive 10 60
persist-key
persist-tun
user $GROUP
group $GROUP
verb 3
EOF
  chmod 600 "$DIR/server.conf"
}
render_profile() {
  local name=$1 host=$2 port=$3 profile
  profile=$(mktemp "$DIR/profiles/.$name.XXXXXX")
  {
    cat <<EOF
client
dev tun
proto tcp4-client
remote $host $port
nobind
persist-key
persist-tun
remote-cert-tls server
verify-x509-name $SERVER_CN name
tls-version-min 1.2
auth-nocache
verb 3
EOF
    printf '<ca>\n'; cat "$DIR/pki/ca.crt"; printf '</ca>\n'
    printf '<cert>\n'; cat "$DIR/pki/$name.crt"; printf '</cert>\n'
    printf '<key>\n'; cat "$DIR/pki/$name.key"; printf '</key>\n'
    printf '<tls-crypt>\n'; cat "$DIR/pki/tls-crypt.key"; printf '</tls-crypt>\n'
  } >"$profile"
  chmod 600 "$profile"
  mv -f "$profile" "$DIR/profiles/$name.ovpn"
}
add_client() {
  local name=$1 host port
  valid_name "$name" || die "Имя: латиница, цифры, . _ - (до 48 символов)"
  [[ -f $DIR/server.conf ]] || die "Сначала tt-ovpn install"
  host=$(cat "$DIR/endpoint"); port=$(cat "$DIR/port")
  valid_host "$host" && valid_port "$port" || die "Некорректный endpoint"
  issue_cert "$name" client
  render_profile "$name" "$host" "$port"
  install -m 0640 -o root -g "$GROUP" /dev/null "$DIR/ccd/$name"
  note "Профиль: $DIR/profiles/$name.ovpn (содержит закрытый ключ)"
}
write_units() {
  local openvpn_bin
  openvpn_bin=$(command -v openvpn)
  cat >/etc/systemd/system/"$UNIT" <<EOF
[Unit]
Description=OpenVPN TCP ingress for TrustTunnel Gateway
After=network-online.target sing-box.service firewalld.service
Wants=network-online.target sing-box.service
[Service]
Type=simple
ExecStartPre=+$BIN rules
ExecStart=$openvpn_bin --config $DIR/server.conf
Restart=on-failure
RestartSec=5s
NoNewPrivileges=true
ProtectHome=true
PrivateTmp=true
[Install]
WantedBy=multi-user.target
EOF
  cat >/etc/systemd/system/tt-ovpn-rules.service <<EOF
[Unit]
Description=Refresh OpenVPN TPROXY rules
After=sing-box.service
[Service]
Type=oneshot
ExecStart=$BIN rules
EOF
  cat >/etc/systemd/system/"$TIMER" <<EOF
[Unit]
Description=Refresh OpenVPN TPROXY port after gateway updates
[Timer]
OnBootSec=20s
OnUnitActiveSec=30s
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
}
firewall_open() {
  local port=$1
  if command -v firewall-cmd >/dev/null && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port="$port/tcp"
    firewall-cmd --permanent --zone=trusted --add-interface="$IFACE"
    firewall-cmd --reload
  elif command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
    ufw allow "$port/tcp"
    ufw allow in on "$IFACE"
  fi
}
healthy() {
  local port _i
  port=$(cat "$DIR/port") || return 1
  for _i in {1..15}; do
    if systemctl is-active --quiet "$UNIT" && ip link show "$IFACE" >/dev/null 2>&1 &&
       [[ -n $(ss -Hlnpt "sport = :$port") ]] &&
       nft list table ip tt_ovpn >/dev/null && nft list table inet tt_ovpn_filter >/dev/null; then return 0; fi
    sleep 1
  done
  return 1
}
install_mod() {
  local host=${1:-} port=${2:-8443} name=${3:-iphone}
  check_base
  if [[ -f $DIR/server.conf ]]; then
    die "Мод уже настроен; используйте tt-ovpn enable/status/update или bash tt-ovpn.sh resume"
  fi
  [[ ! -e $DIR ]] || die "Незавершённая установка в $DIR. Не перезаписываю PKI."
  [[ ! -e $BIN ]] || die "$BIN уже существует; проверьте предыдущую установку"
  [[ ! -e /etc/systemd/system/$UNIT ]] || die "Служба $UNIT уже существует"
  [[ -n $host ]] || host=$(conf_value "$TT_CONF" ENDPOINT)
  [[ -n $host ]] || read -r -p "Публичный домен или IPv4 шлюза: " host
  valid_host "$host" && valid_port "$port" && valid_name "$name" || die "Проверьте адрес, порт и имя"
  port=$((10#$port))
  [[ -z $(ss -Hlnpt "sport = :$port") ]] || die "TCP-порт $port занят"
  ip link show "$IFACE" >/dev/null 2>&1 && die "Интерфейс $IFACE уже существует"
  ip -j -4 route show table main | python3 -c 'import json,ipaddress,sys; n=ipaddress.ip_network("10.11.43.0/24"); sys.exit(any(ipaddress.ip_network(r["dst"],strict=False).overlaps(n) for r in json.load(sys.stdin) if r.get("dst") not in (None,"default")))' || die "Подсеть 10.11.43.0/24 пересекается с существующей"
  pkg_install
  check_openvpn
  [[ -c /dev/net/tun ]] || { modprobe tun; [[ -c /dev/net/tun ]] || die "/dev/net/tun отсутствует"; }
  getent group "$GROUP" >/dev/null || groupadd --system "$GROUP"
  id "$GROUP" >/dev/null 2>&1 || useradd --system --gid "$GROUP" --no-create-home --shell /sbin/nologin "$GROUP"
  init_pki
  printf '%s\n' "$host" >"$DIR/endpoint"
  printf '%s\n' "$port" >"$DIR/port"
  render_server "$port"
  add_client "$name"
  activate_mod
  
  note "OpenVPN TCP: $host:$port; профиль $DIR/profiles/$name.ovpn"
  note "WireGuard не изменён. Откройте TCP $port в файрволе хостера, если требуется."
}
activate_mod() {
  local port
  check_base
  check_openvpn
  [[ -f $DIR/server.conf && -f $DIR/pki/ca.crt && -f $DIR/pki/tt-ovpn-server.crt && -f $DIR/pki/tt-ovpn-server.key && -f $DIR/pki/tls-crypt.key ]] || die "PKI не завершён; конфигурацию не перезаписываю"
  port=$(cat "$DIR/port")
  valid_port "$port" || die "Некорректный порт"
  if [[ -e $BIN ]]; then
    [[ $("$BIN" --version) == "$OVPN_VERSION" ]] || die "Установлена другая версия; используйте её команду update"
  fi
  install -m 0755 "$SELF" "$BIN.new"
  mv -f "$BIN.new" "$BIN"
  command -v restorecon >/dev/null && restorecon -RF "$DIR" "$BIN" || true
  write_units
  rules || die "TPROXY не применён; OpenVPN не запущен"
  firewall_open "$port"
  if ! systemctl enable --now "$UNIT" || ! healthy || ! systemctl enable --now "$TIMER"; then
    systemctl disable --now "$UNIT" "$TIMER" || true
    die "OpenVPN не прошёл запуск; PKI сохранён. journalctl -u $UNIT -n 50"
  fi
}
download() {
  curl -q -fsSL --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 15 --max-time 120 -o "$2" "$1"
}
verify_download() {
  local dir=$1 version=$2 hash actual
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  hash=$(awk 'NR==1 && NF==2 && $2=="tt-ovpn.sh" {print $1}' "$dir/tt-ovpn.sh.sha256")
  [[ $hash =~ ^[a-f0-9]{64}$ ]] || return 1
  actual=$(sha256sum "$dir/tt-ovpn.sh") || return 1
  [[ ${actual%% *} == "$hash" ]] &&
    [[ $(sed -n 's/^OVPN_VERSION=//p' "$dir/tt-ovpn.sh") == "$version" ]] &&
    bash -n "$dir/tt-ovpn.sh"
}
update_mod() {
  local tmp version active=0 url
  [[ -x $BIN && -f $DIR/server.conf ]] || die "Сначала установите мод"
  tmp=$(mktemp -d)
  if ! download "https://raw.githubusercontent.com/$REPO/main/extras/OVPN_VERSION" "$tmp/version"; then rm -rf "$tmp"; die "Не удалось получить версию"; fi
  version=$(cat "$tmp/version")
  if [[ ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then rm -rf "$tmp"; die "Некорректная версия"; fi
  if [[ $version == "$OVPN_VERSION" ]]; then rm -rf "$tmp"; note "Уже актуальная версия $version"; return 0; fi
  if [[ $(printf '%s\n' "$version" "$OVPN_VERSION" | sort -V | tail -1) != "$version" ]]; then rm -rf "$tmp"; die "Автоматический downgrade запрещён"; fi
  url="https://github.com/$REPO/releases/download/ovpn-v$version"
  if ! download "$url/tt-ovpn.sh" "$tmp/tt-ovpn.sh" ||
     ! download "$url/tt-ovpn.sh.sha256" "$tmp/tt-ovpn.sh.sha256" ||
     ! verify_download "$tmp" "$version"; then rm -rf "$tmp"; die "Обновление не прошло проверку; старая версия сохранена"; fi
  systemctl is-active --quiet "$UNIT" && active=1
  if ! cp -a "$BIN" "$tmp/old" || ! install -m 0755 "$tmp/tt-ovpn.sh" "$BIN.new" || ! mv -f "$BIN.new" "$BIN"; then
    rm -f "$BIN.new"; rm -rf "$tmp"; die "Не удалось заменить файл"
  fi
  if [[ $( "$BIN" --version ) == "$version" ]] &&
     { (( ! active )) || { systemctl restart "$UNIT" && healthy; }; }; then
    rm -rf "$tmp"; note "Обновлено: $OVPN_VERSION → $version"; return 0
  fi
  if install -m 0755 "$tmp/old" "$BIN.new" && mv -f "$BIN.new" "$BIN" &&
     { (( ! active )) || { systemctl restart "$UNIT" && healthy; }; }; then
    rm -rf "$tmp"; die "Новая версия не прошла проверку; выполнен откат"
  fi
  die "Откат не подтверждён; резервная копия $tmp/old"
}
status_mod() {
  note "tt-ovpn $OVPN_VERSION"
  [[ -f $DIR/server.conf ]] || die "Не установлен"
  note "Endpoint: $(cat "$DIR/endpoint"):$(cat "$DIR/port")/TCP"
  openvpn --version | sed -n '1p'
  systemctl is-active "$UNIT" "$TIMER" || true
  ip -br addr show "$IFACE" || true
  nft list table ip tt_ovpn || true
  nft list table inet tt_ovpn_filter || true
  note "Выход через sing-box (не полный клиентский тест):"
  curl -q -fsS --noproxy '' --max-time 15 -x socks5h://127.0.0.1:18080 https://api.ipify.org && echo
}
main() {
  case ${1:-} in --version|version) echo "$OVPN_VERSION"; return ;; esac
  require_root
  if [[ ${1:-} == rules ]]; then
    exec 8>/run/tt-ovpn-rules.lock; flock -w 15 8; rules; return
  fi
  exec 9>/run/tt-ovpn.lock; flock -n 9 || die "Другая операция уже выполняется"
  case ${1:-} in
    install) install_mod "${2:-}" "${3:-8443}" "${4:-iphone}" ;;
    resume) activate_mod ;;
    add) add_client "${2:-}" ;;
    show) valid_name "${2:-}" || die "Укажите имя"; [[ -f $DIR/ccd/$2 ]] || die "Профиль не активен"; cat "$DIR/profiles/$2.ovpn" ;;
    revoke) valid_name "${2:-}" || die "Укажите имя"; [[ -f $DIR/ccd/$2 ]] || die "Нет клиента"; rm -f "$DIR/ccd/$2" "$DIR/profiles/$2.ovpn"; if systemctl is-active --quiet "$UNIT"; then systemctl restart "$UNIT"; healthy; fi; note "Клиент отключён; его имя повторно не используется" ;;
    status) status_mod ;;
    enable) check_base; firewall_open "$(cat "$DIR/port")"; systemctl enable --now "$UNIT" "$TIMER"; healthy ;;
    disable) systemctl disable --now "$TIMER" "$UNIT"; note "OpenVPN выключен; WireGuard не изменён" ;;
    update) update_mod ;;
    *) printf '%s\n' "tt-ovpn install [host] [port=8443] [client=iphone]" "tt-ovpn add NAME | show NAME | revoke NAME | status | enable | disable | update | resume" ;;
  esac
}
[[ ${BASH_SOURCE[0]} != "$0" ]] || main "$@"
