import base64, hashlib, unittest
from unittest.mock import patch
import link

class PairingTests(unittest.TestCase):
    def setUp(self):
        self.seed=bytes(range(16)); self.pin=hashlib.sha256(b"test certificate").digest()
    def token(self, mode="reverse-hy2", obfs="none"):
        return link.encode(mode,obfs,"8.8.8.8",4444,self.seed,self.pin)
    def test_roundtrip(self):
        for mode in ("direct-hy2","reverse-hy2"):
            for obfs in ("none","salamander"):
                t=self.token(mode,obfs)
                self.assertEqual(len(t),79)
                self.assertEqual(link.decode(t),(mode,obfs,"8.8.8.8",4444,self.seed,self.pin))
    def test_corruption(self):
        t=self.token()
        for bad in (t[:-1],t+"x",t[:10]+("A" if t[10]!="A" else "B")+t[11:], "bad"):
            with self.assertRaises(ValueError): link.decode(bad)
    def test_invalid_ip_port(self):
        for ip,port in (("127.0.0.1",4444),("10.0.0.1",4444),("0.0.0.0",4444),("8.8.8.8",443),("8.8.8.8",4433),("8.8.8.8",19080),("8.8.8.8",51821),("8.8.8.8",65536)):
            with self.assertRaises(ValueError): link.encode("reverse-hy2","none",ip,port,self.seed,self.pin)
    @patch("link.pub", side_effect=lambda k: base64.b64encode(hashlib.sha256(k.encode()).digest()).decode())
    def test_pair_matrix(self,_):
        for mode in ("direct-hy2","reverse-hy2"):
            for obfs in ("none","salamander"):
                token=self.token(mode,obfs)
                a,aw,ah,ag,ap=link.render(token,True,1001)
                b,bw,bh,bg,bp=link.render(token,False,1001)
                self.assertEqual(a["role"],"gateway" if mode=="reverse-hy2" else "server")
                self.assertNotEqual(a["role"],b["role"])
                self.assertEqual(a["uuid"],b["uuid"])
                self.assertEqual(a["local"],b["peer"])
                self.assertEqual(ah["auth"]["password"],bh["auth"])
                self.assertEqual(bh["tls"]["pinSHA256"].replace(":","").lower(),self.pin.hex())
                self.assertEqual(ah["acl"]["inline"],["direct(127.0.0.1, udp/51821)","reject(all)"])
                self.assertEqual("obfs" in ah,obfs=="salamander")
                self.assertEqual("obfs" in bh,obfs=="salamander")
                if obfs=="salamander":
                    self.assertEqual(ah["obfs"],bh["obfs"])
                    self.assertNotEqual(ah["obfs"]["salamander"]["password"],bh["auth"])
                for wg in (aw,bw):
                    self.assertIn("Table = off",wg)
                    self.assertNotIn("0.0.0.0/0",wg)
                self.assertNotIn("Endpoint =",aw); self.assertIn("Endpoint = 127.0.0.1:51820",bw)
                self.assertIn('iifname != "lo" udp dport { 51821, 51820 } drop',ag)
                self.assertIn('iifname != "wg-hytr" tcp dport 19080 drop',bg)
                self.assertEqual(ap["inbounds"][0]["listen"],"10.77.0.2")
                self.assertEqual(bp["inbounds"][0]["users"][0]["uuid"],a["uuid"])
                exit_guard=ag if a["role"]=="server" else bg
                self.assertIn("meta skuid 1001 fib daddr type local reject",exit_guard)
    @patch("link.pub", return_value="public")
    def test_exit_must_be_unprivileged(self,_):
        with self.assertRaises(ValueError): link.render(self.token(),False,0)
    def test_distinct_derived_keys(self):
        self.assertEqual(len({link.material(self.seed,x) for x in ("wg/gateway","wg/server","wg/psk","hy2/auth","hy2/obfs","vless")}),6)
if __name__=="__main__": unittest.main()
