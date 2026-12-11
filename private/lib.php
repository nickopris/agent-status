<?php
declare(strict_types=1);

const STATES        = ['queued', 'in_progress', 'blocked', 'ready_for_review', 'done', 'cancelled'];
const OPEN_STATES   = ['queued', 'in_progress', 'blocked', 'ready_for_review'];
const SOURCES       = ['jira', 'adhoc'];
const EVENT_KINDS   = ['note', 'progress', 'blocker', 'decision', 'error'];
const KEY_PATTERN   = '/^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$/';
const SCHEMA_VERSION = 5;         // schema.sql is idempotent; bumping re-applies it to add new tables
const JIRA_KEY_PATTERN = '/^[A-Z][A-Z0-9_]+-[1-9][0-9]{0,9}$/';
const JIRA_MAX = 20;               // Jira tickets per job
// Selects a job's Jira tickets as "position:KEY ..." (sorted in PHP: GROUP_CONCAT order is not guaranteed).
const JIRA_SQL = "(SELECT GROUP_CONCAT(jj.position || ':' || jj.jira_key, ' ') FROM job_jira jj WHERE jj.job_id = j.id) AS jira_keys";
const TOKEN_PREFIX   = 'ags-';     // admin-page tokens: ags-<64 hex>; the CLI token check allows '-'
const MACHINE_PATTERN = '/^[a-z0-9][a-z0-9-]{0,49}$/';

/** Max characters per text field. */
const LIMITS = [
    'title'          => 200,
    'summary'        => 4000,
    'blocked_reason' => 1000,
    'url'            => 2000,
    'manager'        => 100,
    'note'           => 4000,
    'session'        => 200,
    'role'           => 50,
    'status'         => 200,
    'body'           => 20000,   // a daily report
];

final class HttpError extends RuntimeException
{
    public function __construct(public readonly int $status, string $message)
    {
        parent::__construct($message);
    }
}

// ---------------------------------------------------------------- config / db

function config(): array
{
    static $config = null;
    if ($config === null) {
        $config = require __DIR__ . '/config.php';
        if (!is_array($config) || !isset($config['tokens'], $config['db_path'])) {
            throw new RuntimeException('private/config.php must return an array with tokens and db_path');
        }
    }
    return $config;
}

function db(): PDO
{
    static $pdo = null;
    if ($pdo !== null) {
        return $pdo;
    }
    $pdo = new PDO('sqlite:' . config()['db_path'], null, null, [
        PDO::ATTR_ERRMODE            => PDO::ERRMODE_EXCEPTION,
        PDO::ATTR_DEFAULT_FETCH_MODE => PDO::FETCH_ASSOC,
        PDO::ATTR_TIMEOUT            => 5,
    ]);
    $pdo->exec('PRAGMA busy_timeout = 5000');
    $pdo->exec('PRAGMA journal_mode = WAL');
    $pdo->exec('PRAGMA synchronous = NORMAL');
    $pdo->exec('PRAGMA foreign_keys = ON');
    migrate($pdo);
    return $pdo;
}

function migrate(PDO $pdo): void
{
    if ((int) $pdo->query('PRAGMA user_version')->fetchColumn() >= SCHEMA_VERSION) {
        return;
    }
    $pdo->exec('BEGIN IMMEDIATE');
    try {
        if ((int) $pdo->query('PRAGMA user_version')->fetchColumn() < SCHEMA_VERSION) {
            $pdo->exec((string) file_get_contents(__DIR__ . '/schema.sql'));
            $pdo->exec('PRAGMA user_version = ' . SCHEMA_VERSION);
        }
        $pdo->exec('COMMIT');
    } catch (Throwable $e) {
        rollback($pdo);
        throw $e;
    }
}

/** Run $fn inside BEGIN IMMEDIATE so concurrent writers queue on busy_timeout instead of deadlocking. */
function tx(callable $fn): mixed
{
    $pdo = db();
    $pdo->exec('BEGIN IMMEDIATE');
    try {
        $result = $fn($pdo);
        $pdo->exec('COMMIT');
        return $result;
    } catch (Throwable $e) {
        rollback($pdo);
        throw $e;
    }
}

function rollback(PDO $pdo): void
{
    try {
        $pdo->exec('ROLLBACK');
    } catch (Throwable) {
        // no transaction active
    }
}

// ---------------------------------------------------------------- http helpers

function iso(?int $ts): ?string
{
    return $ts === null ? null : gmdate('Y-m-d\TH:i:s\Z', $ts);
}

function send_json(int $status, array $data, array $headers = []): never
{
    http_response_code($status);
    header('Content-Type: application/json; charset=utf-8');
    header('Cache-Control: no-store');
    header('X-Content-Type-Options: nosniff');
    foreach ($headers as $h) {
        header($h);
    }
    echo json_encode($data, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_INVALID_UTF8_SUBSTITUTE | JSON_THROW_ON_ERROR);
    exit;
}

/**
 * Path after /api. Uses PATH_INFO when the server provides it; otherwise falls back to REQUEST_URI
 * (some shared-hosting PHP handlers drop PATH_INFO after an .htaccess rewrite).
 */
function request_path(array $server): string
{
    $pathInfo = (string) ($server['PATH_INFO'] ?? '');
    if ($pathInfo !== '') {
        return $pathInfo;
    }
    $uri = (string) parse_url((string) ($server['REQUEST_URI'] ?? '/'), PHP_URL_PATH);
    if (preg_match('#/api(?:\.php)?(/.*)?$#', $uri, $m)) {
        return rawurldecode($m[1] ?? '') ?: '/';
    }
    return '/';
}

function is_https(): bool
{
    if (!empty($_SERVER['HTTPS']) && strtolower((string) $_SERVER['HTTPS']) !== 'off') {
        return true;
    }
    return !empty(config()['trust_forwarded_proto'])
        && strtolower((string) ($_SERVER['HTTP_X_FORWARDED_PROTO'] ?? '')) === 'https';
}

function enforce_https(): void
{
    if ((config()['require_https'] ?? true) && !is_https()) {
        throw new HttpError(403, 'HTTPS required');
    }
}

/** Returns the machine name bound to the X-Agent-Token header. */
function authenticate(): string
{
    $given = $_SERVER['HTTP_X_AGENT_TOKEN'] ?? '';
    if (!is_string($given) || $given === '') {
        throw new HttpError(401, 'missing X-Agent-Token header');
    }
    // Admin-page tokens: look up by hash (the hash reveals nothing usable, so a plain lookup is fine).
    if (str_starts_with($given, TOKEN_PREFIX)) {
        $db = db();
        $st = $db->prepare('SELECT id, machine, last_used_at FROM api_tokens WHERE token_hash = ? AND revoked_at IS NULL');
        $st->execute([hash('sha256', $given)]);
        if ($row = $st->fetch()) {
            $now = time();
            if ($row['last_used_at'] === null || $now - (int) $row['last_used_at'] > 300) {
                $db->prepare('UPDATE api_tokens SET last_used_at = ? WHERE id = ?')->execute([$now, $row['id']]);
            }
            return (string) $row['machine'];
        }
        throw new HttpError(401, 'invalid token');
    }

    $machine = null;
    foreach (config()['tokens'] as $token => $name) {
        $token = (string) $token;
        if (strlen($token) < 32) {
            continue; // refuse placeholder / weak tokens
        }
        if (hash_equals($token, $given)) {
            $machine = (string) $name;
        }
    }
    if ($machine === null) {
        throw new HttpError(401, 'invalid token');
    }
    return $machine;
}

