<?php
// Copy to private/config.php (never commit it). Generate each token with: openssl rand -hex 32
return [
    // token => machine name. The machine is always derived from the token.
    // Tokens shorter than 32 characters are ignored. Optional: tokens generated on the admin page
    // (dashboard/admin.php) are stored hashed in the database; once machines use those, this can be [].
    'tokens' => [
        'change-me-local' => 'local',
        'change-me-cloud' => 'cloud',
    ],
    'db_path'                  => __DIR__ . '/data/agent-status.sqlite',
    'require_https'            => true,   // set false only for local http testing
    'trust_forwarded_proto'    => false,  // true only behind a TLS-terminating proxy you control
    'max_body_bytes'           => 65536,
    'stale_after_seconds'      => 900,    // dashboard: in_progress + no job update and no machine heartbeat for this long = STALE
    'heartbeat_retention_days' => 7,
    'dashboard_require_remote_user' => true, // dashboard refuses to render unless the web server authenticated the request
    'events_default_limit'     => 20,
    // Optional. Links Jira keys on the dashboard: base URL + key, e.g. 'https://example.atlassian.net/browse/'.
    // Empty = taken from any job whose URL is a Jira issue link (…/browse/KEY).
    'jira_browse_url'          => '',
    'display_timezone'         => 'UTC',  // dashboard clock times, any PHP timezone (e.g. Europe/Berlin); data is stored in UTC
    // Optional. Signs the dashboard form tokens. Empty = a random secret generated once and kept
    // in the database (settings table), so no setup is needed. Set one (openssl rand -hex 32) to override.
    'dashboard_form_secret'    => '',
];
