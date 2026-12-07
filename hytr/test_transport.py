import base64
import unittest
from dataclasses import replace
from transport import Plan, render, validate


def key(n):
    return base64.b64encode(bytes([n]) * 32).decode()


class TransportTests(unittest.TestCase):
    def setUp(self):
        self.p = Plan("direct", "192.0.2.1", "192.0.2.1", "vpn.example.com")
        self.secrets = dict(private_key=key(1), peer_public_key=key(2), psk=key(3),
                            auth="a" * 64, socks_password="b" * 64)

    def test_matrix(self):
        for mode in ("direct", "reverse"):
            for obfs in ("none", "salamander"):
                for role in ("gateway", "exit"):
                    with self.subTest(mode=mode, obfs=obfs, role=role):
                        p = replace(self.p, mode=mode, obfs=obfs)
                        s = dict(self.secrets)
                        if obfs == "salamander":
                            s["obfs_password"] = "c" * 64
                        c = render(p, role, **s)
                        client = role == ("gateway" if mode == "direct" else "exit")
                        self.assertEqual(c["initiator"], client)
                        self.assertEqual(c["public_listener"], None if client else p.port)
                        self.assertIn("Table = off", c["wireguard"])
                        self.assertIn(f"AllowedIPs = {c['overlay_peer']}/32", c["wireguard"])
                        self.assertNotIn("0.0.0.0/0", c["wireguard"])
                        self.assertEqual("Endpoint =" in c["wireguard"], client)
                        self.assertEqual("obfs" in c["hysteria"], obfs == "salamander")
                        if client:
                            self.assertIs(c["hysteria"]["tls"]["insecure"], False)
                            self.assertEqual(c["hysteria"]["udpForwarding"][0]["remote"], "127.0.0.1:51821")
                        else:
                            self.assertEqual(c["hysteria"]["acl"]["inline"],
                                             ["direct(127.0.0.1, udp/51821)", "reject(all)"])
                        self.assertEqual(c["socks"]["server"], "10.77.0.2")
                        self.assertEqual(c["exit_proxy"] is not None, role == "exit")

    def test_invalid_plans(self):
        for change in ({"mode": "auto"}, {"obfs": "bad"}, {"port": 443}, {"port": 4433},
                       {"wg_port": 51820}, {"overlay": "10.77.0.0/24"}, {"overlay": "8.8.8.0/30"},
                       {"listener_address": "10.77.0.1"}, {"listener_bind": "0.0.0.0"},
                       {"server_name": "x\ninvalid"}, {"mtu": 1200}, {"mtu": 9000}, {"port": True}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                validate(replace(self.p, **change))

    def test_invalid_credentials(self):
        for change in ({"private_key": "bad"}, {"private_key": key(0)}, {"psk": key(1)},
                       {"auth": "short"}, {"socks_password": "a" * 64}, {"obfs_password": "c" * 64}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                render(self.p, "gateway", **dict(self.secrets, **change))
        with self.assertRaises(ValueError):
            render(replace(self.p, obfs="salamander"), "exit", **self.secrets)
        with self.assertRaises(ValueError):
            render(self.p, "unknown", **self.secrets)

    def test_roles_agree(self):
        for mode in ("direct", "reverse"):
            p = replace(self.p, mode=mode)
            g = render(p, "gateway", **self.secrets)
            e = render(p, "exit", **self.secrets)
            self.assertEqual(g["overlay_peer"], e["overlay_local"])
            self.assertEqual(e["overlay_peer"], g["overlay_local"])
            self.assertEqual(g["socks"]["server"], e["exit_proxy"]["listen"])
            self.assertNotEqual(g["initiator"], e["initiator"])


if __name__ == "__main__":
    unittest.main()