function read_json_body(): array
{
    $max = (int) (config()['max_body_bytes'] ?? 65536);
    if (isset($_SERVER['CONTENT_LENGTH']) && (int) $_SERVER['CONTENT_LENGTH'] > $max) {
        throw new HttpError(413, "body exceeds $max bytes");
    }
    if (!preg_match('#^application/json\b#i', (string) ($_SERVER['CONTENT_TYPE'] ?? ''))) {
        throw new HttpError(415, 'Content-Type must be application/json');
    }
    $raw = file_get_contents('php://input', false, null, 0, $max + 1);
    if ($raw === false) {
        throw new HttpError(400, 'could not read body');
    }
    if (strlen($raw) > $max) {
        throw new HttpError(413, "body exceeds $max bytes");
    }
    if (trim($raw) === '') {
        return [];
    }
    try {
        $data = json_decode($raw, true, 8, JSON_THROW_ON_ERROR);
    } catch (JsonException) {
        throw new HttpError(400, 'invalid JSON');
    }
    if (!is_array($data) || ($data !== [] && array_is_list($data))) {
        throw new HttpError(400, 'body must be a JSON object');
    }
    return $data;
}

// ---------------------------------------------------------------- validation

function reject_unknown(array $body, array $allowed): void
{
    $unknown = array_diff(array_keys($body), $allowed);
    if ($unknown) {
        throw new HttpError(422, 'unknown field(s): ' . implode(', ', $unknown));
    }
}

function valid_key(string $key, string $what): string
{
    if (!preg_match(KEY_PATTERN, $key)) {
        throw new HttpError(422, "$what must match " . trim(KEY_PATTERN, '/'));
    }
    return $key;
}

/**
 * Validates $body[$name] (caller checks presence). Trims; empty string becomes null.
 * Returns null only when $nullable.
 */
function str_field(array $body, string $name, bool $nullable = true, bool $multiline = false): ?string
{
    $v = $body[$name];
    if ($v === null) {
        if ($nullable) {
            return null;
        }
        throw new HttpError(422, "$name may not be null");
    }
    if (!is_string($v)) {
        throw new HttpError(422, "$name must be a string");
    }
    if (!mb_check_encoding($v, 'UTF-8')) {
        throw new HttpError(422, "$name must be valid UTF-8");
    }
    $v = trim($v);
    $max = LIMITS[$name];
    if (mb_strlen($v) > $max) {
        throw new HttpError(422, "$name exceeds $max characters");
    }
    $ctrl = $multiline ? '/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/' : '/[\x00-\x1F\x7F]/';
    if (preg_match($ctrl, $v)) {
        throw new HttpError(422, "$name contains control characters");
    }
    if ($v === '') {
        if ($nullable) {
            return null;
        }
        throw new HttpError(422, "$name may not be empty");
    }
    return $v;
}

function enum_field(array $body, string $name, array $allowed): string
{
    $v = $body[$name];
    if (!is_string($v) || !in_array($v, $allowed, true)) {
        throw new HttpError(422, "$name must be one of: " . implode(', ', $allowed));
    }
    return $v;
}

function url_field(array $body): ?string
{
    $url = str_field($body, 'url');
    if ($url !== null && (!preg_match('#^https?://[^\s/?\#]+#i', $url) || filter_var($url, FILTER_VALIDATE_URL) === false)) {
        throw new HttpError(422, 'url must be an absolute http:// or https:// URL');
    }
    return $url;
}

/** body['jira']: a list of Jira keys (replaces the job's list; [] clears it). Deduplicated, order kept. */
function jira_field(array $body): array
{
    $v = $body['jira'];
    if (!is_array($v) || !array_is_list($v)) {
        throw new HttpError(422, 'jira must be a list of Jira issue keys, e.g. ["ABC-123"]');
    }
    $out = [];
    foreach ($v as $k) {
        if (!is_string($k) || !preg_match(JIRA_KEY_PATTERN, $k)) {
            throw new HttpError(422, 'jira keys look like ABC-123 (upper-case project, dash, number)');
        }
        if (!in_array($k, $out, true)) {
            $out[] = $k;
        }
    }
    if (count($out) > JIRA_MAX) {
        throw new HttpError(422, 'at most ' . JIRA_MAX . ' jira keys per job');
    }
    return $out;
}

/** Parses JIRA_SQL's "position:KEY ..." into an ordered list of keys. */
function jira_list(?string $raw): array
{
    if ($raw === null || $raw === '') {
        return [];
    }
    $pairs = [];
    foreach (explode(' ', $raw) as $p) {
        [$pos, $key] = explode(':', $p, 2);
        $pairs[$key] = (int) $pos;
    }
    asort($pairs);
    return array_keys($pairs);
}

// ---------------------------------------------------------------- formatting

function format_job(array $row, int $now): array
{
    $job = [
        'key'            => $row['job_key'],
        'title'          => $row['title'],
        'state'          => $row['state'],
        'source'         => $row['source'],
        'url'            => $row['url'],
        'jira'           => jira_list($row['jira_keys'] ?? null),
        'summary'        => $row['summary'],
        'blocked_reason' => $row['blocked_reason'],
        'machine'        => $row['machine'],
        'manager'        => $row['manager'],
        'created_at'     => iso($row['created_at']),
        'updated_at'     => iso($row['updated_at']),
        'age_seconds'    => max(0, $now - $row['updated_at']),
    ];
    if (array_key_exists('items_total', $row)) {
        $job['items_done']  = (int) $row['items_done'];
        $job['items_total'] = (int) $row['items_total'];
    }
    return $job;
}

function format_item(array $row): array
{
    return [
        'key'        => $row['item_key'],
        'title'      => $row['title'],
        'done'       => (bool) $row['done'],
        'position'   => $row['position'],
        'updated_at' => iso($row['updated_at']),
    ];
}

function format_event(array $row): array
{
    return [
        'id'         => $row['id'],
        'machine'    => $row['machine'],
        'kind'       => $row['kind'],
        'note'       => $row['note'],
        'created_at' => iso($row['created_at']),
    ];
}

function format_comment(array $row, int $now): array
{
    $c = [
        'id'          => (int) $row['id'],
        'author'      => $row['author'],
        'note'        => $row['note'],
        'created_at'  => iso((int) $row['created_at']),
        'age_seconds' => max(0, $now - (int) $row['created_at']),
        'acked_at'    => $row['acked_at'] === null ? null : iso((int) $row['acked_at']),
        'acked_by'    => $row['acked_by'],
    ];
    if (array_key_exists('job_key', $row)) {
        $c['job_key']   = $row['job_key'];
        $c['job_title'] = $row['job_title'];
        $c['job_state'] = $row['job_state'];
    }
    return $c;
}

