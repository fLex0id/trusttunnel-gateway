#!/usr/bin/env bash
# Independent Hysteria2 ingress; shares the deployed TrustTunnel gateway policy.
set -Eeuo pipefail
HY2_VERSION=1.0.1
REPO=fLex0id/trusttunnel-gateway
BIN=/usr/local/sbin/tt-hy2
SB=/usr/local/bin/sing-box
BASE=/etc/sing-box/config.json
TT_CONF=/etc/tt/tt.conf
DIR=/etc/tt-hy2
STATE=/var/lib/tt-hy2
UNIT=tt-hy2.service
TIMER=tt-hy2-sync.timer
RUN_USER=tthy2
RUN_GROUP=sing-box
SELF=${BASH_SOURCE[0]}
CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
[[ -r $CA_BUNDLE ]] || CA_BUNDLE=/etc/pki/tls/certs/ca-bundle.crt
die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*"; }
valid_name() { [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,47}$ ]]; }
valid_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
valid_host() {
  python3 -c 'import re,sys; s=sys.argv[1]; sys.exit(not (len(s)<=253 and "." in s and all(re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?",p) for p in s.split("."))))' "$1"
}
get_setting() {
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$DIR/settings.json" "$1"
}
check_base() {
  [[ -f $TT_CONF && -x /usr/local/sbin/tt && -x $SB && -r $BASE ]] || die "Нужен установленный TrustTunnel Gateway v3.1.x"
  grep -Eq '^ROLE="?gateway"?$' "$TT_CONF" || die "Это не шлюз TrustTunnel"
  local version
  version=$("$SB" version | sed -n '1s/^sing-box version \([0-9.]*\).*/\1/p')
  [[ -n $version && $(printf '%s\n' 1.14.6 "$version" | sort -V | head -1) == 1.14.6 ]] || die "Требуется sing-box 1.14.6 или новее"
  systemctl is-active --quiet trusttunnel-client || die "Клиент TrustTunnel не запущен"
  nft list table inet tt_guard >/dev/null || die "Нет защитной таблицы TrustTunnel tt_guard"
}
validate_cert() {
  local host=$1 cert=$2 key=$3 pub1 pub2
  [[ -r $cert && -r $key && -r $CA_BUNDLE ]] || return 1
  openssl x509 -in "$cert" -noout -checkend 3600 >/dev/null || return 1
  openssl verify -purpose sslserver -verify_hostname "$host" -CAfile "$CA_BUNDLE" -untrusted "$cert" "$cert" >/dev/null || return 1
  pub1=$(openssl x509 -in "$cert" -pubkey -noout) || return 1
  pub2=$(openssl pkey -in "$key" -passin pass: -pubout) || return 1
  [[ -n $pub1 && $pub1 == "$pub2" ]]
}
# Use the original deployed config, not an independently maintained rule list.
# This function is also used unchanged in the end-to-end integration test.
render_config() {
  python3 -I - "$BASE" "$DIR/settings.json" "$1" <<'PY'
import ipaddress, json, re, subprocess, sys
from pathlib import Path
base, settings, output = map(Path, sys.argv[1:])
c = json.loads(base.read_text())
s = json.loads(settings.read_text())
assert set(c) <= {"log", "dns", "inbounds", "outbounds", "route"}, "unsupported base configuration"
assert c["route"]["final"] == "proxy"
assert c["dns"]["final"] == "dns-remote"
out = {o["tag"]: o for o in c["outbounds"]}
assert set(out) == {"proxy", "direct"} and len(c["outbounds"]) == 2
assert out["proxy"]["type"] == "socks" and out["proxy"]["server"] == "127.0.0.1" and out["proxy"]["server_port"] == 1080
assert out["direct"]["type"] == "direct"
# Only SOCKS-originated sockets get this mark; UDP ASSOCIATE uses an ephemeral loopback port.
assert "routing_mark" not in out["direct"] and "routing_mark" not in out["proxy"]
out["proxy"]["routing_mark"] = 0x54544832
remote = [d for d in c["dns"]["servers"] if d["tag"] == "dns-remote"]
assert len(remote) == 1 and remote[0]["type"] == "https" and remote[0]["detour"] == "proxy"
assert {i["tag"] for i in c["inbounds"]} == {"test-in", "tproxy-in"}
rules = c["route"]["rules"]
assert rules[0] == {"inbound":["test-in"],"action":"route","outbound":"proxy"}
assert any(r.get("port") == 53 and r.get("action") == "hijack-dns" for r in rules)
assert any(r.get("protocol") == "dns" and r.get("action") == "hijack-dns" for r in rules)
assert all("inbound" not in r for r in rules[1:]), "unexpected inbound-specific routing"
for r in c["route"].get("rule_set", []):
    assert r.get("type") == "local" and Path(r["path"]).is_file(), "missing SRS"
assert type(s["port"]) is int and 1 <= s["port"] <= 65535
assert re.fullmatch(r"[a-f0-9]{64}", s["obfs"])
assert isinstance(s["users"], dict) and s["users"]
assert len(set(s["users"].values())) == len(s["users"])
for name, password in s["users"].items():
    assert re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,47}", name)
    assert re.fullmatch(r"[a-f0-9]{64}", password) and password != s["obfs"]
