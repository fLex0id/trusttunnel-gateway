#!/usr/bin/env python3
"""HYTR: preserve HYT application services; add an independently managed link."""
from pathlib import Path
import hashlib, re, subprocess, sys
from install_overlay import apply as apply_install_overlay
ROOT=Path(__file__).resolve().parents[1]
def main():
    subprocess.run([sys.executable,str(ROOT/"hyt/build.py")],check=True)
    s=(ROOT/"dist/hyt.sh").read_text().replace("hyt","hytr").replace("HYT","HYTR")
    ver=(ROOT/"hytr/VERSION").read_text().strip()
    def rep(old,new):
        nonlocal s
        if s.count(old)!=1: raise RuntimeError("Base mismatch: "+old[:100])
        s=s.replace(old,new,1)
    rep("SELF_VERSION=1.2.3","SELF_VERSION="+ver+"\nHYTR_RELEASE_REPO=fLex0id/hytr")
    rep('main() {\n  local cmd=', 'hytr_original_main() {\n  local cmd=')
    # Scope the sing-box policy positively: kernel sockets can lack a skuid,
    # so a negative UID comparison followed by unconditional rejects is unsafe.
    # Preserve every existing sing-box accept/reject rule in the dedicated chain.
    rep("    meta skuid != $uid return\n    ct state established,related accept", "    meta skuid $uid jump singbox_output\n  }\n  chain singbox_output {\n    ct state established,related accept")
    # Keep the application layer, including the complete TrustTunnel server.
    rep('    elif cmd == "pin":\n        ips = []', '''    elif cmd == "pin":
        config = load_conf()
        if config.get("LINK_MODE") in ("direct-hy2","reverse-hy2"):
            port = int(config["LINK_TT_PORT"])
            if any(split_hostport(a)[1] != port for a in ep["addresses"]):
                die("TrustTunnel port does not match pairing configuration")
            write_file(PIN_FILE, "10.77.0.2:%d\\n" % port, 0o600)
            print("10.77.0.2:%d (private link)" % port)
            return 0
        ips = []''')
    rep('  a+="meta skuid ttclient ip daddr . tcp dport { $endpoints } accept"', '  a+="meta skuid ttclient ${link_oif}ip daddr . tcp dport { $endpoints } accept"')
    rep('  a+="meta skuid ttclient ip daddr . udp dport { $endpoints } accept"', '  a+="meta skuid ttclient ${link_oif}ip daddr . udp dport { $endpoints } accept"')
    rep('  local data kind addr port endpoints=\'\' dns=\'\' a=\'\'', '''  local data kind addr port endpoints='' dns='' a='' link_oif=''
  conf_load
  if hytr_is_link; then link_oif='oifname "wg-hytr" '; fi''')
    rep('  if [[ -n $dns ]]; then\n    a+="meta skuid ttclient', '  if [[ -n $dns ]] && ! hytr_is_link; then\n    a+="meta skuid ttclient')
    rep('  local key=${TT_KEY:-} address=${TT_HOST:-} user=${TT_USER:-} pass=${TT_PASS:-} proto=${TT_PROTO:-} p=${TT_PORT:-443}', '  local key=${TT_KEY:-} address=${TT_HOST:-} user=${TT_USER:-} pass=${TT_PASS:-} proto=${TT_PROTO:-$(cf LINK_TT_PORT 443)}')
    # Correctly preserve both variables: proto and port.
    rep('proto=${TT_PROTO:-$(cf LINK_TT_PORT 443)}','proto=${TT_PROTO:-} p=${TT_PORT:-$(cf LINK_TT_PORT 443)}')
    rep('address=; p=443; continue;', 'address=; p=$(cf LINK_TT_PORT 443); continue;')
    rep('address=; user=; pass=; proto=; p=443', 'address=; user=; pass=; proto=; p=$(cf LINK_TT_PORT 443)')
    rep('  srv_select_port\n  srv_preflight_ports','''  if hytr_is_link; then
    PORT=$(cf LINK_TT_PORT)
    srv_valid_port "$PORT" || die "Некорректный порт пары"
    note "TrustTunnel port: $PORT (TCP + UDP, from pairing)"
  else srv_select_port; fi
  srv_preflight_ports''')
    # Only open public ACME in link mode. The private overlay rule is installed by link setup.
    rep('    *) fw_open 80/tcp "$PORT/tcp" "$PORT/udp" || die "Не удалось открыть порты"; ok "Файрвол: открыты 80/tcp и $PORT tcp+udp" ;;',
        '    *) if hytr_is_link; then fw_open 80/tcp || die "ACME firewall"; ok "80/tcp ACME; TrustTunnel — private overlay"; else fw_open 80/tcp "$PORT/tcp" "$PORT/udp" || die "Не удалось открыть порты"; ok "Файрвол: открыты 80/tcp и $PORT tcp+udp"; fi ;;')
    rep('none) note "Файрвол не включён — проверьте, что у хостера открыты 80/tcp и $PORT tcp+udp" ;;',
        'none) if hytr_is_link; then note "80/tcp ACME; TrustTunnel — private overlay (nft guard)"; else note "Файрвол не включён — проверьте, что у хостера открыты 80/tcp и $PORT tcp+udp"; fi ;;')
    # Keep all server key/link operations. Exported gateway keys retain original hostname and port.
    # Pinning redirects the client to the private overlay without changing the TLS identity.
    rep('  gw_guard && hy_guard && gw_health','  { ! hytr_is_link || hytr_link_check; } && gw_guard && hy_guard && gw_health')
    rep('  section "3. Сервер TrustTunnel" "Используйте готовый зарубежный сервер, tt или hytr."',
        '  section "3. Сервер TrustTunnel" "Используйте готовый зарубежный сервер, tt или hytr."\n  if hytr_is_link; then note "Private link: 10.77.0.2:$(cf LINK_TT_PORT); TLS hostname remains unchanged."; fi')
    rep('  hy_valid_port "$port" || die "Порт 443 запрещён"','  hy_valid_port "$port" || die "Порт 443 запрещён"\n  if hytr_is_link && [[ $(hytr_link_get listener) == True && $((10#$port)) == "$(hytr_link_get port)" ]]; then die "Ingress UDP port conflicts with interserver link"; fi')
    # This assertion intentionally unchanged: the existing busy-port test protects the outer listener from hopping.
    rep('  py_install || die "Не удалось установить Python-модуль"\n  conf_load',
        '''  py_install || die "Не удалось установить Python-модуль"
  conf_load
  if hytr_is_link && [[ $cmd == install ]]; then
    hytr_link_pkgs && hytr_link_apply || die "Link setup failed; retry install or use transport repair"
  fi
  if [[ $cmd == transport ]]; then hytr_transport_cmd "$r"; return; fi''')
    rep('After=network-online.target nginx.service\nWants=network-online.target\n', '''After=network-online.target nginx.service
Wants=network-online.target
$(if hytr_is_link; then printf '%s\\n' 'Requires=hytr-link-guard.service' 'After=hytr-link-guard.service wg-quick@wg-hytr.service'; fi)
''')
    rep('After=network-online.target firewalld.service\nWants=network-online.target\n[Service]\nUser=ttclient', '''After=network-online.target firewalld.service
Wants=network-online.target
$(if hytr_is_link; then printf '%s\\n' 'Requires=hytr-link-guard.service' 'After=hytr-link-guard.service wg-quick@wg-hytr.service hytr-transport.service'; fi)
[Service]
User=ttclient''')
    # Preserve the original menus; append one submenu per role, including recovery.
    rep('mi 3 "Журнал"; mi 0 "Выход"; mpick c','mi 3 "Журнал"; mi 4 "Межсерверный транспорт"; mi 0 "Выход"; mpick c')
    rep('        3) "$BIN" logs ;;','        3) "$BIN" logs ;; 4) hytr_transport_menu ;;')
    rep('mi 22 "Уведомления Telegram"; mi 0 "Выход"','mi 22 "Уведомления Telegram"; mi 23 "Межсерверный транспорт"; mi 0 "Выход"')
    rep('21) "$BIN" doctor ;; 22) "$BIN" notify ;;','21) "$BIN" doctor ;; 22) "$BIN" notify ;; 23) hytr_transport_menu ;;')
    rep('mi 16 "Диагностика"; mi 0 "Выход"','mi 16 "Диагностика"; mi 17 "Межсерверный транспорт"; mi 0 "Выход"')
    rep('15) "$BIN" settings ;; 16) "$BIN" doctor ;;','15) "$BIN" settings ;; 16) "$BIN" doctor ;; 17) hytr_transport_menu ;;')
    rep('      kv "TrustTunnel" "$(dot_state trusttunnel-client)"','      kv "TrustTunnel" "$(dot_state trusttunnel-client)"\n      kv "Транспорт" "$(cf LINK_MODE direct-tt)"')
    rep('      kv "TrustTunnel" "$(dot_state trusttunnel) · $(srv_domain)"','      kv "TrustTunnel" "$(dot_state trusttunnel) · $(srv_domain):$(srv_port)"\n      kv "Транспорт" "$(cf LINK_MODE direct-tt)"')
    rep('  note "Журнал: hytr logs. Не публикуйте ключи и необработанные журналы."','  if hytr_is_link; then hytr_link_status; fi\n  note "Журнал: hytr logs. Не публикуйте ключи и необработанные журналы."')
    # The independent distribution uses stable GitHub Releases, not a mutable development branch.
    rep('  if ! fetch "https://raw.githubusercontent.com/$TT_REPO/main/hytr/VERSION" "$tmp/version"; then rm -rf "$tmp"; return 1; fi\n  ver=$(cat "$tmp/version")',
        '  local tag\n  tag=$(gh_latest "$HYTR_RELEASE_REPO")\n  ver=${tag#v}\n  if [[ -z $ver ]]; then rm -rf "$tmp"; warn "Стабильный релиз HYTR недоступен"; return 1; fi')
    rep('https://github.com/$TT_REPO/releases/download/hytr-v$ver/hytr.sh.sha256','https://github.com/$HYTR_RELEASE_REPO/releases/download/v$ver/hytr.sh.sha256')
    rep('https://github.com/$TT_REPO/releases/download/hytr-v$ver/hytr.sh','https://github.com/$HYTR_RELEASE_REPO/releases/download/v$ver/hytr.sh')
    # Fresh-install rollback: do not restart units that were absent before application.
    rep('  local -a changed=() acts=()', '  local -a changed=() acts=()\n  local -A old_active=() old_enabled=() old_load=()')
    rep('  for line in "${changed[@]}"; do\n    IFS=\'|\' read -r f dst mode own act <<<"$line"\n    done_count=', '''  local action u
  for action in "${acts[@]}"; do
    case $action in restart:*|reload:*) u=${action#*:};; nginx) u=nginx;; *) continue;; esac
    old_active[$u]=$(systemctl is-active "$u" 2>/dev/null || true)
    old_enabled[$u]=$(systemctl is-enabled "$u" 2>/dev/null || true)
    old_load[$u]=$(systemctl show "$u" -p LoadState --value 2>/dev/null || true)
  done
  for line in "${changed[@]}"; do
    IFS='|' read -r f dst mode own act <<<"$line"
    done_count=''')
    rep('  if (( rc )); then\n    for ((i = done_count;', '''  if (( rc )); then
    if (( activated )); then
      journalctl -u trusttunnel-client -u sing-box -u trusttunnel -n 40 --no-pager >>"$LOG" 2>&1 || true
      for u in "${!old_load[@]}"; do
        if [[ ${old_load[$u]} == not-found || -z ${old_load[$u]} ]]; then
          systemctl stop "$u" >>"$LOG" 2>&1 || true
          systemctl disable "$u" >>"$LOG" 2>&1 || true
        fi
      done
    fi
    for ((i = done_count;''')
    rep('      apply_actions "${acts[@]}" >>"$LOG" 2>&1 || rollback_rc=1', '''      systemctl daemon-reload >>"$LOG" 2>&1 || rollback_rc=1
      for u in "${!old_load[@]}"; do
        [[ ${old_load[$u]} != not-found && -n ${old_load[$u]} ]] || continue
        if [[ ${old_enabled[$u]} == disabled ]]; then systemctl disable "$u" >>"$LOG" 2>&1 || rollback_rc=1; fi
        if [[ ${old_active[$u]} == active ]]; then systemctl restart "$u" >>"$LOG" 2>&1 || rollback_rc=1
        else systemctl stop "$u" >>"$LOG" 2>&1 || rollback_rc=1; fi
      done''')
    rep('  err "Нет выхода через TrustTunnel"; return 1','  journalctl -u trusttunnel-client -u sing-box -n 40 --no-pager >>"$LOG" 2>&1 || true\n  err "Нет выхода через TrustTunnel"; return 1')

    # A pinned upstream client is used only in link mode. A source build with
    # no CI-produced checksums must fail closed instead of silently using the
    # official client, which ignores SOCKS bound_if in v1.3.0.
    hashes={}
    manifest=ROOT/"hytr/client-checksums.txt"
    if manifest.exists():
        for line in manifest.read_text().splitlines():
            match=re.fullmatch(r"([0-9a-f]{64})  trusttunnel_client-hytr-1.3.0-r1-(x86_64|aarch64)",line)
            if not match or match[2] in hashes: raise RuntimeError("Invalid patched client manifest")
            hashes[match[2]]=match[1]
        if set(hashes)!={"x86_64","aarch64"}: raise RuntimeError("Incomplete patched client manifest")
    rep("SELF_VERSION="+ver, "SELF_VERSION="+ver+"\nHYTR_TTC_HASH_X86_64="+hashes.get("x86_64","")+"\nHYTR_TTC_HASH_AARCH64="+hashes.get("aarch64",""))
    rep('    write_file(os.path.join(out, "trusttunnel_client.toml"), "\\n".join(lines), 0o640)', '''    if c.get("LINK_MODE") in ("direct-hy2","reverse-hy2"):
        lines.insert(-1, 'bound_if = "wg-hytr"')
    write_file(os.path.join(out, "trusttunnel_client.toml"), "\\n".join(lines), 0o640)''')
    rep('gw_stage() {\n  local s=$1', '''gw_stage() {
  local s=$1
  if hytr_is_link; then hytr_client_prepare || return 1; fi''')
    rep('gw_units() {\n  local d=$1', '''gw_units() {
  local d=$1 client_bin
  client_bin=$(hytr_client_path) || return 1''')
    rep('ExecStart=$TTC_DIR/trusttunnel_client --config $TTC_DIR/trusttunnel_client.toml', 'ExecStart=$client_bin --config $TTC_DIR/trusttunnel_client.toml')
    rep('gw_update_client() {\n  local cur want bk', '''gw_update_client() {
  if hytr_is_link; then
    section "Клиент TrustTunnel" "HYTR: проверенная сборка с привязкой SOCKS к wg-hytr"
    if [[ -n ${1:-} && $1 != 1.3.0-r1 ]]; then err "Обновление link-клиента выполняется через проверенный релиз HYTR"; return 1; fi
    hytr_client_prepare && gw_apply || return 1
    ok "Клиент HYTR 1.3.0-r1 проверен"
    return 0
  fi
  local cur want bk''')
    s=apply_install_overlay(s)
    code=(ROOT/"hytr/link.py").read_text().rstrip()
    link="\n".join((ROOT/"hytr"/name).read_text() for name in ("install_ui.sh","server_certificates.sh","performance.sh","link.sh"))
    rep('\nmain "$@"\n','\n'+link+'\nhytr_link_python() {\n  cat <<\'HYTR_LINK_PY_EOF\'\n'+code+'\nHYTR_LINK_PY_EOF\n}\nmain "$@"\n')
    py=s.split("  cat <<'HYTR_PY_EOF'\n",1)[1].split("\nHYTR_PY_EOF\n",1)[0]+"\n"
    compile(py,"tt.py","exec")
    compile(code,"link.py","exec")
    s=re.sub(r"(?m)^PY_SHA=[a-f0-9]+$", "PY_SHA="+hashlib.sha256(py.encode()).hexdigest()[:16],s,count=1)
    p=ROOT/"dist/hytr.sh"
    p.write_text(s);p.chmod(0o755)
    subprocess.run(["bash","-n",str(p)],check=True)
    print("HYTR built:",p,hashlib.sha256(p.read_bytes()).hexdigest())
if __name__=="__main__": main()
