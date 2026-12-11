#!/usr/bin/env bash
# Log in to DroppedNeedle's API as a local user and store a Bearer session
# token at ~/.config/droppedneedle/session (mode 600) for scripted admin work.
# Talks to the container directly on proxy-net (skips the Authelia gate).
# Password is read with hidden input and never stored or printed.
# Revoke later with:  dn-login.sh --logout
set -euo pipefail
TOKEN_FILE="$HOME/.config/droppedneedle/session"
IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' droppedneedle | awk '{print $1}')
BASE="http://$IP:8688/api/v3"

if [ "${1:-}" = "--logout" ]; then
  [ -f "$TOKEN_FILE" ] || { echo "no session file"; exit 0; }
  curl -s -o /dev/null -w "logout: HTTP %{http_code}\n" -X POST \
    -H "Authorization: Bearer $(cat "$TOKEN_FILE")" "$BASE/auth/logout"
  rm -f "$TOKEN_FILE"; echo "session file removed"; exit 0
fi

read -rp "DroppedNeedle username: " DN_USER
read -rsp "DroppedNeedle password: " DN_PASS; echo
umask 077; mkdir -p "$(dirname "$TOKEN_FILE")"
RESP=$(DN_USER="$DN_USER" DN_PASS="$DN_PASS" python3 -c '
import json, os, sys, urllib.request, urllib.error
body = json.dumps({"username": os.environ["DN_USER"], "password": os.environ["DN_PASS"], "transport": "bearer"}).encode()
req = urllib.request.Request(sys.argv[1] + "/auth/login", data=body, headers={"Content-Type": "application/json"})
try:
    d = json.load(urllib.request.urlopen(req, timeout=15))
    print(d["token"]); print("OK as %s (%s)" % (d["user"].get("username"), d["user"].get("role")), file=sys.stderr)
except urllib.error.HTTPError as e:
    print("login failed: HTTP %s %s" % (e.code, e.read().decode()[:300]), file=sys.stderr); sys.exit(1)
' "$BASE")
unset DN_PASS
printf '%s' "$RESP" > "$TOKEN_FILE"; chmod 600 "$TOKEN_FILE"
echo "token saved to $TOKEN_FILE"
