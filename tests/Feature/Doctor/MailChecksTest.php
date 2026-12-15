<?php

use App\Doctor\CheckResult;
use App\Doctor\Checks\MailHost;
use App\Doctor\Checks\MailQueueWorker;
use App\Doctor\Checks\MailSmtp;
use App\Doctor\Checks\MailWebmailUrl;
use App\Doctor\Doctor;
use App\Doctor\SmtpProbe;
use App\Doctor\Status;
use Illuminate\Support\Facades\DB;

beforeEach(fn () => isolateDoctorFromHost());

function queueJob(int $minutesOld): void
{
    $at = now()->subMinutes($minutesOld)->getTimestamp();
    DB::table('jobs')->insert(['queue' => 'default', 'payload' => '{}', 'attempts' => 0, 'reserved_at' => null, 'available_at' => $at, 'created_at' => $at]);
}

/**
 * Runs the smtp check against a throwaway server in a child process. The server sends the first reply as its
 * greeting and one more for each line it reads, then holds the connection open for $hold seconds and exits.
 *
 * @param  list<string>  $replies
 * @return array{0: CheckResult, 1: string} the result, and the lines the server received
 */
function smtpCheckAgainst(array $replies, int $hold = 0): array
{
    $log = (string) tempnam(sys_get_temp_dir(), 'smtp');
    $script = <<<'PHP'
        [, $log, $replies, $hold] = $argv;
        $server = stream_socket_server("tcp://127.0.0.1:0");
        echo substr(strrchr(stream_socket_get_name($server, false), ":"), 1), "\n";
        $client = stream_socket_accept($server, 10);
        foreach (json_decode($replies) as $i => $reply) {
            if ($i > 0) {
                file_put_contents($log, (string) fgets($client), FILE_APPEND);
            }
            fwrite($client, $reply."\r\n");
        }
        sleep((int) $hold);
        PHP;
    $process = proc_open([PHP_BINARY, '-r', $script, '--', $log, json_encode($replies), (string) $hold], [1 => ['pipe', 'w']], $pipes);
    try {
        probeAt((int) trim((string) fgets($pipes[1])));

        return [app(MailSmtp::class)->run(), (string) file_get_contents($log)];
    } finally {
        proc_terminate($process);
        proc_close($process);
        unlink($log);
    }
}

function probeAt(int $port): void
{
    config()->set(['mail.mailers.smtp.host' => '127.0.0.1', 'mail.mailers.smtp.port' => $port]);
    app()->instance(SmtpProbe::class, new SmtpProbe);
}

it('is Ok with an empty queue and warns about a job waiting 11 minutes', function () {
    expect(app(MailQueueWorker::class)->run()->status)->toBe(Status::Ok);

    queueJob(5);
    expect(app(MailQueueWorker::class)->run()->status)->toBe(Status::Ok);

    queueJob(11);
    $result = app(MailQueueWorker::class)->run();
    expect($result->status)->toBe(Status::Warn)
        ->and($result->detail)->toContain('emailsquire-queue.service');
});

it('does not warn about a delayed job that is not due yet', function () {
    DB::table('jobs')->insert(['queue' => 'default', 'payload' => '{}', 'attempts' => 0, 'reserved_at' => null,
        'available_at' => now()->addHour()->getTimestamp(), 'created_at' => now()->subHour()->getTimestamp()]);

    expect(app(MailQueueWorker::class)->run()->status)->toBe(Status::Ok);
});

it('is a database-side check and the smtp check is a server check', function () {
    expect(app(MailQueueWorker::class)->isServerCheck())->toBeFalse()
        ->and(app(MailSmtp::class)->isServerCheck())->toBeTrue()
        ->and(app(MailQueueWorker::class)->id())->toBe('mail.queue_worker')
        ->and(app(MailSmtp::class)->id())->toBe('mail.smtp')
        ->and(Doctor::CHECKS)->toContain(MailQueueWorker::class, MailSmtp::class);
});

it('fails when nothing listens on the smtp port', function () {
    $server = stream_socket_server('tcp://127.0.0.1:0');
    $port = (int) substr((string) strrchr((string) stream_socket_get_name($server, false), ':'), 1);
    fclose($server);

    probeAt($port);

    expect(app(MailSmtp::class)->run()->status)->toBe(Status::Fail);
});

it('is Ok when the server accepts the sender, and sends no message', function () {
    config()->set('emailsquire.mail_from', 'emailsquire@mail.example.org');

    [$result, $commands] = smtpCheckAgainst(['220 test ESMTP', '250 test', '250 2.1.0 Ok', '250 2.0.0 Ok', '221 Bye']);

    expect($result->status)->toBe(Status::Ok)
        ->and($result->detail)->toContain('emailsquire@mail.example.org')
        ->and($commands)->toContain('MAIL FROM:<emailsquire@mail.example.org>')
        ->and($commands)->toContain('RSET')
        ->and($commands)->not->toContain('RCPT')
        ->and($commands)->not->toContain('DATA');
});

