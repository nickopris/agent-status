<?php
declare(strict_types=1);

require __DIR__ . '/../../private/lib.php';

// Board page. Basic auth is enforced by the web server; REMOTE_USER is checked as a fail-safe
// so a misconfigured server never exposes the board. Writes: New job, Mark done and Comment
// (POST, guarded by dashboard_check_post).
dashboard_headers();

$user      = (string) ($_SERVER['REMOTE_USER'] ?? '');
$formError = null;
$notice    = null;
$formIn    = ['title' => '', 'description' => '', 'machine' => ''];
$commentErrKey = null; // comment that failed validation: reopen its box with the text kept
$commentIn     = '';

try {
    enforce_https();
    if ((config()['dashboard_require_remote_user'] ?? true) && $user === '') {
        throw new HttpError(403, 'Dashboard requires web-server basic auth');
    }
    $method = $_SERVER['REQUEST_METHOD'] ?? 'GET';
    if ($method === 'POST') {
        dashboard_check_post($user);
        $action = is_string($_POST['action'] ?? null) ? $_POST['action'] : 'new';
        if ($action === 'done') {
            // "Mark done" on a Ready for review card. Back to the same view afterwards.
            try {
                mark_job_done_from_dashboard($_POST['key'] ?? null, $user !== '' ? $user : 'unknown');
                $qs = (string) ($_SERVER['QUERY_STRING'] ?? '');
                header('Location: ./' . ($qs !== '' ? '?' . $qs : ''), true, 303);
                exit;
            } catch (HttpError $e) {
                if (!in_array($e->status, [404, 409, 422], true)) {
                    throw $e;
                }
                $notice = $e->getMessage(); // e.g. an agent moved it out of review meanwhile
                http_response_code($e->status);
            }
        } elseif ($action === 'comment') {
            // Comment for the agent on an open card. Back to the same card afterwards.
            try {
                $key = add_dashboard_comment($_POST['key'] ?? null, $_POST['comment'] ?? null, $user !== '' ? $user : 'unknown');
                $qs  = (string) ($_SERVER['QUERY_STRING'] ?? '');
                header('Location: ./' . ($qs !== '' ? '?' . $qs : '') . '#j-' . rawurlencode($key), true, 303);
                exit;
            } catch (HttpError $e) {
                if (!in_array($e->status, [404, 409, 422], true)) {
                    throw $e;
                }
                $notice = $e->getMessage();
                http_response_code($e->status);
                if ($e->status === 422) {
                    $commentErrKey = is_string($_POST['key'] ?? null) ? $_POST['key'] : null;
                    $commentIn     = is_string($_POST['comment'] ?? null) ? $_POST['comment'] : '';
                }
            }
        } elseif ($action === 'report') {
            // "Ask for a new report" in the report popup. A machine picks the request up.
            request_report_from_dashboard($user !== '' ? $user : 'unknown');
            parse_str((string) ($_SERVER['QUERY_STRING'] ?? ''), $qp);
            $qp['report'] = '1';
            header('Location: ./?' . http_build_query($qp), true, 303);
            exit;
        } elseif ($action === 'new') {
            foreach ($formIn as $k => $_) {
                $formIn[$k] = is_string($_POST[$k] ?? null) ? $_POST[$k] : '';
            }
            try {
                $key = create_dashboard_job($formIn['title'], $formIn['description'], $formIn['machine'], $user !== '' ? $user : 'unknown');
                header('Location: ./?open=' . rawurlencode($key) . '#j-' . rawurlencode($key), true, 303);
                exit;
            } catch (HttpError $e) {
                if ($e->status !== 422) {
                    throw $e;
                }
                $formError = $e->getMessage(); // re-render with the form open and the input kept
                http_response_code(422);
            }
        } else {
            throw new HttpError(422, 'unknown action');
        }
    } elseif (!in_array($method, ['GET', 'HEAD'], true)) {
        header('Allow: GET, HEAD, POST');
        throw new HttpError(405, 'Method not allowed');
    }
    // Search (?q=...): trimmed, valid UTF-8, at most 200 characters; anything else is ignored.
    $q = is_string($_GET['q'] ?? null) ? trim($_GET['q']) : '';
    if (!mb_check_encoding($q, 'UTF-8') || preg_match('/[\x00-\x1F\x7F]/', $q)) {
        $q = '';
    }
    $q = mb_substr($q, 0, 200);
    $d = dashboard_data($q);
} catch (HttpError $e) {
    http_response_code($e->status);
    header('Content-Type: text/plain; charset=utf-8');
    echo $e->getMessage(), "\n";
    exit;
} catch (Throwable $e) {
    error_log('agent-status dashboard: ' . $e);
    http_response_code(500);
    header('Content-Type: text/plain; charset=utf-8');
    echo "Internal error\n";
    exit;
}

// Display timezone for clock times (ages are timezone-free). Stored times stay UTC.
$tz = (string) (config()['display_timezone'] ?? 'UTC');
date_default_timezone_set(in_array($tz, DateTimeZone::listIdentifiers(), true) ? $tz : 'UTC');

