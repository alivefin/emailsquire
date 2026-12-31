<?php

// The API that tests/client/run.sh sends its requests to: `php -S` with this file as the router.
// Every request becomes one line of JSON in $STUB_DIR/requests. The answer is $STUB_DIR/answer.json,
// {status, headers, body, size}, where size is a number of bytes to add to the body and a header may have percent-encoded bytes, or by default 200
// with {"ok": true}, and for /self what the API answers. `valid` says whether the body of the request is JSON.

$dir = (string) getenv('STUB_DIR');
$headers = array_change_key_case(getallheaders());
$path = (string) parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);
$body = (string) file_get_contents('php://input');

file_put_contents($dir.'/requests', json_encode([
    'method' => $_SERVER['REQUEST_METHOD'],
    'path' => $path,
    'query' => $_GET,
    'token' => $headers['x-emailsquire-token'] ?? null,
    'type' => $headers['content-type'] ?? null,
    'extra' => $headers['x-extra'] ?? null,
    'body' => $body,
    'valid' => json_validate($body),
], JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_INVALID_UTF8_SUBSTITUTE | JSON_THROW_ON_ERROR)."\n", FILE_APPEND);

$answer = is_file($dir.'/answer.json')
    ? json_decode((string) file_get_contents($dir.'/answer.json'), true, flags: JSON_THROW_ON_ERROR)
    : [];

http_response_code($answer['status'] ?? 200);
header('Content-Type: application/json');
foreach ($answer['headers'] ?? [] as $name => $value) {
    header("$name: ".rawurldecode($value));
}
echo $answer['body'] ?? (str_ends_with($path, '/self')
    ? '{"name":"Laptop","abilities":["read"],"domains":"all","expires_at":"2027-03-24T10:00:00+00:00","user":{"name":"Anna","email":"anna@example.org"}}'
    : '{"ok": true}');
echo str_repeat('x', $answer['size'] ?? 0);
