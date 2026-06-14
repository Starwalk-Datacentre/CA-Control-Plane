#!/bin/bash
# commands/add-node.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$SCRIPT_DIR/lib/distro.sh" 2>/dev/null || true  # CP-side only

KEYS_DIR="$SCRIPT_DIR/keys"
REGISTRY="$SCRIPT_DIR/config/nodes.json"
CERT_USER="cert"

usage() {
  cat <<EOF
Usage:
  ca add-node --name <name> --ip <ip> --port <port> --user <user> --pass <pass>

Flags:
  --name    Node name (e.g. grafana-01)
  --ip      Node IP address
  --port    Bootstrap SSH port (from cert-node install output)
  --user    Bootstrap username
  --pass    Bootstrap password
  --domain  Domain(s) this node serves — comma separated (optional, add later with ca domain add)
EOF
  exit 0
}

NAME="" IP="" PORT="" BUSER="" BPASS="" DOMAINS=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)    NAME="$2";    shift 2 ;;
    --ip)      IP="$2";      shift 2 ;;
    --port)    PORT="$2";    shift 2 ;;
    --user)    BUSER="$2";   shift 2 ;;
    --pass)    BPASS="$2";   shift 2 ;;
    --domain)  DOMAINS="$2"; shift 2 ;;
    --help|-h) usage ;;
    *) echo "[✗] Unknown flag: $1"; usage ;;
  esac
done

[[ -z "$NAME"  ]] && echo "[✗] --name required"  && exit 1
[[ -z "$IP"    ]] && echo "[✗] --ip required"    && exit 1
[[ -z "$PORT"  ]] && echo "[✗] --port required"  && exit 1
[[ -z "$BUSER" ]] && echo "[✗] --user required"  && exit 1
[[ -z "$BPASS" ]] && echo "[✗] --pass required"  && exit 1

NODE_KEY="$KEYS_DIR/${NAME}_ed25519"
mkdir -p "$KEYS_DIR" "$(dirname "$REGISTRY")"

# ── 1. Generate keypair ───────────────────────────────────────────────────────
echo "[*] Generating keypair for $NAME..."
[[ -f "$NODE_KEY" ]] && echo "[✗] Key exists. Run: ca remove --name $NAME first" && exit 1

ssh-keygen -t ed25519 -C "ca@${NAME}" -f "$NODE_KEY" -N ""
chmod 600 "$NODE_KEY"
chmod 644 "${NODE_KEY}.pub"
PUBKEY="$(cat "${NODE_KEY}.pub")"
echo "[✓] Keypair generated"

# ── 2. Reachability ───────────────────────────────────────────────────────────
echo "[*] Checking $IP:$PORT ..."
if ! nc -z -w5 "$IP" "$PORT" 2>/dev/null; then
  echo "[✗] Cannot reach $IP:$PORT"
  rm -f "$NODE_KEY" "${NODE_KEY}.pub"
  exit 1
fi
echo "[✓] Node reachable"

# ── 3. Bootstrap in — detect distro, install pubkey ──────────────────────────
echo "[*] Connecting via bootstrap credentials..."

NODE_DISTRO_INFO="$(sshpass -p "$BPASS" ssh \
  -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null \
  -o ConnectTimeout=10 \
  -p "$PORT" \
  "${BUSER}@${IP}" \
  bash -s << 'ENDSSH'

# Detect distro on the node
. /etc/os-release
DISTRO_ID="${ID,,}"
DISTRO_ID_LIKE="${ID_LIKE,,}"

if [[ "$DISTRO_ID" =~ ^(ubuntu|debian|linuxmint|pop)$ ]] \
|| [[ "$DISTRO_ID_LIKE" =~ debian ]]; then
  FAMILY="debian"; SSH_SVC="ssh"
elif [[ "$DISTRO_ID" =~ ^(rhel|centos|almalinux|rocky|fedora|ol)$ ]] \
|| [[ "$DISTRO_ID_LIKE" =~ rhel|fedora ]]; then
  FAMILY="rhel"; SSH_SVC="sshd"
