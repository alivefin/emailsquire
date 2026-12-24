<?php

use App\Auth\AdminSetup;
use App\Auth\ApiTokens;
use App\Auth\Invitations;
use App\Mail\InvitationMail;
use App\Mail\SecurityNotice;
use App\Models\ApiToken;
use App\Models\AuditEntry;
use App\Models\User;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Mail;
use Illuminate\Support\Facades\Password;
use Tests\Support\FakeAuthenticator;
use Tests\Support\GuideFixture;

// Whatever ends all of a user's console sessions, and a two-factor reset, also revokes their API tokens
// for good. Tokens are open to everyone here, so that only a revocation can stop Vic's.

const ATR_PASSWORD = 'a brand new passphrase 7';

beforeEach(function () {
    config(['emailsquire.api_tokens' => 'everyone', 'emailsquire.require_two_factor' => 'off']);
    Mail::fake();
    GuideFixture::load('trixie');
    $this->admin = User::factory()->create(['email' => 'ada@console.test', 'is_server_admin' => true, 'password_set_at' => now()]);
    $this->user = User::factory()->create([
        'email' => 'vic@console.test', 'password' => 'the old passphrase 1', 'is_server_admin' => false, 'password_set_at' => now(),
    ]);
    [$this->token, $this->plain] = app(ApiTokens::class)->create($this->user, 'Laptop', [], null, 30);
});

function atrPasswords(): array
{
    return ['password' => ATR_PASSWORD, 'password_confirmation' => ATR_PASSWORD];
}

/** Does $event to Vic through the real endpoint or command; answers the response, or the exit code. */
function atrDo(string $event): mixed
{
    $test = test();
    $user = $test->user;
    $patch = function (array $body) use ($test, $user) {
        $test->actingAs($test->admin);
        confirmStepUp();

        return $test->patchJson("/api/v1/users/{$user->id}", $body);
    };

    return match ($event) {
        'password change' => $test->actingAs($user)->putJson('/api/v1/me/password', ['current_password' => 'the old passphrase 1', ...atrPasswords()]),
        'password reset by link' => $test->postJson('/api/v1/auth/reset-password', [
            'email' => $user->email, 'token' => Password::broker('users')->createToken($user), ...atrPasswords(),
        ]),
        'setup link' => $test->postJson('/api/v1/auth/setup', [
            'email' => $user->email, 'token' => app(AdminSetup::class)->issue($user), ...atrPasswords(),
        ]),
        'sign out everywhere' => $test->actingAs($user)->postJson('/api/v1/auth/logout-all'),
        'role change' => $patch(['is_server_admin' => true]),
        'deactivation' => $patch(['status' => 'deactivated']),
        'promotion through an invitation' => (function () use ($test, $user) {
            app(Invitations::class)->create($user->email, 'server_admin', null, null, 'en', null, $test->admin);
            $url = Mail::queued(InvitationMail::class)->last()->url;

            return $test->actingAs($user)->postJson('/api/v1/auth/invitations/accept', ['token' => substr($url, strpos($url, '#') + 1)]);
        })(),
        'two-factor reset by an admin' => (function () use ($test, $user) {
            tfaEnrol($user);
            $test->actingAs($test->admin);
            confirmStepUp();

            return $test->postJson("/api/v1/users/{$user->id}/two-factor/reset");
        })(),
        'two-factor reset command' => (function () use ($test, $user) {
            tfaEnrol($user);

            return $test->artisan('emailsquire:reset-two-factor', ['email' => $user->email])->run();
        })(),
        // Without TOTP the reset looks for passkeys first, a plain read.
        'passkey reset by an admin' => (function () use ($test, $user) {
            passkeyEnrol($user, new FakeAuthenticator);
            $test->actingAs($test->admin);
            confirmStepUp();

            return $test->postJson("/api/v1/users/{$user->id}/two-factor/reset");
        })(),
        'passkey reset command' => (function () use ($test, $user) {
            passkeyEnrol($user, new FakeAuthenticator);

            return $test->artisan('emailsquire:reset-two-factor', ['email' => $user->email])->run();
        })(),
    };
}

function atrSucceed(string $event): void
{
    $result = atrDo($event);
    is_int($result) ? expect($result)->toBe(0) : $result->assertSuccessful();
}

/** Runs $fn once, just before the revocation locks the user's token rows. */
function atrBeforeRevocation(Closure $fn): void
{
    $done = false;
    DB::connection()->beforeExecuting(function (string $sql) use (&$done, $fn) {
        if (! $done && str_contains($sql, 'from `api_tokens`') && str_ends_with($sql, 'for update')) {
            $done = true;
            $fn();
        }
    });
}

