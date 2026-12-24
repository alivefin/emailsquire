<?php

// The API that tests/client/run.sh sends its requests to: `php -S` with this file as the router.
// Every request becomes one line of JSON in $STUB_DIR/requests. The answer is $STUB_DIR/answer.json,
// {status, headers, body}, or by default 200 with {"ok": true}.

$dir = (string) getenv('STUB_DIR');
$headers = array_change_key_case(getallheaders());

file_put_contents($dir.'/requests', json_encode([
    'method' => $_SERVER['REQUEST_METHOD'],
    'path' => parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH),
    'query' => $_GET,
    'token' => $headers['x-emailsquire-token'] ?? null,
    'type' => $headers['content-type'] ?? null,
    'extra' => $headers['x-extra'] ?? null,
    'body' => file_get_contents('php://input'),
], JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_THROW_ON_ERROR)."\n", FILE_APPEND);

$answer = is_file($dir.'/answer.json')
    ? json_decode((string) file_get_contents($dir.'/answer.json'), true, flags: JSON_THROW_ON_ERROR)
    : [];

http_response_code($answer['status'] ?? 200);
header('Content-Type: application/json');
foreach ($answer['headers'] ?? [] as $name => $value) {
    header("$name: $value");
}
echo $answer['body'] ?? '{"ok": true}';