function h(?string $s): string
{
    return htmlspecialchars((string) $s, ENT_QUOTES | ENT_SUBSTITUTE | ENT_HTML5, 'UTF-8');
}

function age(int $seconds): string
{
    $seconds = max(0, $seconds);
    return match (true) {
        $seconds < 60     => $seconds . 's',
        $seconds < 3600   => intdiv($seconds, 60) . 'm',
        $seconds < 86400  => intdiv($seconds, 3600) . 'h ' . intdiv($seconds % 3600, 60) . 'm',
        default           => intdiv($seconds, 86400) . 'd ' . intdiv($seconds % 86400, 3600) . 'h',
    };
}

// $short drops " ago" where a clock icon already says it (card footers); the title has the date.
function when(int $ts, int $now, bool $short = false): string
{
    $title = ($short ? 'Updated ' . age($now - $ts) . ' ago, ' : '') . date('Y-m-d H:i:s T', $ts);
    return '<time datetime="' . h(iso($ts)) . '" title="' . h($title) . '">' . h(age($now - $ts)) . ($short ? '' : ' ago') . '</time>';
}

// Clock icon in place of the word "updated" (inline SVG, follows the text colour).
function clock_icon(): string
{
    return '<svg class="clock" viewBox="0 0 16 16" width="12" height="12" role="img" aria-label="updated">'
        . '<circle cx="8" cy="8" r="6.5" fill="none" stroke="currentColor" stroke-width="1.5"/>'
        . '<path d="M8 4.5V8l2.5 1.5" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/></svg>';
}

// How long a job has taken: from creation to now while it is open, to its last update once it
// is ready for review or closed. Hourglass icon; the title spells it out.
function duration(array $j, int $now): string
{
    $created = (int) $j['created_at'];
    $running = in_array($j['state'], ['queued', 'in_progress', 'blocked'], true);
    $end     = $running ? $now : (int) $j['updated_at'];
    $len     = age($end - $created);
    $title   = ($running ? 'Open for ' . $len . ', since it was created ' : 'Took ' . $len . ', from creation ')
             . date('Y-m-d H:i T', $created) . ($running ? '' : ' to its last update ' . date('Y-m-d H:i T', $end));
    return '<span class="duration" title="' . h($title) . '">'
        . '<svg class="icon" viewBox="0 0 16 16" width="12" height="12" role="img" aria-label="duration">'
        . '<path d="M4 1.75h8M4 14.25h8M5 2v2.5L8 8l3-3.5V2M5 14v-2.5L8 8l3 3.5V14" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/></svg>'
        . h($len) . '</span>';
}

// Speech bubble with the number of comments no agent has acknowledged yet.
function unseen_badge(int $n, string $href): string
{
    $label = $n . ' unseen comment' . ($n === 1 ? '' : 's') . ' (no agent has acknowledged ' . ($n === 1 ? 'it' : 'them') . ' yet)';
    return '<a class="unseen-count" href="' . h($href) . '" title="' . h($label) . '" aria-label="' . h($label) . '">'
        . '<svg class="icon" viewBox="0 0 16 16" width="12" height="12" aria-hidden="true">'
        . '<path d="M2.5 3.5h11v7.5H7l-3 2.5V11H2.5z" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"/></svg>'
        . $n . '</a>';
}

// State badge. Ready for review is an eye icon (the word is in the title and for screen readers).
function state_badge(string $state): string
{
    $label = state_label($state);
    if ($state === 'ready_for_review') {
        return '<span class="badge icon-badge s-ready_for_review" title="' . h($label) . '" aria-label="' . h($label) . '" role="img">'
            . '<svg class="icon" viewBox="0 0 16 16" width="14" height="14" aria-hidden="true">'
            . '<path d="M1.5 8S4 3.5 8 3.5 14.5 8 14.5 8 12 12.5 8 12.5 1.5 8 1.5 8z" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"/>'
            . '<circle cx="8" cy="8" r="2" fill="currentColor"/></svg></span>';
    }
    return '<span class="badge s-' . h($state) . '">' . h($label) . '</span>';
}

// Expand/collapse control: a chevron only; the title and screen-reader text say what it does.
function toggle_icon(bool $open): string
{
    $label = $open ? 'Show less' : 'Show more';
    return '<svg class="icon" viewBox="0 0 16 16" width="14" height="14" aria-hidden="true">'
        . '<path d="' . ($open ? 'M4 10l4-4 4 4' : 'M4 6l4 4 4-4') . '" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/></svg>'
        . '<span class="sr-only">' . $label . '</span>';
}

function state_label(string $state): string
{
    return str_replace('_', ' ', $state);
}

function session_table(array $sessions, int $now): string
{
    $rows = '';
    foreach ($sessions as $s) {
        $rows .= '<tr>'
            . '<td class="mono" title="' . h($s['session']) . '">' . h(mb_strimwidth($s['session'], 0, 14, '…')) . '</td>'
            . '<td>' . h($s['role']) . '</td>'
            . '<td class="mono">' . h($s['job_key']) . '</td>'
            . '<td>' . h($s['status']) . '</td>'
            . '<td>' . when($s['last_seen'], $now) . '</td>'
            . '</tr>';
    }
    return '<table><thead><tr><th>Session</th><th>Role</th><th>Job</th><th>Status</th><th>Seen</th></tr></thead>'
        . '<tbody>' . $rows . '</tbody></table>';
}

