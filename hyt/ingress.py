# Hysteria2 edition: only ingress and local egress restrictions differ.
HY_USERS = os.path.join(ETC, "hy-users.json")
HY_MARK = 0x54544832

def hy_load():
    data = json.loads(read_text(HY_USERS))
    if not isinstance(data.get("users"), dict) or not data["users"]:
        die("нет клиентов Hysteria2")
    if not re.fullmatch(r"[a-f0-9]{64}", data.get("obfs", "")):
        die("некорректный пароль Salamander")
    for n, p in data["users"].items():
        if not NAME_RE.fullmatch(n) or not isinstance(p, str) or not re.fullmatch(r"[a-f0-9]{64}", p) or p == data["obfs"]:
            die("некорректная запись клиента")
    if len(set(data["users"].values())) != len(data["users"]):
        die("повтор паролей")
    return data

def hy_port(c):
    try:
        p = int(c.get("HY_PORT", "4433"))
        if p == 443 or not 1 <= p <= 65535: raise ValueError()
        return p
    except (ValueError, TypeError):
        die("неверный порт Hysteria2 (443 зарезервирован)")

def hy_mode(c):
    m = c.get("HY_MODE", "salamander")
    if m not in ("salamander", "none"):
        die("режим: salamander или none")
    return m

def hy_hop(c):
    v = c.get("HY_HOP", "")
    if v:
        m = re.fullmatch(r"([1-9][0-9]{3,4})-([1-9][0-9]{3,4})", v)
        if not m or not 1024 <= int(m.group(1)) < int(m.group(2)) <= 65535:
            die("некорректный диапазон port hopping")
    return v

def hy_cmd(args):
    from urllib.parse import quote, urlencode
    if not args: die("hy init|add|del|list|uri|uri-ports")
    action = args[0]
    if action == "init":
        if os.path.exists(HY_USERS):
            hy_load()
            return 0
        names = args[1:]
        if not names or len(set(names)) != len(names) or not all(NAME_RE.fullmatch(n) for n in names):
            die("некорректные имена клиентов")
        data = {"obfs": secrets.token_hex(32), "users": {n: secrets.token_hex(32) for n in names}}
        write_file(HY_USERS, json.dumps(data)+"\n",0o600)
        return 0
    data = hy_load()
    u = data["users"]
    if action == "list":
        print("\n".join(sorted(u)))
        return 0
    name = args[1] if len(args)>1 else ""
    if not NAME_RE.fullmatch(name): die("некорректное имя клиента")
    if action == "add":
        if name in u: die("клиент существует")
        u[name] = secrets.token_hex(32)
    elif action == "del":
        if name not in u: die("нет клиента")
        if len(u)==1: die("последнего клиента нельзя удалить; используйте disable")
        del u[name]
    elif action in ("uri", "uri-ports"):
        if name not in u: die("нет клиента")
        c = load_conf()
        host = c["HY_HOST"]
        if not HOST_RE.fullmatch(host) or "." not in host or is_ip(host):
            die("некорректное имя шлюза")
        q = {"sni":host,"insecure":"0"}
        if hy_mode(c)=="salamander":
            q.update({"obfs":"salamander","obfs-password":data["obfs"]})
        port, hop = str(hy_port(c)), hy_hop(c)
        if action == "uri-ports":
            if not hop: die("port hopping выключен")
            port = hop                      # формат официального клиента: диапазон на месте порта
        elif hop:
            q["mport"] = hop                # формат сторонних приложений: основной порт + диапазон
        print("hysteria2://%s@%s:%s/?%s#%s" % (quote(u[name],safe=""),host,port,urlencode(q),quote(name,safe="")))
        return 0
    else: die("неизвестная команда")
    write_file(HY_USERS,json.dumps(data)+"\n",0o600)
    return 0

def build_singbox(c):
    import subprocess
    data = hy_load()
    mode = hy_mode(c)
    cfg = build_base_singbox(c)
    tls = {"enabled":True,"min_version":"1.3",
           "certificate":read_text(c["HY_CERT"]).splitlines(),
           "key":read_text(c["HY_KEY"]).splitlines()}
    inbound = {"type":"hysteria2","tag":"hy2-in","listen":"0.0.0.0","listen_port":hy_port(c),
               "users":[{"name":n,"password":p} for n,p in sorted(data["users"].items())],"tls":tls}
    if mode=="salamander":
        inbound["obfs"]={"type":"salamander","password":data["obfs"]}
    cfg["inbounds"] = [inbound, next(i for i in cfg["inbounds"] if i["tag"]=="test-in")]
    proxy = next(o for o in cfg["outbounds"] if o["tag"]=="proxy")
    proxy["routing_mark"] = HY_MARK
    rules = cfg["route"]["rules"]
    idx = next(i for i,r in enumerate(rules) if r.get("ip_cidr") and r.get("action")=="reject")
    local = []
    for iface in json.loads(subprocess.check_output(["ip","-j","address","show"],text=True)):
        for addr in iface.get("addr_info",[]):
            if addr.get("family")=="inet": local.append(str(ipaddress.IPv4Address(addr["local"]))+"/32")
    rules[idx]["ip_cidr"] = sorted(set(rules[idx]["ip_cidr"]+local+["224.0.0.0/4","240.0.0.0/4"]))
    rules.insert(idx,{"ip_version":6,"action":"reject"})
    return cfg


