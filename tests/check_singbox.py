"""Network integration check with the pinned real sing-box CLI (CI only)."""
import importlib.util
import json
import os
import pathlib
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("tt", ROOT / "src/py/tt.py")
tt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tt)


def run(*args):
    subprocess.run(args, check=True, timeout=180)


def main():
    run("sing-box", "version")
    with tempfile.TemporaryDirectory() as tmp:
        tt.RULES_DIR = tmp
        tt.EXC_DIRECT = os.path.join(tmp, "direct.list")
        tt.EXC_PROXY = os.path.join(tmp, "proxy.list")
        for kind, tag, url in tt.RU_SETS:
            path = os.path.join(tmp, tag + ".srs")
            decoded = path + ".json"
            run("curl", "-fsSL", "--retry", "3", "--connect-timeout", "15", "--max-time", "120", "-o", path, url)
            run("sing-box", "rule-set", "decompile", "--output", decoded, path)
            print(tag, flush=True)
            tt.rule_count([kind, decoded])
        for mode in ("tunnel", "block"):
            for direct in ("0", "1"):
                for geo in ("0", "1"):
                    cfg = tt.build_singbox({"RU_DIRECT": direct, "UDP_MODE": mode, "DOH": "quad9", "RU_GEOIP": geo})
                    path = os.path.join(tmp, "config.json")
                    with open(path, "w") as fh:
                        json.dump(cfg, fh)
                    run("sing-box", "check", "-c", path)



if __name__ == "__main__":
    main()
