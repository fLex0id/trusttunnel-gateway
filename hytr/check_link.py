#!/usr/bin/env python3
"""Real two-role network integration using actual HY2, WG, TT and sing-box.
Run as root inside a disposable CI network/mount namespace. All IPs are synthetic.
"""
import contextlib, importlib.util, json, os, pathlib, pwd, shutil, subprocess, sys, tempfile, time, hashlib
ROOT=pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/"tests"))
from check_trusttunnel import run, process, stop
import link
G="hytr-ci-gw"; E="hytr-ci-exit"; TT_PORT=18443; INGRESS=18446
ORIGIN="93.184.216.34"; MARK=b"hytr-real-integration\n"

def ns(n,*args): return ["ip","netns","exec",n,*map(str,args)]
def go(n,*args,**kw): return run(*ns(n,*args),**kw)
def retry(args, expected, limit=20):
    last=None
    for _ in range(limit):
        last=subprocess.run(args,capture_output=True,timeout=8)
        if last.returncode==0 and last.stdout==expected:return
        time.sleep(.5)
    raise RuntimeError("Data path failed: "+repr(last.stderr if last else b""))
def link_diagnostics(mode, stage):
    # Only public peer identifiers, counters and synthetic lab addresses; never dump keys.
    print(f"HYTR diagnostic: {mode} / {stage}", file=sys.stderr, flush=True)
    for name in (G, E):
        for args in (
            ("ip", "-br", "address"),
            ("ip", "-4", "route", "show"),
            ("ip", "-s", "link", "show", "dev", "wg-hytr"),
            ("wg", "show", "wg-hytr", "latest-handshakes"),
            ("wg", "show", "wg-hytr", "endpoints"),
            ("wg", "show", "wg-hytr", "transfer"),
            ("ss", "-lnutp"),
            ("nft", "list", "ruleset"),
        ):
            try:
                result = subprocess.run(ns(name, *args), capture_output=True, text=True, timeout=5)
                print(f"[{name}] {' '.join(args)} (rc={result.returncode})\n{result.stdout}{result.stderr}",
                      file=sys.stderr, flush=True)
            except (OSError, subprocess.TimeoutExpired) as exc:
                print(f"[{name}] diagnostic failed: {exc}", file=sys.stderr, flush=True)

