#!/usr/bin/env python3
"""Build a standalone Hysteria2 + TrustTunnel edition from the shared audited sources."""
import hashlib
import pathlib
import re
ROOT = pathlib.Path(__file__).resolve().parents[1]
def read(path):
    return (ROOT / path).read_text(encoding="utf-8")
def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError("Shared source changed: " + old[:80])
    return text.replace(old, new, 1)
def func(text, name):
    lines = text.splitlines(keepends=True)
    start = next(i for i, line in enumerate(lines) if line.startswith(name + "() {"))
    if re.search(r"}\s*(?:#.*)?$", lines[start]):
        return lines[start]
    limit = next((i for i in range(start+1, len(lines)) if re.match(r"[A-Za-z_][A-Za-z0-9_]*\(\) \{", lines[i])), len(lines))
    end = next(i for i in range(limit-1, start, -1) if lines[i].rstrip() == "}")
    return "".join(lines[start:end+1])
def rename_hints(text, pairs):
    for old, new, count in pairs:
        if text.count(old) != count:
            raise ValueError("Shared source changed: " + old[:80])
        text = text.replace(old, new)
    return text
def heredoc(name, text, tag):
    assert tag not in text.splitlines()
    return f"{name}() {{\n  cat <<'{tag}'\n{text.rstrip()}\n{tag}\n}}\n"
