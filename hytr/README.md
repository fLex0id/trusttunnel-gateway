# HYTR 0.2.1 — experimental
HYT 1.2.3 (816f7e2132337ea7f78143603a56dc0ee03d515a) plus an independent interserver transport. This is a new schema, not an upgrade of 0.1.0-alpha.1. Clean VPS required. Main/HYT releases are unchanged.

All HYT menus, TrustTunnel server users, keys, native links, certificate management, settings, diagnostics, DNS, SRS, ingress Hysteria2, port hopping, update mechanisms, component management and watchdog are retained. The transport submenu is additive. In link mode native public TT links are disabled externally by default (server menu 17 -> 8 can explicitly enable them); gateway key import preserves hostname/TLS verification and pins only the private address.

- Direct TrustTunnel: original HYT; VPS-2 first.
- Reverse link: VPS-1 first, option 2. Choose outer UDP port and TT port (default 8443). Copy the secret H2 code. VPS-2 option 4: enter code, complete the full TrustTunnel server wizard. Obtain the normal TT key or use manual hostname, account, password and matching TT port. VPS-1: `hytr install`, full Hysteria2 gateway wizard.
- Direct link: VPS-2 option 3, complete server wizard. VPS-1 option 4, complete gateway wizard.
- Transport submenu: gateway 23, server 17, incomplete installation 4. Status, pairing code, restart, repair, stop, log, versions. No migration between modes in place.

Link mode uses a private WG overlay (10.77.0.1/30, 10.77.0.2/30, no default route) carried by HY2 UDP forwarding. Original TrustTunnel HTTP/2 or HTTP/3 runs within the overlay. No VLESS replacement or synthetic egress service. The foreign TT port is restricted to loopback/private overlay by nft; ACME still uses public TCP/80. TCP/443 is reserved in link mode to protect Teleport. Public UDP listener belongs only to the designated link listener. TLS verification remains mandatory for TT; HY2 uses pinned leaf. Pairing code includes shared seed and is reusable, secret, incompatible with H1 codes.

Installation after verified CI publication:
```bash
curl -4fLO https://raw.githubusercontent.com/fLex0id/trusttunnel-gateway/hytr-dev/hytr/hytr.sh &&
curl -4fLO https://raw.githubusercontent.com/fLex0id/trusttunnel-gateway/hytr-dev/hytr/hytr.sh.sha256 &&
sha256sum -c hytr.sh.sha256 && bash -n hytr.sh && bash hytr.sh
```

Not production-approved. Keep VNC and snapshots. No automatic migration or complete uninstaller. Actual public network, Rocky SELinux, provider firewall and reboot must be validated on the deployment pair. Shared system paths are exclusive. Teleport is not modified. Do not publish pairing codes or credentials. The rollback changes cover newly created systemd units; not a full OS transaction.

The historical transport.py prototype is not part of this build. The actual renderer is link.py; tests exercise the embedded pinning, original menus, rollback, and real network integration separately.
