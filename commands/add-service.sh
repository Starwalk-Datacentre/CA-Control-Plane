#!/bin/bash
# commands/add-service.sh
# ca add-service --node <name> --service <svc> --reload <cmd>

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REGISTRY="$SCRIPT_DIR/config/nodes.json"

usage() {
  cat <<EOF
Usage:
  ca add-service --node <name> --service <service> --reload <cmd>

Flags:
  --node      Node name (must already be enrolled)
  --service   Service name (e.g. nginx, authentik, grafana)
  --reload    Systemd reload/restart command for this service

Example:
  ca add-service --node grafana-01 --service nginx \\
                 --reload 'sudo /bin/systemctl reload nginx'
  ca add-service --node app-01 --service authentik \\
                 --reload 'sudo /bin/systemctl restart authentik-worker'
EOF
  exit 0
}

NODE="" SERVICE="" RELOAD_CMD=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --node)    NODE="$2";       shift 2 ;;
    --service) SERVICE="$2";    shift 2 ;;
    --reload)  RELOAD_CMD="$2"; shift 2 ;;
    --help|-h) usage ;;
    *) echo "[✗] Unknown flag: $1"; usage ;;
  esac
done

[[ -z "$NODE"       ]] && echo "[✗] --node required"    && exit 1
[[ -z "$SERVICE"    ]] && echo "[✗] --service required" && exit 1
[[ -z "$RELOAD_CMD" ]] && echo "[✗] --reload required"  && exit 1
[[ ! -f "$REGISTRY" ]] && echo "[✗] Registry not found" && exit 1

python3 - << PYEOF
import json, sys

with open("$REGISTRY") as f:
    data = json.load(f)

node = next((n for n in data["nodes"] if n["name"] == "$NODE"), None)
if not node:
    print("[✗] Node '$NODE' not found — enroll it first with: ca add-node")
    sys.exit(1)

existing = next((s for s in node.get("services", []) if s["name"] == "$SERVICE"), None)
if existing:
    print(f"[✗] Service '$SERVICE' already exists on '$NODE'")
    print(f"    Add certs to it: ca add-cert --node $NODE --service $SERVICE ...")
    sys.exit(1)

node.setdefault("services", []).append({
    "name":       "$SERVICE",
    "reload_cmd": "$RELOAD_CMD",
    "certs":      []
})

with open("$REGISTRY", "w") as f:
    json.dump(data, f, indent=2)

print(f"[✓] Service '$SERVICE' added to '$NODE'")
print(f"")
print(f"    Add a cert to it:")
print(f"    ca add-cert --node $NODE --service $SERVICE \\")
print(f"                --domain <domain> --type server \\")
print(f"                --san <ip-or-hostname> [--san <more>] \\")
print(f"                [--peer <nodename>]")
PYEOF