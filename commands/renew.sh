#!/bin/bash
# commands/renew.sh
# ca renew --node <name>
# ca renew --route <name>
# ca renew --domain <domain>
# ca renew --all

set -euo pipefail

SCRIPT_DIR="/opt/ca"
REGISTRY="$SCRIPT_DIR/config/nodes.json"
CA_CONF="$SCRIPT_DIR/config/ca.conf"

[[ ! -f "$CA_CONF"  ]] && echo "[✗] CA config not found — has install.sh been run?" && exit 1
[[ ! -f "$REGISTRY" ]] && echo "[✗] Registry not found" && exit 1

source "$CA_CONF"

usage() {
  cat <<USAGE_EOF
Usage:
  ca renew --route <name>      Renew the mTLS cert pair for a route
  ca renew --node <name>       Renew all certs (routes) touching a node
  ca renew --domain <domain>   Renew cert pair for a domain
  ca renew --all               Renew everything
USAGE_EOF
  exit 0
}

NODE="" ROUTE="" DOMAIN="" ALL=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --node)    NODE="$2";   shift 2 ;;
    --route)   ROUTE="$2";  shift 2 ;;
    --domain)  DOMAIN="$2"; shift 2 ;;
    --all)     ALL=true;    shift ;;
    --help|-h) usage ;;
    *) echo "[✗] Unknown flag: $1"; usage ;;
  esac
done

[[ -z "$NODE" && -z "$ROUTE" && -z "$DOMAIN" && "$ALL" == false ]] && usage

# Required config values from /opt/ca/config/ca.conf
: "${CA_KEY_ENC:?CA_KEY_ENC is not set in $CA_CONF}"
: "${CA_PASS_FILE:?CA_PASS_FILE is not set in $CA_CONF}"
: "${CA_CERT:?CA_CERT is not set in $CA_CONF}"
: "${LOCAL_CERT_DIR:?LOCAL_CERT_DIR is not set in $CA_CONF}"
: "${REMOTE_CERT_DIR:?REMOTE_CERT_DIR is not set in $CA_CONF}"
: "${CA_CHAIN:? CA_CHAIN is not set in $CA_CONF}"
[[ ! -f "$CA_KEY_ENC" ]] && echo "[✗] Encrypted CA key not found: $CA_KEY_ENC" && exit 1
[[ ! -f "$CA_PASS_FILE" ]] && echo "[✗] CA password file not found: $CA_PASS_FILE" && exit 1
[[ ! -f "$CA_CERT" ]] && echo "[✗] CA certificate not found: $CA_CERT" && exit 1
[[ ! -f "$CA_CHAIN" ]] && echo "[] CA Chain certificate not found: $CA_CHAIN" && exit 1
# Decrypt the custom openssl-enc encrypted CA key blob into a temporary key,
# then normalize it into an unencrypted PEM private key that step can read.
# This avoids all interactive password prompts.
PLAINTEXT_KEY_RAW=$(mktemp)
PLAINTEXT_KEY=$(mktemp)
chmod 600 "$PLAINTEXT_KEY_RAW" "$PLAINTEXT_KEY"

cleanup_keys() {
  shred -u "$PLAINTEXT_KEY_RAW" "$PLAINTEXT_KEY" 2>/dev/null || rm -f "$PLAINTEXT_KEY_RAW" "$PLAINTEXT_KEY"
}
trap cleanup_keys EXIT

if ! openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -d \
  -in "$CA_KEY_ENC" \
  -out "$PLAINTEXT_KEY_RAW" \
  -pass "file:$CA_PASS_FILE" 2>/dev/null; then
  echo "[✗] Failed to decrypt root CA key. Check CA_PASS_FILE and CA_KEY_ENC."
  exit 1
fi

if ! openssl pkey \
  -in "$PLAINTEXT_KEY_RAW" \
  -passin "file:$CA_PASS_FILE" \
  -out "$PLAINTEXT_KEY"; then
  echo "[✗] Decrypted CA key is not a valid private key PEM after openssl enc decrypt."
  echo "    CA_KEY_ENC may not contain a PEM private key encrypted with openssl enc."
  exit 1
fi

if ! openssl pkey -in "$PLAINTEXT_KEY" -noout >/dev/null 2>&1; then
  echo "[✗] Temporary CA key validation failed."
  exit 1
fi

echo "[✓] Root CA key decrypted and normalized for this run only"

get_node() {
  local node_name="$1"
  python3 - "$REGISTRY" "$node_name" << 'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
match = next((n for n in data["nodes"] if n["name"] == sys.argv[2]), None)
if not match:
    print(f"[✗] Node '{sys.argv[2]}' not found in registry", file=sys.stderr)
    sys.exit(1)
print(json.dumps(match))
PYEOF
}

