#!/usr/bin/env python3
"""HYTR v2 pairing and private transport, no application-proxy replacement."""
import base64, hashlib, hmac, ipaddress, json, os, pathlib, re, secrets, struct, subprocess, sys, uuid
D = pathlib.Path("/etc/hytr-link")
NET = ipaddress.IPv4Network("10.77.0.0/30")
GW, EXIT = "10.77.0.1", "10.77.0.2"
PORT, WG, FWD = 19080, 51821, 51820
PRIVATE = ["0.0.0.0/8","10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16","172.16.0.0/12","192.0.0.0/24","192.168.0.0/16","198.18.0.0/15","224.0.0.0/4","240.0.0.0/4"]

def address(s):
    a=ipaddress.IPv4Address(s)
    if not a.is_global or a.is_multicast:
        raise ValueError("A public IPv4 listener address is required")
    return a

def encode(mode, obfs, ip, port, seed, pin, tt_port=8443):
    if mode not in ("direct-hy2","reverse-hy2") or obfs not in ("none","salamander"):
        raise ValueError("Invalid mode")
    if type(port) is not int or not 1024<=port<=65535 or port in (1080,1987,4433,8008,18080,PORT,WG,FWD):
        raise ValueError("Invalid transport port")
    if type(tt_port) is not int or not 1<=tt_port<=65535 or tt_port in (22,80,443,8008,1987,WG,FWD,port): raise ValueError("Invalid TrustTunnel port")
    if len(seed)!=16 or len(pin)!=32: raise ValueError("Invalid key size")
    flags=4+(mode=="reverse-hy2")+2*(obfs=="salamander")
    raw=struct.pack("!B4sH16s32sH",flags,address(ip).packed,port,seed,pin,tt_port)
    # Detect accidental transcription errors; this is not authentication.
    raw+=hashlib.sha256(raw).digest()[:2]
    return "H2-"+base64.urlsafe_b64encode(raw).decode().rstrip("=")

def decode(token):
    if not re.fullmatch(r"H2-[A-Za-z0-9_-]{79}",token): raise ValueError("Invalid pairing code")
    raw=base64.b64decode(token[3:]+"=",altchars=b"-_",validate=True)
    if len(raw)!=59 or hashlib.sha256(raw[:-2]).digest()[:2]!=raw[-2:]:
        raise ValueError("Pairing code checksum mismatch")
    f,ip,p,seed,pin,tt_port=struct.unpack("!B4sH16s32sH",raw[:-2])
    if f not in range(4,8): raise ValueError("Unsupported code version")
    result=("reverse-hy2" if f&1 else "direct-hy2","salamander" if f&2 else "none",str(ipaddress.IPv4Address(ip)),p,seed,pin,tt_port)
    if encode(*result)!=token: raise ValueError("Invalid pairing code")
    return result

def material(seed,label):
    return hmac.digest(seed,("hytr-v2/"+label).encode(),"sha256")

def key(seed,label):
    return base64.b64encode(material(seed,label)).decode()

def pub(k):
    return subprocess.check_output(["wg","pubkey"],input=k+"\n",text=True).strip()

