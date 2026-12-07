#!/usr/bin/env python3
"""Build a self-contained experimental HYTR from the original HYT sources."""
from pathlib import Path
import hashlib, re, subprocess, sys
ROOT=Path(__file__).resolve().parents[1]
def main():
    subprocess.run([sys.executable,str(ROOT/"hyt/build.py")],check=True)
    s=(ROOT/"dist/hyt.sh").read_text()
    s=s.replace("hyt","hytr").replace("HYT","HYTR")
    def rep(old,new):
        nonlocal s
        count=s.count(old)
        if count!=1: raise RuntimeError(f"Base source mismatch ({count}): {old[:120]}")
        s=s.replace(old,new,1)
    rep("SELF_VERSION=1.2.2","SELF_VERSION=0.1.0-alpha.1")
    rep('main() {\n  local cmd=', 'hytr_original_main() {\n  local cmd=')
    rep('self_update() {','hytr_original_update() {')
    rep('gw_guard() {','hytr_tt_guard() {')
    rep('ep_info() {','hytr_tt_ep_info() {')
    rep('gw_update_client() {','hytr_tt_update_client() {')
    rep('    proxy["routing_mark"] = HY_MARK', '''    # The outer HY2/WG link carries the private authenticated VLESS hop.
    if c.get("LINK_MODE") in ("direct-hy2","reverse-hy2"):
        import uuid
        ident=str(uuid.UUID(c["LINK_UUID"]))
        proxy.clear()
        proxy.update({"type":"vless","tag":"proxy","server":"10.77.0.2","server_port":19080,
                      "uuid":ident,"packet_encoding":"xudp"})
        if c.get("UDP_MODE")=="block": proxy["network"]="tcp"
    proxy["routing_mark"] = HY_MARK''')
    rep('  local dns uid hop port table=\'\'','  local dns uid hop port mark_rules table=\'\'')
    rep('  # Всё применяется одной транзакцией;', '''  if hytr_is_hy2; then
    mark_rules="meta mark $HY_MARK oifname \\"wg-hytr\\" ip daddr 10.77.0.2 tcp dport 19080 accept"
  else
    mark_rules="meta mark $HY_MARK ip daddr 127.0.0.1 tcp dport $SOCKS_PORT accept"$'\\n'"meta mark $HY_MARK ip daddr 127.0.0.1 meta l4proto udp accept"
  fi
  # Всё применяется одной транзакцией;''')
    rep('''    ct state established,related accept
    meta mark $HY_MARK ip daddr 127.0.0.1 tcp dport $SOCKS_PORT accept
    meta mark $HY_MARK ip daddr 127.0.0.1 meta l4proto udp accept
    meta mark $HY_MARK counter reject''','''    $mark_rules
    meta mark $HY_MARK counter reject
    ct state established,related accept''')
    rep('  py render client "$s" && TT_SB_VERSION="$(sb_version)" py render singbox "$s" || return 1',
        '  if ! hytr_is_hy2; then py render client "$s" || return 1; fi\n  TT_SB_VERSION="$(sb_version)" py render singbox "$s" || return 1')
    rep('  gw_units "$s" || return 1\n  cat <<EOF','''  gw_units "$s" || return 1
  if hytr_is_hy2; then
    sed -i 's/trusttunnel-client.service/hytr-transport.service/g' "$s/sing-box.service" || return 1
  fi
  cat <<EOF''')
    rep('trusttunnel-client.service|/etc/systemd/system/trusttunnel-client.service|644|root:root|daemon',
        '$(if ! hytr_is_hy2; then echo "trusttunnel-client.service|/etc/systemd/system/trusttunnel-client.service|644|root:root|daemon"; fi)')
    rep('trusttunnel_client.toml|$TTC_DIR/trusttunnel_client.toml|640|root:ttclient|restart:trusttunnel-client',
        '$(if ! hytr_is_hy2; then echo "trusttunnel_client.toml|$TTC_DIR/trusttunnel_client.toml|640|root:ttclient|restart:trusttunnel-client"; fi)')
    rep('unit_up trusttunnel-client 10 && unit_up sing-box 8','unit_up "$(hytr_unit)" 10 && unit_up sing-box 8')
    rep('nft list table inet tt_guard >/dev/null && nft list table inet hytr_guard','nft list table inet "$(hytr_guard_table)" >/dev/null && nft list table inet hytr_guard')
    rep('  section "3. Сервер TrustTunnel" "Используйте готовый зарубежный сервер, tt или hytr."',
        '  if hytr_is_hy2; then\n    section "3. Межсерверный транспорт" "$(cf LINK_MODE)"\n    hytr_link_check || die "Сначала запустите транспорт на обоих VPS"\n  else\n  section "3. Сервер TrustTunnel" "Используйте готовый зарубежный сервер, tt или hytr."')
    rep('  py ep pin || die "Не удалось определить IPv4 сервера"\n  section "4.','  py ep pin || die "Не удалось определить IPv4 сервера"\n  fi\n  section "4.')
    rep('  if [[ ! -x $TTC_DIR/trusttunnel_client ]]; then bin_install client "$TTC_PINNED" || die "TrustTunnel client не установлен"; fi',
        '  if ! hytr_is_hy2 && [[ ! -x $TTC_DIR/trusttunnel_client ]]; then bin_install client "$TTC_PINNED" || die "TrustTunnel client не установлен"; fi')
    rep('systemctl start trusttunnel-client sing-box','systemctl start "$(hytr_unit)" sing-box')
    rep('systemctl is-active sing-box trusttunnel-client tt-watchdog.timer','systemctl is-active sing-box "$(hytr_unit)" tt-watchdog.timer')
    rep('  kv "TrustTunnel" "$(ep_info)"','  kv "Транспорт" "$(ep_info)"')
    rep('sing-box trusttunnel-client && { nft delete table ip hytr_hop','sing-box "$(hytr_unit)" && { nft delete table ip hytr_hop')
    rep('systemctl enable --now trusttunnel-client sing-box && gw_apply','systemctl enable --now "$(hytr_unit)" sing-box && gw_apply')
    rep('(( fails == 2 || fails % 10 == 0 )) && systemctl restart trusttunnel-client','(( fails == 2 || fails % 10 == 0 )) && systemctl restart "$(hytr_unit)"')
    rep('  local u c\n  for u in https://1.1.1.1/cdn-cgi/trace','  local u c p=$SOCKS_PORT\n  if hytr_is_hy2; then p=$TEST_PORT; fi\n  for u in https://1.1.1.1/cdn-cgi/trace')
    rep('socks5h://127.0.0.1:$SOCKS_PORT" "$u"','socks5h://127.0.0.1:$p" "$u"')
    rep('udp_works() { py udp-test "$SOCKS_PORT"; }','udp_works() { if hytr_is_hy2; then py udp-test "$TEST_PORT"; else py udp-test "$SOCKS_PORT"; fi; }')
    rep('  if [[ $m == auto ]]; then if udp_works; then m=tunnel; else m=block; fi; fi',
        '  if [[ $m == auto ]]; then\n    if hytr_is_hy2 && [[ $(cf UDP_MODE tunnel) == block ]]; then gw_set UDP_MODE tunnel || return 1; fi\n    if udp_works; then m=tunnel; else m=block; fi\n  fi')
    rep('    gateway) [[ -s $HY_CONFIG && -s $ETC/hy-users.json && -s $ETC/endpoint.json && -s $ETC/endpoint.ip &&',
        '    gateway) if hytr_is_hy2; then [[ -s $HY_CONFIG && -s $ETC/hy-users.json && -x $SB_BIN && -s /etc/systemd/system/sing-box.service && -s /etc/hytr-link/meta.json ]]; return; fi\n      [[ -s $HY_CONFIG && -s $ETC/hy-users.json && -s $ETC/endpoint.json && -s $ETC/endpoint.ip &&')
    rep('      kv "TrustTunnel" "$(dot_state trusttunnel-client)"','      kv "Межсерверный транспорт" "$(dot_state "$(hytr_unit)") · $(cf LINK_MODE direct-tt)"')
    rep('mi 6 "Сменить сервер TrustTunnel"; mi 7 "Обновить закреплённый IP"',
        'if hytr_is_hy2; then mi 6 "Код подключения (на слушателе)"; mi 7 "Перезапустить транспорт"; else mi 6 "Сменить сервер TrustTunnel"; mi 7 "Обновить закреплённый IP"; fi')
    rep('for u in sing-box trusttunnel-client hytr-cert.timer','for u in sing-box "$(hytr_unit)" hytr-cert.timer')
    rep('for u in hytr_guard tt_guard;','for u in hytr_guard "$(hytr_guard_table)";')
    rep('if yesno "Российские ресурсы напрямую, остальное через TrustTunnel?" y','if yesno "Российские ресурсы напрямую, остальное через межсерверный туннель?" y')
    rep('  note "Клиенты → Hysteria2 → шлюз → TrustTunnel → зарубежный сервер → Интернет"',
        '  note "Клиенты → Hysteria2 → шлюз → межсерверный туннель → зарубежный сервер → Интернет"')
    # Replace inherited install hint, not the existing direct TrustTunnel implementation.
    rep('    "1. Зарубежный сервер TrustTunnel (server). Если он уже работает, переустановка не нужна."',
        '    "1. Direct TrustTunnel: сначала VPS-2. Hysteria2: сначала слушатель, затем узел по коду."')
    # Use the independent local update channel. Never install a HYT release over HYTR.
    extra='''\nself_update() { warn "HYTR alpha: обновление только проверенным автономным установщиком; автоматический релиз ещё не опубликован."; return 1; }
gw_guard() { if hytr_is_hy2; then nft -f /etc/hytr-link/guard.nft; else hytr_tt_guard; fi; }
ep_info() { if hytr_is_hy2; then printf '%s · 10.77.0.2:19080' "$(cf LINK_MODE)"; else hytr_tt_ep_info; fi; }
gw_update_client() { if hytr_is_hy2; then note "Hysteria2 закреплена на 2.8.2"; else hytr_tt_update_client "$@"; fi; }
'''
    link=(ROOT/"hytr/link.sh").read_text()
    code=(ROOT/"hytr/link.py").read_text().rstrip()
    if "HYTR_LINK_PY_EOF" in code.splitlines(): raise ValueError("Unsafe heredoc marker")
    rep('\nmain "$@"\n','\n'+extra+'\n'+link+'\nhytr_link_python() {\n  cat <<\'HYTR_LINK_PY_EOF\'\n'+code+'\nHYTR_LINK_PY_EOF\n}\nmain "$@"\n')
    # Ensure Python module is compiled and installed with the new content fingerprint.
    start="  cat <<'HYTR_PY_EOF'\n"
    if start not in s: start="  cat <<'HYTR_PY_EOF'\n" # actual original heredoc uses two spaces
    py=s.split(start,1)[1].split("\nHYTR_PY_EOF\n",1)[0]+"\n"
    compile(py,"tt.py","exec")
    compile(code,"link.py","exec")
    s=re.sub(r"(?m)^PY_SHA=[a-f0-9]+$", "PY_SHA="+hashlib.sha256(py.encode()).hexdigest()[:16],s,count=1)
    p=ROOT/"dist/hytr.sh"
    p.write_text(s);p.chmod(0o755)
    subprocess.run(["bash","-n",str(p)],check=True)
    print("HYTR built:",p,hashlib.sha256(p.read_bytes()).hexdigest())
if __name__=="__main__": main()