// A job or issue ID that copies itself on click (copy.js). Without the script, one click
// still selects the whole ID (user-select: all) for Cmd/Ctrl+C.
// Shows $id; a click copies $copy (the ID itself unless given, e.g. the issue URL).
function copy_id(string $id, ?string $copy = null): string
{
    $copy ??= $id;
    return '<span class="copy" data-copy="' . h($copy) . '" role="button" tabindex="0" title="Click to copy ' . h($copy) . '">' . h($id) . '</span>';
}

function valid_link(array $j): bool
{
    return (string) $j['url'] !== '' && preg_match('#^https?://#i', (string) $j['url']) === 1;
}

// Job key: always shown, copies on click, so a job can be named to an agent. The job's link
// gets a small ↗ unless it is one of the job's Jira issues (those open from their JIRA label).
function key_link(array $j): string
{
    $out = '<span class="mono key">' . copy_id((string) $j['job_key']);
    $url = (string) $j['url'];
    $isIssue = false;
    foreach (jira_ids($j) as $id) {
        $isIssue = $isIssue || jira_url_in_job($j, $id);
    }
    if (valid_link($j) && !$isIssue) {
        $out .= ' <a class="ext" href="' . h($url) . '" rel="noopener noreferrer" target="_blank" title="Open the job link">↗</a>';
    }
    return $out . '</span>';
}

// Base URL for Jira links: jira_browse_url from config, else learnt from any job whose URL is a
// Jira issue link (…/browse/KEY). Set once per page from the loaded jobs.
function jira_base(?string $set = null): ?string
{
    static $base = null;
    if ($set !== null) {
        $base = $set === '' ? null : $set;
    }
    return $base;
}

// The job's Jira tickets: the list agents set (--jira), else, for older jobs, the one Jira key
// found in the job key or URL.
function jira_ids(array $j): array
{
    $list = jira_list($j['jira_keys'] ?? null);
    if ($list) {
        return $list;
    }
    $id = jira_id($j);
    return $id === null ? [] : [$id];
}

function jira_url_in_job(array $j, string $id): bool
{
    return valid_link($j) && preg_match('#/browse/' . preg_quote($id, '#') . '(?:[/?\#]|$)|[?&]selectedIssue=' . preg_quote($id, '#') . '(?:&|$)#', (string) $j['url']) === 1;
}

function jira_url(array $j, string $id): ?string
{
    if (jira_url_in_job($j, $id)) {
        return (string) $j['url'];
    }
    $base = jira_base();
    return $base === null ? null : $base . rawurlencode($id);
}

// The Jira issue key for a job, if there is one: the job key itself when it is
// Jira-shaped (ABC-123) and the job is marked source=jira or its URL names that key;
// else one taken from a Jira link in the job's URL. A Jira-shaped key alone is not
// enough (SMOKE-123 test jobs would match).
function jira_id(array $j): ?string
{
    $re  = '[A-Z][A-Z0-9_]+-[1-9][0-9]*';
    $key = (string) $j['job_key'];
    $url = (string) $j['url'];
    if (preg_match('/^' . $re . '$/', $key) && (($j['source'] ?? '') === 'jira' || ($url !== '' && str_contains($url, $key)))) {
        return $key;
    }
    if ($url !== '' && preg_match('#/browse/(' . $re . ')(?:[/?\#]|$)|[?&]selectedIssue=(' . $re . ')(?:&|$)#', $url, $m)) {
        return $m[1] !== '' ? $m[1] : $m[2];
    }
    return null;
}

// Jira chips, one per ticket: the "JIRA" label opens the issue; the ID copies the issue URL
// (the bare ID when no URL is known).
function jira_chips(array $j): string
{
    $out = '';
    foreach (jira_ids($j) as $id) {
        $url = jira_url($j, $id);
        $tag = $url !== null
            ? '<a class="jira-tag" href="' . h($url) . '" rel="noopener noreferrer" target="_blank" title="Open ' . h($id) . ' in Jira">Jira</a>'
            : '<span class="jira-tag" title="Jira issue">Jira</span>';
        $out .= '<span class="jira">' . $tag . copy_id($id, $url) . '</span>';
    }
    return $out;
}

$now     = $d['now'];
$jobs    = $d['jobs'];
jira_base($d['jira_base']);
$groups  = ['blocked' => 'Blocked', 'ready_for_review' => 'Ready for review', 'in_progress' => 'In progress', 'queued' => 'Queued'];
$counts  = array_count_values(array_column($jobs, 'state'));
$staleN  = count(array_filter($jobs, fn ($j) => $j['stale']));

