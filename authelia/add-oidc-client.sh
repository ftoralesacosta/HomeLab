#!/usr/bin/env bash
# Add an OIDC client to Authelia (file config) in one step: generate the secret and
# its PBKDF2 digest, insert the client into configuration.yml, record the plaintext
# secret in ../.env, validate the config and restart Authelia.
#
#   add-oidc-client.sh [--dry-run] [--auth-method basic|post] <client_id> <client_name> <redirect_uri> [policy]
#
# --auth-method sets token_endpoint_auth_method: how the app sends its client secret
# to the token endpoint. basic (default, client_secret_basic) suits Open WebUI and
# Actual; post (client_secret_post) is needed by apps that only send it in the request
# body, e.g. DroppedNeedle and Kavita. A mismatch shows up as a failed SSO login and
# Authelia logs "...configured to only support 'token_endpoint_auth_method' method...".
#
# Example (DroppedNeedle, music):
#   ./add-oidc-client.sh --auth-method post droppedneedle DroppedNeedle \
#       https://music.ftoralesacosta.me/api/v3/auth/oidc/callback approved
#
#   ./add-oidc-client.sh --dry-run myapp MyApp https://x.example.com/cb media
#
# The secret lands in ../.env as <CLIENT_ID>_OIDC_CLIENT_SECRET (also printed once
# at the end - paste it into the app). Existing clients and env vars are never
# overwritten. The new config is validated before it replaces configuration.yml (the
# old one is kept as configuration.yml.bak-oidc-*); on failure nothing is changed.
set -euo pipefail
DRY=0; AUTH=basic
while [ $# -gt 0 ]; do
  case $1 in
    --dry-run) DRY=1; shift ;;
    --auth-method) AUTH=${2:-}; shift 2 || true ;;
    --auth-method=*) AUTH=${1#*=}; shift ;;
    --*) echo "unknown option: $1"; exit 1 ;;
    *) break ;;
  esac
done
if [ $# -lt 3 ]; then sed -n '3,22p' "$0"; exit 1; fi
case $AUTH in
  basic|client_secret_basic) AUTH=client_secret_basic ;;
  post|client_secret_post)   AUTH=client_secret_post ;;
  *) echo "--auth-method: basic or post"; exit 1 ;;
esac
CID=$1; NAME=$2; REDIR=$3; POLICY=${4:-approved}
[[ $CID =~ ^[A-Za-z0-9._-]+$ ]] || { echo "client_id: letters, digits, . _ - only"; exit 1; }
[[ $REDIR =~ ^https?:// ]] || { echo "redirect_uri must start with http(s)://"; exit 1; }
[[ $POLICY =~ ^[a-z_]+$ ]] || { echo "policy: lowercase name (e.g. approved, media, admin_only)"; exit 1; }

D=$(cd "$(dirname "$0")" && pwd)
F="$D/configuration.yml"
ENVF="$D/../.env"
IMG=ghcr.io/authelia/authelia:4.39
[ -f "$F" ] || { echo "no $F (copy configuration.example.yml and fill in secrets first)"; exit 1; }
ENVVAR="$(printf '%s' "$CID" | tr '[:lower:]-' '[:upper:]_')_OIDC_CLIENT_SECRET"

SECRET=$(docker run --rm "$IMG" authelia crypto rand --length 64 --charset alphanumeric)
DIGEST=$(docker run --rm "$IMG" authelia crypto hash generate pbkdf2 --variant sha512 --password "$SECRET" | sed -n 's/^Digest: //p')
[[ $DIGEST == '$pbkdf2-sha512$'* ]] || { echo "digest generation failed"; exit 1; }

CAND="$D/.configuration.candidate.yml"
trap 'rm -f "$CAND"' EXIT
CID="$CID" NAME="$NAME" REDIR="$REDIR" POLICY="$POLICY" DIGEST="$DIGEST" \
F="$F" CAND="$CAND" ENVVAR="$ENVVAR" DRY="$DRY" AUTH="$AUTH" python3 - <<'EOF'
import os, re, sys
cid, nm, redir, pol, dig, f = (os.environ[k] for k in ("CID","NAME","REDIR","POLICY","DIGEST","F"))
s = open(f).read()
if f"client_id: '{cid}'" in s:
    sys.exit(f"client '{cid}' already exists in {f}")
block = (
 f"      - client_id: '{cid}'\n"
 f"        client_name: '{nm}'\n"
 "        consent_mode: 'implicit'\n"
 f"        client_secret: '{dig}'\n"
 "        public: false\n"
 f"        authorization_policy: '{pol}'\n"
 "        claims_policy: 'default'\n"
 "        require_pkce: false\n"
 "        redirect_uris:\n"
 f"          - '{redir}'\n"
 "        scopes: ['openid', 'profile', 'email']\n"
 "        response_types: ['code']\n"
 "        grant_types: ['authorization_code']\n"
 "        access_token_signed_response_alg: 'none'\n"
 "        userinfo_signed_response_alg: 'none'\n"
 f"        token_endpoint_auth_method: '{os.environ['AUTH']}'\n"
)
if os.environ["DRY"] == "1":
    print("Would insert into " + f + ":\n" + block.replace(dig, "<pbkdf2 digest>"))
    print("Would add to .env:  %s=<random secret>" % os.environ["ENVVAR"])
    sys.exit(0)
s2, n = re.subn(r"(?m)^(    clients:\n)", r"\1" + block, s, count=1)
assert n == 1, "anchor '    clients:' not found in " + f
cand = os.environ["CAND"]
fd = os.open(cand, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, os.stat(f).st_mode & 0o777)
with os.fdopen(fd, "w") as fh:
    fh.write(s2)
print("Prepared client '%s' (policy '%s', %s)" % (cid, pol, os.environ["AUTH"]))
EOF
[ $DRY = 1 ] && exit 0

# Validate the candidate BEFORE it replaces the live config: a bad configuration.yml
# stops Authelia at its next start and locks every app out.
echo "Validating config..."
if ! docker run --rm -e AUTHELIA_NOTIFIER_SMTP_PASSWORD=x \
  -v "$CAND:/config/configuration.yml:ro" -v "$D/users:/config/users:ro" \
  "$IMG" authelia validate-config --config /config/configuration.yml; then
  echo "Validation FAILED - $F and ../.env left unchanged."; exit 1
fi
cp -p "$F" "$F.bak-oidc-$CID-$(date +%Y%m%d-%H%M%S)"
mv "$CAND" "$F"

ENVF="$ENVF" ENVVAR="$ENVVAR" SECRET="$SECRET" python3 - <<'EOF'
import os
envf, var = os.environ["ENVF"], os.environ["ENVVAR"]
if os.path.exists(envf):
    env = open(envf).read()
    if var + "=" in env:
        print("NOTE: %s already in %s (left as-is)" % (var, envf))
    else:
        with open(envf, "a") as fh:
            fh.write(("\n" if not env.endswith("\n") else "") + "%s=%s\n" % (var, os.environ["SECRET"]))
EOF
echo "OK: client '$CID' written to $F (previous version kept as $F.bak-oidc-$CID-*)"
echo "Restarting Authelia..."
docker restart authelia >/dev/null
cat <<EOF

Done. Client '$CID' is live (policy: $POLICY, token auth: $AUTH). The plaintext secret is in ../.env
as $ENVVAR.

Paste this into the app's single-sign-on settings (issuer https://auth.ftoralesacosta.me):
  client ID:     $CID
  client secret: $SECRET
  redirect URI:  $REDIR
EOF
