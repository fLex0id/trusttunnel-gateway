#!/usr/bin/env bash
set -euo pipefail
source <(sed '$d' dist/hytr.sh)
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
ETC=$d/etc; CONF=$ETC/tt.conf; BK_DIR=$d/backup; LOG=$d/log
mkdir -p "$ETC" "$d/stage" "$d/units"
touch "$LOG"
# A real generated module, with synthetic credentials and no network calls.
py_source >"$d/embedded.py"
export TT_ETC=$ETC
printf '%s\n' 'LINK_MODE="reverse-hy2"' 'LINK_TT_PORT="8443"' >"$CONF"
printf '%s\n' '{"hostname":"vpn.test","addresses":["192.0.2.7:8443"],"username":"ci","password":"ci","upstream_protocol":"http2"}' >"$ETC/endpoint.json"
python3 -I "$d/embedded.py" ep pin
grep -Fx '10.77.0.2:8443' "$ETC/endpoint.ip"
python3 -I "$d/embedded.py" render client "$d/stage"
grep -Fx 'bound_if = "wg-hytr"' "$d/stage/trusttunnel_client.toml"
sed -i 's/:8443/:8444/' "$ETC/endpoint.json"
if python3 -I "$d/embedded.py" ep pin; then exit 1; fi
grep -Fx '10.77.0.2:8443' "$ETC/endpoint.ip"
printf '%s\n' 'LINK_MODE="direct-tt"' >"$CONF"
python3 -I "$d/embedded.py" ep pin
grep -Fx '192.0.2.7:8444' "$ETC/endpoint.ip"
python3 -I "$d/embedded.py" render client "$d/stage"
! grep -q '^bound_if =' "$d/stage/trusttunnel_client.toml"
echo 'PASS private pin, mismatch rejection, direct pin'
# Fresh installation rollback must stop new services before removing unit files,
# and never restart a unit which was absent before the transaction.
printf 'unit\n' >"$d/stage/service"
printf 'config\n' >"$d/stage/config"
owner="$(id -un):$(id -gn)"
systemctl(){
  printf '%s\n' "$*" >>"$d/calls"
  case $1 in
    show) if [[ -f $d/units/fixture.service ]]; then echo loaded; else echo not-found; fi;;
    is-active) echo inactive; return 3;;
    is-enabled) if [[ ${2:-} == --quiet ]]; then return 1; fi; echo not-found; return 1;;
    daemon-reload) return 0;;
    enable|restart|stop|disable) [[ -f $d/units/fixture.service ]];;
    *) return 1;;
  esac
}
journalctl(){ echo 'fixture service log'; }
restorecon(){ return 0; }
manifest=$(printf '%s\n' "service|$d/units/fixture.service|644|$owner|daemon" "config|$d/config|600|$owner|restart:fixture.service")
if apply_manifest "$d/stage" "$manifest" false; then exit 1; fi
[[ ! -e $d/units/fixture.service && ! -e $d/config ]]
[[ $(grep -c '^restart fixture.service$' "$d/calls") == 1 ]]
grep -Fx 'stop fixture.service' "$d/calls"
grep -Fx 'disable fixture.service' "$d/calls"
grep -Fx 'fixture service log' "$LOG"
echo 'PASS fresh install rollback removes new units without restarting missing services'