elif [[ "$DISTRO_ID" =~ ^(arch|manjaro|endeavouros|garuda)$ ]] \
|| [[ "$DISTRO_ID_LIKE" =~ arch ]]; then
  FAMILY="arch"; SSH_SVC="sshd"
else
  FAMILY="unknown"; SSH_SVC="sshd"
fi

echo "${FAMILY}|${SSH_SVC}"
ENDSSH
)"

NODE_FAMILY="$(echo "$NODE_DISTRO_INFO" | tail -1 | cut -d'|' -f1)"
NODE_SSH_SVC="$(echo "$NODE_DISTRO_INFO" | tail -1 | cut -d'|' -f2)"
echo "[✓] Node distro family: $NODE_FAMILY (ssh service: $NODE_SSH_SVC)"

# ── 4. Install pubkey on node ─────────────────────────────────────────────────
sshpass -p "$BPASS" ssh \
  -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null \
  -o ConnectTimeout=10 \
  -p "$PORT" \
  "${BUSER}@${IP}" \
  bash -s << EOF
echo "$PUBKEY" | sudo tee -a /home/${CERT_USER}/.ssh/authorized_keys > /dev/null
sudo chmod 600 /home/${CERT_USER}/.ssh/authorized_keys
sudo chown ${CERT_USER}:${CERT_USER} /home/${CERT_USER}/.ssh/authorized_keys
echo "[node] pubkey installed"
EOF

echo "[✓] Pubkey installed"

# ── 5. Verify permanent access ───────────────────────────────────────────────
echo "[*] Verifying key-based access..."
if ! ssh \
  -i "$NODE_KEY" \
  -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null \
  -o ConnectTimeout=10 \
  "${CERT_USER}@${IP}" \
  "echo [node] auth ok as \$(whoami) on \$(hostname)"; then
  echo "[✗] Key-based auth failed"
  rm -f "$NODE_KEY" "${NODE_KEY}.pub"
  exit 1
fi
echo "[✓] Permanent access confirmed"

# ── 6. Register with full service map ────────────────────────────────────────
echo "[*] Registering node..."

TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
FINGERPRINT="$(ssh-keygen -lf "${NODE_KEY}.pub" | awk '{print $2}')"
[[ ! -f "$REGISTRY" ]] && echo '{"nodes":[]}' > "$REGISTRY"

# Build domains array from comma-separated input
DOMAINS_JSON="[]"
if [[ -n "$DOMAINS" ]]; then
  DOMAINS_JSON="$(python3 -c "
import json, sys
domains = [d.strip() for d in '$DOMAINS'.split(',')]
print(json.dumps(domains))
")"
fi

python3 - << PYEOF
import json

with open("$REGISTRY") as f:
    data = json.load(f)

data["nodes"] = [n for n in data["nodes"] if n["name"] != "$NAME"]
data["nodes"].append({
    "name":          "$NAME",
    "ip":            "$IP",
    "ssh_port":      22,
    "cert_user":     "$CERT_USER",
    "key":           "$NODE_KEY",
    "fingerprint":   "$FINGERPRINT",
    "distro_family": "$NODE_FAMILY",
    "services": {
        "ssh":        "$NODE_SSH_SVC",
        "nginx":      "nginx",
        "reload_cmd": "sudo /bin/systemctl reload nginx"
    },
    "domains":       $DOMAINS_JSON,
    "enrolled_at":   "$TIMESTAMP",
    "status":        "enrolled",
    "last_renewed":  None
})

with open("$REGISTRY", "w") as f:
    json.dump(data, f, indent=2)
PYEOF

echo "[✓] Node registered"

echo ""
echo "════════════════════════════════════════════════════════"
echo "  $NAME enrolled"
echo "  IP:          $IP"
echo "  Distro:      $NODE_FAMILY"
echo "  Key:         $NODE_KEY"
echo "  Fingerprint: $FINGERPRINT"
echo "  Enrolled:    $TIMESTAMP"
echo ""
echo "  SSH in:  ssh -i $NODE_KEY ${CERT_USER}@${IP}"
echo "════════════════════════════════════════════════════════"