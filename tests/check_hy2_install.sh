#!/usr/bin/env bash
# Real systemd installation on a disposable runner. No public ACME request.
set -euo pipefail
[[ $EUID == 0 && ${GITHUB_ACTIONS:-} == true ]]
for path in /etc/tt /etc/sing-box /etc/tt-hy2 /usr/local/sbin/tt /usr/local/sbin/tt-hy2 /usr/local/bin/sing-box /etc/systemd/system/sing-box.service /etc/systemd/system/trusttunnel-client.service; do
  [[ ! -e $path ]] || { echo "Refusing to overwrite $path"; exit 1; }
done
d=$(mktemp -d)
cleanup() {
  systemctl disable --now tt-hy2-sync.timer tt-hy2.service sing-box.service trusttunnel-client.service >/dev/null 2>&1 || true
  nft delete table inet tt_hy2_guard 2>/dev/null || true
  nft delete table inet tt_guard 2>/dev/null || true
  rm -f /etc/systemd/system/tt-hy2{,-sync}.service /etc/systemd/system/tt-hy2-sync.timer /etc/systemd/system/{sing-box,trusttunnel-client}.service
  rm -f /usr/local/sbin/tt /usr/local/sbin/tt-hy2 /usr/local/bin/sing-box
  rm -rf /etc/tt /etc/sing-box /etc/tt-hy2 /var/lib/tt-hy2 "$d"
  rm -f /usr/local/share/ca-certificates/tt-hy2-ci.crt
  update-ca-certificates >/dev/null
  systemctl daemon-reload
}
trap cleanup EXIT
trap 'journalctl -u tt-hy2.service -n 60 --no-pager >&2' ERR
mkdir /etc/tt /etc/sing-box
printf 'ROLE="gateway"\n' >/etc/tt/tt.conf
python3 - <<'PY'
import importlib.util,json
s=importlib.util.spec_from_file_location("tt","src/py/tt.py")
m=importlib.util.module_from_spec(s);s.loader.exec_module(m)
with open("/etc/sing-box/config.json","w") as f: json.dump(m.build_singbox({"RU_DIRECT":"0"}),f)
PY
install -m 0755 dist/tt.sh /usr/local/sbin/tt
install -m 0755 "$1" /usr/local/bin/sing-box
nft add table inet tt_guard
for svc in sing-box trusttunnel-client; do
  printf '[Service]\nType=oneshot\nExecStart=/bin/true\nRemainAfterExit=true\n' >"/etc/systemd/system/$svc.service"
done
systemctl daemon-reload
systemctl start sing-box trusttunnel-client
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=hy-ci.test \
  -addext subjectAltName=DNS:hy-ci.test -keyout "$d/key.pem" -out "$d/cert.pem"
install -m 0644 "$d/cert.pem" /usr/local/share/ca-certificates/tt-hy2-ci.crt
update-ca-certificates >/dev/null
if bash extras/tt-hy2.sh install hy-ci.test 443 ci "$d/cert.pem" "$d/key.pem"; then
  echo "Reserved UDP/443 accepted" >&2; exit 1
fi
bash extras/tt-hy2.sh install hy-ci.test "" ci "$d/cert.pem" "$d/key.pem" >/dev/null
python3 -c 'import json; assert json.load(open("/etc/tt-hy2/settings.json"))["port"]==4433'
test -n "$(ss -H -lunp 'sport = :4433')"
echo "Default UDP/4433 and reserved UDP/443: OK"
tt-hy2 qr ci >"$d/qr.ansi"
test -s "$d/qr.ansi"
grep -q $'\033\[' "$d/qr.ansi"
# Verify exact QR input and ANSI output without exposing credentials in CI logs.
mkdir "$d/stub"
cat >"$d/stub/qrencode" <<'QR'
#!/bin/bash
set -euo pipefail
[[ "$*" == "-t ANSIUTF8 -l M -m 2" ]]
actual=$(cat)
expected=$(/usr/local/sbin/tt-hy2 show ci 2>/dev/null) # replaced below: avoid lock recursion
[[ "$actual" == "$expected" ]]
QR
sed -i 's|expected=.*|expected=$(cat "$QR_EXPECTED")|' "$d/stub/qrencode"
chmod 755 "$d/stub/qrencode"
tt-hy2 show ci >"$d/expected"
QR_EXPECTED="$d/expected" PATH="$d/stub:$PATH" tt-hy2 qr ci
if tt-hy2 qr unknown >/dev/null 2>&1; then exit 1; fi
echo "QR generation and exact URI input: OK"
systemctl is-active --quiet tt-hy2.service
systemctl is-active --quiet tt-hy2-sync.timer
systemd-analyze verify tt-hy2.service tt-hy2-sync.service tt-hy2-sync.timer
echo "Real systemd installation: OK"
test "$(stat -c %a /etc/tt-hy2/settings.json)" = 600
test "$(stat -c %a /etc/tt-hy2/config.json)" = 640
tt-hy2 add second >/dev/null
tt-hy2 list | grep -Fx second
tt-hy2 revoke second
! tt-hy2 list | grep -Fx second
tt-hy2 disable
! systemctl is-active --quiet tt-hy2.service
tt-hy2 enable
systemctl is-active --quiet tt-hy2.service
tt-hy2 resume
echo "Client management, disable/enable and resume: OK"
# Timer must not race manual operations.
( flock -n 9; tt-hy2 sync ) 9>/run/tt-hy2.lock
echo "Concurrent timer skips manual operation: OK"
# Validate automatic synchronization and fail-closed invalid base.
cp /etc/sing-box/config.json "$d/base.json"
python3 - <<'PY'
import json
p="/etc/sing-box/config.json"
c=json.load(open(p)); c["log"]["level"]="info"
with open(p,"w") as f: json.dump(c,f)
PY
tt-hy2 sync
python3 -c 'import json; assert json.load(open("/etc/tt-hy2/config.json"))["log"]["level"]=="info"'
printf '{}\n' >/etc/sing-box/config.json
if tt-hy2 sync; then echo "Invalid base accepted" >&2; exit 1; fi
! systemctl is-active --quiet tt-hy2.service
cp "$d/base.json" /etc/sing-box/config.json
tt-hy2 sync
systemctl is-active --quiet tt-hy2.service
echo "Base synchronization, rejection, and recovery: OK"
