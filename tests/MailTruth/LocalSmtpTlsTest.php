<?php

use App\Models\User;
use Illuminate\Support\Facades\Mail;
use Symfony\Component\Process\Process;
use Tests\Support\GuideFixture;

pest()->group('mailtruth');

/*
 * ispmail.sh sets smtpd_tls_security_level=encrypt, so Postfix refuses mail from any client that does not
 * use STARTTLS, this app included. Servers set up otherwise offer TLS without requiring it, or not at all.
 */

beforeEach(function () {
    GuideFixture::load('trixie');

    $this->actingAs(User::factory()->create(['is_server_admin' => true]));
});

/** Sets smtpd_tls_security_level and reloads Postfix. */
function setPostfixTlsLevel(string $level): void
{
    (new Process(['postconf', '-e', "smtpd_tls_security_level={$level}"]))->mustRun();
    (new Process(['postfix', 'reload']))->mustRun();
    usleep(500_000);
}

it('delivers app mail whatever TLS level Postfix is set to', function (string $level) {
    config(['mail.default' => 'smtp']);
    $local = apiLocal('tls');
    createApiMailbox($this, $local);

    try {
        setPostfixTlsLevel($level);
        Mail::raw('Sent by the app itself.', fn ($message) => $message->to("{$local}@example.org")->subject('TLS level'));
        $messages = waitForMaildirMessages($local, 30);
    } finally {
        setPostfixTlsLevel('encrypt');
    }

    expect($messages)->toHaveCount(1)
        ->and($messages[0])->toContain('Sent by the app itself.')
        // Postfix's Received header says ESMTPS when the client used TLS: the app did exactly when it was offered.
        ->and($messages[0])->toMatch($level === 'none' ? '/\(Postfix\) with ESMTP id/' : '/\(Postfix\) with ESMTPS id/');
})->with(['encrypt', 'may', 'none']);