// ---------------------------------------------------------------- data access

function find_job(PDO $db, string $key): ?array
{
    $st = $db->prepare('SELECT j.*, ' . JIRA_SQL . ' FROM jobs j WHERE j.job_key = ?');
    $st->execute([$key]);
    return $st->fetch() ?: null;
}

function require_job(PDO $db, string $key): array
{
    return find_job($db, $key) ?? throw new HttpError(404, 'job not found');
}

function add_event(PDO $db, int $jobId, string $machine, string $kind, string $note, int $now): array
{
    $st = $db->prepare('INSERT INTO events (job_id, machine, kind, note, created_at) VALUES (?, ?, ?, ?, ?)');
    $st->execute([$jobId, $machine, $kind, $note, $now]);
    return ['id' => (int) $db->lastInsertId(), 'machine' => $machine, 'kind' => $kind, 'note' => $note, 'created_at' => $now];
}

function touch_job(PDO $db, int $jobId, int $now): void
{
    $db->prepare('UPDATE jobs SET updated_at = ? WHERE id = ?')->execute([$now, $jobId]);
}

function state_event(string $from, string $to, ?string $reason): array
{
    $note = "state: $from → $to";
    if ($to === 'blocked') {
        $note .= " — $reason";
    }
    return [$to === 'blocked' ? 'blocker' : 'progress', $note];
}

// ---------------------------------------------------------------- operations

/** PUT /jobs/{key}. Returns [status, payload]. */
function upsert_job(string $key, array $body, string $machine): array
{
    reject_unknown($body, ['title', 'state', 'source', 'url', 'jira', 'summary', 'blocked_reason', 'manager']);
    $jira = array_key_exists('jira', $body) ? jira_field($body) : null;
    $in = [];
    if (array_key_exists('title', $body))          $in['title'] = str_field($body, 'title', false);
    if (array_key_exists('state', $body))          $in['state'] = enum_field($body, 'state', STATES);
    if (array_key_exists('source', $body))         $in['source'] = enum_field($body, 'source', SOURCES);
    if (array_key_exists('url', $body))            $in['url'] = url_field($body);
    if (array_key_exists('summary', $body))        $in['summary'] = str_field($body, 'summary', true, true);
    if (array_key_exists('blocked_reason', $body)) $in['blocked_reason'] = str_field($body, 'blocked_reason', true, true);
    if (array_key_exists('manager', $body))        $in['manager'] = str_field($body, 'manager');

    return tx(function (PDO $db) use ($key, $in, $jira, $machine): array {
        $now = time();
        $job = find_job($db, $key);
        // Replaces the job's Jira list; logs the change. Returns true when it changed.
        $setJira = function (int $id, array $before) use ($db, $jira, $machine, $now): bool {
            if ($jira === null || $jira === $before) {
                return false;
            }
            $db->prepare('DELETE FROM job_jira WHERE job_id = ?')->execute([$id]);
            $ins = $db->prepare('INSERT INTO job_jira (job_id, jira_key, position) VALUES (?, ?, ?)');
            foreach ($jira as $i => $k) {
                $ins->execute([$id, $k, $i]);
            }
            add_event($db, $id, $machine, 'note', 'jira: ' . ($jira ? implode(', ', $jira) : 'none'), $now);
            return true;
        };

        if ($job === null) {
            if (!isset($in['title'])) {
                throw new HttpError(422, 'title is required when creating a job');
            }
            $state  = $in['state'] ?? 'queued';
            $reason = $in['blocked_reason'] ?? null;
            if ($state === 'blocked' && $reason === null) {
                throw new HttpError(422, 'blocked_reason is required when state is blocked');
            }
            if ($state !== 'blocked' && $reason !== null) {
                throw new HttpError(422, 'blocked_reason is only allowed when state is blocked');
            }
            if ($state === 'done') {
                throw new HttpError(409, 'a job can only become done from ready_for_review');
            }
            $db->prepare(
                'INSERT INTO jobs (job_key, title, state, source, url, summary, blocked_reason, machine, manager, created_at, updated_at)
                 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)'
            )->execute([
                $key, $in['title'], $state, $in['source'] ?? 'adhoc', $in['url'] ?? null, $in['summary'] ?? null,
                $reason, $machine, $in['manager'] ?? null, $now, $now,
            ]);
            $id = (int) $db->lastInsertId();
            [$kind, $note] = state_event('new', $state, $reason);
            add_event($db, $id, $machine, $kind, $note, $now);
            $setJira($id, []);
            return [201, ['created' => true, 'changed' => true, 'job' => format_job(find_job($db, $key), $now)]];
        }

        $old      = $job;
        $newState = $in['state'] ?? $old['state'];
        if ($newState === 'blocked') {
            $reason = array_key_exists('blocked_reason', $in) ? $in['blocked_reason'] : $old['blocked_reason'];
            if ($reason === null) {
                throw new HttpError(422, 'blocked_reason is required when state is blocked');
            }
        } else {
            if (isset($in['blocked_reason'])) {
                throw new HttpError(422, 'blocked_reason is only allowed when state is blocked');
            }
            $reason = null; // leaving (or not in) blocked clears it
        }
        if ($newState === 'done' && !in_array($old['state'], ['ready_for_review', 'done'], true)) {
            throw new HttpError(409, 'a job can only become done from ready_for_review');
        }

        $new = array_merge($old, $in, ['state' => $newState, 'blocked_reason' => $reason, 'machine' => $machine]);
        $fields  = ['title', 'state', 'source', 'url', 'summary', 'blocked_reason', 'machine', 'manager'];
        $changed = array_filter($fields, fn ($f) => $new[$f] !== $old[$f]);
        $jiraChanged = $setJira((int) $old['id'], jira_list($old['jira_keys']));
        if (!$changed) {
            if ($jiraChanged) {
                touch_job($db, (int) $old['id'], $now);
                return [200, ['created' => false, 'changed' => true, 'job' => format_job(find_job($db, $key), $now)]];
            }
            return [200, ['created' => false, 'changed' => false, 'job' => format_job($old, $now)]];
        }

        $db->prepare(
            'UPDATE jobs SET title = ?, state = ?, source = ?, url = ?, summary = ?, blocked_reason = ?, machine = ?, manager = ?, updated_at = ?
             WHERE id = ?'
        )->execute([
            $new['title'], $new['state'], $new['source'], $new['url'], $new['summary'], $new['blocked_reason'],
            $new['machine'], $new['manager'], $now, $old['id'],
        ]);

        if ($new['state'] !== $old['state']) {
            [$kind, $note] = state_event($old['state'], $new['state'], $reason);
            add_event($db, $old['id'], $machine, $kind, $note, $now);
        } elseif ($new['state'] === 'blocked' && $reason !== $old['blocked_reason']) {
            add_event($db, $old['id'], $machine, 'blocker', "blocked reason updated — $reason", $now);
        }
        return [200, ['created' => false, 'changed' => true, 'job' => format_job(find_job($db, $key), $now)]];
    });
}