issue_and_push() {
  local cert_name="$1"
  local cn="$2"
  local sans_json="$3"
  local type="$4"
  local node_ip="$5"
  local node_port="$6"
  local cert_user="$7"
  local node_key="$8"

  local cert_file="${LOCAL_CERT_DIR}/${cert_name}.crt"
  local key_file="${LOCAL_CERT_DIR}/${cert_name}.key"

  mkdir -p "$LOCAL_CERT_DIR"

  local san_flags=()
  while IFS= read -r san; do
    san_flags+=(--san "$san")
  done < <(python3 -c "import json,sys; [print(s) for s in json.loads(sys.argv[1])]" "$sans_json")

  local eku
  case "$type" in
    server) eku="serverAuth" ;;
    client) eku="clientAuth" ;;
    both)   eku="serverAuth,clientAuth" ;;
    *) echo "[✗] Unknown cert type: $type"; exit 1 ;;
  esac

  step certificate create "$cn" \
    "$cert_file" "$key_file" \
    "${san_flags[@]}" \
    --profile leaf \
    --ca "$CA_CERT" \
    --ca-key "$PLAINTEXT_KEY" \
    --no-password \
    --insecure \
    --not-after 25h \
    --set "extendedKeyUsage=${eku}" \
    --force

  echo "    [issued] ${cert_name}.crt  cn=${cn}  type=${type}"

  scp -i "$node_key" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -P "$node_port" \
    "$cert_file" "${cert_user}@${node_ip}:${REMOTE_CERT_DIR}/${cert_name}.crt.tmp"

  scp -i "$node_key" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -P "$node_port" \
    "$key_file" "${cert_user}@${node_ip}:${REMOTE_CERT_DIR}/${cert_name}.key.tmp"

  scp -i "$node_key" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -P "$node_port" \
    "$CA_CHAIN" "${cert_user}@${node_ip}:${REMOTE_CERT_DIR}/root_ca.crt"

  ssh -i "$node_key" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o BatchMode=yes \
    -p "$node_port" \
    "${cert_user}@${node_ip}" \
    "mv ${REMOTE_CERT_DIR}/${cert_name}.crt.tmp ${REMOTE_CERT_DIR}/${cert_name}.crt && \
     mv ${REMOTE_CERT_DIR}/${cert_name}.key.tmp ${REMOTE_CERT_DIR}/${cert_name}.key"

  echo "    [pushed]  ${cert_name}.crt/.key -> ${node_ip}"
}

