#!/usr/bin/env bash
# Real systemd install in the disposable GitHub runner, with a stub base service.
set -euo pipefail
[[ $EUID == 0 && ${GITHUB_ACTIONS:-} == true ]]
for path in /etc/tt /etc/sing-box /etc/openvpn/tt-ovpn /usr/local/sbin/tt /usr/local/sbin/tt-ovpn /etc/systemd/system/sing-box.service /etc/systemd/system/trusttunnel-client.service; do
  [[ ! -e $path ]] || { echo "Refusing to overwrite $path"; exit 1; }
done
old_forward=$(sysctl -n net.ipv4.ip_forward)
cleanup() {
  systemctl disable --now tt-ovpn-rules.timer tt-ovpn.service sing-box.service trusttunnel-client.service >/dev/null 2>&1 || true
  nft delete table ip tt_ovpn 2>/dev/null || true
  nft delete table inet tt_ovpn_filter 2>/dev/null || true
  nft delete table inet tt_guard 2>/dev/null || true
  ip -4 rule del pref 10443 fwmark 0x5454 lookup 10443 2>/dev/null || true
  ip -4 route flush table 10443 2>/dev/null || true
  sysctl -qw net.ipv4.ip_forward="$old_forward"
  rm -f /etc/systemd/system/tt-ovpn{,-rules}.service /etc/systemd/system/tt-ovpn-rules.timer /etc/systemd/system/{sing-box,trusttunnel-client}.service
  rm -f /usr/local/sbin/tt /usr/local/sbin/tt-ovpn
  rm -rf /etc/tt /etc/sing-box /etc/openvpn/tt-ovpn
  systemctl daemon-reload
}
trap cleanup EXIT
trap 'journalctl -u tt-ovpn.service -n 60 --no-pager >&2' ERR
sysctl -qw net.ipv4.ip_forward=0
mkdir /etc/tt /etc/sing-box
printf 'ROLE=gateway\nENDPOINT=127.0.0.1\n' >/etc/tt/tt.conf
printf '{"inbounds":[{"type":"tproxy","tag":"tproxy-in","listen":"0.0.0.0","listen_port":14205}]}\n' >/etc/sing-box/config.json
install -m 0755 dist/tt.sh /usr/local/sbin/tt
nft add table inet tt_guard
for svc in sing-box trusttunnel-client; do
  printf '[Service]\nType=oneshot\nExecStart=/bin/true\nRemainAfterExit=true\n' >"/etc/systemd/system/$svc.service"
done
systemctl daemon-reload
systemctl start sing-box trusttunnel-client
bash extras/tt-ovpn.sh install 127.0.0.1 18445 ci
systemctl is-active --quiet tt-ovpn.service
systemctl is-active --quiet tt-ovpn-rules.timer
test -s /etc/openvpn/tt-ovpn/profiles/ci.ovpn
systemd-analyze verify tt-ovpn.service tt-ovpn-rules.service tt-ovpn-rules.timer
echo "Real systemd installation: OK"
tt-ovpn add second
test -s /etc/openvpn/tt-ovpn/profiles/second.ovpn
tt-ovpn revoke second
test ! -e /etc/openvpn/tt-ovpn/ccd/second
test ! -e /etc/openvpn/tt-ovpn/profiles/second.ovpn
tt-ovpn disable
! systemctl is-active --quiet tt-ovpn.service
tt-ovpn enable
systemctl is-active --quiet tt-ovpn.service
tt-ovpn resume
echo "Client management, disable/enable and resume: OK"