/** GET /jobs */
function list_jobs(array $query, string $machine): array
{
    $filter = $query['state'] ?? 'open';
    if (!is_string($filter)) {
        throw new HttpError(422, 'state must be a string');
    }
    $where  = [];
    $params = [];
    if ($filter === 'open') {
        $where[] = 'j.state IN (' . implode(',', array_fill(0, count(OPEN_STATES), '?')) . ')';
        array_push($params, ...OPEN_STATES);
    } elseif (in_array($filter, STATES, true)) {
        $where[]  = 'j.state = ?';
        $params[] = $filter;
    } elseif ($filter !== 'all') {
        throw new HttpError(422, 'state must be open, all, or one of: ' . implode(', ', STATES));
    }
    if (($query['mine'] ?? '') === '1') {
        $where[]  = 'j.machine = ?';
        $params[] = $machine;
    }
    $sql = 'SELECT j.*, ' . JIRA_SQL . ', COUNT(c.id) AS items_total, COALESCE(SUM(c.done), 0) AS items_done
            FROM jobs j LEFT JOIN checklist_items c ON c.job_id = j.id'
         . ($where ? ' WHERE ' . implode(' AND ', $where) : '')
         . ' GROUP BY j.id ORDER BY j.updated_at DESC, j.id DESC LIMIT 500';
    $st = db()->prepare($sql);
    $st->execute($params);
    $now = time();
    return ['machine' => $machine, 'jobs' => array_map(fn ($r) => format_job($r, $now), $st->fetchAll())];
}

/** GET /jobs/{key} */
function get_job(string $key, array $query): array
{
    $db  = db();
    $job = require_job($db, $key);
    $limit = (int) ($query['events'] ?? config()['events_default_limit'] ?? 20);
    $limit = max(1, min(100, $limit));

    $items = $db->prepare('SELECT * FROM checklist_items WHERE job_id = ? ORDER BY position, id');
    $items->execute([$job['id']]);
    $events = $db->prepare('SELECT * FROM events WHERE job_id = ? ORDER BY id DESC LIMIT ' . $limit);
    $events->execute([$job['id']]);

    $comments = $db->prepare('SELECT * FROM comments WHERE job_id = ? ORDER BY id DESC LIMIT ' . $limit);
    $comments->execute([$job['id']]);

    $now = time();
    $itemRows = $items->fetchAll();
    $out = format_job($job, $now);
    $out['items_done']  = count(array_filter($itemRows, fn ($r) => $r['done'] === 1));
    $out['items_total'] = count($itemRows);
    return [
        'job'      => $out,
        'items'    => array_map('format_item', $itemRows),
        'events'   => array_map('format_event', $events->fetchAll()),
        'comments' => array_map(fn ($r) => format_comment($r, $now), $comments->fetchAll()),
    ];
}

/**
 * GET /inbox — unacknowledged comments on open jobs whose machine is the caller's, oldest first.
 * A comment goes to the job's machine; that machine's session (or manager) acts on it and acks it.
 */
function inbox(string $machine): array
{
    $st = db()->prepare(
        "SELECT c.*, j.job_key, j.title AS job_title, j.state AS job_state
         FROM comments c JOIN jobs j ON j.id = c.job_id
         WHERE c.acked_at IS NULL AND j.machine = ? AND j.state NOT IN ('done','cancelled')
         ORDER BY c.id LIMIT 50"
    );
    $st->execute([$machine]);
    $now = time();
    return ['machine' => $machine, 'comments' => array_map(fn ($r) => format_comment($r, $now), $st->fetchAll())];
}

/**
 * POST /comments/{id}/ack — marks a comment as acted on. Idempotent: acking again keeps the
 * first machine and time and reports changed: false.
 */
function ack_comment(mixed $id, string $machine): array
{
    if (!is_string($id) || !preg_match('/^[1-9][0-9]{0,17}$/', $id)) {
        throw new HttpError(422, 'invalid comment id');
    }
    return tx(function (PDO $db) use ($id, $machine): array {
        $now = time();
        $st  = $db->prepare('UPDATE comments SET acked_at = ?, acked_by = ? WHERE id = ? AND acked_at IS NULL');
        $st->execute([$now, $machine, (int) $id]);
        $changed = $st->rowCount() === 1;
        $sel = $db->prepare(
            'SELECT c.*, j.job_key, j.title AS job_title, j.state AS job_state
             FROM comments c JOIN jobs j ON j.id = c.job_id WHERE c.id = ?'
        );
        $sel->execute([(int) $id]);
        $row = $sel->fetch() ?: throw new HttpError(404, 'comment not found');
        return ['changed' => $changed, 'comment' => format_comment($row, $now)];
    });
}

/**
 * Dashboard comment box: the signed-in user leaves a comment on an open job for the agent working
 * on it. It does not touch the job's updated time, so it never hides a STALE job.
 */
function add_dashboard_comment(mixed $key, mixed $text, string $user): string
{
    if (!is_string($key) || !preg_match(KEY_PATTERN, $key)) {
        throw new HttpError(422, 'invalid job key');
    }
    if (!is_string($text) || trim($text) === '') {
        throw new HttpError(422, 'comment is empty');
    }
    if (mb_strlen(trim($text)) > LIMITS['note']) {
        throw new HttpError(422, 'comment exceeds ' . LIMITS['note'] . ' characters');
    }
    $note = (string) str_field(['note' => str_replace("\r\n", "\n", $text)], 'note', false, true);
    tx(function (PDO $db) use ($key, $note, $user): void {
        $job = require_job($db, $key);
        if (in_array($job['state'], ['done', 'cancelled'], true)) {
            throw new HttpError(409, 'this job is ' . $job['state'] . '; no agent will read a comment on it');
        }
        $db->prepare('INSERT INTO comments (job_id, author, note, created_at) VALUES (?, ?, ?, ?)')
           ->execute([$job['id'], mb_substr($user, 0, 100), $note, time()]);
    });
    return $key;
}

