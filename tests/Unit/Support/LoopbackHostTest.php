<?php

use App\Support\LoopbackHost;

/**
 * config/mail.php as it reads with these environment variables, which are restored afterwards.
 *
 * @param  array<string, string>  $env
 */
function mailConfigWith(array $env): array
{
    $previous = array_intersect_key($_SERVER, $env);
    $_SERVER = array_merge($_SERVER, $env);
    try {
        return require config_path('mail.php');
    } finally {
        $_SERVER = array_merge(array_diff_key($_SERVER, $env), $previous);
    }
}

it('recognises this machine', fn (string $host) => expect(LoopbackHost::matches($host))->toBeTrue())
    ->with(['127.0.0.1', '127.0.1.1', '::1', '[::1]', 'localhost', 'LOCALHOST', ' 127.0.0.1 ']);

it('treats every other host as remote', fn (string $host) => expect(LoopbackHost::matches($host))->toBeFalse())
    ->with(['', 'mail.example.org', '127.example.org', 'localhost.example.org', '192.0.2.10', '2001:db8::1', '0.0.0.0']);

it('checks the mail server certificate only when it is not this machine', function (array $env, bool $verify) {
    $smtp = mailConfigWith($env)['mailers']['smtp'];

    expect($smtp)->toHaveKey('verify_peer')
        ->and($smtp['verify_peer'])->toBe($verify)
        ->and($smtp)->not->toHaveKey('auto_tls');
})->with([
    'the local Postfix' => [['MAIL_HOST' => '127.0.0.1'], false],
    'localhost' => [['MAIL_HOST' => 'localhost'], false],
    'a remote host' => [['MAIL_HOST' => 'mail.example.org'], true],
    // MAIL_URL's host is the one Laravel connects to, whatever MAIL_HOST says.
    'a remote URL' => [['MAIL_HOST' => '127.0.0.1', 'MAIL_URL' => 'smtp://mail.example.org:587'], true],
    'a local URL' => [['MAIL_HOST' => 'mail.example.org', 'MAIL_URL' => 'smtp://127.0.0.1:25'], false],
    'an empty URL' => [['MAIL_HOST' => '127.0.0.1', 'MAIL_URL' => ''], false],
]);
