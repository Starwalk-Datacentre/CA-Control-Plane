#!/bin/bash
# commands/remove.sh
# ca remove --name <name> [--purge]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REGISTRY="$SCRIPT_DIR/config/nodes.json"
KEYS_DIR="$SCRIPT_DIR/keys"

usage() {
  cat <<EOF
Usage:
  ca remove --name <name>           Remove node from registry
  ca remove --name <name> --purge   Also delete keypair from disk
EOF
  exit 0
}

NAME="" PURGE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)    NAME="$2"; shift 2 ;;
    --purge)   PURGE=true; shift ;;
    --help|-h) usage ;;
    *) echo "[✗] Unknown flag: $1"; usage ;;
  esac
done

[[ -z "$NAME"   ]] && echo "[✗] --name required"                       && exit 1
[[ ! -f "$REGISTRY" ]] && echo "[✗] Registry not found"               && exit 1

EXISTS=$(python3 - "$REGISTRY" "$NAME" << 'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
match = next((n for n in data["nodes"] if n["name"] == sys.argv[2]), None)
print("yes" if match else "no")
PYEOF
)

[[ "$EXISTS" == "no" ]] && echo "[✗] Node '$NAME' not found" && exit 1

KEY_PATH=$(python3 - "$REGISTRY" "$NAME" << 'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
match = next((n for n in data["nodes"] if n["name"] == sys.argv[2]), None)
print(match.get("key", "") if match else "")
PYEOF
)

echo ""
echo "  Node to remove: $NAME"
[[ "$PURGE" == true ]] && echo "  Keypair will be deleted (--purge)"
echo ""
read -rp "  Are you sure? [y/N] " confirm
[[ "$confirm" != "y" && "$confirm" != "Y" ]] && echo "Aborted." && exit 0

python3 - "$REGISTRY" "$NAME" << 'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
before = len(data["nodes"])
data["nodes"] = [n for n in data["nodes"] if n["name"] != sys.argv[2]]
with open(sys.argv[1], "w") as f:
    json.dump(data, f, indent=2)
print(f"[✓] '{sys.argv[2]}' removed from registry")
PYEOF

if [[ "$PURGE" == true && -n "$KEY_PATH" && -f "$KEY_PATH" ]]; then
  shred -u "$KEY_PATH" "${KEY_PATH}.pub" 2>/dev/null || rm -f "$KEY_PATH" "${KEY_PATH}.pub"
  echo "[✓] Keypair shredded: $KEY_PATH"
fi

echo ""
echo "════════════════════════════════════════════════════════"
echo "  $NAME removed."
echo "  The node itself is untouched — it rests peacefully."
echo "════════════════════════════════════════════════════════"