/** PUT /jobs/{key}/items/{item_key} */
function upsert_item(string $key, string $itemKey, array $body): array
{
    reject_unknown($body, ['title', 'done', 'position']);
    $in = [];
    if (array_key_exists('title', $body)) {
        $in['title'] = str_field($body, 'title', false);
    }
    if (array_key_exists('done', $body)) {
        if (!is_bool($body['done'])) {
            throw new HttpError(422, 'done must be true or false');
        }
        $in['done'] = (int) $body['done'];
    }
    if (array_key_exists('position', $body)) {
        if (!is_int($body['position']) || $body['position'] < 0 || $body['position'] > 100000) {
            throw new HttpError(422, 'position must be an integer between 0 and 100000');
        }
        $in['position'] = $body['position'];
    }

    return tx(function (PDO $db) use ($key, $itemKey, $in): array {
        $now = time();
        $job = require_job($db, $key);
        $st  = $db->prepare('SELECT * FROM checklist_items WHERE job_id = ? AND item_key = ?');
        $st->execute([$job['id'], $itemKey]);
        $item = $st->fetch() ?: null;

        if ($item === null) {
            if (!isset($in['title'])) {
                throw new HttpError(422, 'title is required when creating an item');
            }
            if (!isset($in['position'])) {
                $max = $db->prepare('SELECT COALESCE(MAX(position) + 1, 0) FROM checklist_items WHERE job_id = ?');
                $max->execute([$job['id']]);
                $in['position'] = (int) $max->fetchColumn();
            }
            $db->prepare('INSERT INTO checklist_items (job_id, item_key, title, done, position, updated_at) VALUES (?, ?, ?, ?, ?, ?)')
               ->execute([$job['id'], $itemKey, $in['title'], $in['done'] ?? 0, $in['position'], $now]);
            touch_job($db, $job['id'], $now);
            $status  = 201;
            $changed = true;
        } else {
            $new     = array_merge($item, $in);
            $changed = $new['title'] !== $item['title'] || $new['done'] !== $item['done'] || $new['position'] !== $item['position'];
            if ($changed) {
                $db->prepare('UPDATE checklist_items SET title = ?, done = ?, position = ?, updated_at = ? WHERE id = ?')
                   ->execute([$new['title'], $new['done'], $new['position'], $now, $item['id']]);
                touch_job($db, $job['id'], $now);
            }
            $status = 200;
        }
        $st->execute([$job['id'], $itemKey]);
        return [$status, ['created' => $status === 201, 'changed' => $changed, 'item' => format_item($st->fetch())]];
    });
}

/** POST /jobs/{key}/events */
function append_event(string $key, array $body, string $machine): array
{
    reject_unknown($body, ['kind', 'note']);
    $kind = array_key_exists('kind', $body) ? enum_field($body, 'kind', EVENT_KINDS) : 'note';
    if (!array_key_exists('note', $body)) {
        throw new HttpError(422, 'note is required');
    }
    $note = str_field($body, 'note', false, true);

    return tx(function (PDO $db) use ($key, $kind, $note, $machine): array {
        $now   = time();
        $job   = require_job($db, $key);
        $event = add_event($db, $job['id'], $machine, $kind, $note, $now);
        touch_job($db, $job['id'], $now);
        return ['event' => format_event($event)];
    });
}

/** POST /heartbeat */
function heartbeat(array $body, string $machine): array
{
    reject_unknown($body, ['session', 'role', 'job_key', 'status']);
    if (!array_key_exists('session', $body)) {
        throw new HttpError(422, 'session is required');
    }
    $session = str_field($body, 'session', false);
    $role    = array_key_exists('role', $body) ? str_field($body, 'role') : null;
    $status  = array_key_exists('status', $body) ? str_field($body, 'status') : null;
    $jobKey  = null;
    if (array_key_exists('job_key', $body) && $body['job_key'] !== null && $body['job_key'] !== '') {
        if (!is_string($body['job_key'])) {
            throw new HttpError(422, 'job_key must be a string');
        }
        $jobKey = valid_key($body['job_key'], 'job_key');
    }

    return tx(function (PDO $db) use ($machine, $session, $role, $jobKey, $status): array {
        $now = time();
        $db->prepare(
            'INSERT INTO heartbeats (machine, session, role, job_key, status, last_seen) VALUES (?, ?, ?, ?, ?, ?)
             ON CONFLICT (machine, session) DO UPDATE SET
               role = excluded.role, job_key = excluded.job_key, status = excluded.status, last_seen = excluded.last_seen'
        )->execute([$machine, $session, $role, $jobKey, $status, $now]);
        $days = (int) (config()['heartbeat_retention_days'] ?? 7);
        $db->prepare('DELETE FROM heartbeats WHERE last_seen < ?')->execute([$now - $days * 86400]);
        return ['heartbeat' => [
            'machine' => $machine, 'session' => $session, 'role' => $role,
            'job_key' => $jobKey, 'status' => $status, 'last_seen' => iso($now),
        ]];
    });
}

// ---------------------------------------------------------------- dashboard

/** Machine names with a usable token: config.php plus active admin-page tokens, sorted. */
function machine_names(): array
{
    $db = db()->query('SELECT DISTINCT machine FROM api_tokens WHERE revoked_at IS NULL')->fetchAll(PDO::FETCH_COLUMN);
    $m  = array_values(array_unique(array_merge(array_map('strval', config()['tokens']), array_map('strval', $db))));
    sort($m);
    return $m;
}

/** Admin page: generates a machine token, stores only its hash, returns the token (shown once). */
function create_api_token(mixed $machine, string $user): array
{
    $machine = is_string($machine) ? strtolower(trim($machine)) : '';
    if (!preg_match(MACHINE_PATTERN, $machine)) {
        throw new HttpError(422, 'machine name: lowercase letters, digits and -, up to 50 characters, starting with a letter or digit');
    }
    $token = TOKEN_PREFIX . bin2hex(random_bytes(32));
    tx(function (PDO $db) use ($machine, $token, $user): void {
        $db->prepare('INSERT INTO api_tokens (machine, token_hash, hint, created_at, created_by) VALUES (?, ?, ?, ?, ?)')
           ->execute([$machine, hash('sha256', $token), substr($token, -4), time(), mb_substr($user, 0, 100)]);
    });
    return ['machine' => $machine, 'token' => $token];
}

/** Admin page: revokes an admin-page token. Tokens in config.php are removed by editing the file. */
function revoke_api_token(mixed $id): void
{
    if (!is_string($id) || !ctype_digit($id)) {
        throw new HttpError(422, 'invalid token id');
    }
    $n = tx(function (PDO $db) use ($id): int {
        $st = $db->prepare('UPDATE api_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL');
        $st->execute([time(), (int) $id]);
        return $st->rowCount();
    });
    if ($n === 0) {
        throw new HttpError(404, 'token not found or already revoked');
    }
}

/** Admin page: every token, config.php ones first (hint only, never the value). */
function list_api_tokens(): array
{
    $rows = [];
    foreach (config()['tokens'] as $token => $machine) {
        $token = (string) $token;
        if (strlen($token) >= 32) {
            $rows[] = ['id' => null, 'machine' => (string) $machine, 'hint' => substr($token, -4), 'source' => 'config',
                       'created_at' => null, 'created_by' => null, 'last_used_at' => null, 'revoked_at' => null];
        }
    }
    foreach (db()->query('SELECT * FROM api_tokens ORDER BY revoked_at IS NOT NULL, machine, created_at DESC')->fetchAll() as $r) {
        $rows[] = $r + ['source' => 'admin'];
    }
    return $rows;
}

/** Last heartbeat per machine (Unix seconds). */
function machine_last_seen(): array
{
    return db()->query('SELECT machine, MAX(last_seen) AS seen FROM heartbeats GROUP BY machine')->fetchAll(PDO::FETCH_KEY_PAIR);
}

