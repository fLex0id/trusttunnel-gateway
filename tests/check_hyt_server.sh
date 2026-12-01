#!/usr/bin/env bash
# Install the actual generated server edition on a disposable runner.
set -euo pipefail
[[ $EUID == 0 && ${GITHUB_ACTIONS:-} == true ]]
for path in /etc/tt /opt/trusttunnel /usr/local/sbin/hyt; do
  [[ ! -e $path ]] || { echo "Refusing to overwrite $path"; exit 1; }
done
d=$(mktemp -d)
cleanup() {
  systemctl disable --now trusttunnel.service tt-cert.timer nginx.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/trusttunnel.service /etc/systemd/system/tt-cert.{service,timer} /usr/local/sbin/hyt
  rm -rf /etc/tt /opt/trusttunnel /usr/local/lib/tt /var/lib/tt /var/www/tt-decoy /var/www/tt-acme "$d"
  systemctl daemon-reload
}
trap cleanup EXIT
trap 'journalctl -u trusttunnel -u nginx -n 40 --no-pager >&2' ERR
# Nonpublic test certificate is intentional. Public ACME is not exercised on CI.
CERT_SELF_SIGNED=1 DOMAIN=hy-server.test USERS="gw phone" APP_DNS=cloudflare TT_VERSION=v1.3.1 ASSUME_YES=1 \
  bash dist/hyt.sh install server >"$d/install.log" 2>&1 || { tail -n 40 /var/log/tt.log >&2; exit 1; }
systemctl is-active --quiet trusttunnel nginx
python3 tests/check_hyt_menu.py server
test -n "$(ss -H -ltn 'sport = :443')"
test -n "$(ss -H -lun 'sport = :443')"
curl -q -fsS --noproxy '*' --cacert /etc/tt/certs/hy-server.test/fullchain.pem --resolve hy-server.test:443:127.0.0.1 https://hy-server.test/ -o /dev/null
hyt key gw >"$d/key"
grep -q '^ttgw:' "$d/key"
mkdir "$d/import"
TT_ETC="$d/import" python3 -I /usr/local/lib/tt/tt.py ep import - <"$d/key"
python3 - "$d/import/endpoint.json" <<'PY'
import json,sys
e=json.load(open(sys.argv[1])); assert e["username"]=="gw" and e["hostname"]=="hy-server.test"
assert e.get("skip_verification",False)==False
PY
hyt add another >"$d/add.log"
hyt del another >"$d/del.log"
! hyt key another >/dev/null 2>&1
hyt key gw >/dev/null
echo "Foreign role actual install, HTTPS, key roundtrip and user management: OK"
