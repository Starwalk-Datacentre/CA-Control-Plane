#!/bin/bash
# commands/add-cert.sh
# ca add-cert --node <name> --service <svc> --domain <domain>
#             --type <server|client|both>
#             --san <value> [--san <value> ...]
#             [--peer <nodename> ...]
#
# Registers a cert definition under a service on a node.
# The cert is issued and pushed on the next renewal (or: ca renew --domain <domain>)
#
# TYPE meanings:
#   server  — this node is being connected TO. Cert proves its identity to clients.
#   client  — this node initiates connections. Cert is presented to upstreams.
#   both    — node is server and client (common for middle-tier app nodes in a mesh)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REGISTRY="$SCRIPT_DIR/config/nodes.json"

usage() {
  cat <<EOF
Usage:
  ca add-cert --node <name> --service <svc> --domain <domain> \\
              --type <server|client|both> \\
              --san <value> [--san <value> ...] \\
              [--peer <nodename> ...]

Flags:
  --node      Node name
  --service   Service name on that node
  --domain    Primary name for this cert (used as filename: <domain>.crt)
  --type      server | client | both
  --san       Subject alternative name — IP or hostname (repeatable)
  --peer      Node name that will verify this cert (informational, repeatable)

Examples:
  # Outreach node — server cert (app nodes connect to it)
  ca add-cert --node outreach-01 --service nginx \\
              --domain outreach.internal --type server \\
              --san outreach.internal --san 192.168.1.200 \\
              --peer app-01 --peer app-02

  # Outreach node — client cert (it connects to app nodes)
  ca add-cert --node outreach-01 --service nginx \\
              --domain outreach-client.internal --type client \\
              --san outreach.internal --san 192.168.1.200 \\
              --peer app-01 --peer app-02

  # App node — both (accepts from outreach, connects to backend)
  ca add-cert --node app-01 --service nginx \\
              --domain app-01.internal --type both \\
              --san app-01.internal --san 192.168.1.50 \\
              --peer outreach-01 --peer backend-01
EOF
  exit 0
}

NODE="" SERVICE="" DOMAIN="" TYPE=""
SANS=()
PEERS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --node)    NODE="$2";    shift 2 ;;
    --service) SERVICE="$2"; shift 2 ;;
    --domain)  DOMAIN="$2";  shift 2 ;;
    --type)    TYPE="$2";    shift 2 ;;
    --san)     SANS+=("$2"); shift 2 ;;
    --peer)    PEERS+=("$2"); shift 2 ;;
    --help|-h) usage ;;
    *) echo "[✗] Unknown flag: $1"; usage ;;
  esac
done

[[ -z "$NODE"    ]] && echo "[✗] --node required"    && exit 1
[[ -z "$SERVICE" ]] && echo "[✗] --service required" && exit 1
[[ -z "$DOMAIN"  ]] && echo "[✗] --domain required"  && exit 1
[[ -z "$TYPE"    ]] && echo "[✗] --type required (server|client|both)" && exit 1

if [[ ! "$TYPE" =~ ^(server|client|both)$ ]]; then
  echo "[✗] --type must be one of: server, client, both"
  exit 1
fi

if [[ ${#SANS[@]} -eq 0 ]]; then
  echo "[✗] At least one --san required (e.g. --san 192.168.1.50 --san app-01.internal)"
  exit 1
fi

[[ ! -f "$REGISTRY" ]] && echo "[✗] Registry not found" && exit 1

# Build JSON arrays from bash arrays
SANS_JSON=$(python3 -c "import json,sys; print(json.dumps(sys.argv[1:]))" -- "${SANS[@]}")
PEERS_JSON=$(python3 -c "import json,sys; print(json.dumps(sys.argv[1:]))" -- "${PEERS[@]:-}")

python3 - << PYEOF
import json, sys

with open("$REGISTRY") as f:
    data = json.load(f)

# Find node
node = next((n for n in data["nodes"] if n["name"] == "$NODE"), None)
if not node:
    print("[✗] Node '$NODE' not found")
    sys.exit(1)

# Find service
service = next((s for s in node.get("services", []) if s["name"] == "$SERVICE"), None)
if not service:
    print(f"[✗] Service '$SERVICE' not found on '$NODE'")
    print(f"    Add it: ca add-service --node $NODE --service $SERVICE --reload '<cmd>'")
    sys.exit(1)

# Check domain not already registered anywhere in registry
for n in data["nodes"]:
    for s in n.get("services", []):
        for c in s.get("certs", []):
            if c["domain"] == "$DOMAIN":
                print(f"[✗] Domain '$DOMAIN' already registered on node '{n['name']}' service '{s['name']}'")
                sys.exit(1)

sans  = $SANS_JSON
peers = $PEERS_JSON

service.setdefault("certs", []).append({
    "domain": "$DOMAIN",
    "type":   "$TYPE",
    "sans":   sans,
    "peers":  [p for p in peers if p]
})

with open("$REGISTRY", "w") as f:
    json.dump(data, f, indent=2)

print(f"[✓] Cert registered: $DOMAIN")
print(f"    Node:    $NODE")
print(f"    Service: $SERVICE")
print(f"    Type:    $TYPE")
print(f"    SANs:    {', '.join(sans)}")
if peers:
    print(f"    Peers:   {', '.join(p for p in peers if p)}")
print(f"")
print(f"    Issue now:  ca renew --domain $DOMAIN")
print(f"    Or wait for the next scheduled renewal.")
PYEOF
