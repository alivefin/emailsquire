<?php

use App\Mail\Notify;
use App\Mail\SecurityNotice;
use App\Models\User;
use Carbon\CarbonImmutable;
use Illuminate\Contracts\Queue\ShouldQueue;
use Illuminate\Support\Facades\Mail;

it('queues one security notice to the user in their locale', function (string $locale, string $subject) {
    Mail::fake();
    $user = User::factory()->create(['locale' => $locale]);

    Notify::security($user, 'password_changed');

    Mail::assertQueued(SecurityNotice::class, 1);
    Mail::assertQueued(SecurityNotice::class, function (SecurityNotice $mail) use ($user, $locale) {
        return $mail->hasTo($user->email)
            && $mail->locale === $locale
            && $mail->kind === 'password_changed'
            && $mail->envelope()->subject !== '';
    });
})->with([
    ['fi', 'Salasanasi vaihdettiin'],
    ['en', 'Your password was changed'],
]);

it('is queued, not sent in the request', function () {
    expect(new SecurityNotice(User::factory()->make(), 'password_reset', '203.0.113.9'))
        ->toBeInstanceOf(ShouldQueue::class);
});

it('has a subject and body for every kind in both languages', function (string $kind, string $locale) {
    $user = User::factory()->create(['locale' => $locale]);
    $mail = (new SecurityNotice($user, $kind, '203.0.113.9'))->locale($locale);

    $html = $mail->render();

    expect($mail->envelope()->subject)->not->toContain('mail.')
        ->and($html)->not->toContain('mail.security')
        ->and($html)->toContain('203.0.113.9');
})->with(SecurityNotice::KINDS)
    ->with(['en', 'fi']);

it('renders without images or foreign URLs and has a text part', function () {
    $user = User::factory()->create(['locale' => 'fi']);
    $mail = (new SecurityNotice($user, 'two_factor_disabled', '203.0.113.9'))->locale('fi');

    $html = $mail->render();

    expect($html)->not->toContain('<img')
        ->and($html)->toContain('Jos et tehnyt tätä itse');

    preg_match_all('#https?://[^\s"\'<>)]+#', $html, $matches);
    foreach ($matches[0] as $url) {
        expect($url)->toStartWith(config('app.url'));
    }

    $mail->assertSeeInText('203.0.113.9')->assertDontSeeInText('<');
});

it('shows the time in the recipient locale and the app time zone', function () {
    config()->set('app.timezone', 'Europe/Helsinki');
    $user = User::factory()->create(['locale' => 'fi']);
    $at = CarbonImmutable::parse('2026-10-10 12:30:00', 'UTC');

    $html = (new SecurityNotice($user, 'password_changed', null, $at))->locale('fi')->render();

    expect($html)->toContain('10. lokakuuta 2026')->toContain('15.30 (EEST)');
});

it('uses the configured sender and the local Postfix defaults', function () {
    expect(config('mail.from.address'))->toBe(config('emailsquire.mail_from'))
        ->and(config('emailsquire.mail_from'))->toStartWith('emailsquire@')
        ->and(config('mail.mailers.smtp.host'))->toBe('127.0.0.1')
        ->and(config('mail.mailers.smtp.port'))->toBe(25)
        ->and(config('mail.mailers.smtp.verify_peer'))->toBeFalse();
});

it('delivers the notice in Finnish to a Finnish user and in English to an English one', function (string $locale, string $subject, string $body, string $notYou) {
    $user = User::factory()->create(['locale' => $locale]);
    // The queue is sync and the mailer is array in tests, so this renders and "sends" for real.
    Notify::security($user, 'password_changed');

    $sent = app('mailer')->getSymfonyTransport()->messages();
    expect($sent)->toHaveCount(1);
    $message = $sent->first()->getOriginalMessage();

    expect($message->getSubject())->toBe($subject)
        ->and($message->getHtmlBody())->toContain($body)->toContain($notYou)
        ->and($message->getTextBody())->toContain($body)->toContain($notYou);
})->with([
    ['fi', 'Salasanasi vaihdettiin', 'EmailSquire-tilisi salasana vaihdettiin.', 'Jos et tehnyt tätä itse'],
    ['en', 'Your password was changed', 'The password for your EmailSquire account was changed.', 'If this wasn’t you'],
]);

it('drops the queued notice when the user is deleted before the worker runs', function () {
    expect((new SecurityNotice(User::factory()->make(), 'password_changed', null))->deleteWhenMissingModels)->toBeTrue();
});

it('renders a notice queued before `detail` existed', function () {
    $user = User::factory()->create();
    // What unserialize() builds from an older payload: no constructor, and no `detail` in the data.
    $old = (new ReflectionClass(SecurityNotice::class))->newInstanceWithoutConstructor();
    $old->user = $user;
    $old->kind = 'password_changed';
    $old->ip = '203.0.113.9';
    $old->at = CarbonImmutable::now();

    expect($old->locale('en')->render())->toContain('203.0.113.9')->and($old->detail)->toBeNull();
});
