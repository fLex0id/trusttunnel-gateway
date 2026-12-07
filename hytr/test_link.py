import base64, hashlib, unittest
from unittest.mock import patch
import link

class PairingTests(unittest.TestCase):
    def setUp(self):
        self.seed=bytes(range(16)); self.pin=hashlib.sha256(b"test certificate").digest()
    def token(self, mode="reverse-hy2", obfs="none"):
        return link.encode(mode,obfs,"8.8.8.8",4444,self.seed,self.pin,8443)
    def test_roundtrip(self):
        for mode in ("direct-hy2","reverse-hy2"):
            for obfs in ("none","salamander"):
                t=self.token(mode,obfs)
                self.assertEqual(len(t),82)
                self.assertEqual(link.decode(t),(mode,obfs,"8.8.8.8",4444,self.seed,self.pin,8443))
    def test_corruption(self):
        t=self.token()
        for bad in (t[:-1],t+"x",t[:10]+("A" if t[10]!="A" else "B")+t[11:], "bad", "H1-"+t[3:]):
            with self.assertRaises(ValueError): link.decode(bad)
    def test_invalid_port(self):
        for p in (0,22,80,443,8008,1987,51820,51821,4444,65536):
            with self.assertRaises(ValueError): link.encode("reverse-hy2","none","8.8.8.8",4444,self.seed,self.pin,p)
    @patch("link.pub", side_effect=lambda k: base64.b64encode(hashlib.sha256(k.encode()).digest()).decode())
    def test_pair_matrix(self,_):
        for mode in ("direct-hy2","reverse-hy2"):
            for obfs in ("none","salamander"):
                token=self.token(mode,obfs)
                a,aw,ah,ag=link.render(token,True)
                b,bw,bh,bg=link.render(token,False)
                self.assertEqual(a["role"],"gateway" if mode=="reverse-hy2" else "server")
                self.assertNotEqual(a["role"],b["role"])
                self.assertEqual(a["local"],b["peer"])
                self.assertEqual(ah["auth"]["password"],bh["auth"])
                self.assertEqual(bh["tls"]["pinSHA256"].replace(":","").lower(),self.pin.hex())
                self.assertEqual("obfs" in ah,obfs=="salamander")
                for wg in (aw,bw):
                    self.assertIn("Table = off",wg)
                    self.assertNotIn("0.0.0.0/0",wg)
                self.assertNotIn("Endpoint =",aw); self.assertIn("Endpoint = 127.0.0.1:51820",bw)
                server_guard=ag if a["role"]=="server" else bg
                self.assertIn('iifname != { "lo", "wg-hytr" } tcp dport 8443 drop',server_guard)
                self.assertIn('udp dport 8443 accept',server_guard)
                self.assertNotIn("19080",server_guard)
if __name__=="__main__": unittest.main()
