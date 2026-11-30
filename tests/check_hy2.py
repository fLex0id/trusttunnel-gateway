"""Real Hysteria2/Salamander -> original sing-box policy -> TrustTunnel test."""
import contextlib
import http.server
import json
import os
import pathlib
import pwd
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import urlsplit, parse_qs

from check_trusttunnel import ROOT, tt, Handler, MARKER, process, wait_tcp, run, stop
from check_gateway import ORIGIN, CLIENT_NS, ORIGIN_NS, PORT, ns, setup_network, setup_gateway_rules


def client_curl(url, port=11080, timeout=8):
    return subprocess.run(ns(CLIENT_NS, "curl", "-q", "--noproxy", "", "-x", f"socks5h://127.0.0.1:{port}",
                             "--connect-timeout", "3", "--max-time", str(timeout), "-fsS", url),
                          capture_output=True, timeout=timeout+4)


def client_config(directory, settings, pem, port, bad=None):
    tls = {"enabled": True, "server_name": "wrong.test" if bad=="tls" else "vpn.test",
           "certificate_path": pem, "insecure": False}
    hy = {"type":"hysteria2","tag":"hy","server":"198.51.100.1","server_port":18446,
          "password": "x"*64 if bad=="password" else settings["users"]["ci"],
          "obfs":{"type":"salamander","password":"x"*64 if bad=="obfs" else settings["obfs"]},
          "tls":tls}
    c = {"log":{"level":"warn"}, "inbounds":[{"type":"mixed","tag":"local","listen":"127.0.0.1","listen_port":port}],
         "outbounds":[hy],"route":{"final":"hy"}}
    if bad is None:
        c["inbounds"] += [{"type":"direct","tag":"dns-test","listen":"127.0.0.1","listen_port":1053,
                            "override_address":"1.1.1.1","override_port":53},
                          {"type":"direct","tag":"udp-test","listen":"127.0.0.1","listen_port":1054,
                            "override_address":ORIGIN,"override_port":18083}]
    p = directory / f"hy-client-{port}.json"
    p.write_text(json.dumps(c))
    return p


def check_dns():
    for name, expected in (("foreign.test","203.0.113.8"),("direct.test","203.0.113.9"),("blocked.test","203.0.113.8")):
        for proto in ([], ["+tcp"]):
            result=subprocess.check_output(ns(CLIENT_NS,"dig","@127.0.0.1","-p","1053",name,"A","+short",
                                              "+time=4","+tries=1",*proto),text=True,timeout=10)
            assert result.strip()==expected,(name,proto,result)
        print("HY2 DNS",name,expected,"(UDP and TCP)",flush=True)


