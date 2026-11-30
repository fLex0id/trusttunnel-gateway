"""Regression tests for shell transactions; no network, system services or root."""
import pathlib
import subprocess
import tempfile
import unittest

CORE = pathlib.Path(__file__).resolve().parents[1] / "src/lib/core.sh"


class ReliabilityTest(unittest.TestCase):
    def shell(self, body):
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(
                ["bash", "-c", """
set -uo pipefail
source "$1"
ROOT=$2
ETC=$ROOT/etc
BK_DIR=$ROOT/backup
LOG=$ROOT/log
mkdir -p "$ROOT/stage" "$ROOT/dst" "$ETC"
owner="$(id -un):$(id -gn)"
printf 'old-a' >"$ROOT/dst/a"
printf 'new-a' >"$ROOT/stage/a"
printf 'new-b' >"$ROOT/stage/b"
manifest="a|$ROOT/dst/a|600|$owner|none
b|$ROOT/dst/b|600|$owner|none"
warn() { echo "$*" >&2; }
restorecon() { :; }
apply_actions() { echo action >>"$LOG"; }
healthy() { return 0; }
unhealthy() { return 1; }
""" + body, "test", str(CORE), tmp],
                text=True, capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_apply_success(self):
        self.shell("""
apply_manifest "$ROOT/stage" "$manifest" healthy &&
[[ $(cat "$ROOT/dst/a") == new-a && $(cat "$ROOT/dst/b") == new-b ]]
""")

    def test_health_failure_restores_old_and_removes_new(self):
        self.shell("""
! apply_manifest "$ROOT/stage" "$manifest" unhealthy &&
[[ $(cat "$ROOT/dst/a") == old-a && ! -e $ROOT/dst/b ]] &&
[[ $(wc -l <"$LOG") == 2 ]]
""")

    def test_install_failure_rolls_back_without_activation(self):
        self.shell("""
install() {
  [[ ${!#} != "$ROOT/dst/b.tt-new" ]] || return 1
  command install "$@"
}
! apply_manifest "$ROOT/stage" "$manifest" healthy &&
[[ $(cat "$ROOT/dst/a") == old-a && ! -e $ROOT/dst/b && ! -e $LOG ]]
""")

    def test_backup_failure_precedes_changes(self):
        self.shell("""
cp() { return 1; }
! apply_manifest "$ROOT/stage" "$manifest" healthy &&
[[ $(cat "$ROOT/dst/a") == old-a && ! -e $ROOT/dst/b && ! -e $LOG ]]
""")

    def test_missing_staged_file(self):
        self.shell("""
rm "$ROOT/stage/b"
! apply_manifest "$ROOT/stage" "$manifest" healthy &&
[[ $(cat "$ROOT/dst/a") == old-a && ! -e $LOG ]]
""")

    def test_no_changes_still_requires_health(self):
        self.shell("""
cp "$ROOT/stage/a" "$ROOT/dst/a"
cp "$ROOT/stage/b" "$ROOT/dst/b"
! apply_manifest "$ROOT/stage" "$manifest" unhealthy &&
[[ ! -e $LOG ]]
""")

    def test_equal_without_cmp(self):
        self.shell("""
command() {
  if [[ $1 == -v && $2 == cmp ]]; then return 1; fi
  builtin command "$@"
}
cp "$ROOT/stage/a" "$ROOT/dst/a"
files_equal "$ROOT/stage/a" "$ROOT/dst/a" &&
! files_equal "$ROOT/stage/b" "$ROOT/dst/a" &&
! files_equal "$ROOT/stage/b" "$ROOT/dst/b"
""")

    def test_settings_rollback_preserves_original(self):
        self.shell("""
CONF="$ETC/tt.conf"
printf '# original\\nROLE="gateway"\\n' >"$CONF"
cp "$CONF" "$ROOT/original"
conf_load
apply() { [[ $(cf ROLE) == gateway ]]; }
! settings_transaction apply ROLE server NEW_KEY value &&
files_equal "$CONF" "$ROOT/original" &&
[[ $(cf ROLE) == gateway && -z $(cf NEW_KEY) ]]
""")

    def test_snapshot_restores_absence(self):
        self.shell("""
mkdir "$ROOT/snapshot"
snapshot_files "$ROOT/snapshot" "$ROOT/dst" a b || exit 1
printf 'changed' >"$ROOT/dst/a"
printf 'created' >"$ROOT/dst/b"
restore_files "$ROOT/snapshot" "$ROOT/dst" a b &&
[[ $(cat "$ROOT/dst/a") == old-a && ! -e $ROOT/dst/b ]]
""")

    def test_ru_batch_rejects_all_on_failed_download(self):
        self.shell("""
source "$(dirname "$1")/gateway.sh"
RULES_DIR="$ROOT/rules"
mkdir "$RULES_DIR"
printf 'old' >"$RULES_DIR/a.srs"
py() { [[ $1 == sets-init ]] || printf 'domain a https://example.com/first\\ndomain b https://example.com/second\\n'; }
ru_fetch() {
  [[ $1 == https://example.com/first ]] || return 1
  printf 'new' >"$2"
  echo 10
}
ru_count() { echo 10; }
note() { :; }
! ru_download &&
[[ $(cat "$RULES_DIR/a.srs") == old && ! -e $RULES_DIR/b.srs && $RU_CHANGED == 0 ]]
""")

    def test_ru_batch_rejects_shrink(self):
        self.shell("""
source "$(dirname "$1")/gateway.sh"
RULES_DIR="$ROOT/rules"
mkdir "$RULES_DIR"
printf 'old' >"$RULES_DIR/a.srs"
py() { [[ $1 == sets-init ]] || printf 'domain a https://example.com/first\\n'; }
ru_fetch() { printf 'new' >"$2"; echo 4; }
ru_count() { echo 10; }
note() { :; }
! ru_download &&
[[ $(cat "$RULES_DIR/a.srs") == old && $RU_CHANGED == 0 ]]
""")

    def test_gateway_rules_replaced_atomically(self):
        self.shell("""
source "$(dirname "$1")/gateway.sh"
wg_config_base() { echo 10.11.42; }
python3() { echo 14205; }
nft() {
  [[ $1 == -f && $2 == - ]] || return 7
  cat >"$ROOT/nft"
}
ip() {
  printf '%s\\n' "$*" >>"$ROOT/ip"
  if [[ $1 == rule && $2 == show ]]; then
    echo '100: from all fwmark 0x1 lookup 100'
  fi
}
gw_rules up || exit 1
grep -q '^delete table ip tt_tproxy$' "$ROOT/nft" &&
grep -q '^delete table ip6 tt_block6$' "$ROOT/nft" &&
grep -q 'tproxy to :14205' "$ROOT/nft" &&
grep -q '^route replace local' "$ROOT/ip" &&
! grep -Eq 'rule del|route flush|rule add' "$ROOT/ip"
""")

    def test_generation_activation_after_validation(self):
        self.shell("""
source "$(dirname "$1")/gateway.sh"
RULES_DIR="$ROOT/rules"
mkdir "$RULES_DIR"
printf 'old' >"$RULES_DIR/a.srs"
py() {
  case $1 in sets-init) : ;; sets) echo 'domain a https://example.com/a' ;;
    render) printf '{}' >"$3/config.json" ;; *) return 1 ;; esac
}
ru_fetch() { printf 'new' >"$2"; echo 10; }
ru_count() { echo 10; }
note() { :; }
sb_version() { echo v1.14.6; }
SB_BIN=sb_mock
sb_mock() { [[ $1 == check ]] && [[ -f $3 ]] && touch "$ROOT/validated"; }
gw_set() {
  [[ -f $ROOT/validated && $1 == RU_GENERATION && -f $RULES_DIR/$2/a.srs ]] || return 1
  CFG[RU_GENERATION]=$2
}
ru_gc() { :; }
ru_download && [[ $RU_CHANGED == 1 && $(cat "$RULES_DIR/a.srs") == old ]] &&
[[ $(cat "$(ru_active_dir)/a.srs") == new ]]
""")

    def test_generation_check_failure_keeps_previous(self):
        self.shell("""
source "$(dirname "$1")/gateway.sh"
RULES_DIR="$ROOT/rules"
mkdir "$RULES_DIR"
printf 'old' >"$RULES_DIR/a.srs"
py() {
  case $1 in sets-init) : ;; sets) echo 'domain a https://example.com/a' ;;
    render) printf '{}' >"$3/config.json" ;; *) return 1 ;; esac
}
ru_fetch() { printf 'new' >"$2"; echo 10; }
ru_count() { echo 10; }
note() { :; }
sb_version() { echo v1.14.6; }
SB_BIN=false
gw_set() { touch "$ROOT/activated"; }
! ru_download && [[ ! -e $ROOT/activated && $(cat "$RULES_DIR/a.srs") == old && $RU_CHANGED == 0 ]]
""")

    def test_verify_script(self):
        self.shell("""
cd "$ROOT" || exit 1
printf '#!/bin/bash\\ntrue\\n' >tt.sh
sha256sum tt.sh >tt.sh.sha256
verify_script "$ROOT" || exit 2
printf 'modified\\n' >>tt.sh
! verify_script "$ROOT" || exit 3
printf 'if then\\n' >tt.sh
sha256sum tt.sh >tt.sh.sha256
! verify_script "$ROOT" || exit 4
printf 'true\\n' >tt.sh
cp tt.sh other
sha256sum other >tt.sh.sha256
! verify_script "$ROOT" || exit 5
""")

    def test_self_update_reuses_lock_and_rolls_back(self):
        self.shell("""
SELF_VERSION=3.0.4
BIN=$ROOT/tt
TT_REPO=test/repo
printf 'old\\n' >"$BIN"
chmod +x "$BIN"
exec 9>"$ROOT/lock"
flock -n 9 || exit 1
gh_latest() { echo v3.0.5; }
section() { :; }
ok() { :; }
run() { shift; "$@"; }
py_install() { :; }
conf_load() { :; }
role_apply() { :; }
cat >"$ROOT/candidate" <<'CANDIDATE'
#!/bin/bash
SELF_VERSION=3.0.5
[[ ${TT_INHERITED_LOCK:-0} == 1 && $1 == apply ]] || exit 7
flock -n 9 || exit 8
exit 1
CANDIDATE
fetch() {
  if [[ $1 == *.sha256 ]]; then
    sha256sum "$ROOT/candidate" | sed 's@  .*@  tt.sh@' >"$2"
  else
    cp "$ROOT/candidate" "$2"
  fi
}
! self_update || exit 2
[[ $(cat "$BIN") == old && $SELF_UPDATED == 0 ]] || exit 3
sed -i 's/^exit 1$/exit 0/' "$ROOT/candidate"
self_update || exit 4
[[ $SELF_UPDATED == 1 ]] && grep -q '^SELF_VERSION=3.0.5$' "$BIN"
""")


if __name__ == "__main__":
    unittest.main()
