#!/bin/bash
# commands/status.sh
# ca status [--node <name>]
# Shows live cert expiry, nginx status, last renewal per node

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REGISTRY="$SCRIPT_DIR/config/nodes.json"

usage() {
  cat <<EOF
Usage:
  ca status                  Show status of all enrolled nodes
  ca status --node <name>    Show detailed status for a specific node
EOF
  exit 0
}

NODE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --node)   NODE="$2"; shift 2 ;;
    --help|-h) usage ;;
    *) echo "[✗] Unknown flag: $1"; usage ;;
  esac
done

[[ ! -f "$REGISTRY" ]] && echo "No nodes enrolled yet." && exit 0

# ── Helper: check cert expiry on a remote node ────────────────────────────────
check_node_status() {
  local node_json="$1"

  local name ip port cert_user key reload_cmd
  name=$(echo "$node_json"       | python3 -c "import sys,json; print(json.load(sys.stdin)['name'])")
  ip=$(echo "$node_json"         | python3 -c "import sys,json; print(json.load(sys.stdin)['ip'])")
  port=$(echo "$node_json"       | python3 -c "import sys,json; print(json.load(sys.stdin).get('ssh_port',22))")
  cert_user=$(echo "$node_json"  | python3 -c "import sys,json; print(json.load(sys.stdin)['cert_user'])")
  key=$(echo "$node_json"        | python3 -c "import sys,json; print(json.load(sys.stdin)['key'])")
  distro=$(echo "$node_json"     | python3 -c "import sys,json; print(json.load(sys.stdin).get('distro_family','—'))")
  domains=$(echo "$node_json"    | python3 -c "import sys,json; [print(x) for x in json.load(sys.stdin).get('domains',[])]")
  renewed=$(echo "$node_json"    | python3 -c "import sys,json; print(json.load(sys.stdin).get('last_renewed') or 'never')")
  nginx_svc=$(echo "$node_json"  | python3 -c "import sys,json; print(json.load(sys.stdin)['services']['nginx'])")

  echo ""
  echo "  ┌─ $name ($ip) [$distro]"

  # ── SSH reachability ────────────────────────────────────────────────────────
  if ! nc -z -w3 "$ip" "$port" 2>/dev/null; then
    echo "  │  [✗] UNREACHABLE on port $port"
    echo "  └─ last renewed: $renewed"
    return
  fi

  # ── Run remote checks over SSH ──────────────────────────────────────────────
  remote_output=$(ssh \
    -i "$key" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=6 \
    -o BatchMode=yes \
    -p "$port" \
    "${cert_user}@${ip}" \
    bash -s << REMOTE
set -euo pipefail

NGINX_STATUS=\$(systemctl is-active ${nginx_svc} 2>/dev/null || echo "inactive")
echo "NGINX:\$NGINX_STATUS"

# Check expiry of each cert file in /etc/certs
for crt in /etc/certs/*.crt; do
  [[ "\$crt" == *"root_ca"* ]] && continue
  [[ ! -f "\$crt" ]] && continue
  expiry=\$(openssl x509 -enddate -noout -in "\$crt" 2>/dev/null | cut -d= -f2)
  expiry_epoch=\$(date -d "\$expiry" +%s 2>/dev/null || echo 0)
  now_epoch=\$(date +%s)
  diff_hours=\$(( (expiry_epoch - now_epoch) / 3600 ))
  echo "CERT:\$(basename \$crt):\$diff_hours:\$expiry"
done
REMOTE
  2>/dev/null) || {
    echo "  │  [✗] SSH AUTH FAILED — key may be invalid"
    echo "  └─ last renewed: $renewed"
    return
  }

  # ── Parse nginx status ──────────────────────────────────────────────────────
  nginx_status=$(echo "$remote_output" | grep "^NGINX:" | cut -d: -f2)
  if [[ "$nginx_status" == "active" ]]; then
    echo "  │  nginx:       ✓ active"
  else
    echo "  │  nginx:       ✗ $nginx_status"
  fi

  echo "  │  last renewed: $renewed"
  echo "  │"

  # ── Parse cert lines ────────────────────────────────────────────────────────
  while IFS= read -r line; do
    [[ "$line" != CERT:* ]] && continue
    IFS=: read -r _ certfile hours expiry <<< "$line"

    if (( hours < 0 )); then
      icon="✗ EXPIRED"
    elif (( hours < 4 )); then
      icon="⚠ EXPIRING in ${hours}h"
    elif (( hours < 12 )); then
      icon="⚠ ${hours}h remaining"
    else
      icon="✓ ${hours}h remaining"
    fi

    printf "  │  %-40s %s\n" "$certfile" "$icon"
    printf "  │  %-40s expires: %s\n" "" "$expiry"
    echo "  │"
  done <<< "$remote_output"

  # ── If no certs found ───────────────────────────────────────────────────────
  cert_count=$(echo "$remote_output" | grep -c "^CERT:" || true)
  [[ "$cert_count" -eq 0 ]] && echo "  │  [!] No certs found in /etc/certs"

  echo "  └─ domains: $(echo "$domains" | tr '\n' ' ' || echo '—')"
}

# ── Dispatch ──────────────────────────────────────────────────────────────────
echo ""
echo "══════════════════════════════════════════════════════════════"
echo "  CA Status Report — $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
echo "══════════════════════════════════════════════════════════════"

if [[ -n "$NODE" ]]; then
  node_json=$(python3 - "$REGISTRY" "$NODE" << 'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
match = next((n for n in data["nodes"] if n["name"] == sys.argv[2]), None)
if not match:
    print("NOT_FOUND"); sys.exit(1)
import json; print(json.dumps(match))
PYEOF
  )
  check_node_status "$node_json"
else
  python3 - "$REGISTRY" << 'PYEOF' | while IFS= read -r node_json; do
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
for node in data["nodes"]:
    print(json.dumps(node))
PYEOF
    check_node_status "$node_json"
  done
fi

echo ""
echo "══════════════════════════════════════════════════════════════"
echo ""