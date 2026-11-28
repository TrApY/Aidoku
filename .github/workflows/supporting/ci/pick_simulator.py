"""Elige un simulador disponible del tipo pedido (iPhone o iPad) en el runtime de iOS más nuevo.

Lee la salida de `xcrun simctl list devices available -j` por stdin e imprime el UDID.
"""
import json
import re
import sys

kind = sys.argv[1] if len(sys.argv) > 1 else "iPhone"
preferred = {
    "iPhone": ["iPhone 17", "iPhone 17 Pro", "iPhone Air"],
    "iPad": ["iPad Pro 13-inch (M5)", "iPad Pro 11-inch (M5)", "iPad Air 13-inch (M4)", "iPad (A16)"],
}.get(kind, [])

devices = json.load(sys.stdin)["devices"]


def version(runtime: str) -> tuple:
    m = re.search(r"iOS-(\d+)-(\d+)", runtime)
    return (int(m.group(1)), int(m.group(2))) if m else (0, 0)


for runtime in sorted((r for r in devices if "iOS" in r), key=version, reverse=True):
    available = [d for d in devices[runtime] if d.get("isAvailable", True) and d["name"].startswith(kind)]
    if not available:
        continue
    for name in preferred:
        for d in available:
            if d["name"] == name:
                print(d["udid"])
                sys.exit(0)
    print(available[0]["udid"])
    sys.exit(0)

sys.exit(f"No hay simulador {kind} disponible")