/** Configured machines that have connected (sent at least one heartbeat), sorted. */
function connected_machines(): array
{
    $seen = db()->query('SELECT DISTINCT machine FROM heartbeats')->fetchAll(PDO::FETCH_COLUMN);
    $m = array_values(array_intersect(machine_names(), array_map('strval', $seen)));
    sort($m);
    return $m;
}

/**
 * Secret for signing dashboard form tokens: config dashboard_form_secret if set, else a random
 * secret generated once and kept in the settings table. Not derived from API tokens, so it
 * survives token changes and config.php can drop its tokens entirely.
 */
function dashboard_form_key(): string
{
    $secret = (string) (config()['dashboard_form_secret'] ?? '');
    if ($secret === '') {
        $db = db();
        $db->prepare('INSERT OR IGNORE INTO settings (name, value) VALUES (?, ?)')->execute(['form_secret', bin2hex(random_bytes(32))]);
        $st = $db->prepare('SELECT value FROM settings WHERE name = ?');
        $st->execute(['form_secret']);
        $secret = (string) $st->fetchColumn();
    }
    return hash_hmac('sha256', 'agent-status dashboard form v1', $secret);
}

/**
 * The browser sends basic-auth credentials with any request, even one another site starts,
 * so a dashboard POST must prove it came from our page: same-origin fetch metadata (or a
 * matching Origin) plus a signed form token. Throws 413/403 otherwise.
 */
function dashboard_check_post(string $user): void
{
    if ((int) ($_SERVER['CONTENT_LENGTH'] ?? 0) > (int) (config()['max_body_bytes'] ?? 65536)) {
        throw new HttpError(413, 'Request too large');
    }
    $same = ($_SERVER['HTTP_SEC_FETCH_SITE'] ?? '') === 'same-origin';
    if (!$same) {
        $origin = (string) ($_SERVER['HTTP_ORIGIN'] ?? '');
        if ($origin !== '' && $origin !== 'null') {
            $host = parse_url($origin, PHP_URL_HOST);
            $port = parse_url($origin, PHP_URL_PORT);
            $same = is_string($host) && strcasecmp($host . ($port ? ":$port" : ''), (string) ($_SERVER['HTTP_HOST'] ?? '')) === 0;
        }
    }
    if (!$same || !dashboard_form_token_ok($user, $_POST['token'] ?? null)) {
        throw new HttpError(403, 'Form expired or not sent from this page. Reload and try again.');
    }
}

/** Security headers shared by the dashboard pages. script-src 'self' is only for copy.js. */
function dashboard_headers(): void
{
    header('Content-Type: text/html; charset=utf-8');
    header('Cache-Control: no-store');
    header('X-Content-Type-Options: nosniff');
    header('X-Frame-Options: DENY');
    header('Referrer-Policy: no-referrer');
    header("Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'");
}

/** Form token bound to the signed-in user and the UTC day. */
function dashboard_form_token(string $user, ?int $day = null): string
{
    $day ??= intdiv(time(), 86400);
    return hash_hmac('sha256', $user . '|' . $day, dashboard_form_key());
}

/** Accepts today's or yesterday's token, so a page open across midnight still submits. */
function dashboard_form_token_ok(string $user, mixed $token): bool
{
    if (!is_string($token) || $token === '') {
        return false;
    }
    $today = intdiv(time(), 86400);
    return hash_equals(dashboard_form_token($user, $today), $token)
        || hash_equals(dashboard_form_token($user, $today - 1), $token);
}

/**
 * Creates a queued job from the dashboard form. The key is a slug of the title plus a random
 * suffix; the description becomes the summary. Returns the new job key.
 */
function create_dashboard_job(mixed $title, mixed $description, mixed $machine, string $user): string
{
    $title = str_field(['title' => is_string($title) ? $title : null], 'title', false);
    if ($title === '') {
        throw new HttpError(422, 'title is required');
    }
    $summary = is_string($description) ? str_field(['summary' => str_replace("\r\n", "\n", $description)], 'summary', true, true) : null;
    $machines = connected_machines();
    if (!$machines) {
        throw new HttpError(422, 'no machine has connected yet: install the client on one first');
    }
    if (!is_string($machine) || !in_array($machine, $machines, true)) {
        throw new HttpError(422, 'machine must be one of: ' . implode(', ', $machines));
    }

    $slug = strtolower((string) preg_replace('/[^A-Za-z0-9]+/', '-', $title));
    $slug = substr(trim($slug, '-'), 0, 60);
    $slug = rtrim($slug, '-') ?: 'job';

    for ($try = 0; $try < 5; $try++) {
        $key = $slug . '-' . bin2hex(random_bytes(2));
        if (find_job(db(), $key) !== null) {
            continue; // never update someone else's job; pick another suffix
        }
        [, $res] = upsert_job($key, [
            'title'   => $title,
            'summary' => $summary === '' ? null : $summary,
            'state'   => 'queued',
            'source'  => 'adhoc',
            'manager' => 'dashboard',
        ], $machine);
        if ($res['created']) {
            tx(function (PDO $db) use ($key, $machine, $user): void {
                $job = require_job($db, $key);
                add_event($db, (int) $job['id'], $machine, 'note', 'created from the dashboard by ' . mb_substr($user, 0, 100), time());
            });
            return $key;
        }
    }
    throw new RuntimeException('could not allocate a unique job key');
}

/**
 * "Mark done" on a ready_for_review card: the user accepts the work. Same rule as the API
 * (done only from ready_for_review, else 409). The job keeps its machine; a note records who
 * accepted it.
 */
function mark_job_done_from_dashboard(mixed $key, string $user): string
{
    if (!is_string($key) || !preg_match(KEY_PATTERN, $key)) {
        throw new HttpError(422, 'invalid job key');
    }
    $job = find_job(db(), $key) ?? throw new HttpError(404, 'job not found');
    if ($job['state'] !== 'ready_for_review') {
        throw new HttpError(409, 'only a job in Ready for review can be marked done (this one is ' . str_replace('_', ' ', $job['state']) . ')');
    }
    upsert_job($key, ['state' => 'done'], (string) $job['machine']);
    tx(function (PDO $db) use ($key, $job, $user): void {
        $j = require_job($db, $key);
        add_event($db, (int) $j['id'], (string) $job['machine'], 'decision', 'accepted on the dashboard by ' . mb_substr($user, 0, 100), time());
    });
    return $key;
}

/**
 * An in_progress job is stale when neither the job itself nor its machine's heartbeat changed within
 * $threshold seconds. Any update (note, checklist tick, state change), from any machine, keeps it alive,
 * so delegated work stays fresh while the manager's machine is idle.
 */
function job_is_stale(string $state, int $updatedAt, ?int $machineSeen, int $now, int $threshold): bool
{
    return $state === 'in_progress' && $now - max($updatedAt, $machineSeen ?? 0) > $threshold;
}

