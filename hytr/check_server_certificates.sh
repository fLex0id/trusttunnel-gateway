#!/usr/bin/env bash
# Run after the inherited real server test, before its cleanup, on a disposable CI runner.
(
set -euo pipefail
[[ $EUID == 0 && ${GITHUB_ACTIONS:-} == true ]]
source <(sed '$d' dist/hytr.sh)
conf_load
[[ $(role) == server && $(srv_domain) == hy-server.test ]]
fixture=$(mktemp -d)
ca=/usr/local/share/ca-certificates/hytr-server-ci.crt
[[ ! -e $ca ]]
trap 'rm -f "$ca"; update-ca-certificates >/dev/null; rm -rf "$fixture"' EXIT
umask 077
openssl req -x509 -newkey rsa:2048 -nodes -days 3 -subj /CN=HYTR-CI-CA \
  -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
  -keyout "$fixture/ca.key" -out "$fixture/ca.pem" >/dev/null 2>&1
install -m 644 "$fixture/ca.pem" "$ca"
update-ca-certificates >/dev/null
leaf() {
  local n=$1 serial=$2
  openssl req -new -newkey rsa:2048 -nodes -subj /CN=hy-server.test -keyout "$fixture/$n.key" -out "$fixture/$n.csr" >/dev/null 2>&1
  printf '%s\n' 'subjectAltName=DNS:hy-server.test' 'extendedKeyUsage=serverAuth' >"$fixture/ext"
  openssl x509 -req -in "$fixture/$n.csr" -CA "$fixture/ca.pem" -CAkey "$fixture/ca.key" \
    -set_serial "$serial" -days 2 -extfile "$fixture/ext" -out "$fixture/$n.pem" >/dev/null 2>&1
  cat "$fixture/$n.pem" "$fixture/ca.pem" >"$fixture/$n.chain"
}
leaf one 1001
cat "$fixture/one.key" "$fixture/one.chain" >"$fixture/cache"
before=$(sha256sum "$fixture/cache")
port=$(srv_port)
# Real installer must use the existing certificate, keep user data and not need TCP/80.
HYTR_SERVER_CERT_MODE=teleport HYTR_SERVER_TP_SOURCE="$fixture/cache" DOMAIN=hy-server.test PORT="$port" \
  EMAIL=ci@example.test APP_DNS=tls://9.9.9.9 ASSUME_YES=1 \
  bash dist/hytr.sh install server >"$fixture/install.log" 2>&1 || { tail -n 40 "$fixture/install.log" >&2; exit 1; }
conf_load
[[ $(cf CERT_CLIENT) == teleport && $(cf HYTR_SERVER_TP_SOURCE) == "$fixture/cache" ]]
[[ $(sha256sum "$fixture/cache") == "$before" ]]
[[ $(stat -c %a "$(cert_dir)") == 700 && $(stat -c %a "$(cert_dir)/privkey.pem") == 600 ]]
grep -F "cert_chain_path = \"$(cert_dir)/fullchain.pem\"" /opt/trusttunnel/hosts.toml
! grep -F 'listen 80 default_server;' /etc/nginx/nginx.conf
systemctl is-active --quiet trusttunnel nginx tt-cert.timer
curl -q -fsS --noproxy '*' --cacert "$fixture/ca.pem" --resolve "hy-server.test:$port:127.0.0.1" "https://hy-server.test:$port/" -o /dev/null
hytr key gw >/dev/null
grep -F 'ExecStart=/usr/local/sbin/hytr cert renew' /etc/systemd/system/tt-cert.service
old=$(cert_dir)
pid=$(systemctl show -p MainPID --value trusttunnel)
hytr cert renew
[[ $(systemctl show -p MainPID --value trusttunnel) == "$pid" ]]
leaf two 1002
cat "$fixture/two.key" "$fixture/two.chain" >"$fixture/cache.next"
mv "$fixture/cache.next" "$fixture/cache"
systemctl start tt-cert.service
conf_load
[[ $(cert_dir) != "$old" ]]
[[ $(openssl x509 -in "$(cert_dir)/fullchain.pem" -noout -serial) == serial=03EA ]]
curl -q -fsS --noproxy '*' --cacert "$fixture/ca.pem" --resolve "hy-server.test:$port:127.0.0.1" "https://hy-server.test:$port/" -o /dev/null
old=$(cert_dir)
pid=$(systemctl show -p MainPID --value trusttunnel)
printf 'invalid\n' >"$fixture/cache"
if hytr cert renew; then exit 1; fi
conf_load
[[ $(cert_dir) == "$old" && $(systemctl show -p MainPID --value trusttunnel) == "$pid" ]]
cat "$fixture/one.key" "$fixture/two.chain" >"$fixture/cache"
if hytr cert renew; then exit 1; fi
conf_load
[[ $(cert_dir) == "$old" && $(systemctl show -p MainPID --value trusttunnel) == "$pid" ]]
if hytr_srv_stage_cert external wrong.test '' "$fixture/two.chain" "$fixture/two.key"; then exit 1; fi
stage=$(hytr_srv_stage_cert external hy-server.test '' "$fixture/two.chain" "$fixture/two.key")
[[ -s $stage/fullchain.pem && -s $stage/privkey.pem ]]
rm -rf "$stage"
log=$(find /var/log/hytr/install -type f -name '*.log' -printf '%T@ %p\n' | sort -nr | sed -n '1p' | cut -d' ' -f2-)
[[ -f $log && $(stat -c %a "$log") == 600 ]]
grep -F 'Завершение процесса, код 0' "$log"
! grep -E '^ *ttgw:|^ *tt://|^ *H2-|BEGIN.*PRIVATE KEY' "$log"
echo 'Real VPS-2 Teleport source selection, unchanged sync, timer renewal, invalid cache/key, PEM validation and private log: OK'
)
