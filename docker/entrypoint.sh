#!/bin/sh
set -eu

mkdir -p /var/www/private/data
chown www-data:www-data /var/www/private/data

# Dashboard basic-auth credential comes from DASHBOARD_USER / DASHBOARD_PASS (.env).
if [ -n "${DASHBOARD_USER:-}" ] && [ -n "${DASHBOARD_PASS:-}" ]; then
    printf '%s\n' "$DASHBOARD_PASS" | htpasswd -ciB /etc/apache2/.htpasswd "$DASHBOARD_USER"
else
    echo "WARNING: DASHBOARD_USER/DASHBOARD_PASS not set; dashboard will reject every login" >&2
    : > /etc/apache2/.htpasswd
fi
chown root:www-data /etc/apache2/.htpasswd
chmod 640 /etc/apache2/.htpasswd

exec docker-php-entrypoint "$@"