def main():
    ver = read("hyt/VERSION").strip()
    assert re.fullmatch(r"\d+\.\d+\.\d+", ver)
    py = read("src/py/tt.py")
    py = replace_once(py, "def build_singbox(c):", "def build_base_singbox(c):")
    # Keep one shared routing implementation, replacing only the ingress.
    py = replace_once(py, '        else:\n            try:\n                ep = endpoint_from_toml(read_text(src))', '        elif src.startswith("tt://"):\n            ep = hy_decode_deeplink(src)\n        else:\n            try:\n                ep = endpoint_from_toml(read_text(src))')
    py = replace_once(py, 'src = (args[1] if len(args) > 1 else "").strip()', 'src = (sys.stdin.read(65537) if len(args) > 1 and args[1] == "-" else (args[1] if len(args) > 1 else "")).strip()\n        if len(src) > 65536: die("Слишком длинный ключ")')
    py = replace_once(py, 'data = zlib.decompress(base64.urlsafe_b64decode(raw + "=" * (-len(raw) % 4))).decode("utf-8")', 'dec = zlib.decompressobj()\n                data = dec.decompress(base64.urlsafe_b64decode(raw + "=" * (-len(raw) % 4)), 262145).decode("utf-8")\n                if not dec.eof or dec.unused_data or len(data) > 262144: raise ValueError("invalid key size")')
    py = replace_once(py, 'die("не удалось прочитать %s: %s" % (src, exc.strerror))', 'die("не удалось прочитать экспорт: %s" % exc.strerror)')
    py = replace_once(py, 'die("файл %s — не экспорт TrustTunnel (%s)" % (src, exc))', 'die("файл не является экспортом TrustTunnel")')
    py = replace_once(py, 'COMMANDS = {', read("hyt/ingress.py") + "\n\nCOMMANDS = {\n    'hy': hy_cmd,")
    py = rename_hints(py, [
        ("(на сервере: tt → Ключ для шлюза)", "(на сервере: hyt key ИМЯ)", 1),
        ("выполните tt repin", "выполните hyt repin", 2),
        ("обновите списки: tt ru update", "обновите списки: hyt ru update", 1),
        ("changes become active after tt ru update", "changes become active after hyt ru update", 1)])
    py = replace_once(py, '        ep = {k: v for k, v in ep.items() if k in EP_KEYS}', '        if not isinstance(ep, dict): die("некорректные параметры сервера")\n        ep = {k: v for k, v in ep.items() if k in EP_KEYS}')
    ui = read("src/lib/ui.sh")
    # Keep TT unchanged: correct HYT's interactive and noninteractive numeric/default handling.
    ui = replace_once(ui, 'if [[ -n $_ud ]] && [[ -z $_ure || $_ud =~ $_ure ]]; then', 'if [[ -n $_ud ]] && [[ -z $_ure || $_ud =~ $_ure ]] && { [[ -z $_uf ]] || "$_uf" "$_ud"; }; then')
    ui = replace_once(ui, 'if [[ $_ua =~ ^[0-9]+$ ]] && (( _ua >= 1 && _ua <= ${#_ukeys[@]} )); then', 'if [[ $_ua =~ ^[0-9]{1,6}$ ]] && (( 10#$_ua >= 1 && 10#$_ua <= ${#_ukeys[@]} )); then\n      _ua=$((10#$_ua))')
    ui = replace_once(ui, 'if [[ $_pa =~ ^[0-9]+$ ]] && (( _pa >= 1 && _pa <= $# )); then _pa=${!_pa}; fi', 'if [[ $_pa =~ ^[0-9]{1,6}$ ]] && (( 10#$_pa >= 1 && 10#$_pa <= $# )); then _pa=$((10#$_pa)); _pa=${!_pa}; fi')
    core = read("src/lib/core.sh").replace("BIN=/usr/local/sbin/tt\n", "BIN=/usr/local/sbin/hyt\n")
    # Firewall and update ownership is handled by the edition-specific code.
    for name in ("fw_open","fw_close","self_update","verify_script"):
        core = replace_once(core,func(core,name),"")
    core = core.replace("ufw status 2>/dev/null", "LC_ALL=C ufw status 2>/dev/null")
    srv = read("src/lib/server.sh")
    # HYT only: choose the foreign endpoint port before checking listeners.
    # Shared TT source and all gateway behavior stay unchanged.
    srv = replace_once(srv, 'srv_port() { cf PORT 443; }\n', '''srv_port() { cf PORT 443; }
srv_port_suffix() { [[ $1 == 443 ]] || printf ':%s' "$1"; return 0; }
srv_valid_port() {
  v_port "$1" && (( 10#$1 != 80 && 10#$1 != DECOY_PORT && 10#$1 != 1987 ))
}
srv_select_port() {
  section "Порт зарубежного сервера" "TrustTunnel слушает выбранный порт TCP и UDP. По умолчанию 443." "80/tcp нужен для ACME; 8008 и 1987 — внутренние порты."
  local default_port
  default_port=$(cf PORT 443)
  if [[ -n ${PORT:-} ]]; then
    srv_valid_port "$PORT" || die "Недопустимый порт TrustTunnel: $PORT"
  else
    PORT=
    ask PORT "Порт TrustTunnel (TCP + UDP)" "$default_port" "" "Порт 1–65535, кроме 80, 8008 и 1987" srv_valid_port
  fi
  PORT=$((10#$PORT))
}
''')
    srv = replace_once(srv, '  for p in 80 443; do', '  for p in 80 "$PORT"; do')
    srv = replace_once(srv, 'Порты 80 и 443 нужны серверу', 'Порты 80 и $PORT нужны серверу')
    srv = replace_once(srv, '  who=$(port_users udp 443)', '  who=$(port_users udp "$PORT")')
    srv = replace_once(srv, 'Порт 443/udp занят', 'Порт $PORT/udp занят')
    srv = replace_once(srv, '  ok "Порты 80 и 443 свободны"', '  ok "Проверка портов 80/tcp и $PORT tcp+udp завершена"')
    srv = replace_once(srv, '  srv_preflight_ports\n  srv_questions', '  srv_select_port\n  srv_preflight_ports\n  srv_questions')
    srv = replace_once(srv, '  local ip r existing t dd p ac', '  local ip r existing t dd ac')
    srv = replace_once(srv, '  PORT=${PORT:-$(cf PORT 443)}; THEME=', '  THEME=')
    srv = replace_once(srv, 'Дополнительные параметры (порт, сайт-заглушка, сертификаты)?', 'Дополнительные параметры (сайт-заглушка, сертификаты)?')
    srv = replace_once(srv, '    section "Порт" "443 — как у любого сайта. Другой порт заметнее."\n'
        '    p=$PORT; PORT=; ask PORT "Порт" "$p" "" "Число от 1 до 65535" v_port; PORT=$((10#$PORT))\n', '')
    # The decoy redirect and displayed website URL must include a non-default port.
    srv = replace_once(srv, r'https://\$host\$request_uri', r'https://\$host$(srv_port_suffix "$(srv_port)")\$request_uri')
    srv = replace_once(srv, 'https://$(cf DECOY_DOMAIN "$(srv_domain)") в браузере', 'https://$(cf DECOY_DOMAIN "$(srv_domain)")$(srv_port_suffix "$(srv_port)") в браузере')
    srv = replace_once(srv, 'chk "https://$d открывается', 'chk "https://$d$(srv_port_suffix "$(srv_port)") открывается')
    srv = replace_once(srv, 'https://${DECOY_DOMAIN:-$DOMAIN} · тема:', 'https://${DECOY_DOMAIN:-$DOMAIN}$(srv_port_suffix "$PORT") · тема:')
    srv = replace_once(srv, 'https://${DECOY_DOMAIN:-$DOMAIN} — обычный сайт', 'https://${DECOY_DOMAIN:-$DOMAIN}$(srv_port_suffix "$PORT") — обычный сайт')
    srv = replace_once(srv, 'fw_open 80/tcp "$PORT/tcp" "$PORT/udp"; ok', 'fw_open 80/tcp "$PORT/tcp" "$PORT/udp" || die "Не удалось открыть порты"; ok')
    srv = replace_once(srv, 'fw_close "$(srv_port)/tcp" "$(srv_port)/udp"', 'fw_close "$(srv_port)/tcp" "$(srv_port)/udp" 80/tcp || return 1')
    srv = replace_once(srv, "pkg_install qrencode || true", "pkg_install qrencode || return 1")
    # Self-signed fixture has no renewal timer; do not include nonexistent files.
    srv = replace_once(srv, "tt-cert.service|/etc/systemd/system/tt-cert.service|644|root:root|daemon\n"
        "tt-cert.timer|/etc/systemd/system/tt-cert.timer|644|root:root|restart:tt-cert.timer\n",
        '$([[ -f $s/tt-cert.service ]] && printf "%s\\n" "tt-cert.service|/etc/systemd/system/tt-cert.service|644|root:root|daemon" "tt-cert.timer|/etc/systemd/system/tt-cert.timer|644|root:root|restart:tt-cert.timer")\n')
    gw = read("src/lib/gateway.sh")
    names = """onoff ep_host ep_info doh_name ru_dns_name dns_explain_tunnel dns_explain_ru pick_doh v_ru_custom pick_ru_dns gw_exit_ip gw_apply gw_set gw_guard ru_count ru_fetch ru_active_dir ru_gc ru_download ru_update ru_enable ru_disable norm_dom ru_exc_change ru_exc_add ru_exc_del ru_exc_list ru_status tunnel_alive watchdog endpoint_rollback gw_repin udp_works gw_udp sb_install sb_version gw_update_client gw_update_singbox""".split()
    shared = "\n".join(func(gw,n) for n in names)
    core = rename_hints(core, [("Меняйте через tt (меню) — после правки вручную выполните: tt apply",
                                "Меняйте командами hyt — после правки вручную выполните: hyt apply", 1)])
    srv = rename_hints(srv, [
        ("(на готовом шлюзе: tt → Сменить сервер)", "(на готовом шлюзе: hyt endpoint)", 1),
        ("Показать снова: tt key $1", "Показать снова: hyt key $1", 1),
        ("(обновление — в меню tt)", "(обновление — hyt components)", 1),
        ("Проверьте состояние: tt status", "Проверьте состояние: hyt status", 1),
        ('kv "Управление" "tt"', 'kv "Управление" "hyt"', 1),
        ("Для шлюза: tt key ИМЯ", "Для шлюза: hyt key ИМЯ", 1)])
    shared = rename_hints(shared, [('warn "tt guard:', 'warn "hyt guard:', 1)])
    overlay = read("hyt/main.sh") + "\n" + read("hyt/certificates.sh") + "\n" + read("hyt/menu.sh")
    out = "#!/usr/bin/env bash\n# hyt: standalone Hysteria2 + TrustTunnel\nset -uo pipefail\nexport PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\numask 022\n"
    out += "SELF_VERSION=" + ver + "\nPY_SHA=" + hashlib.sha256(py.encode()).hexdigest()[:16] + "\n"
    out += "\n".join((ui,core,srv,shared,overlay,heredoc("py_source",py,"HYT_PY_EOF"),heredoc("gpg_key",read("src/keys/adguard-trusttunnel.asc"),"HYT_GPG_EOF"),'main "$@"\n'))
    dest = ROOT / "dist"
    dest.mkdir(exist_ok=True)
    p = dest / "hyt.sh"
    p.write_text(out, encoding="utf-8")
    p.chmod(0o755)
    (dest/"hyt.sh.sha256").write_text(hashlib.sha256(p.read_bytes()).hexdigest()+"  hyt.sh\n")
    print("Built hyt", ver, len(out), "characters")
if __name__=="__main__":
    main()