// Status filter (?status=...). Read-only GET param, validated against a fixed list.
$filters = ['all' => 'All'] + $groups + ['stale' => 'Stale', 'closed' => 'Done & cancelled'];
$filter  = is_string($_GET['status'] ?? null) && isset($filters[$_GET['status']]) ? $_GET['status'] : 'all';
$filterCount = fn (string $f): int => match ($f) {
    'all'    => count($jobs),
    'stale'  => $staleN,
    'closed' => (int) $d['closed_total'],
    default  => (int) ($counts[$f] ?? 0),
};

// Expanded cards (?open=KEY1,KEY2). Non-blocked cards are collapsed unless listed here.
// Kept in the URL so the 60s refresh keeps them open (the page has no JavaScript).
$open = [];
if (is_string($_GET['open'] ?? null)) {
    foreach (explode(',', $_GET['open']) as $k) {
        if (preg_match(KEY_PATTERN, $k) && !in_array($k, $open, true) && count($open) < 50) {
            $open[] = $k;
        }
    }
}
$pageUrl = function (string $f, array $o, ?string $search = null) use ($q): string {
    $p = [];
    $search ??= $q;
    if ($search !== '') $p['q'] = $search;
    if ($f !== 'all') $p['status'] = $f;
    if ($o) $p['open'] = implode(',', $o);
    return $p ? '?' . http_build_query($p) : './';
};
$toggleUrl = function (string $key) use ($open, $filter, $pageUrl): string {
    $next = in_array($key, $open, true) ? array_values(array_diff($open, [$key])) : [...$open, $key];
    return $pageUrl($filter, $next) . '#j-' . $key;
};

// "New job" form: opened with ?new=1 (or kept open after a validation error). While it is open
// the page does not auto-refresh, so typed text is never lost.
$showNew  = $formError !== null || ($_GET['new'] ?? '') === '1';

// Comment box: opened with ?comment=KEY (or kept open after an error, with the text kept).
// Like the New job form, it pauses the auto-refresh while open.
$commentKey = null;
foreach ([$commentErrKey, $_GET['comment'] ?? null] as $k) {
    if ($commentKey === null && is_string($k) && preg_match(KEY_PATTERN, $k)) {
        $commentKey = $k;
    }
}
if ($commentKey !== null && !in_array($commentKey, $open, true)) {
    $open[] = $commentKey;
}
$paused   = $showNew || $commentKey !== null;
$boardUrl = $pageUrl($filter, $open);
$commentUrl = fn (string $key): string => $boardUrl . ($boardUrl === './' ? '?' : '&') . 'comment=' . rawurlencode($key) . '#j-' . $key;
$newUrl   = $boardUrl . ($boardUrl === './' ? '?' : '&') . 'new=1';

// Daily report popup (?report=1). Written by a machine (agent-status report); the page keeps
// refreshing while it is open so a report asked for here shows up when it arrives.
$showReport = ($_GET['report'] ?? '') === '1';
$reportUrl  = $boardUrl . ($boardUrl === './' ? '?' : '&') . 'report=1';
$report     = $showReport ? latest_report() : null;
$reportReq  = $showReport ? report_request() : null;
$formToken    = dashboard_form_token($user !== '' ? $user : 'unknown');
$formMachines = connected_machines();
if (!in_array($formIn['machine'], $formMachines, true)) {
    $formIn['machine'] = in_array('local', $formMachines, true) ? 'local' : ($formMachines[0] ?? '');
}

// Sections to render, in priority order: blocked first.
$sections = [];
if ($filter === 'stale') {
    $sections['stale'] = ['Stale', array_filter($jobs, fn ($j) => $j['stale'])];
} elseif ($filter !== 'closed') {
    foreach ($groups as $state => $label) {
        if ($filter === 'all' || $filter === $state) {
            $sections[$state] = [$label, array_filter($jobs, fn ($j) => $j['state'] === $state)];
        }
    }
}

