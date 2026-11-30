"""Real endpoint/client smoke test in an isolated Linux network namespace.

The fixture permits private egress only in a test copy of the server config.
"""
import contextlib
import http.server
import importlib.util
import os
import pathlib
import pwd
import socket
import shutil
import subprocess
import sys
import tempfile
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("tt", ROOT / "src/py/tt.py")
tt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tt)

DOMAIN = "vpn.test"
PORT = 18443
ORIGIN = "http://192.0.2.2:18081/"
MARKER = b"tt-smoke-ok"


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", str(len(MARKER)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(MARKER)

    def log_message(self, *_):
        pass


def run(*args, **kwargs):
    return subprocess.run(args, check=True, timeout=30, **kwargs)


def wait_tcp(port, process):
    for _ in range(100):
        if process.poll() is not None:
            raise RuntimeError("process exited: %s" % process.returncode)
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=.2):
                return
        except OSError:
            time.sleep(.1)
    raise RuntimeError("port %d did not start" % port)


def stop(p):
    if p.poll() is None:
        p.terminate()
        try:
            p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()


@contextlib.contextmanager
def process(args, log, **kwargs):
    with open(log, "wb") as fh:
        p = subprocess.Popen(args, stdout=fh, stderr=subprocess.STDOUT, **kwargs)
        try:
            yield p
        except BaseException:
            fh.flush()
            print(pathlib.Path(log).read_text(errors="replace")[-12000:], file=sys.stderr)
            raise
        finally:
            stop(p)


def curl(url, proxy=None, **kwargs):
    args = ["curl", "-q", "-fsS", "--noproxy", "", "--connect-timeout", "3", "--max-time", "8"]
    args += ["--proxy", proxy or ""]
    args.append(url)
    return subprocess.run(args, capture_output=True, timeout=12, **kwargs)


def retry_tunnel():
    for _ in range(8):
        result = curl(ORIGIN, "socks5h://127.0.0.1:1080")
        if result.returncode == 0 and result.stdout == MARKER:
            return
        time.sleep(.5)
    raise RuntimeError("SOCKS transport failed: " + result.stderr.decode(errors="replace"))


def install_guard(config_dir):
    script = """
set -uo pipefail
source "$1/src/lib/core.sh"
source "$1/src/lib/gateway.sh"
TTC_DIR=$2
MODULE=$3
py() { python3 "$MODULE" "$@"; }
warn() { echo "$*" >&2; }
gw_guard
"""
    run("bash", "-c", script, "test", str(ROOT), str(config_dir), str(ROOT / "src/py/tt.py"))


def main():
    bins = pathlib.Path(sys.argv[1])
    endpoint = str(bins / "trusttunnel_endpoint")
    client = str(bins / "trusttunnel_client")
    user = pwd.getpwnam("ttclient")
    run(endpoint, "--version")
    run(client, "--version")
    with tempfile.TemporaryDirectory(prefix="tt-smoke-") as raw:
        directory = pathlib.Path(raw)
        directory.chmod(0o755)
        client_copy = directory / "trusttunnel_client"
        shutil.copy2(client, client_copy)
        client_copy.chmod(0o755)
        client = str(client_copy)
        etc = directory / "etc"
        etc.mkdir()
        tt.ETC = str(etc)
        tt.CONF = str(etc / "tt.conf")
        tt.TT_DIR = str(directory)
        tt.CREDS = str(directory / "credentials.toml")
        tt.DENY_LIST = str(etc / "deny.list")
        tt.EP_FILE = str(etc / "endpoint.json")
        tt.PIN_FILE = str(etc / "endpoint.ip")
        cert = etc / "certs" / DOMAIN
        cert.mkdir(parents=True)
        run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
            "-subj", "/CN=" + DOMAIN, "-addext", "subjectAltName=DNS:" + DOMAIN,
            "-keyout", str(cert / "privkey.pem"), "-out", str(cert / "fullchain.pem"),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        tt.write_file(tt.CONF, 'DOMAIN="%s"\nPORT="%s"\nPIN_MODE="pin"\n' % (DOMAIN, PORT), 0o600)
        load_conf = tt.load_conf
        tt.load_conf = lambda: load_conf(tt.CONF)
        tt.creds_save([{"username": "ci", "password": "ci-only-password"}])
        tt.render_server(str(directory))
        vpn = directory / "vpn.toml"
        production = vpn.read_text()
        assert "allow_private_network_connections = false" in production
        assert "ipv6_available = false" in production
        test_vpn = directory / "vpn-test.toml"
        test_vpn.write_text(production.replace("allow_private_network_connections = false",
                                               "allow_private_network_connections = true"))
        hosts = str(directory / "hosts.toml")
        decoy = http.server.ThreadingHTTPServer(("127.0.0.1", tt.DECOY_PORT), Handler)
        origin = http.server.ThreadingHTTPServer(("192.0.2.2", 18081), Handler)
        for server in (decoy, origin):
            threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            exported = subprocess.check_output([endpoint, str(vpn), hosts, "-c", "ci",
                                                "-a", "127.0.0.1:%s" % PORT, "--format", "toml"],
                                               text=True, timeout=20)
            ep = tt.endpoint_from_toml(exported)
            assert not ep.get("skip_verification", False)
            assert ep.get("certificate"), "self-signed certificate must be exported"
            for protocol in ("http2", "http3"):
                ep["upstream_protocol"] = protocol
                tt.ep_save(ep)
                tt.ep_cmd(["pin"])
                tt.render_client(str(directory))
                config = directory / "trusttunnel_client.toml"
                os.chown(config, 0, user.pw_gid)
                config.chmod(0o640)
                install_guard(directory)
                assert curl(ORIGIN).stdout == MARKER
                denied = curl(ORIGIN, user=user.pw_uid, group=user.pw_gid)
                assert denied.returncode != 0, "direct origin accessible to ttclient"
                with process([endpoint, str(test_vpn), hosts], directory / "server.log") as server:
                    wait_tcp(PORT, server)
                    run("curl", "-q", "-fsS", "--noproxy", "", "--cacert", str(cert / "fullchain.pem"),
                        "--resolve", "%s:%d:127.0.0.1" % (DOMAIN, PORT),
                        "--max-time", "5", "https://%s:%d/" % (DOMAIN, PORT), stdout=subprocess.DEVNULL)
                    with process([client, "--config", str(config)], directory / "client.log",
                                 user=user.pw_uid, group=user.pw_gid, cwd=str(directory)) as cli:
                        wait_tcp(1080, cli)
                        retry_tunnel()
                        print(protocol + ": authenticated proxy transport OK", flush=True)
                        stop(server)
                        result = curl(ORIGIN, "socks5h://127.0.0.1:1080")
                        assert result.returncode != 0 or result.stdout != MARKER, "direct fallback leak"
                        print(protocol + ": endpoint stopped, no direct fallback", flush=True)
        finally:
            for server in (decoy, origin):
                server.shutdown()
                server.server_close()


if __name__ == "__main__":
    main()
