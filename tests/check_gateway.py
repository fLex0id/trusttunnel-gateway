"""Run the built gateway policy in disposable Linux network namespaces."""
import base64
import contextlib
import http.server
import json
import os
import pathlib
import pwd
import shutil
import socket
import socketserver
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit

from check_trusttunnel import ROOT, tt, Handler, MARKER, process, wait_tcp, run, stop

ORIGIN = "192.0.2.2"
CLIENT_NS = "tt-ci-client"
ORIGIN_NS = "tt-ci-origin"
PORT = 18443


def dns_response(data, address):
    if len(data) < 17:
        raise ValueError("short DNS query")
    end = 12
    while data[end]:
        end += 1 + data[end]
    end += 5
    question = data[12:end]
    return (data[:2] + struct.pack("!HHHHH", 0x8180, 1, 1, 0, 0) +
            question + b"\xc0\x0c" + struct.pack("!HHIH", 1, 1, 30, 4) + socket.inet_aton(address))


class UDPHandler(socketserver.BaseRequestHandler):
    def handle(self):
        data, sock = self.request
        sock.sendto(dns_response(data, "203.0.113.9"), self.client_address)


class DoH(http.server.BaseHTTPRequestHandler):
    def reply(self, data):
        response = dns_response(data, "203.0.113.8")
        self.send_response(200)
        self.send_header("Content-Type", "application/dns-message")
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)

    def do_POST(self):
        self.reply(self.rfile.read(int(self.headers["Content-Length"])))

    def do_GET(self):
        encoded = parse_qs(urlsplit(self.path).query)["dns"][0]
        self.reply(base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4)))

    def log_message(self, *_):
        pass


def serve_origin(cert, key):
    servers = [
        http.server.ThreadingHTTPServer((ORIGIN, 18081), Handler),
        socketserver.UDPServer((ORIGIN, 53), UDPHandler),
        http.server.ThreadingHTTPServer((ORIGIN, 18444), DoH),
    ]
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert, key)
    servers[2].socket = ctx.wrap_socket(servers[2].socket, server_side=True)
    for server in servers[:-1]:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    servers[-1].serve_forever()


def ns(name, *args):
    return ["ip", "netns", "exec", name, *args]


def setup_network(directory, transport="wireguard"):
    for name in (CLIENT_NS, ORIGIN_NS):
        run("ip", "netns", "add", name)
        run(*ns(name, "ip", "link", "set", "lo", "up"))
    for name, local, remote, net, space in [
        ("tte", "tte0", "tte1", "192.0.2", ORIGIN_NS),
        ("ttc", "ttc0", "ttc1", "198.51.100", CLIENT_NS),
    ]:
        run("ip", "link", "add", local, "type", "veth", "peer", "name", remote)
        run("ip", "link", "set", remote, "netns", space)
        run("ip", "address", "add", net + ".1/24", "dev", local)
        run("ip", "link", "set", local, "up")
        run(*ns(space, "ip", "address", "add", net + ".2/24", "dev", remote))
        run(*ns(space, "ip", "link", "set", remote, "up"))
    # TrustTunnel monitors default-route availability; this route stays isolated.
    run("ip", "route", "add", "default", "via", ORIGIN, "dev", "tte0")
    if transport == "openvpn":
        run("ip", "-6", "address", "add", "2001:db8:1::1/64", "dev", "ttc0", "nodad")
        run(*ns(CLIENT_NS, "ip", "-6", "address", "add", "2001:db8:1::2/64", "dev", "ttc1", "nodad"))
        run(*ns(CLIENT_NS, "ip", "-6", "route", "add", "default", "via", "2001:db8:1::1"))
        run("ip", "-6", "address", "add", "2001:db8:2::1/64", "dev", "tte0", "nodad")
        run(*ns(ORIGIN_NS, "ip", "-6", "address", "add", "2001:db8:2::2/64", "dev", "tte1", "nodad"))
        run(*ns(CLIENT_NS, "ip", "route", "add", "default", "via", "198.51.100.1"))
        run("sysctl", "-qw", "net.ipv4.ip_forward=0", "net.ipv6.conf.all.forwarding=0")
        return
    keys = []
    for name in ("gw", "client"):
        path = directory / (name + ".key")
        key = subprocess.check_output(["wg", "genkey"], timeout=5)
        path.write_bytes(key)
        path.chmod(0o600)
        pub = subprocess.check_output(["wg", "pubkey"], input=key, timeout=5).decode().strip()
        keys.append((key, pub))
    run("ip", "link", "add", "wg0", "type", "wireguard")
    run("wg", "set", "wg0", "private-key", "/dev/stdin", "listen-port", "51820",
        "peer", keys[1][1], "allowed-ips", "10.11.42.2/32", input=keys[0][0])
    run("ip", "address", "add", "10.11.42.1/24", "dev", "wg0")
    run("ip", "link", "set", "wg0", "up")
    run(*ns(CLIENT_NS, "ip", "link", "add", "wg0", "type", "wireguard"))
    run(*ns(CLIENT_NS, "wg", "set", "wg0", "private-key", "/dev/stdin", "peer", keys[0][1],
            "endpoint", "198.51.100.1:51820", "allowed-ips", "0.0.0.0/0"), input=keys[1][0])
    run(*ns(CLIENT_NS, "ip", "address", "add", "10.11.42.2/24", "dev", "wg0"))
    run(*ns(CLIENT_NS, "ip", "link", "set", "wg0", "up"))
    run(*ns(CLIENT_NS, "ip", "route", "add", "default", "dev", "wg0"))
    run("sysctl", "-qw", "net.ipv4.ip_forward=0", "net.ipv6.conf.all.forwarding=0")