reload_nginx() {
  local node_json="$1"
  local ip port cert_user node_key name reload_cmd
  ip=$(echo "$node_json"        | python3 -c "import sys,json; print(json.load(sys.stdin)['ip'])")
  port=$(echo "$node_json"      | python3 -c "import sys,json; print(json.load(sys.stdin).get('ssh_port',22))")
  cert_user=$(echo "$node_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['cert_user'])")
  node_key=$(echo "$node_json"  | python3 -c "import sys,json; print(json.load(sys.stdin)['key'])")
  name=$(echo "$node_json"      | python3 -c "import sys,json; print(json.load(sys.stdin)['name'])")

  reload_cmd=$(echo "$node_json" | python3 -c "
import sys, json
data = json.load(sys.stdin)
svc = next((s for s in data.get('services',[]) if s['name']=='nginx'), None)
print(svc['reload_cmd'] if svc else 'sudo /bin/systemctl reload nginx')
")

  echo "    [reload]  nginx on $name ($ip)"
  ssh -i "$node_key" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o BatchMode=yes \
    -p "$port" \
    "${cert_user}@${ip}" \
    "$reload_cmd"
}

renew_route() {
  local route_json="$1"

  local rname domain outreach_node app_node app_ip app_port app_cert outreach_cert
  rname=$(echo "$route_json"         | python3 -c "import sys,json; print(json.load(sys.stdin)['name'])")
  domain=$(echo "$route_json"        | python3 -c "import sys,json; print(json.load(sys.stdin)['domain'])")
  outreach_node=$(echo "$route_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['outreach_node'])")
  app_node=$(echo "$route_json"      | python3 -c "import sys,json; print(json.load(sys.stdin)['app_node'])")
  app_ip=$(echo "$route_json"        | python3 -c "import sys,json; print(json.load(sys.stdin)['app_ip'])")
  app_port=$(echo "$route_json"      | python3 -c "import sys,json; print(json.load(sys.stdin)['app_port'])")
  app_cert=$(echo "$route_json"      | python3 -c "import sys,json; print(json.load(sys.stdin)['app_cert_name'])")
  outreach_cert=$(echo "$route_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['outreach_cert'])")

  echo ""
  echo "[*] Route: $rname  ($domain)"
  echo "    $outreach_node -> $app_node ($app_ip:$app_port)"

  local outreach_json app_json
  outreach_json=$(get_node "$outreach_node")
  app_json=$(get_node "$app_node")

  local outreach_ip outreach_port outreach_user outreach_key
  outreach_ip=$(echo "$outreach_json"   | python3 -c "import sys,json; print(json.load(sys.stdin)['ip'])")
  outreach_port=$(echo "$outreach_json" | python3 -c "import sys,json; print(json.load(sys.stdin).get('ssh_port',22))")
  outreach_user=$(echo "$outreach_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['cert_user'])")
  outreach_key=$(echo "$outreach_json"  | python3 -c "import sys,json; print(json.load(sys.stdin)['key'])")

  local app_ssh_port app_user app_key
  app_ssh_port=$(echo "$app_json" | python3 -c "import sys,json; print(json.load(sys.stdin).get('ssh_port',22))")
  app_user=$(echo "$app_json"     | python3 -c "import sys,json; print(json.load(sys.stdin)['cert_user'])")
  app_key=$(echo "$app_json"      | python3 -c "import sys,json; print(json.load(sys.stdin)['key'])")

  local outreach_node_ip
  outreach_node_ip=$(echo "$outreach_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['ip'])")
  local outreach_sans
  outreach_sans=$(python3 -c "import json; print(json.dumps(['$domain', '$outreach_node_ip']))")

  echo ""
  echo "  -- Outreach client cert --"
  issue_and_push \
    "$outreach_cert" \
    "$domain" \
    "$outreach_sans" \
    "client" \
    "$outreach_ip" "$outreach_port" "$outreach_user" "$outreach_key"

  local app_sans
  app_sans=$(python3 -c "import json; print(json.dumps(['$app_cert', '$app_ip']))")

  echo ""
  echo "  -- App server cert --"
  issue_and_push \
    "$app_cert" \
    "$app_cert" \
    "$app_sans" \
    "server" \
    "$app_ip" "$app_ssh_port" "$app_user" "$app_key"

  echo ""
  reload_nginx "$outreach_json"
  reload_nginx "$app_json"

  python3 - "$REGISTRY" "$rname" << 'PYEOF'
import json, sys
from datetime import datetime, timezone
with open(sys.argv[1]) as f:
    data = json.load(f)
for route in data.get("routes", []):
    if route["name"] == sys.argv[2]:
        route["last_renewed"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
with open(sys.argv[1], "w") as f:
    json.dump(data, f, indent=2)
PYEOF

  echo ""
  echo "[✓] Route '$rname' cert pair renewed"
}

# Dispatch
echo ""
echo "=== ca renew - $(date -u '+%Y-%m-%d %H:%M:%S UTC') ==="

if [[ "$ALL" == true ]]; then
  echo "[*] Renewing all routes..."

  mapfile -t routes < <(python3 - "$REGISTRY" << 'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)

for route in data.get("routes", []):
    print(json.dumps(route))
PYEOF
)

  echo "[*] Found ${#routes[@]} route(s)"

  for route_json in "${routes[@]}"; do
    route_name=$(echo "$route_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['name'])")
    echo ""
    echo "[*] Renewing route from --all: $route_name"

    renew_route "$route_json"
  done
elif [[ -n "$ROUTE" ]]; then
  route_json=$(python3 - "$REGISTRY" "$ROUTE" << 'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
match = next((r for r in data.get("routes",[]) if r["name"] == sys.argv[2]), None)
if not match:
    print(f"[✗] Route '{sys.argv[2]}' not found", file=sys.stderr)
    sys.exit(1)
print(json.dumps(match))
PYEOF
  )
  renew_route "$route_json"

elif [[ -n "$NODE" ]]; then
  echo "[*] Renewing all routes touching node: $NODE"
  python3 - "$REGISTRY" "$NODE" << 'PYEOF' | while IFS= read -r route_json; do
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
node_name = sys.argv[2]
for route in data.get("routes", []):
    if route["outreach_node"] == node_name or route["app_node"] == node_name:
        print(json.dumps(route))
PYEOF
    renew_route "$route_json"
  done

elif [[ -n "$DOMAIN" ]]; then
  route_json=$(python3 - "$REGISTRY" "$DOMAIN" << 'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
match = next((r for r in data.get("routes",[]) if r["domain"] == sys.argv[2]), None)
if not match:
    print(f"[✗] No route found for domain '{sys.argv[2]}'", file=sys.stderr)
    sys.exit(1)
print(json.dumps(match))
PYEOF
  )
  renew_route "$route_json"
fi

echo ""
echo "=== done ==="
