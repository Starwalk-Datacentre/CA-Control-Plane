#!/bin/bash
# commands/add-domain.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REGISTRY="$SCRIPT_DIR/config/nodes.json"

usage() {
  cat <<EOF
Usage:
  ca add-domain --node <name> --service <service> --domain <domain>

Flags:
  --node      Node name
  --service   Service name the domain belongs to
  --domain    Domain to add (e.g. grafana.skillhivelabs.com)

Example:
  ca add-domain --node grafana-01 --service nginx --domain grafana.skillhivelabs.com
  ca add-domain --node grafana-01 --service nginx --domain monitoring.skillhivelabs.com
EOF
  exit 0
}

NODE="" SERVICE="" DOMAIN=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --node)    NODE="$2";    shift 2 ;;
    --service) SERVICE="$2"; shift 2 ;;
    --domain)  DOMAIN="$2";  shift 2 ;;
    --help|-h) usage ;;
    *) echo "[✗] Unknown flag: $1"; usage ;;
  esac
done

[[ -z "$NODE"    ]] && echo "[✗] --node required"    && exit 1
[[ -z "$SERVICE" ]] && echo "[✗] --service required" && exit 1
[[ -z "$DOMAIN"  ]] && echo "[✗] --domain required"  && exit 1
[[ ! -f "$REGISTRY" ]] && echo "[✗] Registry not found" && exit 1

python3 - << PYEOF
import json, sys

with open("$REGISTRY") as f:
    data = json.load(f)

# Find node
node = next((n for n in data["nodes"] if n["name"] == "$NODE"), None)
if not node:
    print("[✗] Node '$NODE' not found")
    sys.exit(1)

# Find service on node
service = next((s for s in node.get("services", []) if s["name"] == "$SERVICE"), None)
if not service:
    print(f"[✗] Service '$SERVICE' not found on '$NODE'")
    print(f"    Add it first with: ca add-service --node $NODE --service $SERVICE --reload '<cmd>'")
    sys.exit(1)

# Check domain not already registered anywhere in the registry
# (a domain should only live on one service on one node)
for n in data["nodes"]:
    for s in n.get("services", []):
        if "$DOMAIN" in s.get("domains", []):
            print(f"[✗] Domain '$DOMAIN' already registered on node '{n['name']}' service '{s['name']}'")
            sys.exit(1)

# Add domain
service.setdefault("domains", []).append("$DOMAIN")

with open("$REGISTRY", "w") as f:
    json.dump(data, f, indent=2)

print(f"[✓] Domain '$DOMAIN' added to $NODE → $SERVICE")
print(f"")
print(f"    It will be included in the next renewal.")
print(f"    To renew now: ca renew --domain $DOMAIN")
PYEOF