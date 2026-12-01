#!/usr/bin/env bash
# Real units and native sing-box with fixture certificate; live public ACME is deliberately excluded.
set -euo pipefail
[[ $EUID == 0 && ${GITHUB_ACTIONS:-} == true ]]
for path in /etc/tt /etc/sing-box /usr/local/sbin/hyt /usr/local/bin/sing-box /opt/trusttunnel_client /etc/systemd/system/sing-box.service /etc/systemd/system/trusttunnel-client.service; do
  [[ ! -e $path ]] || { echo "Refusing to overwrite $path"; exit 1; }
done
d=$(mktemp -d)
cleanup() {
  systemctl disable --now tt-watchdog.timer tt-ru.timer hyt-cert.timer sing-box.service trusttunnel-client.service >/dev/null 2>&1 || true
  nft delete table inet hyt_guard 2>/dev/null || true
  nft delete table inet tt_guard 2>/dev/null || true
  nft delete table ip hyt_hop 2>/dev/null || true
  rm -f /etc/systemd/system/{sing-box,trusttunnel-client,tt-watchdog,tt-ru,hyt-cert}.service /etc/systemd/system/{tt-watchdog,tt-ru,hyt-cert}.timer
  rm -f /usr/local/sbin/hyt /usr/local/bin/sing-box
  rm -rf /etc/tt /etc/sing-box /opt/trusttunnel_client /usr/local/lib/tt /var/lib/tt /var/lib/sing-box "$d"
  rm -f /usr/local/share/ca-certificates/hyt-ci.crt
  update-ca-certificates >/dev/null
  systemctl daemon-reload
}
trap cleanup EXIT
trap 'journalctl -u sing-box -u trusttunnel-client -n 60 --no-pager >&2' ERR
mkdir -p /etc/tt /etc/sing-box /opt/trusttunnel_client /usr/local/lib/tt
install -m 755 dist/hyt.sh /usr/local/sbin/hyt
install -m 755 "$1/sing-box" /usr/local/bin/sing-box
# The client is already tested as a real binary in isolated network integration.
# A small stub is used only for the systemd lifecycle; guard reads the real rendered TOML.
printf '#!/bin/sh\nexec sleep infinity\n' >/opt/trusttunnel_client/trusttunnel_client
chmod 755 /opt/trusttunnel_client/trusttunnel_client
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=hy-ci.test \
  -addext subjectAltName=DNS:hy-ci.test -keyout "$d/key.pem" -out "$d/cert.pem"
install -m 644 "$d/cert.pem" /usr/local/share/ca-certificates/hyt-ci.crt
update-ca-certificates >/dev/null
source <(sed '$d' dist/hyt.sh)
conf_set EDITION hyt ROLE gateway HY_HOST hy-ci.test HY_PORT 4433 HY_MODE salamander HY_CERT "$d/cert.pem" HY_KEY "$d/key.pem" HY_CERT_MODE external PIN_MODE pin DOH quad9 RU_DIRECT 0 UDP_MODE tunnel
py_install
printf '%s\n' '{"hostname":"vpn.test","addresses":["192.0.2.2:443"],"username":"ci","password":"ci","upstream_protocol":"http2"}' > /etc/tt/endpoint.json
printf '%s\n' 192.0.2.2:443 > /etc/tt/endpoint.ip
py hy init ci
# Only the internet exit probe is mocked; all actual units/configs/nft checks remain active.
gw_exit_ip(){ echo 192.0.2.2; }
gw_apply
systemctl is-active --quiet sing-box trusttunnel-client
test -n "$(ss -H -lunp 'sport = :4433')"
! ss -H -lunp 'sport = :443' | grep -q sing-box
systemd-analyze verify sing-box.service trusttunnel-client.service hyt-cert.timer
hy_user_change add second >/dev/null
py hy list | grep -Fx second
hy_user_change del second
! py hy list | grep -Fx second
gw_set HY_MODE none
python3 -c 'import json; c=json.load(open("/etc/sing-box/config.json")); assert "obfs" not in c["inbounds"][0]'
gw_set HY_MODE salamander
python3 -c 'import json; c=json.load(open("/etc/sing-box/config.json")); assert c["inbounds"][0]["obfs"]["type"]=="salamander"'
test "$(stat -c %a /etc/tt/hy-users.json)" = 600
test "$(stat -c %a /etc/sing-box/config.json)" = 640
gw_hop 20000-20100
nft list table ip hyt_hop | grep -F 'redirect to :4433' >/dev/null
# A restart of the unit restores the redirect through ExecStartPre.
nft delete table ip hyt_hop
systemctl restart sing-box
nft list table ip hyt_hop | grep -F 'redirect to :4433' >/dev/null
gw_hop off
if nft list table ip hyt_hop >/dev/null 2>&1; then echo "hyt_hop left behind"; exit 1; fi
echo "Actual systemd, client lifecycle, mode switching, port hopping: OK"
