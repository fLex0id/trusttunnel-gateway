#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../extras/tt-hy2.sh"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
DIR=$fixture/config
BIN=$fixture/installed
mkdir "$DIR" "$fixture/release"
touch "$DIR/settings.json"
printf '#!/bin/bash\nHY2_VERSION=1.0.1\n[[ $1 == --version ]] && echo "$HY2_VERSION"\n' >"$BIN"
chmod 755 "$BIN"
printf '#!/bin/bash\nHY2_VERSION=1.0.2\n[[ $1 == --version ]] && echo "$HY2_VERSION"\n' >"$fixture/release/tt-hy2.sh"
printf '1.0.2\n' >"$fixture/release/version"
(cd "$fixture/release" && sha256sum tt-hy2.sh >tt-hy2.sh.sha256)
verify_download "$fixture/release" 1.0.2
! verify_download "$fixture/release" 1.0.3
download() {
  local name=${1##*/}
  [[ $name == HY2_VERSION ]] && name=version
  cp "$fixture/release/$name" "$2"
}
systemctl() { return 0; }
healthy() { [[ $("$BIN" --version) == 1.0.1 ]]; }
if (update_mod); then echo "Unexpected acceptance of failed health check" >&2; exit 1; fi
[[ $("$BIN" --version) == 1.0.1 ]]
echo "Update rollback: OK"
printf 'bad\n' >"$fixture/release/tt-hy2.sh.sha256"
if (update_mod); then echo "Unexpected acceptance of bad checksum" >&2; exit 1; fi
[[ $("$BIN" --version) == 1.0.1 ]]
echo "Corrupt download rejected: OK"
(cd "$fixture/release" && sha256sum tt-hy2.sh >tt-hy2.sh.sha256)
healthy() { return 0; }
update_mod
[[ $("$BIN" --version) == 1.0.2 ]]
echo "Verified upgrade: OK"
