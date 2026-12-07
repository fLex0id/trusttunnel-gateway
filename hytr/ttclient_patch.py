#!/usr/bin/env python3
"""Minimal HYTR-only patch to the upstream CLI. Do not patch released binaries."""
import json
from pathlib import Path
import subprocess
import sys

UPSTREAM = "232f151ea9864849a422666f1ce73ddc1bb4de3a"
PATCHES = json.loads(r'''[["trusttunnel/include/vpn/trusttunnel/config.h","    struct SocksListener {\n        std::string username;\n        std::string password;\n        std::string address;\n    };","    struct SocksListener {\n        std::string username;\n        std::string password;\n        std::string address;\n        std::string bound_if;\n    };"],["trusttunnel/src/config.cpp","            .password = (*socks_config)[\"password\"].value_or<std::string>({}),\n            .address = std::move(*address),\n    };","            .password = (*socks_config)[\"password\"].value_or<std::string>({}),\n            .address = std::move(*address),\n            .bound_if = (*socks_config)[\"bound_if\"].value_or<std::string>({}),\n    };"],["trusttunnel/src/trusttunnel_client.cpp","    if (const auto *tun = std::get_if<TrustTunnelConfig::TunListener>(&config.listener)) {\n        bound_if = tun->bound_if;\n    }\n\n    auto client","    if (const auto *tun = std::get_if<TrustTunnelConfig::TunListener>(&config.listener)) {\n        bound_if = tun->bound_if;\n    } else if (const auto *socks = std::get_if<TrustTunnelConfig::SocksListener>(&config.listener)) {\n        bound_if = socks->bound_if;\n    }\n\n    auto client"],["trusttunnel/test/test_trusttunnel_config.cpp","static std::optional<TrustTunnelConfig> build_full_config(std::string_view endpoint_extra) {","static std::optional<TrustTunnelConfig> build_full_config(std::string_view endpoint_extra,\n        std::string_view socks_extra = {}) {"],["trusttunnel/test/test_trusttunnel_config.cpp","address = \"127.0.0.1:1080\"\n)\");\n\n    toml::parse_result parsed","address = \"127.0.0.1:1080\"\n)\").append(socks_extra);\n\n    toml::parse_result parsed"],["trusttunnel/test/test_trusttunnel_config.cpp","TEST(TrustTunnelConfigParseTest, TlsProfileDefaultsToChrome) {","TEST(TrustTunnelConfigParseTest, SocksBoundInterfaceDefaultsToAuto) {\n    auto config = build_full_config(\"\");\n    ASSERT_TRUE(config.has_value());\n    const auto *socks = std::get_if<TrustTunnelConfig::SocksListener>(&config->listener);\n    ASSERT_NE(socks, nullptr);\n    EXPECT_TRUE(socks->bound_if.empty());\n}\n\nTEST(TrustTunnelConfigParseTest, SocksBoundInterfaceIsPreserved) {\n    auto config = build_full_config(\"\", \"bound_if = \\\"wg-hytr\\\"\\n\");\n    ASSERT_TRUE(config.has_value());\n    const auto *socks = std::get_if<TrustTunnelConfig::SocksListener>(&config->listener);\n    ASSERT_NE(socks, nullptr);\n    EXPECT_EQ(socks->bound_if, \"wg-hytr\");\n}\n\nTEST(TrustTunnelConfigParseTest, TlsProfileDefaultsToChrome) {"]]''')

def main():
    root = Path(sys.argv[1]).resolve()
    actual = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True).strip()
    if actual != UPSTREAM:
        raise SystemExit("Unexpected upstream revision: " + actual)
    files = {}
    for rel, old, new in PATCHES:
        path = root / rel
        text = files.get(path)
        if text is None:
            text = path.read_text(encoding="utf-8")
        if text.count(old) != 1:
            raise SystemExit("Patch context mismatch: " + rel)
        files[path] = text.replace(old, new, 1)
    for path, text in files.items():
        path.write_text(text, encoding="utf-8")
    subprocess.run(["git", "-C", str(root), "diff", "--check"], check=True)
    print("HYTR: SOCKS bound_if patch applied to " + actual)

if __name__ == "__main__":
    main()
