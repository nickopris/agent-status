<?php
declare(strict_types=1);

require __DIR__ . '/../../private/lib.php';

// Admin page: generate and revoke machine tokens. Same basic auth and POST guard as the board.
// A new token is shown once, on the response to the POST that made it; only its hash is stored.
dashboard_headers();

$user    = (string) ($_SERVER['REMOTE_USER'] ?? '');
$created = null;   // ['machine' => ..., 'token' => ...] right after generating
$error   = null;
$nameIn  = '';

try {
    enforce_https();
    if ((config()['dashboard_require_remote_user'] ?? true) && $user === '') {
        throw new HttpError(403, 'Dashboard requires web-server basic auth');
    }
    $method = $_SERVER['REQUEST_METHOD'] ?? 'GET';
    if ($method === 'POST') {
        dashboard_check_post($user);
        $action = is_string($_POST['action'] ?? null) ? $_POST['action'] : '';
        try {
            if ($action === 'create') {
                $nameIn  = is_string($_POST['machine'] ?? null) ? $_POST['machine'] : '';
                $created = create_api_token($nameIn, $user !== '' ? $user : 'unknown');
            } elseif ($action === 'revoke') {
                revoke_api_token($_POST['id'] ?? null);
                header('Location: admin.php', true, 303);
                exit;
            } else {
                throw new HttpError(422, 'unknown action');
            }
        } catch (HttpError $e) {
            if (!in_array($e->status, [404, 422], true)) {
                throw $e;
            }
            $error = $e->getMessage();
            http_response_code($e->status);
        }
    } elseif (!in_array($method, ['GET', 'HEAD'], true)) {
        header('Allow: GET, HEAD, POST');
        throw new HttpError(405, 'Method not allowed');
    }
    $tokens = list_api_tokens();
    $seen   = machine_last_seen();
} catch (HttpError $e) {
    http_response_code($e->status);
    header('Content-Type: text/plain; charset=utf-8');
    echo $e->getMessage(), "\n";
    exit;
} catch (Throwable $e) {
    error_log('agent-status admin: ' . $e);
    http_response_code(500);
    header('Content-Type: text/plain; charset=utf-8');
    echo "Internal error\n";
    exit;
}

$tz = (string) (config()['display_timezone'] ?? 'UTC');
date_default_timezone_set(in_array($tz, DateTimeZone::listIdentifiers(), true) ? $tz : 'UTC');

function h(?string $s): string
{
    return htmlspecialchars((string) $s, ENT_QUOTES | ENT_SUBSTITUTE | ENT_HTML5, 'UTF-8');
}

function at(?int $ts): string
{
    return $ts === null ? '—' : h(date('Y-m-d H:i', $ts));
}

// The API URL machines should use: this site, with /dashboard/... replaced by /api.
$path   = (string) parse_url((string) ($_SERVER['REQUEST_URI'] ?? '/'), PHP_URL_PATH);
$apiUrl = (is_https() ? 'https' : 'http') . '://' . ($_SERVER['HTTP_HOST'] ?? 'localhost')
        . preg_replace('#/dashboard/.*$#', '/api', $path);
$formToken = dashboard_form_token($user !== '' ? $user : 'unknown');
?>
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<title>Machines &amp; tokens · Agent Status</title>
<link rel="icon" type="image/svg+xml" href="favicon.svg?v=1">
<link rel="stylesheet" href="style.css?v=14">
<script src="copy.js?v=1" defer></script>
</head>
<body>
<header class="top">
  <h1><a href="./">Agent Status</a></h1>
  <span class="crumb">Machines &amp; tokens</span>
  <a class="new-job-btn active" href="./">← Board</a>
</header>

