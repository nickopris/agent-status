#!/usr/bin/env bash
# Generates production secrets locally (no SSH needed on the host). Run from anywhere:
#   bash deploy/make-live-config.sh
# Writes, into scratch/live/ (gitignored, mode 600):
#   config.php                    upload to ~/agent-status/private/config.php on the server
#   local.token, cloud.token      paste into `install.sh --configure` on each machine
#   local.header, cloud.header    for: bash tests/api-smoke.sh https://<host>/api scratch/live/local.header scratch/live/cloud.header
# Refuses to overwrite an existing scratch/live/config.php, so live tokens are never silently rotated.
set -euo pipefail
cd "$(dirname "$0")/.."

OUT=scratch/live
if [ -e "$OUT/config.php" ]; then
    echo "$OUT/config.php already exists; move it away first if you really want new tokens" >&2
    exit 1
fi
mkdir -p "$OUT"
chmod 700 "$OUT"
umask 077

LOCAL_TOKEN=$(openssl rand -hex 32)
CLOUD_TOKEN=$(openssl rand -hex 32)

# Start from the committed example so the live config always has every key.
sed -e "s/'change-me-local'/'$LOCAL_TOKEN'/" -e "s/'change-me-cloud'/'$CLOUD_TOKEN'/" \
    private/config.example.php > "$OUT/config.php"
grep -q "$LOCAL_TOKEN" "$OUT/config.php" && grep -q "$CLOUD_TOKEN" "$OUT/config.php" || {
    echo "token substitution failed; check private/config.example.php" >&2
    rm -f "$OUT/config.php"
    exit 1
}

printf '%s\n' "$LOCAL_TOKEN" > "$OUT/local.token"
printf '%s\n' "$CLOUD_TOKEN" > "$OUT/cloud.token"
printf 'X-Agent-Token: %s\n' "$LOCAL_TOKEN" > "$OUT/local.header"
printf 'X-Agent-Token: %s\n' "$CLOUD_TOKEN" > "$OUT/cloud.header"

echo "Wrote $OUT/: config.php, local.token, cloud.token, local.header, cloud.header (tokens not shown)."