/**
 * Everything the dashboard needs, in one consistent read.
 * Open jobs are ordered blocked → ready_for_review → in_progress → queued, newest update first.
 */
function dashboard_data(string $q = ''): array
{
    $db    = db();
    $now   = time();
    $stale = (int) (config()['stale_after_seconds'] ?? 900);

    // Search: case-insensitive substring over every card field, checklist item titles and
    // every event note (not only the five shown), for open and closed jobs alike.
    $search = '';
    $sp     = [];
    if ($q !== '') {
        $like   = '%' . strtr($q, ['\\' => '\\\\', '%' => '\\%', '_' => '\\_']) . '%';
        $fields = ['j.job_key', 'j.title', 'j.summary', 'j.blocked_reason', 'j.manager', 'j.machine', 'j.url', 'j.state'];
        $or     = array_map(fn ($f) => "$f LIKE ? ESCAPE '\\'", $fields);
        $or[]   = "EXISTS (SELECT 1 FROM checklist_items ci WHERE ci.job_id = j.id AND ci.title LIKE ? ESCAPE '\\')";
        $or[]   = "EXISTS (SELECT 1 FROM events ev WHERE ev.job_id = j.id AND ev.note LIKE ? ESCAPE '\\')";
        $or[]   = "EXISTS (SELECT 1 FROM comments cm WHERE cm.job_id = j.id AND cm.note LIKE ? ESCAPE '\\')";
        $or[]   = "EXISTS (SELECT 1 FROM job_jira jq WHERE jq.job_id = j.id AND jq.jira_key LIKE ? ESCAPE '\\')";
        $search = ' AND (' . implode(' OR ', $or) . ')';
        $sp     = array_fill(0, count($or), $like);
    }
    $run = function (string $sql) use ($db, $sp): PDOStatement {
        $st = $db->prepare($sql);
        $st->execute($sp);
        return $st;
    };

    $db->exec('BEGIN'); // snapshot so jobs, events and heartbeats agree
    try {
        $jobs = $run(
            "SELECT j.*, " . JIRA_SQL . ", COUNT(c.id) AS items_total, COALESCE(SUM(c.done), 0) AS items_done
             FROM jobs j LEFT JOIN checklist_items c ON c.job_id = j.id
             WHERE j.state IN ('blocked','ready_for_review','in_progress','queued')$search
             GROUP BY j.id
             ORDER BY CASE j.state WHEN 'blocked' THEN 0 WHEN 'ready_for_review' THEN 1 WHEN 'in_progress' THEN 2 ELSE 3 END,
                      j.updated_at DESC, j.id DESC"
        )->fetchAll();

        $closed = $run(
            "SELECT j.*, " . JIRA_SQL . ", COUNT(c.id) AS items_total, COALESCE(SUM(c.done), 0) AS items_done
             FROM jobs j LEFT JOIN checklist_items c ON c.job_id = j.id
             WHERE j.state IN ('done','cancelled')$search
             GROUP BY j.id ORDER BY j.updated_at DESC, j.id DESC LIMIT 50"
        )->fetchAll();
        $closedTotal = (int) $run("SELECT COUNT(*) FROM jobs j WHERE j.state IN ('done','cancelled')$search")->fetchColumn();

        $events   = [];
        $items    = [];
        $comments = [];
        $unseen   = [];
        $ids = array_merge(array_column($jobs, 'id'), array_column($closed, 'id')); // closed jobs show progress too
        if ($ids) {
            $st  = $db->prepare(
                'SELECT * FROM (
                    SELECT e.*, ROW_NUMBER() OVER (PARTITION BY e.job_id ORDER BY e.id DESC) AS rn
                    FROM events e WHERE e.job_id IN (' . implode(',', array_fill(0, count($ids), '?')) . ')
                 ) WHERE rn <= 5 ORDER BY job_id, id DESC'
            );
            $st->execute($ids);
            foreach ($st->fetchAll() as $e) {
                $events[$e['job_id']][] = $e;
            }

            $st = $db->prepare(
                'SELECT job_id, title, done FROM checklist_items
                 WHERE job_id IN (' . implode(',', array_fill(0, count($ids), '?')) . ')
                 ORDER BY job_id, position, id'
            );
            $st->execute($ids);
            foreach ($st->fetchAll() as $c) {
                $items[$c['job_id']][] = ['title' => $c['title'], 'done' => (bool) $c['done']];
            }

            // Latest five comments per job, plus how many are still unacknowledged.
            $in = implode(',', array_fill(0, count($ids), '?'));
            $st = $db->prepare(
                "SELECT * FROM (
                    SELECT c.*, ROW_NUMBER() OVER (PARTITION BY c.job_id ORDER BY c.id DESC) AS rn
                    FROM comments c WHERE c.job_id IN ($in)
                 ) WHERE rn <= 5 ORDER BY job_id, id DESC"
            );
            $st->execute($ids);
            foreach ($st->fetchAll() as $c) {
                $comments[$c['job_id']][] = $c;
            }
            $st = $db->prepare("SELECT job_id, COUNT(*) FROM comments WHERE acked_at IS NULL AND job_id IN ($in) GROUP BY job_id");
            $st->execute($ids);
            $unseen = $st->fetchAll(PDO::FETCH_KEY_PAIR);
        }

        $heartbeats = $db->query('SELECT * FROM heartbeats ORDER BY machine, last_seen DESC')->fetchAll();

        // Base for Jira links: config, else learnt from the latest job URL that is a Jira issue link.
        $jiraBase = (string) (config()['jira_browse_url'] ?? '');
        if ($jiraBase === '') {
            $urls = $db->query("SELECT url FROM jobs WHERE url LIKE '%/browse/%' ORDER BY updated_at DESC LIMIT 20")->fetchAll(PDO::FETCH_COLUMN);
            foreach ($urls as $u) {
                if (preg_match('#^(https?://[^\s]+/browse/)[A-Z][A-Z0-9_]+-[1-9][0-9]*(?:[/?\#]|$)#', (string) $u, $m)) {
                    $jiraBase = $m[1];
                    break;
                }
            }
        }
        $db->exec('COMMIT');
    } catch (Throwable $e) {
        rollback($db);
        throw $e;
    }

    $machineSeen = [];
    foreach ($heartbeats as $h) {
        $machineSeen[$h['machine']] = max($machineSeen[$h['machine']] ?? 0, $h['last_seen']);
    }
    foreach ($jobs as &$j) {
        $j['stale']    = job_is_stale($j['state'], (int) $j['updated_at'], $machineSeen[$j['machine']] ?? null, $now, $stale);
        $j['events']   = $events[$j['id']] ?? [];
        $j['items']    = $items[$j['id']] ?? [];
        $j['comments'] = $comments[$j['id']] ?? [];
        $j['unseen']   = (int) ($unseen[$j['id']] ?? 0);
    }
    unset($j);
    foreach ($closed as &$j) {
        $j['events']   = $events[$j['id']] ?? [];
        $j['items']    = $items[$j['id']] ?? [];
        $j['comments'] = $comments[$j['id']] ?? [];
        $j['unseen']   = 0;
    }
    unset($j);

    $byMachine = [];
    foreach ($heartbeats as $h) {
        $byMachine[$h['machine']][] = $h;
    }

    return [
        'now'          => $now,
        'stale_after'  => $stale,
        'jobs'         => $jobs,
        'closed'       => $closed,
        'closed_total' => $closedTotal,
        'heartbeats'   => $byMachine,
        'machine_seen' => $machineSeen,
        'jira_base'    => $jiraBase,
    ];
}