<main class="admin">
  <?php if ($created !== null): ?>
  <section class="new-token" aria-labelledby="new-token-h">
    <h2 id="new-token-h">Token for <?= h($created['machine']) ?></h2>
    <p class="warn">Copy it now. It is shown only once; the server keeps only a hash.</p>
    <p class="token-value"><?= '<span class="copy mono" data-copy="' . h($created['token']) . '" role="button" tabindex="0" title="Click to copy the token">' . h($created['token']) . '</span>' ?></p>
    <p>On <strong><?= h($created['machine']) ?></strong>, install the client and run:</p>
    <pre class="mono">~/agent-status-client/install.sh --configure</pre>
    <p>When it asks, give the API URL <span class="copy mono" data-copy="<?= h($apiUrl) ?>" role="button" tabindex="0" title="Click to copy"><?= h($apiUrl) ?></span>
      and paste the token. The machine shows on the board after its first Claude Code session.</p>
    <p><a href="admin.php">Done, I have copied it</a></p>
  </section>
  <?php endif ?>

  <section class="new-job" aria-labelledby="gen-h">
    <h2 id="gen-h">Generate a token</h2>
    <?php if ($error !== null): ?><p class="form-error" role="alert"><?= h($error) ?></p><?php endif ?>
    <form method="post" action="admin.php">
      <input type="hidden" name="token" value="<?= h($formToken) ?>">
      <input type="hidden" name="action" value="create">
      <label>Machine name
        <input type="text" name="machine" required maxlength="50" pattern="[a-z0-9][a-z0-9-]{0,49}"
               placeholder="e.g. laptop, cloud, build-box" value="<?= h($nameIn) ?>">
      </label>
      <p class="hint">Lowercase letters, digits and dashes. Using an existing name adds a second token for that machine (to rotate: generate, reinstall, then revoke the old one).</p>
      <div class="form-actions"><button type="submit">Generate token</button></div>
    </form>
  </section>

  <section aria-labelledby="list-h">
    <h2 id="list-h">Tokens <span class="count"><?= count(array_filter($tokens, fn ($t) => $t['revoked_at'] === null)) ?> active</span></h2>
    <?php if (!$tokens): ?>
      <p class="none">No tokens yet.</p>
    <?php else: ?>
    <table class="tokens">
      <thead><tr><th>Machine</th><th>Token</th><th>Source</th><th>Created</th><th>Last used</th><th>Last heartbeat</th><th></th></tr></thead>
      <tbody>
      <?php foreach ($tokens as $t):
          $revoked = $t['revoked_at'] !== null;
          $hb = $seen[$t['machine']] ?? null;
      ?>
        <tr class="<?= $revoked ? 'old' : '' ?>">
          <td><strong><?= h($t['machine']) ?></strong></td>
          <td class="mono">…<?= h($t['hint']) ?></td>
          <td><?= $t['source'] === 'config' ? 'config.php' : 'admin' . ($t['created_by'] ? ' (' . h($t['created_by']) . ')' : '') ?></td>
          <td><?= at($t['created_at'] !== null ? (int) $t['created_at'] : null) ?></td>
          <td><?= $t['source'] === 'config' ? '<span class="muted">not tracked</span>' : at($t['last_used_at'] !== null ? (int) $t['last_used_at'] : null) ?></td>
          <td><?= $hb !== null ? at((int) $hb) : '<span class="muted">never</span>' ?></td>
          <td>
            <?php if ($revoked): ?>
              <span class="badge">revoked <?= at((int) $t['revoked_at']) ?></span>
            <?php elseif ($t['source'] === 'config'): ?>
              <span class="muted" title="Remove it from private/config.php to revoke">edit config.php</span>
            <?php else: ?>
              <form class="done-form revoke-form" method="post" action="admin.php">
                <input type="hidden" name="token" value="<?= h($formToken) ?>">
                <input type="hidden" name="action" value="revoke">
                <input type="hidden" name="id" value="<?= (int) $t['id'] ?>">
                <button type="submit" title="Revoke this token: the machine using it gets 401 from now on">Revoke</button>
              </form>
            <?php endif ?>
          </td>
        </tr>
      <?php endforeach ?>
      </tbody>
    </table>
    <?php endif ?>
    <p class="hint">Machine heartbeats are kept for <?= (int) (config()['heartbeat_retention_days'] ?? 7) ?> days.</p>
  </section>
</main>
</body>
</html>