def hy2_test(d, stack, sb, pem, key, endpoint):
    # The gateway service runs as a dedicated user with the original sing-box group.
    user=pwd.getpwnam("tthy2")
    binpath=d/"sing-box"
    shutil.copy2(sb,binpath)
    binpath.chmod(0o755)
    run("setcap","cap_net_admin,cap_net_bind_service+ep",str(binpath))
    hy=d/"hy"
    script = """
source "$1/extras/tt-hy2.sh"
BASE=$2/config.json
DIR=$2/hy
SB=$2/sing-box
CA_BUNDLE=$3
validate_cert vpn.test "$3" "$4"
! validate_cert wrong.test "$3" "$4" || exit 3
init_state vpn.test 18446 ci "$3" "$4"
render_config "$DIR/config.json"
chown root:sing-box "$DIR/config.json"
chmod 640 "$DIR/config.json"
runuser -u tthy2 -- "$SB" check -c "$DIR/config.json"
guard
guard
show_client ci >"$2/uri"
"""
    run("bash","-c",script,"test",str(ROOT),str(d),pem,key)
    assert (hy/"settings.json").stat().st_mode & 0o777==0o600
    settings=json.loads((hy/"settings.json").read_text())
    base=json.loads((d/"config.json").read_text())
    generated=json.loads((hy/"config.json").read_text())
    assert generated["dns"]==base["dns"]
    expected=json.loads(json.dumps(base["outbounds"]))
    next(o for o in expected if o["tag"]=="proxy")["routing_mark"]=0x54544832
    assert generated["outbounds"]==expected
    assert generated["route"]["rule_set"]==base["route"]["rule_set"]
    assert generated["inbounds"][0]["obfs"]["type"]=="salamander"
    uri=urlsplit((d/"uri").read_text().strip())
    query=parse_qs(uri.query)
    assert uri.username==settings["users"]["ci"] and query["obfs-password"]==[settings["obfs"]] and query["insecure"]==["0"]
    # A direct fixture accessible after stopping the foreign endpoint.
    run(*ns(ORIGIN_NS,"ip","address","add","203.0.113.9/32","dev","lo"))
    run("ip","route","add","203.0.113.9/32","via",ORIGIN)
    (d/"marker").write_bytes(MARKER)
    stack.enter_context(process(ns(ORIGIN_NS,sys.executable,"-m","http.server","18082","--bind","203.0.113.9",
                                   "--directory",str(d)),d/"direct-origin.log"))
    # Generic UDP echo, distinct from DNS. No public internet is involved.
    echo="import socket; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(('192.0.2.2',18083));\nwhile True:\n d,a=s.recvfrom(65535); s.sendto(d,a)"
    stack.enter_context(process(ns(ORIGIN_NS,sys.executable,"-c",echo),d/"udp-origin.log"))
    h=stack.enter_context(process([str(binpath),"run","-c",str(hy/"config.json")],d/"hy-server.log",
                                   user=user.pw_uid,group=user.pw_gid,cwd=str(d)))
    cfg=client_config(d,settings,pem,11080)
    run(str(binpath),"check","-c",str(cfg))
    c=stack.enter_context(process(ns(CLIENT_NS,str(binpath),"run","-c",str(cfg)),d/"hy-client.log"))
    for _ in range(8):
        result=client_curl("http://"+ORIGIN+":18081/")
        if result.returncode==0 and result.stdout==MARKER: break
        if h.poll() is not None or c.poll() is not None: raise RuntimeError("HY2 process exited")
        time.sleep(.5)
    else: raise RuntimeError("HY2 path failed: "+result.stderr.decode(errors="replace"))
    print("Hysteria2 Salamander UDP -> original policy -> TrustTunnel: OK",flush=True)
    check_dns()
    result=client_curl("http://direct.test:18082/marker")
    assert result.returncode==0 and result.stdout==MARKER, result.stderr
    # Authenticated clients cannot access the gateway-local TCP listeners.
    assert client_curl("http://198.51.100.1:18080/",timeout=3).returncode!=0
    assert client_curl("http://127.0.0.1:1080/",timeout=3).returncode!=0
    for i,bad in enumerate(("password","obfs","tls"),11081):
        cfg=client_config(d,settings,pem,i,bad)
        with process(ns(CLIENT_NS,str(binpath),"run","-c",str(cfg)),d/f"bad-{bad}.log") as bad_client:
            time.sleep(.3)
            assert client_curl("http://"+ORIGIN+":18081/",i,3).returncode!=0,bad
            assert bad_client.poll() is None,bad
        print("HY2 rejected invalid",bad,flush=True)
    # Verify a real generic UDP payload across both tunnels. This also detects SOCKS relay restrictions.
    send="import socket; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.settimeout(8); s.sendto(b'udp-ci',('127.0.0.1',1054)); assert s.recv(64)==b'udp-ci'"
    try:
        run(*ns(CLIENT_NS,sys.executable,"-c",send))
    except subprocess.CalledProcessError:
        run("nft","list","table","inet","tt_hy2_guard")
        run("nft","list","table","inet","tt_guard")
        run("ss","-lunp")
        raise
    print("HY2 generic UDP echo through TrustTunnel: OK",flush=True)
    stop(endpoint)
    assert client_curl("http://"+ORIGIN+":18081/",timeout=5).returncode!=0,"fallback leak"
    result=client_curl("http://direct.test:18082/marker")
    assert result.returncode==0 and result.stdout==MARKER,"direct route lost"
    print("Endpoint stopped: foreign fails closed, domestic remains available",flush=True)
    run("nft","list","table","ip","tt_tproxy")
    print("Original WireGuard firewall unchanged",flush=True)


