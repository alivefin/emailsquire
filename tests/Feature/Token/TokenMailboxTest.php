<?php

use App\MailServer\GuideSchema;
use App\Models\AuditEntry;
use App\Models\User;
use Illuminate\Support\Facades\DB;
use Tests\Support\AuthorizationMatrix as Matrix;
use Tests\Support\TokenRoutes;

beforeEach(function () {
    $admin = Matrix::seed()['admin'];
    config(['emailsquire.api_tokens' => 'everyone']);
    $this->plain = TokenRoutes::token($admin, ['mailboxes']);
    $this->users = fn () => DB::table(GuideSchema::table('virtual_users'));
});

test('a token creates a mailbox nobody can sign in to yet, and no answer shows a password', function () {
    $answer = withToken($this->plain, 'POST', 'domains/a.org/mailboxes', ['local' => 'Anna', 'display_name' => 'Anna A', 'quota_bytes' => 2147483648])
        ->assertCreated()->assertJsonPath('address', 'anna@a.org')->assertJsonPath('display_name', 'Anna A')
        ->assertJsonPath('quota_bytes', 2147483648)->assertJsonPath('status', 'active')->assertJsonPath('password_set', false);

    // The fields of a mailbox as reading it answers them, and the one more.
    $read = withToken($this->plain, 'GET', 'domains/a.org/mailboxes/anna')->assertOk()->json();
    expect($answer->json())->toBe([...$read, 'password_set' => false]);

    $hash = ($this->users)()->where('email', 'anna@a.org')->value('password');
    expect($hash)->toMatch('/^\{BLF-CRYPT\}\$2y\$12\$.{53}$/')
        ->and($answer->getContent())->not->toContain($hash)->not->toContain('BLF-CRYPT');
    $audit = AuditEntry::query()->where('action', 'mailbox.create')->sole();
    expect($audit->changes)->toEqual(['quota_bytes' => 2147483648, 'display_name' => 'Anna A'])
        ->and($audit->api_token_name)->toBe('Laptop');
});

test('a token may not send a password for a new mailbox, not even an empty one', function (?string $password) {
    $answer = withToken($this->plain, 'POST', 'domains/a.org/mailboxes', ['local' => 'anna', 'password' => $password, 'quota_bytes' => 2147483648])
        ->assertUnprocessable()->assertJsonPath('code', 'validation_failed')->assertJsonStructure(['errors' => ['password']]);

    expect(array_keys($answer->json('errors')))->toBe(['password'])
        ->and($answer->getContent())->not->toContain('correct-horse-9')
        ->and(($this->users)()->where('email', 'anna@a.org')->exists())->toBeFalse()
        ->and(AuditEntry::query()->where('action', 'mailbox.create')->exists())->toBeFalse();
})->with(['long enough' => 'correct-horse-9', 'one letter' => 'x', 'empty' => '', 'null' => null]);

test('the refusal of a password says in both languages that the field must be left out', function (string $locale, string $message) {
    User::query()->where('email', 'admin@console.test')->sole()->forceFill(['locale' => $locale])->save();

    withToken($this->plain, 'POST', 'domains/a.org/mailboxes', ['local' => 'anna', 'password' => null, 'quota_bytes' => 2147483648])
        ->assertUnprocessable()->assertJsonPath('errors', ['password' => [$message]]);
})->with([
    ['en', 'The password field must be missing.'],
    ['fi', 'Kenttä salasana ei saa olla mukana.'],
]);

test('the console’s other rules for a new mailbox hold for a token', function (array $body, string $code, string $field) {
    withToken($this->plain, 'POST', 'domains/a.org/mailboxes', $body + ['quota_bytes' => 2147483648])
        ->assertUnprocessable()->assertJsonPath('code', $code)->assertJsonStructure(['errors' => [$field]]);
})->with([
    'a mailbox' => [['local' => 'john'], 'exists_mailbox', 'local'],
    'forwarding' => [['local' => 'jack'], 'exists_forwarding', 'local'],
    'blocked' => [['local' => 'spam'], 'blocked', 'local'],
    'too little storage' => [['local' => 'anna', 'quota_bytes' => 1], 'validation_failed', 'quota_bytes'],
]);

test('a change to a mailbox leaves its password alone', function () {
    withToken($this->plain, 'PATCH', 'domains/a.org/mailboxes/john', ['display_name' => 'John', 'password' => 'correct-horse-9'])->assertOk();

    expect(($this->users)()->where('email', 'john@a.org')->value('password'))->toBe('{BLF-CRYPT}x');
});

test('a mailbox of another domain is a 404', function (string $method, string $under) {
    ($this->users)()->insert(['domain_id' => Matrix::B_ID, 'email' => 'only@b.org', 'password' => '{BLF-CRYPT}x', 'quota' => 0]);

    withToken($this->plain, $method, "domains/a.org/mailboxes/only{$under}")->assertNotFound()->assertJsonPath('code', 'not_found');
})->with([['GET', ''], ['GET', '/usage'], ['PATCH', ''], ['POST', '/disable'], ['POST', '/enable']]);