def certificate(cert,key,name):
    run("openssl","req","-x509","-newkey","ec","-pkeyopt","ec_paramgen_curve:prime256v1",
        "-nodes","-days","1","-subj","/CN="+name,"-addext","subjectAltName=DNS:"+name,
        "-keyout",str(key),"-out",str(cert),stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
def readable(path,user):
    os.chown(path,0,pwd.getpwnam(user).pw_gid);path.chmod(0o640)
def clean_ns(name):
    for pid in subprocess.run(["ip","netns","pids",name],capture_output=True,text=True).stdout.split():
        try: os.kill(int(pid),15)
        except ProcessLookupError: pass
    subprocess.run(["ip","netns","del",name],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
def one(bins,mode,obfs,proto):
    with tempfile.TemporaryDirectory(prefix="hytr-real-") as path, contextlib.ExitStack() as stack:
        d=pathlib.Path(path);d.chmod(0o755)
        for n in (G,E):
            run("ip","netns","add",n)
            stack.callback(clean_ns,n)
            go(n,"ip","link","set","lo","up")
        run("ip","link","add","hytrg","type","veth","peer","name","hytre")
        run("ip","link","set","hytrg","netns",G);run("ip","link","set","hytre","netns",E)
        listener=G if mode=="reverse-hy2" else E
        connector=E if listener==G else G
        gw_ip="8.8.8.8" if listener==G else "8.8.8.9"
        exit_ip="8.8.8.8" if listener==E else "8.8.8.9"
        for n,iface,local,peer in ((G,"hytrg",gw_ip,exit_ip),(E,"hytre",exit_ip,gw_ip)):
            go(n,"ip","addr","add",local+"/24","dev",iface)
            go(n,"ip","link","set",iface,"up")
            go(n,"ip","route","add","default","via",peer)
        go(E,"ip","addr","add",ORIGIN+"/32","dev","lo")
        # Use the actual shipped renderer and actual certificate pin.
        link.D=d/"listener"
        link.D.mkdir(mode=0o755)
        certificate(link.D/"cert.pem",link.D/"key.pem","hytr.local")
        for f in ("cert.pem","key.pem"):readable(link.D/f,"hytr-link")
        der=subprocess.check_output(["openssl","x509","-in",str(link.D/"cert.pem"),"-outform","DER"])
        token=link.encode(mode,obfs,"8.8.8.8",4444,os.urandom(16),hashlib.sha256(der).digest(),TT_PORT)
        hy=d/"hysteria";shutil.copy2(bins/"hysteria",hy);hy.chmod(0o755)
        ttclient=d/"trusttunnel_client";shutil.copy2(bins/"trusttunnel_client-hytr",ttclient);ttclient.chmod(0o755)
        sb=d/"sing-box";shutil.copy2(bins/"sing-box",sb);sb.chmod(0o755)
        run("setcap","cap_net_admin,cap_net_bind_service+ep",str(sb))
        configs={}
        for n,is_listener in ((listener,True),(connector,False)):
            meta,wg,cfg,guard=link.render(token,is_listener)
            nd=d/n;nd.mkdir(mode=0o755)
            wgfile=nd/"wg-hytr.conf";wgfile.write_text(wg);wgfile.chmod(0o600)
            gf=nd/"guard.nft";gf.write_text(guard)
            hf=nd/"hy.json";hf.write_text(json.dumps(cfg));readable(hf,"hytr-link")
            go(n,"nft","-c","-f",gf);go(n,"nft","-f",gf)
            go(n,"wg-quick","up",wgfile)
            configs[n]=hf
        # Match the shipped systemd service environment in the isolated lab.
        server_cmd=ns(listener,"runuser","-u","hytr-link","--","env","HYSTERIA_DISABLE_UPDATE_CHECK=1",hy,"server","-c",configs[listener])
        client_cmd=ns(connector,"runuser","-u","hytr-link","--","env","HYSTERIA_DISABLE_UPDATE_CHECK=1",hy,"client","-c",configs[connector])
        outer_server=stack.enter_context(process(server_cmd,d/"outer-server.log"))
        outer_client=stack.enter_context(process(client_cmd,d/"outer-client.log"))
        # Render the actual preserved application server and gateway, using only lab-specific paths.
        embedded=d/"embedded.py"
        text=(ROOT/"dist/hytr.sh").read_text()
        embedded.write_text(text.split("cat <<'HYTR_PY_EOF'\n",1)[1].split("\nHYTR_PY_EOF\n",1)[0]+"\n")
        spec=importlib.util.spec_from_file_location("hytr_ci",embedded)
        tt=importlib.util.module_from_spec(spec);spec.loader.exec_module(tt)
        load=tt.load_conf
        sec=d/"server";sec.mkdir(mode=0o755)
        etc=sec/"etc";etc.mkdir()
        tt.ETC=str(etc);tt.CONF=str(etc/"tt.conf");tt.TT_DIR=str(sec)
        tt.CREDS=str(sec/"credentials.toml");tt.DENY_LIST=str(etc/"deny.list")
        tt.load_conf=lambda:load(tt.CONF)
        cert=etc/"certs"/"vpn.test";cert.mkdir(parents=True)
        certificate(cert/"fullchain.pem",cert/"privkey.pem","vpn.test")
        tt.write_file(tt.CONF,'DOMAIN="vpn.test"\nPORT="%d"\n'%TT_PORT,0o600)
        tt.creds_save([{"username":"ci","password":"ci-only-password"}])
        tt.render_server(str(sec))
        vpn=sec/"vpn.toml";fixture=sec/"vpn-ci.toml"
        assert "allow_private_network_connections = false" in vpn.read_text()
        fixture.write_text(vpn.read_text().replace("allow_private_network_connections = false","allow_private_network_connections = true"))
        origin=d/"origin";origin.mkdir();(origin/"marker").write_bytes(MARK)
        for addr,port,name in (("127.0.0.1",8008,"decoy"),(ORIGIN,18081,"origin")):
            stack.enter_context(process(ns(E,sys.executable,"-m","http.server",port,"--bind",addr,"--directory",origin),d/(name+".log")))
        endpoint=str(bins/"trusttunnel_endpoint")
        exported=subprocess.check_output([endpoint,str(vpn),str(sec/"hosts.toml"),"-c","ci","-a",exit_ip+":"+str(TT_PORT),"--format","toml"],text=True,timeout=20)
        ep=tt.endpoint_from_toml(exported);ep["upstream_protocol"]=proto
        assert ep["hostname"]=="vpn.test" and ep.get("certificate") and not ep.get("skip_verification",False)
        ttserver=stack.enter_context(process(ns(E,endpoint,fixture,sec/"hosts.toml"),d/"tt-server.log"))
        gw=d/"gateway";gw.mkdir(mode=0o755)
        gcert=gw/"cert.pem";gkey=gw/"key.pem";certificate(gcert,gkey,"gw.test")
        tt.ETC=str(gw);tt.CONF=str(gw/"tt.conf");tt.EP_FILE=str(gw/"endpoint.json");tt.PIN_FILE=str(gw/"endpoint.ip");tt.HY_USERS=str(gw/"hy-users.json")
        config=dict(EDITION="hytr",ROLE="gateway",LINK_MODE=mode,LINK_TT_PORT=str(TT_PORT),HY_HOST="gw.test",HY_PORT=str(INGRESS),HY_MODE="salamander",HY_CERT=str(gcert),HY_KEY=str(gkey),RU_DIRECT="0",DOH="quad9",PIN_MODE="pin",UDP_MODE="tunnel")
        tt.write_file(tt.CONF,"".join('%s="%s"\n'%kv for kv in config.items()),0o600)
        tt.ep_save(ep);tt.ep_cmd(["pin"])
        assert pathlib.Path(tt.PIN_FILE).read_text()=="10.77.0.2:%d\n"%TT_PORT
        tt.render_client(str(gw))
        assert 'bound_if = "wg-hytr"' in (gw/"trusttunnel_client.toml").read_text()
        readable(gw/"trusttunnel_client.toml","ttclient")
        tt.hy_cmd(["init","ci"])
        cfg=tt.build_singbox(config)
        assert any(o.get("type")=="socks" for o in cfg["outbounds"])
        sbcfg=gw/"config.json";sbcfg.write_text(json.dumps(cfg));readable(sbcfg,"sing-box")
        shell=r'''
set -uo pipefail
source <(sed '$d' "$1/dist/hytr.sh")
ETC=$2; CONF=$ETC/tt.conf; PY=$3; TTC_DIR=$ETC; HY_CONFIG=$ETC/config.json
conf_load
gw_guard && hy_guard
'''
        go(G,"bash","-c",shell,"test",ROOT,gw,embedded)
        # A normal public TT request must fail, while TLS through the overlay succeeds.
        base=["curl","-q","--noproxy","*","-fsS","--connect-timeout","2","--max-time","4","--cacert",str(cert/"fullchain.pem")]
        url="https://vpn.test:%d/marker"%TT_PORT
        private=ns(G,*base,"--resolve","vpn.test:%d:10.77.0.2"%TT_PORT,url)
        print("CHECK",mode,obfs,proto,"private TLS before TrustTunnelClient",flush=True)
        try:
            retry(private,MARK)
            retry(ns(G,"runuser","-u","ttclient","--",*base,"--resolve","vpn.test:%d:10.77.0.2"%TT_PORT,url),MARK)
        except (RuntimeError, subprocess.TimeoutExpired):
            link_diagnostics(mode, "private TLS")
            raise
        # Force the old application's wrong-interface route to fail. The
        # corrected client below must succeed with the identical firewall.
        wrong=ns(G,"runuser","-u","ttclient","--",*base,"--interface","hytrg","--resolve","vpn.test:%d:10.77.0.2"%TT_PORT,url)
        assert subprocess.run(wrong,capture_output=True,timeout=7).returncode!=0
        public=ns(G,*base,"--resolve","vpn.test:%d:%s"%(TT_PORT,exit_ip),url)
        assert subprocess.run(public,capture_output=True,timeout=7).returncode!=0
        cli=stack.enter_context(process(ns(G,"runuser","-u","ttclient","--",ttclient,"--config",gw/"trusttunnel_client.toml"),d/"tt-client.log"))
        # Test actual ingress and authenticated egress, not only WG state.
        go(G,sb,"check","-c",sbcfg)
        gateway=stack.enter_context(process(ns(G,"runuser","-u","sing-box","--",sb,"run","-c",sbcfg),d/"sb-gateway.log"))
        users=tt.hy_load()
        client_cfg={"log":{"level":"warn"},"inbounds":[{"type":"mixed","tag":"local","listen":"127.0.0.1","listen_port":11080}],
                    "outbounds":[{"type":"hysteria2","tag":"hy","server":"127.0.0.1","server_port":INGRESS,"password":users["users"]["ci"],
                    "obfs":{"type":"salamander","password":users["obfs"]},"tls":{"enabled":True,"server_name":"gw.test","certificate_path":str(gcert)}}],"route":{"final":"hy"}}
        cpath=d/"ingress-client.json";cpath.write_text(json.dumps(client_cfg))
        end=stack.enter_context(process(ns(G,sb,"run","-c",cpath),d/"sb-client.log"))
        through=ns(G,"curl","-q","--noproxy","","--proxy","socks5h://127.0.0.1:11080","-fsS","--connect-timeout","2","--max-time","5","http://"+ORIGIN+":18081/marker")
        retry(through,MARK)
        print("PASS",mode,obfs,proto,"real Hysteria2 ingress -> sing-box -> TrustTunnel -> WG/HY2 link -> origin",flush=True)
        stop(outer_client)
        assert subprocess.run(through,capture_output=True,timeout=8).returncode!=0,"unexpected direct fallback"
        outer_client=stack.enter_context(process(client_cmd,d/"outer-client-restart.log"))
        retry(through,MARK,30)
        print("PASS",mode,obfs,proto,"link restart and no direct fallback",flush=True)
if __name__=="__main__":
    assert os.geteuid()==0
    bins=pathlib.Path(sys.argv[1]).resolve()
    for mode in ("reverse-hy2", "direct-hy2"):
        for obfs in ("none", "salamander"):
            for proto in ("http2", "http3"):
                one(bins, mode, obfs, proto)
