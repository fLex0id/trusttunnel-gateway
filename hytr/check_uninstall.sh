#!/usr/bin/env bash
# Only source after actual disposable-runner installation tests.
(
set -euo pipefail
[[ $EUID == 0 && ${GITHUB_ACTIONS:-} == true ]]
grep -Fxq 'EDITION="hytr"' /etc/tt/tt.conf
fixture=/etc/systemd/system/teleport-hytr-ci.service
[[ ! -e $fixture ]]
trap 'systemctl stop teleport-hytr-ci.service 2>/dev/null || true; rm -f "$fixture"; systemctl daemon-reload' EXIT
printf "[Unit]\nDescription=Independent management fixture\n[Service]\nExecStart=/bin/sleep infinity\n" >"$fixture"
systemctl daemon-reload
systemctl start teleport-hytr-ci.service
expected=$(sha256sum "$fixture")
bash tools/hytr-uninstall.sh --check
test -f /etc/tt/tt.conf
if grep -Fxq 'ROLE="server"' /etc/tt/tt.conf; then
  expected_nginx=$(sha256sum /etc/tt/nginx.conf.orig | cut -d" " -f1)
else expected_nginx=; fi
bash tools/hytr-uninstall.sh --yes
[[ ! -e /etc/tt && ! -e /usr/local/sbin/hytr ]]
systemctl is-active --quiet teleport-hytr-ci.service
[[ $(sha256sum "$fixture") == "$expected" ]]
if [[ -n $expected_nginx ]]; then
  [[ $(sha256sum /etc/nginx/nginx.conf | cut -d" " -f1) == "$expected_nginx" ]]
  ! systemctl is-active --quiet trusttunnel.service
else
  ! systemctl is-active --quiet sing-box.service
  ! systemctl is-active --quiet trusttunnel-client.service
  ! nft list table inet hytr_guard >/dev/null 2>&1
fi
backup=$(find /root -maxdepth 1 -type d -name "hytr-uninstall-*" -printf "%T@ %p\n" | sort -nr | sed -n "1p" | cut -d" " -f2-)
[[ -n $backup && $(stat -c %a "$backup") == 700 ]]
tar -tzf "$backup/files.tar.gz" >/dev/null
if bash tools/hytr-uninstall.sh --check; then echo "Missing-owner check failed"; exit 1; fi
echo "PASS HYTR uninstall, backup, unrelated management fixture, ownership refusal"
)