it('offers a non-ASCII sender domain as punycode, as the app sends it', function () {
    config()->set('emailsquire.mail_from', 'emailsquire@ylläpito.example');

    [$result, $commands] = smtpCheckAgainst(['220 test ESMTP', '250 test', '250 2.1.0 Ok', '250 2.0.0 Ok', '221 Bye']);

    expect($result->status)->toBe(Status::Ok)
        ->and($commands)->toContain('MAIL FROM:<emailsquire@xn--yllpito-7wa.example>');
});

it('fails with the server\'s answer when it refuses the sender', function () {
    [$result] = smtpCheckAgainst(['220 test ESMTP', '250 test', '530 5.7.0 Must issue a STARTTLS command first', '221 Bye']);

    expect($result->status)->toBe(Status::Fail)
        ->and($result->detail)->toContain('530 5.7.0 Must issue a STARTTLS command first');
});

it('fails when the greeting is not 220', function () {
    [$result] = smtpCheckAgainst(['554 go away']);

    expect($result->status)->toBe(Status::Fail)->and($result->detail)->toContain('554 go away');
});

it('fails when STARTTLS is offered but does not work', function () {
    [$result] = smtpCheckAgainst(['220 test ESMTP', "250-test\r\n250 STARTTLS", '220 Ready to start TLS']);

    expect($result->status)->toBe(Status::Fail)->and($result->detail)->toContain('STARTTLS');
});

it('gives up on a server that goes silent', function () {
    $start = microtime(true);
    [$result] = smtpCheckAgainst(['220 test ESMTP'], 20);

    expect($result->status)->toBe(Status::Fail)
        ->and($result->detail)->toContain('timed out')
        ->and(microtime(true) - $start)->toBeLessThan(10.0);
});

it('fails when the app cannot send from the sender address', function (string $sender) {
    config()->set('emailsquire.mail_from', $sender);

    $result = app(MailSmtp::class)->run();
    expect($result->status)->toBe(Status::Fail)->and($result->detail)->toContain('EMAILSQUIRE_MAIL_FROM');
})->with([
    'empty' => '',
    'no domain' => 'emailsquire@',
    // Symfony refuses to send from a non-ASCII local part; a non-ASCII domain is sent as punycode.
    'a non-ASCII local part' => 'ylläpito@example.org',
]);

it('rejects a MAIL_URL the app could not send through', function () {
    config()->set('mail.mailers.smtp.url', 'smtps://127.0.0.1:25');
    app()->instance(SmtpProbe::class, new SmtpProbe);

    // Doctor reports an exception as a failed check.
    expect(fn () => app(MailSmtp::class)->run())->toThrow(InvalidArgumentException::class, 'Unsupported mail transport [smtps]');
});

it('checks the server MAIL_URL names, which is the one the app sends through', function () {
    config()->set('mail.mailers.smtp.url', 'smtp://127.0.0.1:1');
    app()->instance(SmtpProbe::class, new SmtpProbe);

    $result = app(MailSmtp::class)->run();
    expect($result->status)->toBe(Status::Fail)->and($result->detail)->toContain('127.0.0.1:1 ');
});

it('warns when the mail host for the welcome email has no dot', function (string $host) {
    config()->set('emailsquire.mail_host', $host);

    $result = app(MailHost::class)->run();
    expect($result->status)->toBe(Status::Warn)
        ->and($result->detail)->toContain('EMAILSQUIRE_MAIL_HOST');
})->with(['localhost', 'mailserver', '', '.', 'mail.', '192.0.2.10', '2001:db8::1', '[192.0.2.10]', '[2001:db8::1]']);

it('is Ok with a mail host that has a dot, and is a configuration check', function () {
    config()->set('emailsquire.mail_host', 'mail.example.org');

    $result = app(MailHost::class)->run();
    expect($result->status)->toBe(Status::Ok)
        ->and($result->detail)->toContain('mail.example.org')
        ->and(app(MailHost::class)->id())->toBe('mail.host')
        ->and(app(MailHost::class)->isServerCheck())->toBeFalse()
        ->and(Doctor::CHECKS)->toContain(MailHost::class);
});

it('warns when webmail_url is set but is not an http or https URL', function (string $url) {
    config()->set('emailsquire.webmail_url', $url);

    $result = app(MailWebmailUrl::class)->run();
    expect($result->status)->toBe(Status::Warn)
        ->and($result->detail)->toContain('EMAILSQUIRE_WEBMAIL_URL');
})->with(['javascript:alert(1)', 'webmail.example.org', 'ftp://webmail.example.org/', 'https://']);

it('is Ok with an https webmail_url or none', function (string $url) {
    config()->set('emailsquire.webmail_url', $url);

    expect(app(MailWebmailUrl::class)->run()->status)->toBe(Status::Ok)
        ->and(app(MailWebmailUrl::class)->id())->toBe('mail.webmail_url')
        ->and(app(MailWebmailUrl::class)->isServerCheck())->toBeFalse()
        ->and(Doctor::CHECKS)->toContain(MailWebmailUrl::class);
})->with(['', 'https://webmail.example.org/', 'http://webmail.example.org']);