def render(token,listener):
    mode,obfs,ip,port,seed,pin,tt_port=decode(token)
    role=("gateway" if mode=="reverse-hy2" else "server") if listener else ("server" if mode=="reverse-hy2" else "gateway")
    local,peer=(GW,EXIT) if role=="gateway" else (EXIT,GW)
    other="server" if role=="gateway" else "gateway"
    mykey,peerkey=key(seed,"wg/"+role),key(seed,"wg/"+other)
    wg=f"[Interface]\nAddress = {local}/30\nListenPort = {WG}\nPrivateKey = {mykey}\nMTU = 1280\nTable = off\n\n[Peer]\nPublicKey = {pub(peerkey)}\nPresharedKey = {key(seed,'wg/psk')}\nAllowedIPs = {peer}/32\n"
    auth=material(seed,"hy2/auth").hex()
    if listener:
        hy={"listen":f"0.0.0.0:{port}","tls":{"cert":str(D/"cert.pem"),"key":str(D/"key.pem")},
            "auth":{"type":"password","password":auth},"disableUDP":False,"udpIdleTimeout":"120s",
            "acl":{"inline":[f"direct(127.0.0.1, udp/{WG})","reject(all)"]}}
    else:
        wg+=f"Endpoint = 127.0.0.1:{FWD}\nPersistentKeepalive = 25\n"
        hy={"server":f"{ip}:{port}","auth":auth,"tls":{"sni":"hytr.local","insecure":True,
            "pinSHA256":":".join(f"{b:02X}" for b in pin)},"transport":{"type":"udp"},
            "udpForwarding":[{"listen":f"127.0.0.1:{FWD}","remote":f"127.0.0.1:{WG}","timeout":"120s"}]}
    if obfs=="salamander": hy["obfs"]={"type":"salamander","salamander":{"password":material(seed,"hy2/obfs").hex()}}
    guard=f"""table inet hytr_link
delete table inet hytr_link
table inet hytr_link {{
 chain input {{
  type filter hook input priority -10; policy accept;
  iifname != "lo" udp dport {{ {WG}, {FWD} }} drop
"""
    if role=="server":
        # Public TT traffic is not required in link mode. Preserve loopback health checks.
        guard+=f'''  iifname != {{ "lo", "wg-hytr" }} tcp dport {tt_port} drop
  iifname != {{ "lo", "wg-hytr" }} udp dport {tt_port} drop
  iifname "wg-hytr" ip saddr {peer} ip daddr {local} tcp dport {tt_port} accept
  iifname "wg-hytr" ip saddr {peer} ip daddr {local} udp dport {tt_port} accept
'''
    guard+=f'  iifname "wg-hytr" ip saddr {peer} ip daddr {local} ct state established,related accept\n'
    guard+='  iifname "wg-hytr" drop\n }\n chain forward {\n  type filter hook forward priority -10; policy accept;\n  iifname "wg-hytr" drop\n  oifname "wg-hytr" drop\n }\n}\n'
    return dict(schema=2,mode=mode,obfs=obfs,role=role,listener=listener,ip=ip,port=port,tt_port=tt_port,local=local,peer=peer),wg,hy,guard

def write(p,s):
    p.write_text(s,encoding="utf-8")
    p.chmod(0o600)

def main():
    os.umask(0o077)
    action=sys.argv[1]
    if action=="inspect":
        v=decode(sys.stdin.read().strip())
        print(json.dumps({"mode":v[0],"obfs":v[1],"ip":v[2],"port":v[3],"tt_port":v[6]}));return
    if D.exists(): raise ValueError("Existing HYTR link state; refusing to overwrite")
    stage=pathlib.Path(str(D)+".new")
    stage.mkdir(mode=0o700)
    try:
        if action=="listen":
            mode,obfs,ip,port,tt_port=sys.argv[2:7]
            subprocess.run(["openssl","req","-new","-x509","-newkey","ec","-pkeyopt","ec_paramgen_curve:prime256v1",
              "-nodes","-days","1825","-subj","/CN=hytr.local","-addext","subjectAltName=DNS:hytr.local",
              "-keyout",str(stage/"key.pem"),"-out",str(stage/"cert.pem")],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            der=subprocess.check_output(["openssl","x509","-in",str(stage/"cert.pem"),"-outform","DER"])
            token=encode(mode,obfs,ip,int(port),secrets.token_bytes(16),hashlib.sha256(der).digest(),int(tt_port))
            listener=True
        elif action=="join":
            token=sys.stdin.read().strip();decode(token);listener=False
        else: raise ValueError("Invalid operation")
        meta,wg,hy,guard=render(token,listener)
        write(stage/"meta.json",json.dumps(meta))
        write(stage/"wg.conf",wg)
        write(stage/"hysteria.json",json.dumps(hy,indent=2))
        write(stage/"guard.nft",guard)
        if listener: write(stage/"code",token+"\n")
        stage.rename(D)
    except BaseException:
        import shutil
        shutil.rmtree(stage,ignore_errors=True)
        raise

if __name__=="__main__":
    try: main()
    except (ValueError,OSError,subprocess.CalledProcessError) as e:
        print("HYTR link error:",type(e).__name__,file=sys.stderr);sys.exit(1)
