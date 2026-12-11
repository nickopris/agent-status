<?php
declare(strict_types=1);

require __DIR__ . '/../private/lib.php';

/**
 * Routes (path after /api, e.g. /api/jobs/ABC-1 is rewritten to /api.php/jobs/ABC-1):
 *   GET  /jobs?state=open|all|<state>&mine=1
 *   GET  /jobs/{key}?events=N
 *   PUT  /jobs/{key}
 *   PUT  /jobs/{key}/items/{item_key}
 *   POST /jobs/{key}/events
 *   POST /heartbeat
 *   GET  /heartbeats
 *   GET  /inbox                    unacknowledged dashboard comments for this machine's jobs
 *   POST /comments/{id}/ack
 *   GET  /report/activity?since=   jobs and notes a daily report covers (default: since midnight)
 *   GET  /reports/latest           latest report, and whether the dashboard asked for a new one
 *   POST /reports                  store a report {body, since?}
 */
function route(string $method, array $seg, string $machine): never
{
    $allow = function (string ...$methods) use ($method): void {
        if (!in_array($method, $methods, true)) {
            send_json(405, ['error' => 'method not allowed'], ['Allow: ' . implode(', ', $methods)]);
        }
    };

    switch (true) {
        case $seg === ['jobs']:
            $allow('GET');
            send_json(200, list_jobs($_GET, $machine));

        case count($seg) === 2 && $seg[0] === 'jobs':
            $key = valid_key($seg[1], 'job key');
            $allow('GET', 'PUT');
            if ($method === 'GET') {
                send_json(200, get_job($key, $_GET));
            }
            [$status, $payload] = upsert_job($key, read_json_body(), $machine);
            send_json($status, $payload);

        case count($seg) === 4 && $seg[0] === 'jobs' && $seg[2] === 'items':
            $key     = valid_key($seg[1], 'job key');
            $itemKey = valid_key($seg[3], 'item key');
            $allow('PUT');
            [$status, $payload] = upsert_item($key, $itemKey, read_json_body());
            send_json($status, $payload);

        case count($seg) === 3 && $seg[0] === 'jobs' && $seg[2] === 'events':
            $key = valid_key($seg[1], 'job key');
            $allow('POST');
            send_json(201, append_event($key, read_json_body(), $machine));

        case $seg === ['heartbeat']:
            $allow('POST');
            send_json(200, heartbeat(read_json_body(), $machine));

        case $seg === ['heartbeats']:
            $allow('GET');
            send_json(200, list_heartbeats());

        case $seg === ['inbox']:
            $allow('GET');
            send_json(200, inbox($machine));

        case count($seg) === 3 && $seg[0] === 'comments' && $seg[2] === 'ack':
            $allow('POST');
            send_json(200, ack_comment($seg[1], $machine));

        case $seg === ['report', 'activity']:
            $allow('GET');
            send_json(200, report_activity($_GET));

        case $seg === ['reports', 'latest']:
            $allow('GET');
            send_json(200, report_status());

        case $seg === ['reports']:
            $allow('POST');
            send_json(201, save_report(read_json_body(), $machine));
    }
    send_json(404, ['error' => 'not found']);
}

try {
    enforce_https();
    $machine = authenticate();
    $path    = request_path($_SERVER);
    $seg     = array_values(array_filter(explode('/', $path), fn ($s) => $s !== ''));
    route((string) $_SERVER['REQUEST_METHOD'], $seg, $machine);
} catch (HttpError $e) {
    send_json($e->status, ['error' => $e->getMessage()]);
} catch (Throwable $e) {
    error_log('agent-status api: ' . $e);
    send_json(500, ['error' => 'internal error']);
}
