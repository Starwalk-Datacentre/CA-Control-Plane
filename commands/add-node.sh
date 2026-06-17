#!/bin/bash
# commands/add-node.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
KEYS_DIR="$SCRIPT_DIR/keys"
REGISTRY="$SCRIPT_DIR/config/nodes.json"
CERT_USER="cert"

# Common SSH options — no host key checking during bootstrap (no known_hosts yet)
SSH_OPTS=(
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=10
  -o BatchMode=no        # sshpass needs this off for password auth
  -o LogLevel=ERROR      # suppress "Warning: Permanently added..." noise
)

usage() {
  cat <<EOF
Usage:
  ca add-node --name <name> --ip <ip> --port <port> --user <user> --pass <pass>

Flags:
  --name    Friendly name for the node (e.g. grafana-01)
  --ip      IP address of the node
  --port    Bootstrap SSH port printed by cert-node install
  --user    Bootstrap username printed by cert-node install
  --pass    Bootstrap password printed by cert-node install
EOF
  exit 0
}

NAME="" IP="" PORT="" BUSER="" BPASS=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)    NAME="$2";  shift 2 ;;
    --ip)      IP="$2";    shift 2 ;;
    --port)    PORT="$2";  shift 2 ;;
    --user)    BUSER="$2"; shift 2 ;;
    --pass)    BPASS="$2"; shift 2 ;;
    --help|-h) usage ;;
    *) echo "[✗] Unknown flag: $1"; usage ;;
  esac
done

[[ -z "$NAME"  ]] && echo "[✗] --name required"  && exit 1
[[ -z "$IP"    ]] && echo "[✗] --ip required"    && exit 1
[[ -z "$PORT"  ]] && echo "[✗] --port required"  && exit 1
[[ -z "$BUSER" ]] && echo "[✗] --user required"  && exit 1
[[ -z "$BPASS" ]] && echo "[✗] --pass required"  && exit 1

# ── Helper: run a command block on the node via bootstrap credentials ───────
# Usage: bootstrap_ssh <script>
# No -t: we're scripting, not interactive. -t + heredoc stdin fight each other.
# No sudo -S: bootstrap user has NOPASSWD:ALL — no password needed at all.
bootstrap_ssh() {
  sshpass -p "$BPASS" ssh \
    "${SSH_OPTS[@]}" \
    -p "$PORT" \
    "${BUSER}@${IP}" \
    "$@"
}

# ── Keypair ─────────────────────────────────────────────────────────────────
NODE_KEY="$KEYS_DIR/${NAME}_ed25519"
mkdir -p "$KEYS_DIR" "$(dirname "$REGISTRY")"

echo "[*] Generating keypair for $NAME..."

if [[ -f "$NODE_KEY" ]]; then
  echo "[✗] Key already exists at $NODE_KEY"
  echo "    Re-enrolling? Run: ca remove --name $NAME first"
  exit 1
fi

ssh-keygen -t ed25519 -C "ca@${NAME}" -f "$NODE_KEY" -N ""
chmod 600 "$NODE_KEY"
chmod 644 "${NODE_KEY}.pub"
PUBKEY="$(cat "${NODE_KEY}.pub")"
echo "[✓] Keypair generated"

# ── Reachability check ───────────────────────────────────────────────────────
echo "[*] Checking $IP:$PORT ..."

if ! nc -z -w5 "$IP" "$PORT" 2>/dev/null; then
  echo "[✗] Cannot reach $IP:$PORT"
  echo "    Has cert-node install been run on the node?"
  rm -f "$NODE_KEY" "${NODE_KEY}.pub"
  exit 1
fi

echo "[✓] Node reachable"

# ── Distro detection ─────────────────────────────────────────────────────────
# Sentinel prefix "RESULT:" lets us grep past any stray ssh warnings that
# bleed through even with LogLevel=ERROR (banner messages, MOTDs, etc.)
echo "[*] Detecting node distro..."

RAW_DETECT="$(bootstrap_ssh bash << 'ENDSSH'
. /etc/os-release
DISTRO_ID="${ID,,}"
DISTRO_ID_LIKE="${ID_LIKE:-}"
DISTRO_ID_LIKE="${DISTRO_ID_LIKE,,}"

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

echo "RESULT:${FAMILY}|${SSH_SVC}"
ENDSSH
)"

