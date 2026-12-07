"""HYTR experimental HY2/WG renderer. No system mutations or installer."""
from dataclasses import dataclass
import base64
import binascii
import ipaddress
import re


@dataclass(frozen=True)
class Plan:
    mode: str
    listener_address: str
    listener_bind: str
    server_name: str
    overlay: str = "10.77.0.0/30"
    port: int = 4444
    ingress_port: int = 4433
    wg_port: int = 51821
    forward_port: int = 51820
    socks_port: int = 1080
    mtu: int = 1280
    obfs: str = "none"


def _key(value):
    try:
        raw = base64.b64decode(value, validate=True)
        if len(raw) != 32 or raw == bytes(32) or base64.b64encode(raw).decode() != value:
            raise ValueError()
    except (ValueError, TypeError, binascii.Error):
        raise ValueError("Invalid WireGuard key") from None
    return value


def _secret(value):
    if not isinstance(value, str) or not re.fullmatch(r"[0-9a-f]{64}", value) or value == "0" * 64:
        raise ValueError("Expected a nonzero 32-byte hexadecimal secret")
    return value


def _address(value):
    a = ipaddress.IPv4Address(value)
    if a.is_unspecified or a.is_loopback or a.is_multicast or a.is_link_local or a.is_reserved:
        raise ValueError("Invalid underlay IPv4 address")
    return str(a)


def validate(p):
    if p.mode not in ("direct", "reverse") or p.obfs not in ("none", "salamander"):
        raise ValueError("Invalid transport mode")
    _address(p.listener_address)
    _address(p.listener_bind)
    if not isinstance(p.server_name, str) or len(p.server_name) > 253 or not all(
        re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", s)
        for s in p.server_name.split(".")
    ) or "." not in p.server_name:
        raise ValueError("Invalid TLS server name")
    n = ipaddress.IPv4Network(p.overlay, strict=True)
    if n.prefixlen != 30 or not any(n.subnet_of(ipaddress.IPv4Network(x)) for x in (
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"
    )):
        raise ValueError("Overlay must be an RFC1918 /30")
    if ipaddress.IPv4Address(p.listener_address) in n or ipaddress.IPv4Address(p.listener_bind) in n:
        raise ValueError("Underlay overlaps overlay")
    ports = (p.port, p.ingress_port, p.wg_port, p.forward_port, p.socks_port)
    if any(type(x) is not int or not 1024 <= x <= 65535 for x in ports) or len(set(ports)) != len(ports):
        raise ValueError("Conflicting or invalid ports")
    if type(p.mtu) is not int or not 1228 <= p.mtu <= 1380:
        raise ValueError("MTU outside supported preliminary range")
    return tuple(str(x) for x in n.hosts())


def render(p, role, *, private_key, peer_public_key, psk, auth, socks_password, obfs_password=None):
    """Return only role-local files and metadata; caller must protect secrets.

    This is not a deployer. A validated firewall, address/port conflict checks,
    certificate provisioning and lifecycle integration are required before use.
    """
    gateway, exit_ip = validate(p)
    if role not in ("gateway", "exit"):
        raise ValueError("Invalid role")
    private_key, peer_public_key, psk = map(_key, (private_key, peer_public_key, psk))
    if len({private_key, peer_public_key, psk}) != 3:
        raise ValueError("Keys must be distinct")
    auth, socks_password = map(_secret, (auth, socks_password))
    if auth == socks_password:
        raise ValueError("Secrets must be distinct")
    if p.obfs == "salamander":
        obfs_password = _secret(obfs_password)
        if obfs_password in (auth, socks_password):
            raise ValueError("Secrets must be distinct")
    elif obfs_password is not None:
        raise ValueError("Unexpected obfuscation secret")
    listener = "exit" if p.mode == "direct" else "gateway"
    client = role != listener
    local, peer = (gateway, exit_ip) if role == "gateway" else (exit_ip, gateway)
    wg = (
        f"[Interface]\nAddress = {local}/30\nListenPort = {p.wg_port}\nPrivateKey = {private_key}\n"
        f"MTU = {p.mtu}\nTable = off\n\n[Peer]\nPublicKey = {peer_public_key}\n"
        f"PresharedKey = {psk}\nAllowedIPs = {peer}/32\n"
    )
    if client:
        wg += f"Endpoint = 127.0.0.1:{p.forward_port}\nPersistentKeepalive = 25\n"
        hy = {"server": f"{p.listener_address}:{p.port}", "auth": auth,
              "tls": {"sni": p.server_name, "insecure": False, "ca": "/etc/hytr/transport-ca.pem"},
              "transport": {"type": "udp"}, "udpForwarding": [
                  {"listen": f"127.0.0.1:{p.forward_port}", "remote": f"127.0.0.1:{p.wg_port}", "timeout": "120s"}]}
    else:
        hy = {"listen": f"{p.listener_bind}:{p.port}",
              "tls": {"cert": "/etc/hytr/transport-cert.pem", "key": "/etc/hytr/transport-key.pem"},
              "auth": {"type": "password", "password": auth}, "disableUDP": False, "udpIdleTimeout": "120s",
              "acl": {"inline": [f"direct(127.0.0.1, udp/{p.wg_port})", "reject(all)"]}}
    if p.obfs == "salamander":
        hy["obfs"] = {"type": "salamander", "salamander": {"password": obfs_password}}
    socks = {"server": exit_ip, "server_port": p.socks_port, "version": "5",
             "username": "hytr", "password": socks_password}
    return {"role": role, "initiator": client, "overlay_local": local, "overlay_peer": peer,
            "wireguard": wg, "hysteria": hy, "socks": socks,
            "required_interface": "wg-hytr", "public_listener": None if client else p.port,
            "exit_proxy": {"type": "socks", "tag": "hytr-exit", "listen": exit_ip,
                           "listen_port": p.socks_port, "users": [{"username": "hytr", "password": socks_password}]}
            if role == "exit" else None}
