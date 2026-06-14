#!/bin/bash
# commands/renew.sh
# ca renew --node <name>
# ca renew --domain <domain>
# ca renew --all

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REGISTRY="$SCRIPT_DIR/config/nodes.json"
LOCAL_CERT_DIR="/etc/certs"
CA_CERT="$HOME/.step/certs/root_ca.crt"
CA_COMBINED_CERT="$HOME/.step/certs/combined_root.crt"
CA_KEY="$HOME/.step/secrets/root_ca_key"
CA_PASS_FILE="$HOME/.step/secrets/ca_pass.txt"

usage() {
  cat <<EOF
Usage:
  ca renew --node <name>       Renew all certs on a specific node
  ca renew --domain <domain>   Renew cert for a specific domain
  ca renew --all               Renew all certs on all nodes
EOF
  exit 0
}

NODE="" DOMAIN="" ALL=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --node)    NODE="$2";   shift 2 ;;
    --domain)  DOMAIN="$2"; shift 2 ;;
    --all)     ALL=true;    shift ;;
    --help|-h) usage ;;
    *) echo "[✗] Unknown flag: $1"; usage ;;
  esac
done

[[ -z "$NODE" && -z "$DOMAIN" && "$ALL" == false ]] && usage

# ── Helper: renew all domains on a single node entry ─────────────────────────
renew_node() {
  local node_json="$1"

  local name ip port cert_user key reload_cmd
  name="$(echo "$node_json"        | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['name'])")"
  ip="$(echo "$node_json"          | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['ip'])")"
  port="$(echo "$node_json"        | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('ssh_port',22))")"
  cert_user="$(echo "$node_json"   | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['cert_user'])")"
  key="$(echo "$node_json"         | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['key'])")"
  reload_cmd="$(echo "$node_json"  | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['services']['reload_cmd'])")"
  domains="$(echo "$node_json"     | python3 -c "import sys,json; d=json.load(sys.stdin); [print(x) for x in d.get('domains',[])]")"

  echo "[*] Renewing node: $name ($ip)"

  if [[ -z "$domains" ]]; then
    echo "[!] No domains configured for $name — skipping"
    return
  fi

  while IFS= read -r domain; do
    [[ -z "$domain" ]] && continue
    renew_domain_on_node "$domain" "$name" "$ip" "$port" "$cert_user" "$key" "$reload_cmd"
  done <<< "$domains"

  # Reload once after all certs pushed
  echo "[*] Reloading nginx on $name..."
  ssh -i "$key" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -p "$port" \
    "${cert_user}@${ip}" \
    "$reload_cmd"

  # Update last_renewed in registry
  python3 - << PYEOF
import json
from datetime import datetime, timezone

with open("$REGISTRY") as f:
    data = json.load(f)

for node in data["nodes"]:
    if node["name"] == "$name":
        node["last_renewed"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

with open("$REGISTRY", "w") as f:
    json.dump(data, f, indent=2)
PYEOF

  echo "[✓] $name renewed"
}

# ── Helper: issue + push a single domain cert ─────────────────────────────────
renew_domain_on_node() {
  local domain="$1" name="$2" ip="$3" port="$4" cert_user="$5" key="$6" reload_cmd="$7"

  echo "  -> $domain"

  local cert_file="${LOCAL_CERT_DIR}/${domain}.crt"
  local key_file="${LOCAL_CERT_DIR}/${domain}.key"

  step certificate create "$domain" \
    "$cert_file" \
    "$key_file" \
    --san "$domain" \
    --san "$ip" \
    --profile leaf \
    --ca "$CA_CERT" \
    --ca-key "$CA_KEY" \
    --ca-password-file "$CA_PASS_FILE" \
    --no-password \
    --insecure \
    --not-after 24h \
    --force

  # Atomic push — write to tmp, then mv on node
  scp -i "$key" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -P "$port" \
    "$cert_file" "${cert_user}@${ip}:/etc/certs/${domain}.crt.tmp"

  scp -i "$key" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -P "$port" \
    "$key_file" "${cert_user}@${ip}:/etc/certs/${domain}.key.tmp"

  # Push combined CA cert
  scp -i "$key" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -P "$port" \
    "$CA_COMBINED_CERT" "${cert_user}@${ip}:/etc/certs/root_ca.crt"

  # Atomic rename on node
  ssh -i "$key" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -p "$port" \
    "${cert_user}@${ip}" \
    "mv /etc/certs/${domain}.crt.tmp /etc/certs/${domain}.crt && \
     mv /etc/certs/${domain}.key.tmp /etc/certs/${domain}.key"
}

# ── Dispatch ──────────────────────────────────────────────────────────────────
if [[ "$ALL" == true ]]; then
  echo "[*] Renewing all nodes..."
  python3 -c "
import json, sys
with open('$REGISTRY') as f:
    data = json.load(f)
for node in data['nodes']:
    print(json.dumps(node))
" | while IFS= read -r node_json; do
    renew_node "$node_json"
  done

elif [[ -n "$NODE" ]]; then
  node_json="$(python3 -c "
import json, sys
with open('$REGISTRY') as f:
    data = json.load(f)
match = next((n for n in data['nodes'] if n['name'] == '$NODE'), None)
if not match:
    print('NOT_FOUND')
    sys.exit(1)
print(json.dumps(match))
")"
  renew_node "$node_json"

elif [[ -n "$DOMAIN" ]]; then
  node_json="$(python3 -c "
import json, sys
with open('$REGISTRY') as f:
    data = json.load(f)
match = next((n for n in data['nodes'] if '$DOMAIN' in n.get('domains', [])), None)
if not match:
    print('NOT_FOUND')
    sys.exit(1)
print(json.dumps(match))
")"
  name="$(echo "$node_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['name'])")"
  ip="$(echo "$node_json"   | python3 -c "import sys,json; print(json.load(sys.stdin)['ip'])")"
  port="$(echo "$node_json" | python3 -c "import sys,json; print(json.load(sys.stdin).get('ssh_port',22))")"
  cert_user="$(echo "$node_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['cert_user'])")"
  key="$(echo "$node_json"       | python3 -c "import sys,json; print(json.load(sys.stdin)['key'])")"
  reload_cmd="$(echo "$node_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['services']['reload_cmd'])")"

  renew_domain_on_node "$DOMAIN" "$name" "$ip" "$port" "$cert_user" "$key" "$reload_cmd"

  ssh -i "$key" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -p "$port" \
    "${cert_user}@${ip}" \
    "$reload_cmd"

  echo "[✓] $DOMAIN renewed"
fi