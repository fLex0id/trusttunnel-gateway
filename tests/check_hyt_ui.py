#!/usr/bin/env python3
"""Exercise real shell prompts through a pseudo-terminal; only synthetic credentials."""
import base64
import os
import pathlib
import pty
import select
import signal
import subprocess
import tempfile
import time

ROOT=pathlib.Path(__file__).resolve().parents[1]
def v(n):
    return bytes([n]) if n<64 else (n|0x4000).to_bytes(2,"big")
def tlv(tag,data):
    return v(tag)+v(len(data))+data
def link():
    fields=[(0,b"\x02"),(1,b"vpn.example.test"),(2,b"192.0.2.1:443"),(5,b"fixture"),(6,b"x"*5000)]
    return b"tt://?"+base64.urlsafe_b64encode(b"".join(tlv(k,v) for k,v in fields)).rstrip(b"=")
def session(directory, steps, mode="import"):
    master,slave=pty.openpty()
    setup=r'''
source <(sed '$d' dist/hyt.sh)
ETC="$1"; CONF=$ETC/tt.conf; LIB=$ETC/lib; PY=$LIB/tt.py; LOG=$ETC/log
export TT_ETC=$ETC NO_COLOR=1
py_install || exit 1
case $2 in
  import) hy_import || exit 1 ;;
  welcome) hy_welcome ;;
  foreign-port) unset PORT; srv_select_port; printf '%s\n' "$PORT" >"$ETC/selected-port" ;;
  delete)
    py hy init alpha beta 123 || exit 1
    # Stub only the mutating child command. The displayed registry and prompt are real.
    fixture_delete(){ printf 'DELETE:%s:%s\n' "$1" "$2" >"$ETC/delete-call"; }
    BIN=fixture_delete
    hy_delete_menu || exit 1 ;;
  numeric) selected=; choose selected "Число" 1 "1|One|" "2|Two|" "3|Three|" "4|Four|" "5|Five|" "6|Six|" "7|Seven|" "8|Eight|"; [[ $selected == 8 ]] || exit 1
    selected=; pick_from selected "Выбор элемента" one two three four five six seven eight || exit 1
    [[ $selected == eight ]] || exit 1 ;;
esac
printf '\n__DONE__\n'
'''
    p=subprocess.Popen(["bash","-c",setup,"ui",str(directory),mode],cwd=ROOT,
                       stdin=slave,stdout=slave,stderr=slave,start_new_session=True)
    os.close(slave)
    data=b""
    def expect(needle):
        nonlocal data
        deadline=time.monotonic()+15
        while needle not in data:
            left=deadline-time.monotonic()
            if left<=0: raise AssertionError("prompt not reached: "+needle.decode())
            if not select.select([master],[],[],left)[0]: continue
            try: chunk=os.read(master,65536)
            except OSError: raise AssertionError("PTY closed before "+needle.decode())
            if not chunk: raise AssertionError("PTY closed")
            data+=chunk
        data=data.split(needle,1)[1]
    try:
        for prompt,answer in steps:
            expect(prompt)
            if answer is not None:
                # The read -n implementation must handle noncanonical input above 4095 bytes.
                for i in range(0,len(answer),512):
                    os.write(master,answer[i:i+512])
                    time.sleep(.005)
        expect(b"__DONE__")
        assert p.wait(timeout=5)==0
    finally:
        if p.poll() is None:
            os.killpg(p.pid,signal.SIGKILL)
            p.wait()
        os.close(master)

if __name__=="__main__":
    import json
    prompt="Ключ подключения TrustTunnel".encode()
    with tempfile.TemporaryDirectory() as d:
        path=pathlib.Path(d)
        session(path,[(prompt,b"tt://?invalid\n"),(prompt,link()+b"\n")])
        ep=json.loads((path/"endpoint.json").read_text())
        assert ep["username"]=="fixture" and ep["password"]=="x"*5000
        session(path,[(prompt,b"\n"),("Адрес TrustTunnel".encode(),b"vpn.example.test:8443\n"),
                      ("Логин TrustTunnel".encode(),b"manual\n"),("Пароль TrustTunnel".encode(),b"secret-fixture\n"),
                      ("Выбор".encode(),b"1\n")])
        ep=json.loads((path/"endpoint.json").read_text())
        assert ep["username"]=="manual" and ep["addresses"]==["vpn.example.test:8443"]
        session(path,[("Порядок установки".encode(),None)],mode="welcome")
        port_prompt="Порт TrustTunnel (TCP + UDP)".encode()
        session(path,[(port_prompt,b"80\n"),(port_prompt,b"8443\n")],mode="foreign-port")
        assert (path/"selected-port").read_text().strip()=="8443"
        session(path,[(port_prompt,b"\n")],mode="foreign-port")
        assert (path/"selected-port").read_text().strip()=="443"
        session(path,[(b"123",None),(b"alpha",None),(b"beta",None),
                      ("Выбор".encode(),b"99999999999999999999\n"),
                      ("Выбор".encode(),b"03\n"),("Удалить beta?".encode(),b"n\n")],mode="delete")
        assert not (path/"delete-call").exists()
        session(path,[("Выбор".encode(),b"0\n")],mode="delete")
        assert not (path/"delete-call").exists()
        session(path,[("Выбор".encode(),b"\n")],mode="delete")
        assert not (path/"delete-call").exists()
        session(path,[("Выбор".encode(),b"1\n"),("Удалить 123?".encode(),b"y\n")],mode="delete")
        assert (path/"delete-call").read_text()=="DELETE:del:123\n"
        session(path,[("Выбор".encode(),b"99999999999999999999\n"),("Выбор".encode(),b"08\n"),("Выбор элемента".encode(),b"08\n")],mode="numeric")
    print("Interactive retry, >4095-byte native URI, Enter/manual fallback, welcome: OK")
