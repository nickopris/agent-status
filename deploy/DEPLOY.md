# Deploying the Agent Status Board

Runs on any web server with PHP. No database server, no Composer, no build step.
Examples use `status.example.com`; replace it with your host.

## Requirements

- PHP 8.1 or newer with the `pdo_sqlite` and `mbstring` extensions (both are on by default in most builds)
- A web server that can run PHP: Apache, nginx + PHP-FPM, Caddy, LiteSpeed, or a shared host
- HTTPS (the API refuses plain http unless you turn that off for local testing)
- HTTP basic auth on the `dashboard/` folder
- A local filesystem for the SQLite database (not NFS/SMB; see Troubleshooting)

## Layout

```
agent-status/public/    the web root: api.php, dashboard/, .htaccess
agent-status/private/   lib.php, schema.sql, config.php, data/   (never served)
agent-status/extras/    dashboard.htaccess template
```

Point the site's document root at `public/`. Keep `private/` beside it, outside the web root.
If you can only upload under an existing web root, the bundled `private/.htaccess` denies access to it on Apache;
on other servers deny it in the server config, and check that `https://<site>/…/private/schema.sql` returns 403 or 404.

## 1. Get the files

Download a release zip, or build one from a checkout:

```bash
bash deploy/build-zips.sh
```

This writes `dist/agent-status-server.zip` (server) and `dist/agent-status-client.zip` (per-machine client).
Unzip the server zip on the host so it creates `agent-status/`.

## 2. Config

Copy `private/config.example.php` to `private/config.php`. The defaults work; things you may want to change:

- `display_timezone`: dashboard clock times (any PHP timezone, default `UTC`)
- `trust_forwarded_proto`: `true` only behind a TLS-terminating proxy you control
- `tokens`: can stay empty. Machine tokens are created on the dashboard's admin page and stored hashed.

The database is created on first request at `private/data/agent-status.sqlite`; the schema applies and upgrades itself.

Permissions: the PHP process must be able to write `private/data/`. Keep the rest private:

```bash
chmod 700 agent-status/private agent-status/private/data
```

```bash
chmod 600 agent-status/private/config.php
```

