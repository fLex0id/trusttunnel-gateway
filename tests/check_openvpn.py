"""Real OpenVPN TCP ingress with the existing TrustTunnel gateway fixture."""
import json
import pathlib
import subprocess
import sys
import time

from check_trusttunnel import ROOT, process, run, wait_tcp

CLIENT_NS = "tt-ci-client"


def setup_openvpn(directory, stack):
    d = directory / "ovpn"
    script = """
source "$1/extras/tt-ovpn.sh"
DIR=$2/ovpn
SB_CONF=$2/config.json
init_pki
printf '%s\\n' 198.51.100.1 >"$DIR/endpoint"
printf '%s\\n' 18445 >"$DIR/port"
render_server 18445
add_client ci
rules
rules
"""
    run("bash", "-c", script, "test", str(ROOT), str(directory))
    assert (d / "profiles/ci.ovpn").stat().st_mode & 0o777 == 0o600
    server = stack.enter_context(process(["openvpn", "--config", str(d / "server.conf")], directory / "ovpn-server.log"))
    wait_tcp(18445, server)
    client = stack.enter_context(process(["ip", "netns", "exec", CLIENT_NS, "openvpn",
                                          "--config", str(d / "profiles/ci.ovpn")], directory / "ovpn-client.log"))
    for _ in range(150):
        if client.poll() is not None or server.poll() is not None:
            raise RuntimeError("OpenVPN process exited")
        result = subprocess.run(["ip", "netns", "exec", CLIENT_NS, "ip", "-j", "-4", "route", "get", "192.0.2.2"],
                                capture_output=True, text=True, timeout=3)
        if result.returncode == 0 and json.loads(result.stdout)[0].get("dev", "").startswith("tun"):
            break
        time.sleep(.1)
    else:
        raise RuntimeError("OpenVPN route did not appear")
    print("OpenVPN TCP authenticated client, redirected IPv4: OK", flush=True)
    ipv6 = subprocess.run(["ip", "netns", "exec", CLIENT_NS, "ip", "-j", "-6", "route", "get", "2001:db8:2::2"],
                          capture_output=True, text=True, timeout=3)
    if ipv6.returncode == 0:
        assert json.loads(ipv6.stdout)[0].get("dev", "").startswith("tun"), ipv6.stdout
    blocked = subprocess.run(["ip", "netns", "exec", CLIENT_NS, "ping", "-6", "-c", "1", "-W", "1",
                              "2001:db8:2::2"], capture_output=True, timeout=4)
    assert blocked.returncode != 0, "IPv6 bypass"
    print("IPv6 with physical default route: no bypass", flush=True)
    result = subprocess.run(["ip", "netns", "exec", CLIENT_NS, "curl", "-q", "--proxy", "", "-fsS",
                             "--max-time", "2", "http://10.11.43.1:18445/"], capture_output=True, timeout=4)
    assert result.returncode != 0
    run("nft", "list", "table", "ip", "tt_ovpn")
    print("OpenVPN dedicated TPROXY rules active", flush=True)


if __name__ == "__main__":
    from check_gateway import main
    main(pathlib.Path(sys.argv[1]), "openvpn")
