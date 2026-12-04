#!/usr/bin/env bash
# Builds the two deploy archives from an allow-list of files (secrets can't slip in):
#   dist/agent-status-server.zip  -> unzips to agent-status/         (public/ + private/ + DEPLOY.md)
#   dist/agent-status-client.zip  -> unzips to agent-status-client/  (CLI, skill, rules, installer)
# Run from anywhere: bash deploy/build-zips.sh
set -euo pipefail
cd "$(dirname "$0")/.."

STAGE=scratch/dist-stage
rm -rf "$STAGE" dist
mkdir -p "$STAGE/agent-status/private/data" "$STAGE/agent-status-client" dist

# ---- server
cp -R public "$STAGE/agent-status/public"
cp private/lib.php private/schema.sql private/config.example.php private/.htaccess "$STAGE/agent-status/private/"
mkdir -p "$STAGE/agent-status/extras"
cp deploy/htaccess/dashboard.htaccess "$STAGE/agent-status/extras/dashboard.htaccess"
cp private/data/.gitkeep "$STAGE/agent-status/private/data/"
[ -f "$STAGE/agent-status/public/.htaccess" ] || { echo "public/.htaccess missing from stage" >&2; exit 1; }
cp deploy/DEPLOY.md "$STAGE/agent-status/DEPLOY.md"

# ---- client
cp -R client/skills client/claude "$STAGE/agent-status-client/"
cp client/install.sh client/README.md "$STAGE/agent-status-client/"
chmod 755 "$STAGE/agent-status-client/install.sh" "$STAGE/agent-status-client/skills/agent-status/bin/agent-status"

find "$STAGE" -name '.DS_Store' -delete

# ---- safety: no local config, env files, databases or anything token-shaped
if find "$STAGE" \( -name 'config.php' -o -name '.env' -o -name '*.sqlite*' -o -name '*.header' -o -name 'htpasswd' \) | grep -q .; then
    echo "refusing to build: a secret-bearing file is staged" >&2
    exit 1
fi
if grep -rEq '[0-9a-f]{64}' "$STAGE"; then
    echo "refusing to build: a 64-hex-character token-like string is staged" >&2
    exit 1
fi

( cd "$STAGE" && zip -qrX ../../dist/agent-status-server.zip agent-status )
( cd "$STAGE" && zip -qrX ../../dist/agent-status-client.zip agent-status-client )

echo "built:"
ls -l dist/