c["inbounds"] = [{
    "type": "hysteria2", "tag": "hy2-in", "listen": "0.0.0.0", "listen_port": s["port"],
    "obfs": {"type": "salamander", "password": s["obfs"]},
    "users": [{"name": n, "password": p} for n, p in sorted(s["users"].items())],
    "tls": {"enabled": True, "min_version": "1.3", "certificate": Path(s["cert"]).read_text().splitlines(),
            "key": Path(s["key"]).read_text().splitlines()},
}]
# Preserve the original priorities. Reject IPv6 literals and gateway-local IPs after DNS hijacking.
private = next(i for i,r in enumerate(rules) if r.get("ip_cidr") and r.get("action") == "reject")
local = []
for iface in json.loads(subprocess.check_output(["ip", "-j", "address", "show"], text=True)):
    for addr in iface.get("addr_info", []):
        if addr.get("family") == "inet":
            local.append(str(ipaddress.ip_address(addr["local"])) + "/32")
rules[private]["ip_cidr"] = sorted(set(rules[private]["ip_cidr"] + local + ["224.0.0.0/4", "240.0.0.0/4"]))
rules.insert(private, {"ip_version":6,"action":"reject"})
c["route"]["rules"] = rules[1:]
# Local DNS traffic in this process is deliberately limited to configured upstreams.
# TLS key is embedded so certificate replacement and config activation are one atomic operation.
output.write_text(json.dumps(c, ensure_ascii=False, indent=2, sort_keys=True) + "\n")
PY
}
guard() {
  local uid port dns
  uid=$(id -u "$RUN_USER") || return 1
  port=$(get_setting port) || return 1
  valid_port "$port" || return 1
  # Only known local DNS upstreams may be reached on their configured ports.
  dns=$(python3 -I - "$BASE" <<'PY'
import ipaddress,json,sys
for s in json.load(open(sys.argv[1]))["dns"]["servers"]:
    if s.get("tag") != "dns-ru": continue
    if s.get("type") == "local":
        print("ip daddr 127.0.0.0/8 tcp dport 53 accept")
        print("ip daddr 127.0.0.0/8 udp dport 53 accept")
    else:
        try: ip=ipaddress.IPv4Address(s["server"])
        except (ValueError, KeyError): continue
        p=int(s.get("server_port", 53 if s.get("type")=="udp" else 443))
        assert 1 <= p <= 65535
        if s.get("type") in ("udp","tcp","https","tls"):
            proto="udp" if s["type"]=="udp" else "tcp"
            print(f"ip daddr {ip} {proto} dport {p} accept")
PY
) || return 1
  # Server replies and the existing local SOCKS upstream are permitted.
  # New direct connections to private/local networks are denied at the kernel layer.
  nft -f - <<NFT
table inet tt_hy2_guard
delete table inet tt_hy2_guard
table inet tt_hy2_guard {
  chain output {
    type filter hook output priority filter; policy accept;
    meta skuid != $uid return
    ct state established,related accept
    meta mark 0x54544832 ip daddr 127.0.0.1 tcp dport 1080 accept
    meta mark 0x54544832 ip daddr 127.0.0.1 meta l4proto udp accept
    meta mark 0x54544832 counter reject
    $dns
    meta nfproto ipv6 counter reject
    fib daddr type local counter reject
    ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4 } counter reject
  }
  chain input {
    type filter hook input priority filter; policy accept;
    iifname "wg0" udp dport $port counter drop
    iifname "ttovpn0" udp dport $port counter drop
  }
}
NFT
}
prepare() (
  set -e
  check_base
  # Base gateway updates use this lock. Do not read a pending config/generation.
  exec 7>/run/tt.lock
  flock -w 60 7 || die "Основной шлюз занят"
  local host cert key tmp stamp
  host=$(get_setting host) && cert=$(get_setting cert) && key=$(get_setting key) || return 1
  validate_cert "$host" "$cert" "$key" || die "TLS: неверная цепочка, имя, ключ или срок сертификата"
  tmp=$(mktemp "$DIR/.config.XXXXXX") || return 1
  trap 'rm -f "$tmp"' EXIT
  chown root:"$RUN_GROUP" "$tmp" && chmod 640 "$tmp" || return 1
  render_config "$tmp" || return 1
  runuser -u "$RUN_USER" -- "$SB" check -c "$tmp" || return 1
  guard || return 1
  if ! cmp -s "$tmp" "$DIR/config.json"; then mv -f "$tmp" "$DIR/config.json" || return 1; fi
  stamp=$(stat -Lc "%d:%i:%s:%Y" "$SB") || return 1
  printf "%s\n" "$stamp" >"$DIR/.binary-stamp.new" && mv -f "$DIR/.binary-stamp.new" "$DIR/binary-stamp" || return 1
)
healthy() {
  local port _i
  port=$(get_setting port) || return 1
  for _i in {1..15}; do
    if systemctl is-active --quiet "$UNIT" && [[ -n $(ss -H -lunp "sport = :$port" | grep -F 'sing-box' || true) ]] &&
      nft list table inet tt_hy2_guard >/dev/null; then return 0; fi
    sleep 1
  done
  return 1
}
write_units() {
  cat >/etc/systemd/system/"$UNIT" <<EOF
[Unit]
Description=Hysteria2 ingress for TrustTunnel Gateway
After=network-online.target trusttunnel-client.service sing-box.service firewalld.service
Wants=network-online.target sing-box.service
Requires=trusttunnel-client.service
[Service]
User=$RUN_USER
Group=$RUN_GROUP
StateDirectory=tt-hy2
WorkingDirectory=$STATE
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
ExecStartPre=+$BIN prepare
ExecStart=$SB -D $STATE -c $DIR/config.json run
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576
NoNewPrivileges=true
ProtectHome=true
PrivateTmp=true
[Install]
WantedBy=multi-user.target
EOF
  cat >/etc/systemd/system/tt-hy2-sync.service <<EOF
[Unit]
Description=Synchronize Hysteria2 policy and certificates with TrustTunnel
After=trusttunnel-client.service
[Service]
Type=oneshot
ExecStart=$BIN sync
EOF
  cat >/etc/systemd/system/"$TIMER" <<EOF
[Unit]
Description=Synchronize Hysteria2 policy and renewed TLS certificates
[Timer]
OnActiveSec=30s
OnUnitInactiveSec=30s
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
}
firewall_open() {
  local port=$1
  if command -v firewall-cmd >/dev/null && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port="$port/udp"
    firewall-cmd --reload
  elif command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
    ufw allow "$port/udp"
  fi
}
pkg_certbot() {
  command -v certbot >/dev/null && return 0
  if command -v apt-get >/dev/null; then
    apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends certbot
  elif command -v dnf >/dev/null; then
    dnf -y install certbot
  else
    die "Установите certbot или укажите готовые сертификат и ключ"
  fi
}
obtain_cert() {
  local host=$1
  [[ -z $(ss -H -ltn 'sport = :80') ]] || die "TCP/80 занят. Укажите готовые fullchain.pem и privkey.pem."
  pkg_certbot
  note "Для ACME HTTP-01 должен быть доступен TCP/80. Для передачи VPN-данных используется только UDP."
  certbot certonly --standalone --non-interactive --agree-tos --register-unsafely-without-email --cert-name "$host" -d "$host"
}
init_state() {
  local host=$1 port=$2 name=$3 cert=$4 key=$5
  install -d -m 0750 -o root -g "$RUN_GROUP" "$DIR"
  python3 - "$DIR/settings.json" "$host" "$port" "$name" "$cert" "$key" <<'PY'
import json, os, secrets, sys
from pathlib import Path
p,host,port,name,cert,key=sys.argv[1:]
d={"host":host,"port":int(port),"cert":cert,"key":key,
   "obfs":secrets.token_hex(32),"users":{name:secrets.token_hex(32)}}
fd=os.open(p,os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o600)
with os.fdopen(fd,"w") as f: json.dump(d,f,indent=2); f.write("\n")
PY
}
show_client() {
  local name=$1
  valid_name "$name" || die "Некорректное имя"
  python3 - "$DIR/settings.json" "$name" <<'PY'
import json,sys
from urllib.parse import quote,urlencode
s=json.load(open(sys.argv[1])); name=sys.argv[2]
if name not in s["users"]: raise SystemExit("Клиент не найден")
q=urlencode({"sni":s["host"],"insecure":"0","obfs":"salamander","obfs-password":s["obfs"]})
print(f'hysteria2://{quote(s["users"][name],safe="")}@{s["host"]}:{s["port"]}/?{q}#{quote(name,safe="")}')
PY
}
qr_client() {
  local name=$1
  valid_name "$name" || die "Некорректное имя"
  # Validate client before installing anything. Credentials travel through stdin, not argv.
  local uri
  uri=$(show_client "$name") || return 1
  if ! command -v qrencode >/dev/null; then
    if command -v apt-get >/dev/null; then
      apt-get update >&2 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends qrencode >&2 || return 1
    elif command -v dnf >/dev/null; then
      dnf -y install qrencode >&2 || return 1
    else
      note "Установите qrencode из репозитория ОС" >&2
      return 1
    fi
  fi
  printf '%s' "$uri" | qrencode -t ANSIUTF8 -l M -m 2
}
present_client() {
  show_client "$1" || return 1
  if [[ -t 1 ]]; then
    note "QR-код для импорта в клиент:"
    qr_client "$1" || note "QR недоступен. Повторите: tt-hy2 qr $1" >&2
  fi
}
sync_mod() {
  local before after
  before=$(sha256sum "$DIR/config.json" "$DIR/binary-stamp" 2>/dev/null || true)
  if ! (prepare); then
    systemctl stop "$UNIT" || true
    note "Синхронизация не удалась; Hysteria2 остановлен во избежание устаревшей политики."
    return 1
  fi
  after=$(sha256sum "$DIR/config.json" "$DIR/binary-stamp") || { systemctl stop "$UNIT" || true; return 1; }
  if systemctl is-active --quiet "$UNIT"; then
    if [[ $before != "$after" ]]; then systemctl restart "$UNIT" && healthy; fi
  elif systemctl is-enabled --quiet "$UNIT"; then
    systemctl start "$UNIT" && healthy
  fi
}
change_client() {
  local action=$1 name=$2
  valid_name "$name" || die "Имя: латиница, цифры, . _ - (до 48 символов)"
  python3 - "$DIR/settings.json" "$action" "$name" <<'PY'
import json,os,secrets,sys,tempfile
from pathlib import Path
p=Path(sys.argv[1]); action,name=sys.argv[2:]; s=json.loads(p.read_text()); u=s["users"]
if action=="add":
    if name in u: raise SystemExit("Клиент уже существует")
    u[name]=secrets.token_hex(32)
elif action=="revoke":
    if name not in u: raise SystemExit("Клиент не найден")
    if len(u)==1: raise SystemExit("Нельзя удалить последнего клиента: отключите мод")
    del u[name]
else: raise SystemExit("unknown action")
fd,tmp=tempfile.mkstemp(dir=p.parent,prefix=".settings.")
try:
    with os.fdopen(fd,"w") as f: json.dump(s,f,indent=2); f.write("\n"); f.flush(); os.fsync(f.fileno())
    os.replace(tmp,p)
finally:
    if os.path.exists(tmp): os.unlink(tmp)
PY
  sync_mod || die "Состояние клиентов сохранено; исправьте ошибку и выполните resume"
  if [[ $action == add ]]; then present_client "$name"; else note "Клиент отключён"; fi
}
activate_mod() {
  check_base
  [[ -f $DIR/settings.json ]] || die "Сначала install"
  if [[ -e $BIN ]]; then [[ $("$BIN" --version) == "$HY2_VERSION" ]] || die "Используйте установленную версию"; fi
  install -m 0755 "$SELF" "$BIN.new"
  mv -f "$BIN.new" "$BIN"
  command -v restorecon >/dev/null && restorecon -RF "$DIR" "$BIN" || true
  write_units
  firewall_open "$(get_setting port)"
  if ! systemctl enable "$UNIT" || ! systemctl restart "$UNIT" || ! healthy || ! systemctl enable --now "$TIMER"; then
    systemctl disable --now "$UNIT" "$TIMER" || true
    die "Служба не запустилась; данные сохранены. journalctl -u $UNIT -n 50"
  fi
}
install_mod() {
  local host=${1:-} port=${2:-4433} name=${3:-iphone} cert=${4:-} key=${5:-}
  check_base
  [[ ! -e $DIR && ! -e $BIN && ! -e /etc/systemd/system/$UNIT ]] || die "Мод уже настроен или установка прервалась; используйте resume"
  valid_host "$host" && valid_port "$port" && valid_name "$name" || die "Укажите FQDN, UDP-порт и имя клиента"
  port=$((10#$port))
  [[ $port != 443 ]] || die "Порт 443 зарезервирован для других служб; используйте 4433/UDP"
  [[ -z $(ss -H -lun "sport = :$port") ]] || die "UDP-порт $port занят"
  if [[ -z $cert && -z $key ]]; then
    cert="/etc/letsencrypt/live/$host/fullchain.pem"; key="/etc/letsencrypt/live/$host/privkey.pem"
    if [[ ! -e $cert || ! -e $key ]]; then obtain_cert "$host"; fi
  elif [[ -z $cert || -z $key ]]; then die "Нужно указать и сертификат, и ключ"; fi
  cert=$(realpath -s "$cert"); key=$(realpath -s "$key")
  validate_cert "$host" "$cert" "$key" || die "TLS-сертификат не прошёл проверку"
  getent group "$RUN_GROUP" >/dev/null || die "Нет группы sing-box"
  id "$RUN_USER" >/dev/null 2>&1 || useradd --system --gid "$RUN_GROUP" --no-create-home --shell /sbin/nologin "$RUN_USER"
  [[ $(id -gn "$RUN_USER") == "$RUN_GROUP" ]] || die "Пользователь $RUN_USER уже существует с другой группой"
  init_state "$host" "$port" "$name" "$cert" "$key"
  activate_mod
  note "Hysteria2 UDP: $host:$port; откройте UDP-порт в панели VPS при необходимости."
  note "WireGuard/OpenVPN и основной tt.sh не изменены."
  present_client "$name"
}
download() {
  curl -q -fsSL --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 15 --max-time 120 -o "$2" "$1"
}
verify_download() {
  local dir=$1 version=$2 hash actual
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  hash=$(awk 'NR==1 && NF==2 && $2=="tt-hy2.sh" {print $1}' "$dir/tt-hy2.sh.sha256")
  [[ $hash =~ ^[a-f0-9]{64}$ ]] || return 1
  actual=$(sha256sum "$dir/tt-hy2.sh") || return 1
  [[ ${actual%% *} == "$hash" ]] &&
    [[ $(sed -n 's/^HY2_VERSION=//p' "$dir/tt-hy2.sh") == "$version" ]] &&
    bash -n "$dir/tt-hy2.sh"
}
update_mod() {
  local tmp version active=0 url
  [[ -x $BIN && -f $DIR/settings.json ]] || die "Сначала install"
  tmp=$(mktemp -d)
  if ! download "https://raw.githubusercontent.com/$REPO/main/extras/HY2_VERSION" "$tmp/version"; then rm -rf "$tmp"; die "Не удалось получить версию"; fi
  version=$(cat "$tmp/version")
  if [[ ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then rm -rf "$tmp"; die "Некорректная версия"; fi
  if [[ $version == "$HY2_VERSION" ]]; then rm -rf "$tmp"; note "Уже актуальная версия $version"; return 0; fi
  if [[ $(printf '%s\n' "$version" "$HY2_VERSION" | sort -V | tail -1) != "$version" ]]; then rm -rf "$tmp"; die "Автоматический downgrade запрещён"; fi
  url="https://github.com/$REPO/releases/download/hy2-v$version"
  if ! download "$url/tt-hy2.sh" "$tmp/tt-hy2.sh" ||
     ! download "$url/tt-hy2.sh.sha256" "$tmp/tt-hy2.sh.sha256" ||
     ! verify_download "$tmp" "$version"; then rm -rf "$tmp"; die "Обновление не прошло проверку; старая версия сохранена"; fi
  systemctl is-active --quiet "$UNIT" && active=1
  if ! cp -a "$BIN" "$tmp/old" || ! install -m 0755 "$tmp/tt-hy2.sh" "$BIN.new" || ! mv -f "$BIN.new" "$BIN"; then
    rm -f "$BIN.new"; rm -rf "$tmp"; die "Не удалось заменить файл"
  fi
  if [[ $("$BIN" --version) == "$version" ]] &&
     { (( ! active )) || { systemctl restart "$UNIT" && healthy; }; }; then
    rm -rf "$tmp"; note "Обновлено: $HY2_VERSION → $version"; return 0
  fi
  if install -m 0755 "$tmp/old" "$BIN.new" && mv -f "$BIN.new" "$BIN" &&
     { (( ! active )) || { systemctl restart "$UNIT" && healthy; }; }; then
    rm -rf "$tmp"; die "Новая версия не прошла проверку; выполнен откат"
  fi
  systemctl stop "$UNIT" || true
  die "Откат не подтверждён; резервная копия $tmp/old"
}
status_mod() {
  note "tt-hy2 $HY2_VERSION"
  [[ -f $DIR/settings.json ]] || die "Не установлен"
  note "Endpoint: $(get_setting host):$(get_setting port)/UDP · Salamander"
  "$SB" version | sed -n '1p'
  systemctl is-active "$UNIT" "$TIMER" || true
  ss -lunp "sport = :$(get_setting port)"
  nft list table inet tt_hy2_guard || true
  openssl x509 -in "$(get_setting cert)" -noout -enddate
  note "Выход через основной шлюз (не клиентский тест Hysteria2):"
  curl -q -fsS --noproxy '' --max-time 15 -x socks5h://127.0.0.1:18080 https://api.ipify.org && echo
}
main() {
  case ${1:-} in --version|version) echo "$HY2_VERSION"; return ;; esac
  [[ $EUID == 0 ]] || die "Запустите от root"
  # ExecStartPre must not acquire the operation lock held by systemctl callers.
  if [[ ${1:-} == prepare ]]; then prepare; return; fi
  exec 9>/run/tt-hy2.lock
  if [[ ${1:-} == sync ]]; then
    flock -n 9 || { note "Мод занят — следующая синхронизация по таймеру"; return 0; }
  else
    flock -w 90 9 || die "Другая операция уже выполняется"
  fi
  case ${1:-} in
    install) install_mod "${2:-}" "${3:-4433}" "${4:-iphone}" "${5:-}" "${6:-}" ;;
    resume) activate_mod ;;
    add|revoke) change_client "$1" "${2:-}" ;;
    show) show_client "${2:-}" ;;
    qr) qr_client "${2:-}" ;;
    list) python3 -c 'import json,sys; print("\n".join(sorted(json.load(open(sys.argv[1]))["users"])))' "$DIR/settings.json" ;;
    status) status_mod ;;
    sync) sync_mod ;;
    enable) activate_mod ;;
    disable) systemctl disable --now "$TIMER" "$UNIT"; note "Hysteria2 выключен; остальные транспорты не изменены" ;;
    update) update_mod ;;
    *) printf '%s\n' "tt-hy2 install DOMAIN [UDP_PORT=4433] [CLIENT=iphone] [CERT KEY]" "tt-hy2 add NAME | show NAME | qr NAME | list | revoke NAME | status | enable | disable | resume | update" ;;
  esac
}
[[ ${BASH_SOURCE[0]} != "$0" ]] || main "$@"