def hy_decode_deeplink(uri):
    """TrustTunnel DEEP_LINK.md v2; static endpoints only, no subscription fetch."""
    import ssl
    def varint(buf, pos):
        if pos >= len(buf): raise ValueError()
        size = 1 << (buf[pos] >> 6)
        if pos + size > len(buf): raise ValueError()
        return int.from_bytes(buf[pos:pos+size], "big") & ((1 << (size*8-2))-1), pos+size
    def chain(raw):
        result = []
        while raw:
            if len(raw)<2 or raw[0]!=48: raise ValueError()
            n=raw[1]
            if n<128: header=2
            else:
                size=n&127
                if not 1<=size<=4 or len(raw)<2+size: raise ValueError()
                header=2+size
                n=int.from_bytes(raw[2:header],"big")
            if n==0 or header+n>len(raw): raise ValueError()
            result.append(ssl.DER_cert_to_PEM_cert(raw[:header+n]))
            raw=raw[header+n:]
        if not result: raise ValueError()
        return "".join(result)
    try:
        payload=uri[6:] if uri.startswith("tt://?") else uri[5:]
        if not re.fullmatch(r"[A-Za-z0-9_-]+={0,2}",payload): raise ValueError()
        buf=base64.b64decode(payload+"="*(-len(payload)%4),altchars=b"-_",validate=True)
        if not buf or len(buf)>49152: raise ValueError()
        ep={"addresses":[],"upstream_protocol":"http2"}
        pos=0
        version=0
        subscription=False
        strings={1:"hostname",3:"custom_sni",5:"username",6:"password",11:"client_random",15:"client_random_auth_key"}
        profiles=("chrome","chrome_canary","safari","firefox","okhttp","openssl","boringssl")
        while pos<len(buf):
            tag,pos=varint(buf,pos)
            length,pos=varint(buf,pos)
            if pos+length>len(buf): raise ValueError()
            raw=buf[pos:pos+length]
            pos+=length
            if tag==0:
                version,end=varint(raw,0)
                if end!=len(raw): raise ValueError()
            elif tag==2: ep["addresses"].append(raw.decode("utf-8"))
            elif tag in strings:
                value=raw.decode("utf-8")
                if any(ord(ch)<32 or ord(ch)==127 for ch in value): raise ValueError()
                ep[strings[tag]]=value
            elif tag in (4,7,10):
                if raw not in (b"\x00",b"\x01"): raise ValueError()
                if tag!=4: ep[{7:"skip_verification",10:"anti_dpi"}[tag]]=raw==b"\x01"
            elif tag==8: ep["certificate"]=chain(raw)
            elif tag==9:
                if raw not in (b"\x01",b"\x02"): raise ValueError()
                ep["upstream_protocol"]="http2" if raw==b"\x01" else "http3"
            elif tag==13:
                # The gateway has an independent DNS policy; validate but do not import app DNS.
                p=0
                while p<len(raw):
                    n,p=varint(raw,p)
                    if p+n>len(raw): raise ValueError()
                    raw[p:p+n].decode("utf-8")
                    p+=n
            elif tag==14:
                if not raw.decode("utf-8").startswith("https://"): raise ValueError()
                subscription=True
            elif tag==16:
                if len(raw)!=1 or raw[0]>=len(profiles): raise ValueError()
                ep["tls_profile"]=profiles[raw[0]]
        if version>2: die("неподдерживаемая версия tt://")
        if not all(ep.get(k) for k in ("hostname","addresses","username","password")):
            if subscription: die("ссылки только с подпиской не поддерживаются; экспортируйте статический endpoint")
            raise ValueError()
        if subscription: print("Примечание: импортируются статические параметры; подписка не обновляется.",file=sys.stderr)
        return ep
    except (ValueError,TypeError,UnicodeError,IndexError):
        die("некорректная ссылка tt://; скопируйте её целиком")