def setup_gateway_rules(directory):
    # Source the actual built artifact, not a second implementation.
    script = """
set -uo pipefail
source <(sed '$d' "$1/dist/tt.sh")
TTC_DIR=$2
WG_CONF_PATH=$2/wg0.conf
SB_CONF_PATH=$2/config.json
MODULE=$2/embedded.py
py_source >"$MODULE"
cmp -s "$MODULE" "$1/src/py/tt.py" || exit 2
py() { python3 "$MODULE" "$@"; }
gw_guard && gw_rules up && gw_rules up
"""
    run("bash", "-c", script, "test", str(ROOT), str(directory))


def client_curl(url):
    return subprocess.run(ns(CLIENT_NS, "curl", "-q", "--proxy", "", "--connect-timeout", "3",
                             "--max-time", "8", "-fsS", url),
                          capture_output=True, timeout=12)


def check_dns(dns_server="10.11.42.1"):
    for name, expected in (("foreign.test", "203.0.113.8"), ("direct.test", "203.0.113.9"),
                           ("blocked.test", "203.0.113.8")):
        for proto in ([], ["+tcp"]):
            result = subprocess.check_output(ns(CLIENT_NS, "dig", "@" + dns_server, name, "A", "+short",
                                                "+time=4", "+tries=1", *proto), text=True, timeout=10)
            assert result.strip() == expected, (name, proto, result, expected)
        print("DNS", name, expected, "(UDP and TCP)", flush=True)


def main(bins, transport="wireguard"):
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
        setup_network(d, transport)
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
        if transport == "openvpn":
            from check_openvpn import setup_openvpn
            setup_openvpn(d, stack)
        origin = stack.enter_context(process(ns(ORIGIN_NS, sys.executable, __file__, "--origin", pem, key), d / "origin.log"))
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
        for _ in range(8):
            result = client_curl("http://" + ORIGIN + ":18081/")
            if result.returncode == 0 and result.stdout == MARKER:
                break
            time.sleep(.4)
        else:
            raise RuntimeError("WireGuard/TPROXY path failed: " + result.stderr.decode(errors="replace"))
        print(transport + " -> TPROXY -> sing-box -> TrustTunnel: OK", flush=True)
        check_dns("10.11.43.1" if transport == "openvpn" else "10.11.42.1")
        assert client_curl("http://198.51.100.1:14205/").returncode != 0
        print("External TPROXY port denied", flush=True)
        stop(server)
        assert client_curl("http://" + ORIGIN + ":18081/").returncode != 0, "fallback leak"
        # Deliberately test the independent kernel fail-closed layer.
        if transport == "openvpn":
            run("nft", "delete", "table", "ip", "tt_ovpn")
            run("nft", "delete", "table", "inet", "tt_ovpn_filter")
            run("nft", "list", "table", "ip", "tt_tproxy")
        else:
            run("nft", "delete", "table", "ip", "tt_tproxy")
        assert client_curl("http://" + ORIGIN + ":18081/").returncode != 0, "forwarding leak"
        print("Endpoint stopped and TPROXY removed: no direct forwarding", flush=True)


if __name__ == "__main__":
    if sys.argv[1] == "--origin":
        serve_origin(sys.argv[2], sys.argv[3])
    else:
        main(pathlib.Path(sys.argv[1]))