If PHP runs as a different user from the file owner (common with Apache's mod_php or PHP-FPM pools), give that user ownership of `private/data/` instead of using 700.

## 3. Web server

### Apache (or a host that reads .htaccess)

`public/.htaccess` handles `/api/*` routing, the HTTPS redirect and security headers. It needs `AllowOverride All` (or at least `FileInfo AuthConfig Indexes Options`) and `mod_rewrite` and `mod_headers`.

### nginx (starting point)

```nginx
server {
    listen 443 ssl;
    server_name status.example.com;
    root /srv/agent-status/public;
    index index.php;

    client_max_body_size 64k;
    location ~ /\.(?!well-known) { deny all; }

    location = / { return 302 /dashboard/; }
    location /api/ { rewrite ^/api/(.*)$ /api.php/$1 last; }

    location /dashboard/ {
        auth_basic "Agent Status";
        auth_basic_user_file /srv/agent-status/.htpasswd;
        try_files $uri $uri/ /dashboard/index.php;
        location ~ \.php$ {
            include fastcgi_params;
            fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
            fastcgi_param REMOTE_USER $remote_user;
            fastcgi_pass unix:/run/php/php-fpm.sock;
        }
    }

    location ~ ^/api\.php(/|$) {
        fastcgi_split_path_info ^(.+\.php)(/.*)$;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        fastcgi_param PATH_INFO $fastcgi_path_info;
        fastcgi_pass unix:/run/php/php-fpm.sock;
    }
}
```

Add the security headers from `public/.htaccess` (`X-Content-Type-Options`, `Referrer-Policy`, `Strict-Transport-Security`) if you want them at the server level; the PHP pages also send their own.

### Shared hosting with a control panel

Create a (sub)domain whose document root is `agent-status/public`, select PHP 8.1+ with `pdo_sqlite`, and upload/extract the zip one level above it. Use the panel's directory-password tool on `public/dashboard`, or the manual method below.

## 4. Password-protect the dashboard

Protect only `public/dashboard/`. The API authenticates with its own `X-Agent-Token` header, so don't put basic auth on the whole site.
The dashboard refuses to render unless the server authenticated the request (`dashboard_require_remote_user`).

Create a password file outside the web root:

```bash
htpasswd -c -m /srv/agent-status/.htpasswd yourname
```

`-m` (apr1) is accepted almost everywhere; some servers reject bcrypt. From a checkout you can instead put `DASHBOARD_USER` / `DASHBOARD_PASS` in `.env` and run `bash deploy/make-htpasswd.sh`, which writes the line to `scratch/live/htpasswd` without the password touching the command line.

On Apache, copy `extras/dashboard.htaccess` to `public/dashboard/.htaccess` and set `AuthUserFile` to the file's **absolute** filesystem path. A path relative to the web root fails silently: the browser keeps asking for the password.

Check it (uses the `.env` login):

```bash
bash deploy/check-auth.sh https://status.example.com/dashboard/
```

## 5. HTTPS

Install a certificate (e.g. Let's Encrypt). `public/.htaccess` redirects http to https on Apache; the API also refuses plain http with a 403.

## 6. Machine tokens

Open `https://status.example.com/dashboard/admin.php` (or **Machines → Manage machines & tokens**), enter a machine name such as `laptop`, and generate a token.
It is shown once, with the install command. Only a SHA-256 hash is stored. Revoke a token there when a machine is retired.
A machine appears on the board after its first heartbeat.

## 7. Clients (each machine)

```bash
unzip agent-status-client.zip -d ~
```

```bash
~/agent-status-client/install.sh --configure
```

- URL: `https://status.example.com/api`
- Token: the one generated for this machine. Move it over a channel you trust; never paste it into email or chat.

## 8. Verify

1. `https://status.example.com/` should redirect to `/dashboard/`, ask for the password, and show the board.
2. From a checkout, run the API smoke suite with two header files (`X-Agent-Token: <token>` per line, for two different machines). It creates `SMOKE-*` jobs.

```bash
bash tests/api-smoke.sh https://status.example.com/api scratch/live/local.header scratch/live/cloud.header
```

## Troubleshooting

| Symptom | Fix |
|---|---|
| Dashboard login keeps re-prompting | (1) `AuthUserFile` must be the absolute filesystem path; (2) regenerate the `.htpasswd` line; (3) use apr1 (`$apr1$`), not bcrypt. |
| Every page returns **500** | The server rejects an `.htaccess` directive. Check the error log and remove the line it names (often `AcceptPathInfo On` or `Options -Indexes`). |
| `/api/...` returns 404, but `/api.php/jobs` works | The rewrite isn't running. Use `https://status.example.com/api.php` as the client base URL; the API accepts both forms. |
| API says **HTTPS required** over https | TLS ends at a proxy before PHP. Set `'trust_forwarded_proto' => true` in `config.php`. |
| Dashboard says **requires web-server basic auth** after you logged in | The server doesn't pass `REMOTE_USER` to PHP (on nginx add `fastcgi_param REMOTE_USER $remote_user;`). As a last resort, and only if the browser really asked for a password, set `'dashboard_require_remote_user' => false`. |
| **database is locked** or **disk I/O** errors | The data folder is on network storage, which SQLite's WAL mode doesn't support. Move `db_path` to local disk. |
| **unable to open database file** | PHP can't write `private/data/`. Fix ownership or permissions. |

## Updating

### Server

1. Back up the database (see [Backups](#backups)).
2. Build the new zip from an up-to-date checkout (`bash deploy/build-zips.sh`), or download the release zip.
3. Extract `agent-status-server.zip` over the existing `agent-status/` folder, letting it overwrite files. These stay untouched:
   - `private/config.php`: the zip never contains it.
   - `private/data/`: the database. The zip only adds an empty `.gitkeep`.
   - `public/dashboard/.htaccess` and your htpasswd file: the zip ships the template in `extras/`, not in `dashboard/`.
4. Load the dashboard and sign in. Check the API answers; `401` without a token is correct:

```bash
curl -s -o /dev/null -w '%{http_code}\n' https://status.example.com/api/jobs
```

No restart is needed. The schema upgrades itself on the next request: when the database's `user_version` is lower than the code's `SCHEMA_VERSION`, `schema.sql` is re-applied in one transaction. Every statement in it is `IF NOT EXISTS`, so existing data is kept.

If you upload files one by one instead of extracting the zip, upload all of `private/lib.php`, `private/schema.sql` and `public/` together. A new `lib.php` with an old `schema.sql`, or the reverse, can leave the database or the dashboard out of step.

### Each machine

From a git checkout:

```bash
git -C ~/agent-status pull
```

```bash
~/agent-status/client/install.sh
```

From the zip: extract the new `agent-status-client.zip` over the old folder, then run its `install.sh`.

The installer is safe to run again. It refreshes the skill link, the CLAUDE.md rules and the heartbeat hooks, and keeps the URL and token in `~/.config/agent-status/`. Add `--configure` only to change the URL or token. Restart running Claude Code sessions so they load the updated skill and hooks.

## Removing test jobs

The API has no delete endpoint, and database triggers keep events append-only. To remove `SMOKE-*` jobs, run the smoke suite against a staging copy instead of production, or delete them with the `sqlite3` CLI on the server (back up first):

```sql
PRAGMA foreign_keys = ON;
BEGIN;
DROP TRIGGER events_no_delete;
DELETE FROM jobs WHERE job_key LIKE 'SMOKE-%';
CREATE TRIGGER events_no_delete BEFORE DELETE ON events
BEGIN SELECT RAISE(ABORT, 'events are append-only'); END;
COMMIT;
```

Deleting a job removes its checklist items and events (`ON DELETE CASCADE`). Always recreate the trigger as shown.

## Backups

Copy `private/data/agent-status.sqlite` together with its `-wal` and `-shm` files, or use `sqlite3 agent-status.sqlite ".backup backup.sqlite"` for a consistent snapshot.
