#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../extras/tt-ovpn.sh"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
DIR=$fixture/config
BIN=$fixture/installed
mkdir "$DIR" "$fixture/release"
touch "$DIR/server.conf"
printf '#!/bin/bash\nOVPN_VERSION=1.0.0\n[[ $1 == --version ]] && echo "$OVPN_VERSION"\n' >"$BIN"
chmod 755 "$BIN"
printf '#!/bin/bash\nOVPN_VERSION=1.0.1\n[[ $1 == --version ]] && echo "$OVPN_VERSION"\n' >"$fixture/release/tt-ovpn.sh"
printf '1.0.1\n' >"$fixture/release/version"
(cd "$fixture/release" && sha256sum tt-ovpn.sh >tt-ovpn.sh.sha256)
verify_download "$fixture/release" 1.0.1
! verify_download "$fixture/release" 1.0.2
download() {
  local name=${1##*/}
  [[ $name == OVPN_VERSION ]] && name=version
  cp "$fixture/release/$name" "$2"
}
systemctl() { return 0; }
healthy() { [[ $("$BIN" --version) == 1.0.0 ]]; }
if (update_mod); then echo "Unexpected acceptance of failed health check" >&2; exit 1; fi
[[ $("$BIN" --version) == 1.0.0 ]]
echo "Update rollback: OK"
printf 'bad\n' >"$fixture/release/tt-ovpn.sh.sha256"
if (update_mod); then echo "Unexpected acceptance of bad checksum" >&2; exit 1; fi
[[ $("$BIN" --version) == 1.0.0 ]]
echo "Corrupt download rejected: OK"
(cd "$fixture/release" && sha256sum tt-ovpn.sh >tt-ovpn.sh.sha256)
healthy() { return 0; }
update_mod
[[ $("$BIN" --version) == 1.0.1 ]]
echo "Verified upgrade: OK"