def main(bins):
    endpoint = str(bins / "trusttunnel_endpoint")
    sb = str(bins / "sing-box")
    user = pwd.getpwnam("ttclient")
    with tempfile.TemporaryDirectory(prefix="tt-gateway-ci-") as raw, contextlib.ExitStack() as stack:
        d = pathlib.Path(raw)
        d.chmod(0o755)
        client = d / "trusttunnel_client"
        shutil.copy2(bins / "trusttunnel_client", client)
        client.chmod(0o755)
        # All network interfaces and policy rules are local to the outer namespace.
        for space in (ORIGIN_NS, CLIENT_NS):
            stack.callback(subprocess.run, ["ip", "netns", "del", space], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        setup_network(d, "openvpn")
        etc = d / "etc"
        etc.mkdir()
        tt.ETC = str(etc)
        tt.CONF = str(etc / "tt.conf")
        tt.TT_DIR = str(d)
        tt.CREDS = str(d / "credentials.toml")
        tt.DENY_LIST = str(etc / "deny.list")
        tt.EP_FILE = str(etc / "endpoint.json")
        tt.PIN_FILE = str(etc / "endpoint.ip")
        tt.EXC_DIRECT = str(etc / "ru-direct.list")
        tt.EXC_PROXY = str(etc / "ru-proxy.list")
        tt.RULES_DIR = str(d / "rules")
        os.mkdir(tt.RULES_DIR)
        cert = etc / "certs" / "vpn.test"
        cert.mkdir(parents=True)
        pem, key = str(cert / "fullchain.pem"), str(cert / "privkey.pem")
        run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
            "-subj", "/CN=vpn.test", "-addext", "subjectAltName=DNS:vpn.test,IP:" + ORIGIN,
            "-keyout", key, "-out", pem, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        tt.write_file(tt.CONF, 'DOMAIN="vpn.test"\nPORT="18443"\nPIN_MODE="pin"\n', 0o600)
        load_conf = tt.load_conf
        tt.load_conf = lambda: load_conf(tt.CONF)
        tt.creds_save([{"username": "ci", "password": "ci-only-password"}])
        tt.render_server(str(d))
        vpn = d / "vpn-test.toml"
        vpn.write_text((d / "vpn.toml").read_text().replace("allow_private_network_connections = false",
                                                             "allow_private_network_connections = true"))
        ep = tt.endpoint_from_toml(subprocess.check_output(
            [endpoint, str(d / "vpn.toml"), str(d / "hosts.toml"), "-c", "ci",
             "-a", "127.0.0.1:18443", "--format", "toml"], text=True, timeout=20))
        ep["upstream_protocol"] = "http2"
        tt.ep_save(ep)
        tt.ep_cmd(["pin"])
        tt.render_client(str(d))
        os.chown(d / "trusttunnel_client.toml", 0, user.pw_gid)
        (d / "trusttunnel_client.toml").chmod(0o640)
        (d / "wg0.conf").write_text("Address = 10.11.42.1/24\n")
        for kind, tag, _ in tt.RU_SETS:
            if kind == "ip":
                continue
            names = ["direct.test", "blocked.test"] if tag == "geosite-category-ru" else (
                ["blocked.test"] if kind == "guard" else [tag + ".test"])
            source = d / (tag + ".json")
            source.write_text(json.dumps({"version": 3, "rules": [{"domain_suffix": names}]}))
            run(sb, "rule-set", "compile", "--output", str(pathlib.Path(tt.RULES_DIR) / (tag + ".srs")), str(source))
        cfg = tt.build_singbox({"RU_DIRECT": "1", "RU_GEOIP": "0", "RU_GUARD": "1", "RU_SUFFIX": "0",
                                "DOH": "custom", "DOH_URL": "https://" + ORIGIN + ":18444/dns-query",
                                "RU_DNS": "custom", "RU_DNS_CUSTOM": ORIGIN})
        # Test-only trust anchor. Production configuration retains normal CA verification.
        for resolver in cfg["dns"]["servers"]:
            if resolver["tag"] == "dns-remote":
                resolver["tls"]["certificate_path"] = pem
        (d / "config.json").write_text(json.dumps(cfg))
        run(sb, "check", "-c", str(d / "config.json"))
        setup_gateway_rules(d)
        origin = stack.enter_context(process(ns(ORIGIN_NS, sys.executable, str(ROOT / "tests/check_gateway.py"), "--origin", pem, key), d / "origin.log"))
        for _ in range(50):
            try:
                with socket.create_connection((ORIGIN, 18081), timeout=.2):
                    break
            except OSError:
                time.sleep(.1)
        else:
            raise RuntimeError("origin unavailable")
        decoy = http.server.ThreadingHTTPServer(("127.0.0.1", tt.DECOY_PORT), Handler)
        threading.Thread(target=decoy.serve_forever, daemon=True).start()
        stack.callback(decoy.server_close)
        stack.callback(decoy.shutdown)
        server = stack.enter_context(process([endpoint, str(vpn), str(d / "hosts.toml")], d / "server.log"))
        wait_tcp(PORT, server)
        cli = stack.enter_context(process([str(client), "--config", str(d / "trusttunnel_client.toml")],
                                          d / "client.log", user=user.pw_uid, group=user.pw_gid, cwd=str(d)))
        wait_tcp(1080, cli)
        proxy = stack.enter_context(process([sb, "run", "-c", str(d / "config.json")], d / "singbox.log"))
        wait_tcp(18080, proxy)
        hy2_test(d, stack, sb, pem, key, server)


if __name__ == "__main__":
    main(pathlib.Path(sys.argv[1]))