// ---------------------------------------------------------------- daily report

function display_tz(): DateTimeZone
{
    $tz = (string) (config()['display_timezone'] ?? 'UTC');
    return new DateTimeZone(in_array($tz, DateTimeZone::listIdentifiers(), true) ? $tz : 'UTC');
}

/** Midnight of $ts's day in display_timezone, and that day as YYYY-MM-DD. */
function report_day(int $ts): array
{
    $d = (new DateTimeImmutable('@' . $ts))->setTimezone(display_tz())->setTime(0, 0);
    return [$d->format('Y-m-d'), $d->getTimestamp()];
}

/** ?since= as Unix seconds or ISO 8601; default today's midnight. At most 31 days back. */
function report_since(mixed $since, int $now): int
{
    if ($since === null || $since === '') {
        return report_day($now)[1];
    }
    if (!is_string($since) && !is_int($since)) {
        throw new HttpError(422, 'since must be Unix seconds or an ISO 8601 time');
    }
    $ts = is_int($since) || ctype_digit($since) ? (int) $since : strtotime($since);
    if ($ts === false || $ts > $now || $ts < $now - 31 * 86400) {
        throw new HttpError(422, 'since must be a time in the last 31 days');
    }
    return $ts;
}

/**
 * GET /report/activity?since= — what a daily report covers: jobs updated or noted since then,
 * plus every job still in progress or blocked, with their checklist and the notes since then.
 */
function report_activity(array $query): array
{
    $db    = db();
    $now   = time();
    $since = report_since($query['since'] ?? null, $now);
    $st = $db->prepare(
        "SELECT j.*, " . JIRA_SQL . " FROM jobs j
         WHERE j.updated_at >= ? OR j.state IN ('in_progress','blocked')
            OR EXISTS (SELECT 1 FROM events e WHERE e.job_id = j.id AND e.created_at >= ?)
         ORDER BY j.updated_at DESC LIMIT 200"
    );
    $st->execute([$since, $since]);
    $items  = $db->prepare('SELECT title, done FROM checklist_items WHERE job_id = ? ORDER BY position, id');
    $events = $db->prepare('SELECT * FROM (SELECT * FROM events WHERE job_id = ? AND created_at >= ? ORDER BY id DESC LIMIT 40) ORDER BY id');
    $jobs = [];
    foreach ($st->fetchAll() as $row) {
        $job = format_job($row, $now);
        unset($job['age_seconds']);
        $items->execute([$row['id']]);
        $job['checklist'] = array_map(fn ($r) => ['title' => $r['title'], 'done' => (bool) $r['done']], $items->fetchAll());
        $events->execute([$row['id'], $since]);
        $job['notes_since'] = array_map(fn ($r) => [
            'kind'       => $r['kind'],
            'note'       => $r['note'],
            'created_at' => iso($r['created_at']),
        ], $events->fetchAll());
        $jobs[] = $job;
    }
    return [
        'day'      => report_day($since)[0],
        'timezone' => display_tz()->getName(),
        'since'    => iso($since),
        'until'    => iso($now),
        'jobs'     => $jobs,
    ];
}

/** POST /reports {body, since?} — stores a report written by a machine; clears a pending request. */
function save_report(array $body, string $machine): array
{
    reject_unknown($body, ['body', 'since']);
    if (!array_key_exists('body', $body)) {
        throw new HttpError(422, 'body is required');
    }
    $text  = str_field($body, 'body', false, true);
    $now   = time();
    $since = report_since($body['since'] ?? null, $now);
    return tx(function (PDO $db) use ($text, $since, $machine, $now): array {
        $db->prepare('INSERT INTO reports (report_day, period_start, body, machine, created_at) VALUES (?, ?, ?, ?, ?)')
           ->execute([report_day($since)[0], $since, $text, $machine, $now]);
        $id = (int) $db->lastInsertId();
        $db->prepare("DELETE FROM settings WHERE name = 'report_request' AND CAST(substr(value, 1, instr(value, '|') - 1) AS INTEGER) <= ?")
           ->execute([$now]);
        $r = latest_report($db);
        unset($r['created_ts']);
        return ['report' => $r];
    });
}

function latest_report(?PDO $db = null): ?array
{
    $row = ($db ?? db())->query('SELECT * FROM reports ORDER BY id DESC LIMIT 1')->fetch();
    return $row ? [
        'id'           => $row['id'],
        'day'          => $row['report_day'],
        'period_start' => iso($row['period_start']),
        'body'         => $row['body'],
        'machine'      => $row['machine'],
        'created_at'   => iso($row['created_at']),
        'created_ts'   => $row['created_at'],
    ] : null;
}

/** A report asked for on the dashboard and not yet written: ['at' => ts, 'by' => user] or null. */
function report_request(): ?array
{
    $st = db()->prepare("SELECT value FROM settings WHERE name = 'report_request'");
    $st->execute();
    $v = $st->fetchColumn();
    if (!is_string($v) || !str_contains($v, '|')) {
        return null;
    }
    [$at, $by] = explode('|', $v, 2);
    return ['at' => (int) $at, 'by' => $by];
}

/** GET /reports/latest — the latest report and whether the dashboard asked for a new one. */
function report_status(): array
{
    $req = report_request();
    $r   = latest_report();
    if ($r !== null) {
        unset($r['created_ts']);
    }
    return [
        'report'       => $r,
        'requested'    => $req !== null,
        'requested_at' => $req === null ? null : iso($req['at']),
        'requested_by' => $req['by'] ?? null,
    ];
}

/** Dashboard "Write a new report": a machine running `agent-status report --if-requested` picks it up. */
function request_report_from_dashboard(string $user): void
{
    db()->prepare("INSERT OR REPLACE INTO settings (name, value) VALUES ('report_request', ?)")
        ->execute([time() . '|' . mb_substr($user, 0, 100)]);
}

/** GET /heartbeats */
function list_heartbeats(): array
{
    $now  = time();
    $rows = db()->query('SELECT * FROM heartbeats ORDER BY machine, last_seen DESC')->fetchAll();
    return ['heartbeats' => array_map(fn ($r) => [
        'machine'     => $r['machine'],
        'session'     => $r['session'],
        'role'        => $r['role'],
        'job_key'     => $r['job_key'],
        'status'      => $r['status'],
        'last_seen'   => iso($r['last_seen']),
        'age_seconds' => max(0, $now - $r['last_seen']),
    ], $rows)];
}