dataset('session endings', [
    'password change' => ['password change', 'sessions_ended', 'user'],
    'password reset by link' => ['password reset by link', 'sessions_ended', 'user'],
    'setup link' => ['setup link', 'sessions_ended', 'user'],
    'sign out everywhere' => ['sign out everywhere', 'sessions_ended', 'user'],
    'role change' => ['role change', 'sessions_ended', 'admin'],
    'deactivation' => ['deactivation', 'sessions_ended', 'admin'],
    'promotion through an invitation' => ['promotion through an invitation', 'sessions_ended', 'user'],
    'two-factor reset by an admin' => ['two-factor reset by an admin', 'two_factor_reset', 'admin'],
    'two-factor reset command' => ['two-factor reset command', 'two_factor_reset', 'cli'],
    'passkey reset by an admin' => ['passkey reset by an admin', 'two_factor_reset', 'admin'],
    'passkey reset command' => ['passkey reset command', 'two_factor_reset', 'cli'],
]);

it('revokes the user\'s tokens, in the name of whoever did it, and nobody else\'s', function (string $event, string $reason, string $actor) {
    [, $adminsPlain] = app(ApiTokens::class)->create($this->admin, 'Desk', [], null, 30);
    withToken($this->plain, 'GET', 'self')->assertOk();

    atrSucceed($event);

    withToken($this->plain, 'GET', 'self')->assertUnauthorized()->assertJsonPath('code', 'token_invalid');
    withToken($adminsPlain, 'GET', 'self')->assertOk();
    $entry = AuditEntry::query()->where('action', 'api_token.revoked')->sole();
    expect($entry->changes)->toBe(['name' => 'Laptop', 'reason' => $reason])
        ->and($entry->object_key)->toBe('vic@console.test')
        ->and($entry->actor_type)->toBe($actor === 'cli' ? 'cli' : 'user');
    if ($actor !== 'cli') {
        expect($entry->actor_id)->toBe((string) $this->{$actor}->id);
    }
})->with('session endings');

it('revokes a token that is used at that very moment, and sends any security notice once', function (string $event) {
    // What the guard writes on use, committed by another connection after this one's first reads:
    // MariaDB then refuses the row lock (1020) to a transaction that already has a snapshot.
    config(['database.connections.token_use' => config('database.connections.mysql'), 'session.driver' => 'database']);
    $used = 0;
    atrBeforeRevocation(function () use (&$used) {
        $used = DB::connection('token_use')->table('api_tokens')->where('id', $this->token->id)
            ->update(['last_used_at' => now(), 'last_used_ip' => '192.0.2.7']);
    });

    try {
        atrSucceed($event);
    } finally {
        DB::purge('token_use');
    }

    expect($used)->toBe(1)
        ->and($this->token->refresh()->revoked_at)->not->toBeNull()
        ->and($this->token->last_used_ip)->toBe('192.0.2.7')
        ->and(AuditEntry::query()->where('action', 'api_token.revoked')->count())->toBe(1)
        ->and(Mail::queued(SecurityNotice::class)->map(fn (SecurityNotice $m): string => $m->kind)->all())->toBe(match ($event) {
            'password change' => ['password_changed'],
            'password reset by link' => ['password_reset'],
            'sign out everywhere' => ['sessions_revoked'],
            'setup link', 'role change', 'deactivation', 'promotion through an invitation' => [],
            default => ['two_factor_disabled'],
        });
})->with('session endings');

it('changes nothing when the tokens can\'t be revoked', function (string $event) {
    insertSessionRow($this->user->id, 'vic-phone');
    $tried = false;
    atrBeforeRevocation(function () use (&$tried) {
        $tried = true;
        throw new RuntimeException('no revocation');
    });
    $row = fn (): array => (array) DB::table('users')->where('id', $this->user->id)->first(['password', 'is_server_admin', 'status']);
    $was = $row();

    try {
        atrDo($event);
    } catch (RuntimeException $e) {
        expect($e->getMessage())->toBe('no revocation');
    }

    expect($tried)->toBeTrue()
        ->and($row())->toBe($was)
        ->and(sessionRowIds())->toContain('vic-phone')
        ->and($this->token->refresh()->revoked_at)->toBeNull();
    if (str_contains($event, 'reset') && ! str_contains($event, 'link')) {
        expect($this->user->refresh()->hasSecondFactor())->toBeTrue();
    }
})->with('session endings');

it('leaves the setup link usable when the tokens can\'t be revoked', function () {
    $link = app(AdminSetup::class)->issue($this->user);
    $body = ['email' => 'vic@console.test', 'token' => $link, ...atrPasswords()];
    atrBeforeRevocation(fn () => throw new RuntimeException('no revocation'));

    $this->postJson('/api/v1/auth/setup', $body)->assertInternalServerError();
    $this->postJson('/api/v1/auth/setup', $body)->assertOk();

    expect($this->token->refresh()->revoked_at)->not->toBeNull();
});

