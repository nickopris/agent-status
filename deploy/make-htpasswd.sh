#!/usr/bin/env bash
# Builds an .htpasswd line from DASHBOARD_USER / DASHBOARD_PASS in .env, in Apache MD5 (apr1) format,
# which Apache, nginx and most hosts accept (some reject bcrypt). The password goes to htpasswd on
# stdin, never as an argument.
# Output: scratch/live/htpasswd (mode 600). Paste its single line into the server's .htpasswd file.
# Usage: bash deploy/make-htpasswd.sh
set -euo pipefail
cd "$(dirname "$0")/.."

USER_NAME=$(sed -n 's/^DASHBOARD_USER=//p' .env)
[ -n "$USER_NAME" ] || { echo "DASHBOARD_USER missing in .env" >&2; exit 1; }
grep -q '^DASHBOARD_PASS=.' .env || { echo "DASHBOARD_PASS missing in .env" >&2; exit 1; }

mkdir -p scratch/live
umask 077
sed -n 's/^DASHBOARD_PASS=//p' .env | htpasswd -nim "$USER_NAME" | sed '/^$/d' > scratch/live/htpasswd
echo "Wrote scratch/live/htpasswd for user '$USER_NAME' (apr1). Paste its one line into the server's .htpasswd."
