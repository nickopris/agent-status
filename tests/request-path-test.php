<?php
// Unit test for request_path() (PATH_INFO vs REQUEST_URI fallback). Run: php tests/request-path-test.php
declare(strict_types=1);
require __DIR__ . '/../private/lib.php';

$cases = [
    'PATH_INFO wins'                 => [['PATH_INFO' => '/jobs/A-1', 'REQUEST_URI' => '/x'], '/jobs/A-1'],
    'rewritten /api path'            => [['REQUEST_URI' => '/api/jobs/A-1'], '/jobs/A-1'],
    'direct api.php path'            => [['REQUEST_URI' => '/api.php/jobs/A-1/items/s-1'], '/jobs/A-1/items/s-1'],
    'query string ignored'           => [['REQUEST_URI' => '/api/jobs?state=open&mine=1'], '/jobs'],
    'subfolder install'              => [['REQUEST_URI' => '/status/api/heartbeats'], '/heartbeats'],
    'job key named api'              => [['REQUEST_URI' => '/api/jobs/api'], '/jobs/api'],
    'folder starting with api'       => [['REQUEST_URI' => '/apiary/api/jobs'], '/jobs'],
    'bare /api'                      => [['REQUEST_URI' => '/api'], '/'],
    'encoded segment decoded'        => [['REQUEST_URI' => '/api/jobs/bad%20key'], '/jobs/bad key'],
    'unrelated path'                 => [['REQUEST_URI' => '/other'], '/'],
];

$fail = 0;
foreach ($cases as $name => [$server, $want]) {
    $got = request_path($server);
    if ($got === $want) {
        echo "ok    $name\n";
    } else {
        $fail++;
        echo "FAIL  $name: want $want, got $got\n";
    }
}
echo 'passed ' . (count($cases) - $fail) . ", failed $fail\n";
exit($fail ? 1 : 0);