// Only machines that have connected (sent a heartbeat) appear. A configured token that was
// never used stays hidden until its machine first connects.
$machines = array_keys($d['heartbeats']);
sort($machines);
?>
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<?php if (!$paused): ?><meta http-equiv="refresh" content="60"><?php endif ?>
<meta name="robots" content="noindex, nofollow">
<title><?= ($counts['blocked'] ?? 0) ? '(' . (int) $counts['blocked'] . ' blocked) ' : '' ?>Agent Status</title>
<link rel="icon" type="image/svg+xml" href="<?= ($counts['blocked'] ?? 0) ? 'favicon-blocked.svg?v=1' : 'favicon.svg?v=1' ?>">
<link rel="stylesheet" href="style.css?v=23">
<script src="copy.js?v=1" defer></script>
</head>
<body>
<header class="top">
  <h1><a href="./">Agent Status</a></h1>

  <details class="machines-menu">
    <summary title="Machines and sessions">
      <?php if (!$machines): ?><span class="mchip quiet">no machines connected yet</span><?php endif ?>
      <?php foreach ($machines as $m):
          $seen = $d['machine_seen'][$m] ?? null;
          $live = $seen !== null && $now - $seen <= $d['stale_after'];
      ?>
        <span class="mchip <?= $live ? 'live' : 'quiet' ?>"><span class="dot" aria-hidden="true"></span><?= h($m) ?>
          <span class="mage"><?= $seen === null ? 'never' : h(age($now - $seen)) ?></span></span>
      <?php endforeach ?>
      <span class="caret" aria-hidden="true">▾</span>
    </summary>
    <div class="machines-panel">
    <div class="machines">
      <?php if (!$machines): ?><p class="none">A machine appears here after its first heartbeat. Generate its token on <a href="admin.php">Machines &amp; tokens</a>, install the client, then start a Claude Code session.</p><?php endif ?>
      <?php foreach ($machines as $m):
          $seen   = $d['machine_seen'][$m] ?? null;
          $isLive = $seen !== null && $now - $seen <= $d['stale_after'];
          $sessions = $d['heartbeats'][$m] ?? [];
      ?>
      <div class="machine <?= $isLive ? 'live' : 'quiet' ?>">
        <h3><span class="dot" aria-hidden="true"></span><?= h($m) ?>
          <span class="seen"><?= $seen === null ? 'never seen' : 'last seen ' . when($seen, $now) ?></span></h3>
        <?php
          $recent = array_filter($sessions, fn ($s) => $now - $s['last_seen'] <= $d['stale_after']);
          $older  = array_filter($sessions, fn ($s) => $now - $s['last_seen'] > $d['stale_after']);
        ?>
        <?php if ($recent): ?>
          <?= session_table($recent, $now) ?>
        <?php elseif ($sessions): ?>
          <p class="no-recent">No active sessions.</p>
        <?php endif ?>
        <?php if ($older): ?>
          <details class="older">
            <summary><?= count($older) ?> older session<?= count($older) === 1 ? '' : 's' ?></summary>
            <?= session_table($older, $now) ?>
          </details>
        <?php endif ?>
      </div>
      <?php endforeach ?>
    </div>
    <a class="manage-link" href="admin.php">Manage machines &amp; tokens →</a>
    </div>
  </details>

  <a class="report-btn<?= $showReport ? ' active' : '' ?>" href="<?= h($showReport ? $boardUrl : $reportUrl) ?>" title="Daily report for your PM">
    <svg class="icon" viewBox="0 0 16 16" width="15" height="15" aria-hidden="true"><path d="M4 1.5h5.5L13 5v9.5H4z" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linejoin="round"/><path d="M9.5 1.5V5H13M6 8h5M6 10.5h5M6 13h3" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round"/></svg>
    Report</a>

  <a class="new-job-btn<?= $showNew ? ' active' : '' ?>" href="<?= h($showNew ? $boardUrl : $newUrl) ?>"><?= $showNew ? '× Close' : '+ New job' ?></a>

  <form class="search" method="get" action="./" role="search">
    <?php if ($filter !== 'all'): ?><input type="hidden" name="status" value="<?= h($filter) ?>"><?php endif ?>
    <input type="search" name="q" value="<?= h($q) ?>" maxlength="200" placeholder="Search cards…" aria-label="Search cards">
    <?php if ($q !== ''): ?><a class="search-clear" href="<?= h($pageUrl($filter, $open, '')) ?>" title="Clear search">×</a><?php endif ?>
  </form>

  <p class="generated">Updated <?= h(date('H:i:s T', $now)) ?> · <?= $paused ? 'auto-refresh paused' : 'refreshes every 60s' ?></p>

  <nav class="filters" aria-label="Filter by status">
    <?php foreach ($filters as $f => $label):
        $n = $filterCount($f);
        if ($f === 'stale' && $n === 0 && $filter !== 'stale') continue;
    ?>
      <a class="chip f-<?= h($f) ?><?= $f === $filter ? ' active' : '' ?>"
         href="<?= h($pageUrl($f, $open)) ?>"
         <?= $f === $filter ? 'aria-current="page"' : '' ?>><?= h($label) ?> <span class="n"><?= $n ?></span></a>
    <?php endforeach ?>
  </nav>
</header>

<?php if ($showReport): ?>
<a class="modal-backdrop" href="<?= h($boardUrl) ?>" aria-label="Close the report"></a>
<section class="modal report" role="dialog" aria-modal="true" aria-labelledby="report-h">
  <header class="modal-head">
    <h2 id="report-h">Daily report<?php if ($report): ?> <span class="hint"><?= h((new DateTimeImmutable($report['day']))->format('D j M Y')) ?></span><?php endif ?></h2>
    <a class="modal-close" href="<?= h($boardUrl) ?>" title="Close">×</a>
  </header>
  <?php if ($report): ?>
    <?php if ($report['day'] !== report_day($now)[0]): ?>
      <p class="report-old">This is the latest report; none has been written today yet.</p>
    <?php endif ?>
    <p class="report-meta">Written by <?= h($report['machine']) ?> at <?= h(date('H:i', $report['created_ts'])) ?>
      (<?= h(age($now - $report['created_ts'])) ?> ago) · covers activity since <?= h(date('D H:i', strtotime($report['period_start']))) ?></p>
    <div class="report-body"><?= h($report['body']) ?></div>
  <?php else: ?>
    <p class="none">No report yet. A machine writes one with <code>agent-status report</code>, on a schedule or when you ask for it below.</p>
  <?php endif ?>
  <div class="report-actions">
    <?php if ($report): ?>
      <button type="button" class="copy-report" data-copy="<?= h($report['body']) ?>">Copy report</button>
    <?php endif ?>
    <?php if ($reportReq): ?>
      <span class="report-wait">New report asked for at <?= h(date('H:i', $reportReq['at'])) ?>; a machine checking for requests writes it within a few minutes.</span>
    <?php else: ?>
      <form method="post" action="<?= h($reportUrl) ?>">
        <input type="hidden" name="token" value="<?= h($formToken) ?>">
        <input type="hidden" name="action" value="report">
        <button type="submit">Ask for a new report</button>
      </form>
    <?php endif ?>
  </div>
