#!/bin/bash
# commands/add-route.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REGISTRY="$SCRIPT_DIR/config/nodes.json"

usage() {
  cat <<EOF
Usage:
  ca add-route --name <name> --domain <domain> \\
               --outreach <node> --app <node> \\
               --app-ip <ip> [--app-port <port>] \\
               [--app-cert-name <name>]

Flags:
  --name            Short name for this route (e.g. entertainment)
  --domain          Public domain or internal hostname (e.g. entertainment.linuxguy.tech)
  --outreach        Outreach node name (must be enrolled)
  --app             App node name (must be enrolled)
  --app-ip          IP of the app node (used as SAN on app cert)
  --app-port        Port app node listens on for mTLS (default: 8443)
  --app-cert-name   CN/SAN for app cert (default: app_<name>)
                    Must match proxy_ssl_name in outreach nginx config

Examples:
  ca add-route --name entertainment \\
               --domain entertainment.linuxguy.tech \\
               --outreach outreach-01 --app app-01 \\
               --app-ip 192.168.1.50

  ca add-route --name database \\
               --domain database.linuxguy.tech \\
               --outreach outreach-01 --app db-01 \\
               --app-ip 192.168.1.199 --app-port 8443 \\
               --app-cert-name app_database
EOF
  exit 0
}

NAME="" DOMAIN="" OUTREACH="" APP="" APP_IP="" APP_PORT="8443" APP_CERT_NAME=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)          NAME="$2";          shift 2 ;;
    --domain)        DOMAIN="$2";        shift 2 ;;
    --outreach)      OUTREACH="$2";      shift 2 ;;
    --app)           APP="$2";           shift 2 ;;
    --app-ip)        APP_IP="$2";        shift 2 ;;
    --app-port)      APP_PORT="$2";      shift 2 ;;
    --app-cert-name) APP_CERT_NAME="$2"; shift 2 ;;
    --help|-h) usage ;;
    *) echo "[✗] Unknown flag: $1"; usage ;;
  esac
done

[[ -z "$NAME"     ]] && echo "[✗] --name required"     && exit 1
[[ -z "$DOMAIN"   ]] && echo "[✗] --domain required"   && exit 1
[[ -z "$OUTREACH" ]] && echo "[✗] --outreach required" && exit 1
[[ -z "$APP"      ]] && echo "[✗] --app required"      && exit 1
[[ -z "$APP_IP"   ]] && echo "[✗] --app-ip required"   && exit 1

[[ -z "$APP_CERT_NAME" ]] && APP_CERT_NAME="app_${NAME}"
OUTREACH_CERT_NAME="outreach_${DOMAIN}"
TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

python3 - << PYEOF
import json, sys

with open("$REGISTRY") as f:
    data = json.load(f)

# Validate both nodes are enrolled
nodes_by_name = {n["name"]: n for n in data.get("nodes", [])}

if "$OUTREACH" not in nodes_by_name:
    print("[✗] Outreach node '$OUTREACH' not enrolled — run: ca add-node --name $OUTREACH ...")
    sys.exit(1)

if "$APP" not in nodes_by_name:
    print("[✗] App node '$APP' not enrolled — run: ca add-node --name $APP ...")
    sys.exit(1)

# Check route name not already taken
routes = data.setdefault("routes", [])
if any(r["name"] == "$NAME" for r in routes):
    print("[✗] Route '$NAME' already exists")
    sys.exit(1)

routes.append({
    "name":              "$NAME",
    "domain":            "$DOMAIN",
    "outreach_node":     "$OUTREACH",
    "app_node":          "$APP",
    "app_ip":            "$APP_IP",
    "app_port":          int("$APP_PORT"),
    "app_cert_name":     "$APP_CERT_NAME",
    "outreach_cert":     "$OUTREACH_CERT_NAME",
    "created_at":        "$TIMESTAMP",
    "last_renewed":      None
})

with open("$REGISTRY", "w") as f:
    json.dump(data, f, indent=2)

outreach_node = nodes_by_name["$OUTREACH"]
app_node      = nodes_by_name["$APP"]

print(f"[✓] Route '$NAME' registered")
print(f"")
print(f"  Domain:        $DOMAIN")
print(f"  Outreach:      $OUTREACH ({outreach_node['ip']})")
print(f"  App:           $APP ($APP_IP:$APP_PORT)")
print(f"")
print(f"  Cert pair that will be generated:")
print(f"  outreach cert: $OUTREACH_CERT_NAME.crt  → pushed to $OUTREACH")
print(f"  app cert:      $APP_CERT_NAME.crt        → pushed to $APP")
print(f"  root CA:       root_ca.crt               → pushed to both")
print(f"")
print(f"  Issue now:  ca renew --route $NAME")
print(f"  Or wait for the next scheduled renewal.")
print(f"")
print(f"  Nginx snippets for reference:")
print(f"")
print(f"  [outreach nginx — proxy block]")
print(f"    proxy_ssl_certificate     /etc/certs/$OUTREACH_CERT_NAME.crt;")
print(f"    proxy_ssl_certificate_key /etc/certs/$OUTREACH_CERT_NAME.key;")
print(f"    proxy_ssl_trusted_certificate /etc/certs/root_ca.crt;")
print(f"    proxy_ssl_verify          on;")
print(f"    proxy_ssl_name            \"$APP_CERT_NAME\";")
print(f"    proxy_ssl_server_name     on;")
print(f"")
print(f"  [app nginx — server block listening on $APP_PORT]")
print(f"    ssl_certificate           /etc/certs/$APP_CERT_NAME.crt;")
print(f"    ssl_certificate_key       /etc/certs/$APP_CERT_NAME.key;")
print(f"    ssl_client_certificate    /etc/certs/root_ca.crt;")
print(f"    ssl_verify_client         on;")
PYEOF