#!/usr/bin/env python3
"""HYTR alpha: pairing token and role-specific configuration generator."""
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

def encode(mode, obfs, ip, port, seed, pin):
    if mode not in ("direct-hy2","reverse-hy2") or obfs not in ("none","salamander"):
        raise ValueError("Invalid mode")
    if type(port) is not int or not 1024<=port<=65535 or port in (4433,PORT,WG,FWD):
        raise ValueError("Invalid transport port")
    if len(seed)!=16 or len(pin)!=32: raise ValueError("Invalid key size")
    flags=4+(mode=="reverse-hy2")+2*(obfs=="salamander")
    raw=struct.pack("!B4sH16s32s",flags,address(ip).packed,port,seed,pin)
    # Detect accidental transcription errors; this is not authentication.
    raw+=hashlib.sha256(raw).digest()[:2]
    return "H1-"+base64.urlsafe_b64encode(raw).decode().rstrip("=")

def decode(token):
    if not re.fullmatch(r"H1-[A-Za-z0-9_-]{76}",token): raise ValueError("Invalid pairing code")
    raw=base64.b64decode(token[3:],altchars=b"-_",validate=True)
    if len(raw)!=57 or hashlib.sha256(raw[:-2]).digest()[:2]!=raw[-2:]:
        raise ValueError("Pairing code checksum mismatch")
    f,ip,p,seed,pin=struct.unpack("!B4sH16s32s",raw[:-2])
    if f not in range(4,8): raise ValueError("Unsupported code version")
    result=("reverse-hy2" if f&1 else "direct-hy2","salamander" if f&2 else "none",str(ipaddress.IPv4Address(ip)),p,seed,pin)
    if encode(*result)!=token: raise ValueError("Invalid pairing code")
    return result

def material(seed,label):
    return hmac.digest(seed,("hytr-v1/"+label).encode(),"sha256")

def key(seed,label):
    return base64.b64encode(material(seed,label)).decode()

def pub(k):
    return subprocess.check_output(["wg","pubkey"],input=k+"\n",text=True).strip()

def render(token,listener,uid=0):
    mode,obfs,ip,port,seed,pin=decode(token)
    role=("gateway" if mode=="reverse-hy2" else "server") if listener else ("server" if mode=="reverse-hy2" else "gateway")
    local,peer=(GW,EXIT) if role=="gateway" else (EXIT,GW)
    other="server" if role=="gateway" else "gateway"
    mykey,peerkey=key(seed,"wg/"+role),key(seed,"wg/"+other)
    ident=str(uuid.UUID(bytes=material(seed,"vless")[:16],version=4))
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
  iifname != "wg-hytr" tcp dport {PORT} drop
  iifname "wg-hytr" ip saddr {peer} ip daddr {local} ct state established,related accept
"""
    if role=="server": guard+=f'  iifname "wg-hytr" ip saddr {peer} ip daddr {local} tcp dport {PORT} accept\n'
    guard+='  iifname "wg-hytr" drop\n }\n chain forward {\n  type filter hook forward priority -10; policy accept;\n  iifname "wg-hytr" drop\n  oifname "wg-hytr" drop\n }\n'
    if role=="server":
        if uid<=0: raise ValueError("Exit service must use non-root UID")
        guard+=f''' chain output {{
  type filter hook output priority -10; policy accept;
  meta skuid {uid} oifname "wg-hytr" ip daddr {peer} ct state established,related accept
  meta skuid {uid} meta nfproto ipv6 reject
  meta skuid {uid} fib daddr type local reject
  meta skuid {uid} ip daddr {{ {", ".join(PRIVATE)} }} reject
 }}
'''
    guard+="}\n"
    proxy={"log":{"level":"warn"},"dns":{"servers":[{"type":"udp","tag":"dns-exit","server":"9.9.9.9"}],
        "strategy":"ipv4_only","final":"dns-exit"},"inbounds":[{"type":"vless","tag":"overlay","listen":EXIT,
        "listen_port":PORT,"users":[{"uuid":ident}]}],"outbounds":[{"type":"direct","tag":"direct"}],
        "route":{"rules":[{"ip_version":6,"action":"reject"},{"ip_cidr":PRIVATE,"action":"reject"}],
        "default_domain_resolver":"dns-exit","final":"direct"}}
    return dict(mode=mode,obfs=obfs,role=role,listener=listener,ip=ip,port=port,uuid=ident,local=local,peer=peer),wg,hy,guard,proxy

def write(p,s):
    p.write_text(s,encoding="utf-8")
    p.chmod(0o600)

def main():
    os.umask(0o077)
    action=sys.argv[1]
    if action=="inspect":
        print(json.dumps(decode(sys.stdin.read().strip())[:4]));return
    if D.exists(): raise ValueError("Existing HYTR link state; refusing to overwrite")
    stage=pathlib.Path("/etc/hytr-link.new")
    stage.mkdir(mode=0o700)
    try:
        if action=="listen":
            mode,obfs,ip,port=sys.argv[2:6]
            subprocess.run(["openssl","req","-new","-x509","-newkey","ec","-pkeyopt","ec_paramgen_curve:prime256v1",
              "-nodes","-days","1825","-subj","/CN=hytr.local","-addext","subjectAltName=DNS:hytr.local",
              "-keyout",str(stage/"key.pem"),"-out",str(stage/"cert.pem")],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            der=subprocess.check_output(["openssl","x509","-in",str(stage/"cert.pem"),"-outform","DER"])
            token=encode(mode,obfs,ip,int(port),secrets.token_bytes(16),hashlib.sha256(der).digest())
            listener=True
        elif action=="join":
            token=sys.stdin.read().strip();decode(token);listener=False
        else: raise ValueError("Invalid operation")
        uid=int(subprocess.check_output(["id","-u","hytr-exit"],text=True))
        meta,wg,hy,guard,proxy=render(token,listener,uid)
        write(stage/"meta.json",json.dumps(meta))
        write(stage/"wg.conf",wg)
        write(stage/"hysteria.json",json.dumps(hy,indent=2))
        write(stage/"guard.nft",guard)
        if meta["role"]=="server": write(stage/"exit.json",json.dumps(proxy,indent=2))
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