it('keeps the browser that changed the password signed in, without the tokens', function () {
    config(['session.driver' => 'database']);
    $as = function (string $sessionId) {
        app('auth')->forgetGuards();
        session()->flush();

        return $this->withCredentials()->withCookie(config('session.cookie'), $sessionId);
    };
    $id = $as('')->postJson('/api/v1/auth/login', ['email' => 'vic@console.test', 'password' => 'the old passphrase 1'])
        ->assertOk()->getCookie(config('session.cookie'))->getValue();

    $id = $as($id)->putJson('/api/v1/me/password', ['current_password' => 'the old passphrase 1', ...atrPasswords()])
        ->assertNoContent()->getCookie(config('session.cookie'))->getValue();

    $as($id)->getJson('/api/v1/me')->assertOk();
    withToken($this->plain, 'GET', 'self')->assertUnauthorized();
});

it('revokes the tokens of a server admin who loses the role', function () {
    $this->user->forceFill(['is_server_admin' => true])->save();
    $this->actingAs($this->admin);
    confirmStepUp();

    $this->patchJson("/api/v1/users/{$this->user->id}", ['is_server_admin' => false])->assertOk();

    withToken($this->plain, 'GET', 'self')->assertUnauthorized()->assertJsonPath('code', 'token_invalid');
    expect($this->token->refresh()->revoked_at)->not->toBeNull()
        ->and(AuditEntry::query()->where('action', 'api_token.revoked')->sole()->changes)->toBe(['name' => 'Laptop', 'reason' => 'sessions_ended']);
});

it('keeps a token revoked when its user is reactivated', function () {
    atrSucceed('deactivation');
    $this->patchJson("/api/v1/users/{$this->user->id}", ['status' => 'active'])->assertOk();

    expect($this->user->refresh()->isActive())->toBeTrue();
    withToken($this->plain, 'GET', 'self')->assertUnauthorized()->assertJsonPath('code', 'token_invalid');
    expect(ApiToken::query()->sole()->revoked_at)->not->toBeNull();
});

it('leaves the token working when only the email changes: no session ends then either', function () {
    $this->actingAs($this->admin);
    confirmStepUp();
    $this->patchJson("/api/v1/users/{$this->user->id}", ['email' => 'victor@console.test'])->assertOk();

    expect($this->user->refresh()->email)->toBe('victor@console.test');
    withToken($this->plain, 'GET', 'self')->assertOk();
    expect(AuditEntry::query()->where('action', 'api_token.revoked')->count())->toBe(0);
});

it('create-admin revokes the tokens of a user it promotes', function () {
    $this->artisan('emailsquire:create-admin', ['email' => 'vic@console.test', '--reset' => true])
        ->expectsOutputToContain('/setup/')->assertExitCode(0);

    expect($this->user->refresh()->is_server_admin)->toBeTrue();
    withToken($this->plain, 'GET', 'self')->assertUnauthorized()->assertJsonPath('code', 'token_invalid');
    $entry = AuditEntry::query()->where('action', 'api_token.revoked')->sole();
    expect($entry->changes)->toBe(['name' => 'Laptop', 'reason' => 'sessions_ended'])
        ->and($entry->object_key)->toBe('vic@console.test')
        ->and($entry->actor_type)->toBe('cli')
        ->and(AuditEntry::query()->where('action', 'admin.create')->sole()->changes)->toBe(['created' => false, 'reset' => true]);
});

it('create-admin promotes nobody when the tokens can\'t be revoked', function () {
    atrBeforeRevocation(fn () => throw new RuntimeException('no revocation'));

    expect(fn () => $this->artisan('emailsquire:create-admin', ['email' => 'vic@console.test', '--reset' => true])->run())
        ->toThrow(RuntimeException::class, 'no revocation');

    expect($this->user->refresh()->is_server_admin)->toBeFalse()
        ->and(DB::table('admin_setup_tokens')->count())->toBe(0)
        ->and(AuditEntry::query()->where('action', 'admin.create')->count())->toBe(0);
});

it('create-admin leaves the tokens of a user who is a server admin already', function () {
    [, $plain] = app(ApiTokens::class)->create($this->admin, 'Desk', [], null, 30);

    $this->artisan('emailsquire:create-admin', ['email' => 'ada@console.test', '--reset' => true])->assertExitCode(0);

    withToken($plain, 'GET', 'self')->assertOk();
    expect(AuditEntry::query()->where('action', 'api_token.revoked')->count())->toBe(0);
});
