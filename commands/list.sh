#!/bin/bash
# commands/list.sh
# ca list

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REGISTRY="$SCRIPT_DIR/config/nodes.json"

[[ ! -f "$REGISTRY" ]] && echo "No nodes enrolled yet." && exit 0

python3 - "$REGISTRY" << 'PYEOF'
import json, sys

registry_path = sys.argv[1]

with open(registry_path) as f:
    data = json.load(f)

nodes = data.get("nodes", [])

if not nodes:
    print("No nodes enrolled yet.")
    sys.exit(0)

col_name    = 16
col_ip      = 16
col_distro  = 10
col_status  = 12
col_renewed = 22

header = (
    f"{'NAME':<{col_name}}"
    f"{'IP':<{col_ip}}"
    f"{'DISTRO':<{col_distro}}"
    f"{'STATUS':<{col_status}}"
    f"{'LAST RENEWED':<{col_renewed}}"
    f"DOMAINS"
)
divider = "─" * 100

print()
print(divider)
print(header)
print(divider)

for node in nodes:
    name    = node.get("name", "—")
    ip      = node.get("ip", "—")
    distro  = node.get("distro_family", "—")
    status  = node.get("status", "—")
    domains = ", ".join(node.get("domains", [])) or "—"
    renewed = node.get("last_renewed") or "never"

    print(
        f"{name:<{col_name}}"
        f"{ip:<{col_ip}}"
        f"{distro:<{col_distro}}"
        f"{status:<{col_status}}"
        f"{renewed:<{col_renewed}}"
        f"{domains}"
    )

print(divider)
print(f"  {len(nodes)} node(s) enrolled")
print()
PYEOF