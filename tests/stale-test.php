<?php
// Unit test for job_is_stale(). Run: php tests/stale-test.php
declare(strict_types=1);
require __DIR__ . '/../private/lib.php';

$now = 1_800_000_000;
$t   = 900;
$cases = [ // name => [state, updated_at, machine heartbeat, want stale]
    'fresh heartbeat, old job'               => ['in_progress', $now - 5000, $now - 60,   false],
    'no heartbeat, job updated recently'     => ['in_progress', $now - 120,  null,        false],
    'old heartbeat, job updated recently'    => ['in_progress', $now - 120,  $now - 5000, false],
    'old heartbeat, old job'                 => ['in_progress', $now - 1000, $now - 2000, true],
    'no heartbeat, old job'                  => ['in_progress', $now - 1000, null,        true],
    'exactly at the threshold is not stale'  => ['in_progress', $now - $t,   null,        false],
    'blocked is never stale'                 => ['blocked',     $now - 9999, null,        false],
    'queued is never stale'                  => ['queued',      $now - 9999, null,        false],
    'ready_for_review is never stale'        => ['ready_for_review', $now - 9999, null,   false],
];

$fail = 0;
foreach ($cases as $name => [$state, $updated, $seen, $want]) {
    $got = job_is_stale($state, $updated, $seen, $now, $t);
    if ($got === $want) {
        echo "ok    $name\n";
    } else {
        $fail++;
        echo "FAIL  $name: want " . var_export($want, true) . ', got ' . var_export($got, true) . "\n";
    }
}
echo 'passed ' . (count($cases) - $fail) . ", failed $fail\n";
exit($fail ? 1 : 0);
