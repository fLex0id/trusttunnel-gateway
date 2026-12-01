#!/usr/bin/env python3
"""Regression: invoke the installed hyt executable, not its menu function.

Run only on disposable CI runners with the actual installed HYT fixtures.
The menu must not install packages, rewrite configurations or restart services.
"""
import fcntl
import hashlib
import os
import pathlib
import pty
import select
import signal
import subprocess
import sys
import time

BIN="/usr/local/sbin/hyt"
FILES=("/etc/tt/tt.conf","/etc/tt/hy-users.json","/etc/tt/endpoint.json",
       "/etc/tt/endpoint.ip","/etc/sing-box/config.json","/opt/trusttunnel/vpn.toml",
       "/opt/trusttunnel/hosts.toml","/usr/local/lib/tt/tt.py",
       "/etc/systemd/system/sing-box.service","/etc/systemd/system/trusttunnel-client.service",
       "/etc/systemd/system/trusttunnel.service",BIN)
SERVICES=("sing-box","trusttunnel-client","trusttunnel")

def snapshot():
    result={}
    for name in FILES:
        p=pathlib.Path(name)
        if p.is_file():
            s=p.stat()
            result[name]=(hashlib.sha256(p.read_bytes()).hexdigest(),s.st_mtime_ns,s.st_ino)
    for service in SERVICES:
        result[service]=subprocess.run(["systemctl","show","-p","MainPID","-p","ActiveState",service],
                                       capture_output=True,text=True,timeout=10).stdout
    return result

def terminal(args, steps):
    master,slave=pty.openpty()
    env=dict(os.environ,NO_COLOR="1",TERM="dumb")
    process=subprocess.Popen([BIN]+args,stdin=slave,stdout=slave,stderr=slave,
                             start_new_session=True,env=env)
    os.close(slave)
    data=b""
    all_data=b""
    def expect(needle):
        nonlocal data,all_data
        needle=needle.encode()
        deadline=time.monotonic()+12
        while needle not in data:
            left=deadline-time.monotonic()
            if left<=0:
                raise AssertionError("menu prompt not reached: "+needle.decode())
            if not select.select([master],[],[],left)[0]: continue
            try: chunk=os.read(master,65536)
            except OSError: raise AssertionError("PTY closed before "+needle.decode())
            if not chunk: raise AssertionError("PTY closed before prompt")
            data+=chunk
            all_data+=chunk
        data=data.split(needle,1)[1]
    try:
        for needle,answer in steps:
            expect(needle)
            if answer is not None: os.write(master,answer)
        assert process.wait(timeout=12)==0
        assert b"Reading package lists" not in all_data
        assert b"apt-get" not in all_data
        assert "Порядок установки".encode() not in all_data
    finally:
        if process.poll() is None:
            os.killpg(process.pid,signal.SIGKILL)
            process.wait()
        os.close(master)

def main():
    assert os.geteuid()==0 and os.environ.get("GITHUB_ACTIONS")=="true"
    role=sys.argv[1]
    phase=sys.argv[2] if len(sys.argv)>2 else "complete"
    label="Установка не завершена" if phase=="incomplete" else (
        "Клиенты" if role=="gateway" else "Пользователи")
    before=snapshot()
    # Read-only menu must not wait on a long running install/apply lock.
    with open("/run/hyt.lock","a") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        for args in ([],["menu"]):
            steps=[(label,None)]
            if phase!="incomplete":
                steps += [("Сертификаты",None),("external" if role=="gateway" else "self (тестовый)",None)]
            terminal(args,steps+[("Выбор",b"0\n")])
        if role=="gateway" and phase=="complete":
            terminal([],[(label,None),("Выбор",b"13\n"),
                         ("Выбрать источник",None),("Выбор",b"0\n"),
                         ("Любая клавиша",b"x"),(label,None),("Выбор",b"Q\n")])
        if role=="gateway" and phase=="multiple":
            terminal([],[(label,None),("Выбор",b"4\n"),
                         ("Удаление клиента Hysteria2",None),("ci",None),("second",None),
                         ("Выбор",b"2\n"),("Удалить second?",b"n\n"),
                         ("Любая клавиша",b"x"),(label,None),("Выбор",b"0\n")])
        if role=="gateway" and phase=="complete":
            terminal([],[(label,None),("Выбор",b"4\n"),
                         ("Удаление клиента Hysteria2",None),("ci",None),
                         ("Последнего клиента нельзя удалить",None),
                         ("Любая клавиша",b"x"),(label,None),("Выбор",b"0\n")])
        for args in ([],["menu"]):
            result=subprocess.run([BIN]+args,stdin=subprocess.DEVNULL,
                                  capture_output=True,text=True,timeout=10)
            assert result.returncode==0
            assert "без параметров" in result.stdout
            assert "Порядок установки" not in result.stdout
    assert snapshot()==before, "Menu modified live configuration or service state"
    print("Installed hyt and hyt menu: %s/%s; PTY/noninteractive, no apply or package installation: OK"%(role,phase))

if __name__=="__main__":
    main()