</section>
<?php endif ?>

<main>
  <?php if ($notice !== null): ?><p class="form-error notice" role="alert"><?= h($notice) ?></p><?php endif ?>
  <?php if ($showNew): ?>
  <section class="new-job" aria-labelledby="new-job-h">
    <h2 id="new-job-h">New job <span class="hint">goes into Queued</span></h2>
    <?php if ($formError !== null): ?><p class="form-error" role="alert"><?= h($formError) ?></p><?php endif ?>
    <form method="post" action="<?= h($boardUrl) ?>">
      <input type="hidden" name="token" value="<?= h($formToken) ?>">
      <input type="hidden" name="action" value="new">
      <label>Title
        <input type="text" name="title" required maxlength="<?= LIMITS['title'] ?>" value="<?= h($formIn['title']) ?>" autofocus>
      </label>
      <label>Description
        <textarea name="description" rows="5" maxlength="<?= LIMITS['summary'] ?>"><?= h($formIn['description']) ?></textarea>
      </label>
      <fieldset>
        <legend>Machine</legend>
        <?php if (!$formMachines): ?><p class="none">No machine has connected yet. Install the client on one first.</p><?php endif ?>
        <?php foreach ($formMachines as $m): ?>
          <label class="radio"><input type="radio" name="machine" value="<?= h($m) ?>"<?= $m === $formIn['machine'] ? ' checked' : '' ?>> <?= h($m) ?></label>
        <?php endforeach ?>
      </fieldset>
      <div class="form-actions">
        <button type="submit">Add to Queued</button>
        <a href="<?= h($boardUrl) ?>">Cancel</a>
      </div>
    </form>
  </section>
  <?php endif ?>

  <?php if ($q !== ''): ?>
    <p class="search-summary"><?= count($jobs) + (int) $d['closed_total'] ?> card<?= count($jobs) + (int) $d['closed_total'] === 1 ? '' : 's' ?> match
      “<?= h($q) ?>” (titles, descriptions, checklists and all notes) · <a href="<?= h($pageUrl($filter, $open, '')) ?>">clear</a></p>
  <?php endif ?>

  <?php if ($filter === 'all' && !$jobs): ?>
    <p class="empty"><?= $q !== '' ? 'No open jobs match.' : 'No open jobs.' ?></p>
  <?php endif ?>

  <?php foreach ($sections as $state => [$label, $list]):
      if (!$list && $filter === 'all') continue; // hide empty groups in the overview
  ?>
  <section class="group g-<?= h($state) ?>" aria-labelledby="g-<?= h($state) ?>">
    <h2 id="g-<?= h($state) ?>"><?= h($label) ?> <span class="count"><?= count($list) ?></span></h2>
    <?php if (!$list): ?><p class="none">Nothing here.</p><?php endif ?>
    <div class="jobs">
    <?php foreach ($list as $j):
        $collapsible = $j['state'] !== 'blocked';
        $isOpen      = !$collapsible || in_array($j['job_key'], $open, true);
    ?>
      <article id="j-<?= h($j['job_key']) ?>" class="job s-<?= h($j['state']) ?><?= $j['stale'] ? ' is-stale' : '' ?><?= $isOpen ? '' : ' collapsed' ?>">
        <header>
          <h3><?php if ($collapsible): ?><a class="expand" href="<?= h($toggleUrl($j['job_key'])) ?>"
                 aria-expanded="<?= $isOpen ? 'true' : 'false' ?>"><?= h($j['title']) ?></a><?php else: ?><?= h($j['title']) ?><?php endif ?></h3>
          <div class="badges">
            <?php if ($j['stale']): ?><span class="badge stale" title="No update to this job and no heartbeat from <?= h($j['machine']) ?> for over <?= h(age($d['stale_after'])) ?>">STALE</span><?php endif ?>
            <?= state_badge($j['state']) ?>
          </div>
        </header>

        <?php if ($j['state'] === 'blocked'): ?>
          <p class="blocked-reason"><strong>Blocked:</strong> <?= h($j['blocked_reason']) ?></p>
        <?php endif ?>

        <p class="meta">
          <?= key_link($j) ?><?= jira_chips($j) ?>
          <span><?= h($j['machine']) ?><?= $j['manager'] ? ' / ' . h($j['manager']) : '' ?></span>
          <?php if (!$collapsible): ?><?= duration($j, $now) ?><span class="age"><?= clock_icon() ?><?= when($j['updated_at'], $now) ?></span><?php endif ?>
        </p>

        <?php if ($j['items_total'] > 0): ?>
          <?php
            // ?? []: tolerate an older private/lib.php that does not return items yet.
            $tip = implode("\n", array_map(fn ($c) => ($c['done'] ? '✓ ' : '○ ') . $c['title'], $j['items'] ?? []));
          ?>
          <?php
            // Collapsed: the checklist row opens the card. Open: the items are listed below it.
            $ptag = $isOpen ? 'div' : 'a';
            $phref = $isOpen ? '' : ' href="' . h($toggleUrl($j['job_key'])) . '"';
          ?>
          <<?= $ptag ?> class="progress"<?= $phref ?> title="<?= h($tip) ?>">
            <span class="plabel">Checklist</span>
            <progress max="<?= (int) $j['items_total'] ?>" value="<?= (int) $j['items_done'] ?>"
                      aria-label="Checklist: <?= (int) $j['items_done'] ?> of <?= (int) $j['items_total'] ?> done"></progress>
            <span><?= (int) $j['items_done'] ?>/<?= (int) $j['items_total'] ?></span>
          </<?= $ptag ?>>
          <?php if ($isOpen && !empty($j['items'])): ?>
            <ul class="checklist">
            <?php foreach ($j['items'] as $c): ?>
              <li class="<?= $c['done'] ? 'done' : 'todo' ?>"><span class="tick" aria-hidden="true"><?= $c['done'] ? '✓' : '○' ?></span><span class="sr-only"><?= $c['done'] ? 'done: ' : 'to do: ' ?></span><?= h($c['title']) ?></li>
            <?php endforeach ?>
            </ul>
          <?php endif ?>
        <?php endif ?>

        <?php if ($j['summary']): ?>
          <p class="summary"><?= h($j['summary']) ?></p>
        <?php endif ?>

        <?php if ($isOpen): ?>
          <section class="comments" aria-label="Comments for the agent">
            <?php if ($j['comments']): ?>
              <ol>
              <?php foreach ($j['comments'] as $c): ?>
                <li class="<?= $c['acked_at'] === null ? 'unseen' : 'seen' ?>">
                  <span class="kind">Comment</span>
                  <span class="note"><?= h($c['note']) ?></span>
                  <span class="ev-meta"><?= h($c['author']) ?> · <?= when((int) $c['created_at'], $now) ?> ·
                    <?php if ($c['acked_at'] === null): ?><span class="ack none">not seen by an agent yet</span>
                    <?php else: ?><span class="ack">✓ seen by <?= h($c['acked_by']) ?> <?= when((int) $c['acked_at'], $now) ?></span><?php endif ?>
                  </span>
                </li>
              <?php endforeach ?>
              </ol>
            <?php endif ?>
            <?php if ($commentKey === $j['job_key']): ?>
              <form class="comment-form" method="post" action="<?= h($boardUrl) ?>#j-<?= h($j['job_key']) ?>">
                <input type="hidden" name="token" value="<?= h($formToken) ?>">
                <input type="hidden" name="action" value="comment">
                <input type="hidden" name="key" value="<?= h($j['job_key']) ?>">
                <label class="sr-only" for="c-<?= h($j['job_key']) ?>">Comment for the agent on <?= h($j['job_key']) ?></label>
                <textarea id="c-<?= h($j['job_key']) ?>" name="comment" rows="3" maxlength="<?= LIMITS['note'] ?>" required autofocus
                          placeholder="Comment for the agent working on this job. It reaches the agent when it next finishes a turn."><?= h($commentIn) ?></textarea>
                <div class="comment-actions">
                  <button type="submit">Send to agent</button>
                  <a href="<?= h($boardUrl) ?>#j-<?= h($j['job_key']) ?>">Cancel</a>
                </div>
              </form>
            <?php else: ?>
              <a class="add-comment" href="<?= h($commentUrl($j['job_key'])) ?>">+ Comment for the agent</a>
            <?php endif ?>
          </section>
        <?php endif ?>

        <?php if ($j['events'] && $isOpen): ?>
          <ol class="events">
          <?php foreach ($j['events'] as $e): ?>
            <li class="k-<?= h($e['kind']) ?>">
              <span class="kind"><?= h($e['kind']) ?></span>
              <span class="note"><?= h($e['note']) ?></span>
              <span class="ev-meta"><?= h($e['machine']) ?> · <?= when($e['created_at'], $now) ?></span>
            </li>
          <?php endforeach ?>
          </ol>
        <?php endif ?>

        <?php if ($collapsible): ?>
          <div class="card-foot">
            <a class="toggle" href="<?= h($toggleUrl($j['job_key'])) ?>" title="<?= $isOpen ? 'Show less' : 'Show more' ?>" aria-expanded="<?= $isOpen ? 'true' : 'false' ?>"><?= toggle_icon($isOpen) ?></a>
            <?php if ($j['unseen'] > 0 && !$isOpen): ?>
              <?= unseen_badge((int) $j['unseen'], $toggleUrl($j['job_key'])) ?>
            <?php endif ?>
            <span class="foot-times"><?= duration($j, $now) ?><span class="age"><?= clock_icon() ?><?= when($j['updated_at'], $now, true) ?></span></span>
            <?php if ($j['state'] === 'ready_for_review'): ?>
              <form class="done-form" method="post" action="<?= h($boardUrl) ?>">
                <input type="hidden" name="token" value="<?= h($formToken) ?>">
                <input type="hidden" name="action" value="done">
                <input type="hidden" name="key" value="<?= h($j['job_key']) ?>">
                <button type="submit" title="Accept the work and move <?= h($j['job_key']) ?> to done">✓ Mark done</button>
              </form>
            <?php endif ?>
          </div>
        <?php endif ?>
      </article>
    <?php endforeach ?>
    </div>
  </section>
  <?php endforeach ?>

  <?php if ($filter === 'closed' && $d['closed_total'] === 0): ?>
    <p class="none">Nothing here.</p>
  <?php endif ?>
  <?php if ($d['closed_total'] > 0 && ($filter === 'all' || $filter === 'closed')): ?>
  <?php $closedOpen = array_intersect($open, array_column($d['closed'], 'job_key')); ?>
  <details class="closed"<?= $filter === 'closed' || $q !== '' || $closedOpen ? ' open' : '' ?>>
    <summary>Done &amp; cancelled <span class="count"><?= (int) $d['closed_total'] ?></span><?= $d['closed_total'] > count($d['closed']) ? ' <span class="note">(latest ' . count($d['closed']) . ')</span>' : '' ?></summary>
    <table>
      <thead><tr><th>Key</th><th>Title</th><th>State</th><th>Machine</th><th>Checklist</th><th>Took</th><th>Updated</th></tr></thead>
      <tbody>
      <?php foreach ($d['closed'] as $j):
          $rowOpen = in_array($j['job_key'], $open, true);
      ?>
        <tr id="j-<?= h($j['job_key']) ?>" class="closed-row<?= $rowOpen ? ' is-open' : '' ?>">
          <td class="mono keys"><?= key_link($j) ?><?= jira_chips($j) ?></td>
          <td><a class="expand" href="<?= h($toggleUrl($j['job_key'])) ?>" aria-expanded="<?= $rowOpen ? 'true' : 'false' ?>"><span class="caret" aria-hidden="true"><?= $rowOpen ? '▾' : '▸' ?></span> <?= h($j['title']) ?></a></td>
          <td><span class="badge s-<?= h($j['state']) ?>"><?= h(state_label($j['state'])) ?></span></td>
          <td><?= h($j['machine']) ?></td>
          <td>
            <?php if ($j['items_total']): ?>
              <span class="progress mini" title="<?= h(implode("\n", array_map(fn ($c) => ($c['done'] ? '✓ ' : '○ ') . $c['title'], $j['items'] ?? []))) ?>">
                <progress max="<?= (int) $j['items_total'] ?>" value="<?= (int) $j['items_done'] ?>"
                          aria-label="Checklist: <?= (int) $j['items_done'] ?> of <?= (int) $j['items_total'] ?> done"></progress>
                <span><?= (int) $j['items_done'] ?>/<?= (int) $j['items_total'] ?></span>
              </span>
            <?php else: ?><span class="muted">no checklist</span><?php endif ?>
          </td>
          <td><?= duration($j, $now) ?></td>
          <td><?= when($j['updated_at'], $now) ?></td>
        </tr>
        <?php if ($rowOpen): ?>
        <tr class="closed-detail">
          <td colspan="7">
            <?php if ($j['summary']): ?><p class="summary full"><?= h($j['summary']) ?></p><?php endif ?>
            <?php if (!empty($j['items'])): ?>
              <ul class="checklist">
              <?php foreach ($j['items'] as $c): ?>
                <li class="<?= $c['done'] ? 'done' : 'todo' ?>"><span class="tick" aria-hidden="true"><?= $c['done'] ? '✓' : '○' ?></span><span class="sr-only"><?= $c['done'] ? 'done: ' : 'to do: ' ?></span><?= h($c['title']) ?></li>
              <?php endforeach ?>
              </ul>
            <?php endif ?>
            <?php if (!empty($j['events'])): ?>
              <ol class="events">
              <?php foreach ($j['events'] as $e): ?>
                <li class="k-<?= h($e['kind']) ?>">
                  <span class="kind"><?= h($e['kind']) ?></span>
                  <span class="note"><?= h($e['note']) ?></span>
                  <span class="ev-meta"><?= h($e['machine']) ?> · <?= when($e['created_at'], $now) ?></span>
                </li>
              <?php endforeach ?>
              </ol>
            <?php endif ?>
            <?php if (!$j['summary'] && empty($j['items']) && empty($j['events'])): ?><p class="none">No details recorded.</p><?php endif ?>
          </td>
        </tr>
        <?php endif ?>
      <?php endforeach ?>
      </tbody>
    </table>
  </details>
  <?php endif ?>
</main>
</body>
</html>