RESULT_LINE="$(echo "$RAW_DETECT" | grep '^RESULT:' | tail -1)"
[[ -z "$RESULT_LINE" ]] && { echo "[✗] Could not detect node distro" >&2; exit 1; }

NODE_FAMILY="$(echo "$RESULT_LINE" | cut -d: -f2 | cut -d'|' -f1)"
NODE_SSH_SVC="$(echo "$RESULT_LINE" | cut -d: -f2 | cut -d'|' -f2)"
echo "[*] Node distro: $NODE_FAMILY (ssh service: $NODE_SSH_SVC)"

# ── Install pubkey for cert user ─────────────────────────────────────────────
# The bootstrap user has NOPASSWD:ALL sudo — just call sudo directly.
# No -t (not interactive), no sudo -S (no password needed), no pipe chain.
# We inject $PUBKEY and $CERT_USER via local heredoc expansion (unquoted EOF).
echo "[*] Installing pubkey for $CERT_USER..."

bootstrap_ssh bash << EOF
set -euo pipefail

# .ssh dir was created by cert-node install, but ensure it exists
sudo mkdir -p /home/${CERT_USER}/.ssh
sudo chmod 700 /home/${CERT_USER}/.ssh

# Write pubkey — printf avoids any ambiguity with echo and special chars
printf '%s\n' '${PUBKEY}' | sudo tee -a /home/${CERT_USER}/.ssh/authorized_keys > /dev/null

sudo chmod 600 /home/${CERT_USER}/.ssh/authorized_keys
# chown to uid:gid of the cert user — avoids hardcoding group name
sudo chown \$(id -u ${CERT_USER}):\$(id -g ${CERT_USER}) \
  /home/${CERT_USER}/.ssh \
  /home/${CERT_USER}/.ssh/authorized_keys

echo "[node] pubkey installed for ${CERT_USER}"
EOF

echo "[✓] Pubkey installed"

# ── Verify key-based access as cert user ─────────────────────────────────────
# Switch to BatchMode=yes here — if key auth fails we want an immediate error,
# not a password prompt hang.
echo "[*] Verifying key-based access as $CERT_USER ..."

if ! ssh \
  -i "$NODE_KEY" \
  -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null \
  -o ConnectTimeout=10 \
  -o BatchMode=yes \
  -o LogLevel=ERROR \
  -p "$PORT" \
  "${CERT_USER}@${IP}" \
  "echo \"[node] auth ok as \$(whoami) on \$(hostname)\""; then
  echo "[✗] Key-based auth failed — check sshd AuthorizedKeysFile config on the node"
  rm -f "$NODE_KEY" "${NODE_KEY}.pub"
  exit 1
fi

echo "[✓] Permanent access confirmed"

echo "[*] Performing Cleanup..."

bootstrap_ssh bash << EOF
set -euo pipefail
sudo sed -i '/# Bootstrap window - temporary/,/PermitTTY yes/d' /etc/ssh/sshd_config
sudo sshd -t || { echo "[!] sshd config invalid after cleanup — NOT reloading" >&2; exit 1; }
sudo systemctl reload ${NODE_SSH_SVC}
sudo systemctl restart ${NODE_SSH_SVC}
echo "[node] bootstrap port closed. exiting..."
EOF


echo "[*] Registering node..."

TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
FINGERPRINT="$(ssh-keygen -lf "${NODE_KEY}.pub" | awk '{print $2}')"

[[ ! -f "$REGISTRY" ]] && echo '{"nodes":[]}' > "$REGISTRY"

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
    "services":      [],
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
echo ""
echo "  IP:          $IP"
echo "  Distro:      $NODE_FAMILY"
echo "  Key:         $NODE_KEY"
echo "  Fingerprint: $FINGERPRINT"
echo "  Enrolled:    $TIMESTAMP"
echo ""
echo "  Next — add a service:"
echo "  ca add-service --node $NAME \\"
echo "                 --service nginx \\"
echo "                 --reload 'sudo /bin/systemctl reload nginx'"
echo ""
echo "  Then add domains to it:"
echo "  ca add-domain --node $NAME \\"
echo "                --service nginx \\"
echo "                --domain example.skillhivelabs.com"
echo "════════════════════════════════════════════════════════"
