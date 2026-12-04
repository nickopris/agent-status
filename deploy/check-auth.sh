#!/usr/bin/env bash
# Tries the dashboard login from .env (DASHBOARD_USER / DASHBOARD_PASS) against a deployed site.
# The password is passed to curl via a netrc file (mode 600), never on the command line.
# Usage: bash deploy/check-auth.sh https://status.example.com/dashboard/
set -euo pipefail
cd "$(dirname "$0")/.."

URL=${1:?usage: $0 <dashboard-url>}
USER_NAME=$(sed -n 's/^DASHBOARD_USER=//p' .env)
PASS=$(sed -n 's/^DASHBOARD_PASS=//p' .env)
HOST=$(printf '%s' "$URL" | sed -E 's#^https?://([^/:]+).*#\1#')
[ -n "$USER_NAME" ] && [ -n "$PASS" ] || { echo "DASHBOARD_USER/DASHBOARD_PASS missing in .env" >&2; exit 1; }

mkdir -p scratch/live
umask 077
printf 'machine %s login %s password %s\n' "$HOST" "$USER_NAME" "$PASS" > scratch/live/dashboard.netrc

STATUS=$(curl -sS -o scratch/live/dashboard-body.txt -w '%{http_code}' --netrc-file scratch/live/dashboard.netrc "$URL")
echo "user '$USER_NAME' -> HTTP $STATUS"
case $STATUS in
    200) echo "login works" ;;
    401) echo "rejected: password/user doesn't match the .htpasswd line, the hash format isn't supported, or AuthUserFile path is wrong" ;;
    403) echo "login accepted by the server, but the page refused: $(head -c 200 scratch/live/dashboard-body.txt)" ;;
    *)   echo "unexpected: $(head -c 200 scratch/live/dashboard-body.txt)" ;;
esac
