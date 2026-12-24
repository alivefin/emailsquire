<?php

use App\Auth\ApiTokens;
use App\Mail\SecurityNotice;
use App\MailServer\GuideSchema;
use App\MailServer\Models\Domain;
use App\Models\ApiToken;
use App\Models\AuditEntry;
use App\Models\User;
use Illuminate\Log\Events\MessageLogged;
use Illuminate\Support\Facades\Auth;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Event;
use Illuminate\Support\Facades\Mail;
use Illuminate\Testing\TestResponse;
use Tests\Support\AuthorizationMatrix;
use Tests\Support\GuideFixture;

beforeEach(function () {
    config(['emailsquire.api_tokens' => 'admins']);
    $this->admin = User::factory()->create(['email' => 'ada@console.test', 'is_server_admin' => true, 'password_set_at' => now()]);
});

function atrBody(array $override = []): array
{
    return array_merge(['name' => 'Laptop', 'abilities' => ['mailboxes'], 'domains' => 'all', 'days' => 90], $override);
}

function atrCreate(array $override = []): TestResponse
{
    confirmStepUp();

    return test()->postJson('/api/v1/me/tokens', atrBody($override));
}

function atrManager(string $domain = 'example.org'): User
{
    $manager = User::factory()->create(['email' => 'mia@console.test', 'is_server_admin' => false, 'password_set_at' => now()]);
    AuthorizationMatrix::grant($manager, $domain, 'manager');

    return $manager;
}

test('the token routes need a console session', function () {
    $this->getJson('/api/v1/me/tokens')->assertUnauthorized();
    $this->postJson('/api/v1/me/tokens', atrBody())->assertUnauthorized();
    $this->deleteJson('/api/v1/me/tokens/1')->assertUnauthorized();
});

test('creating answers 201 with the plaintext once and no-store', function () {
    $this->actingAs($this->admin);

    $response = atrCreate()->assertCreated();

    expect($response->headers->get('Cache-Control'))->toContain('no-store');
    $plain = $response->json('token');
    expect($plain)->toMatch('/^esq_[A-Za-z0-9_-]{43}$/')
        ->and($response->json('api_token'))->toMatchArray([
            'name' => 'Laptop',
            'last_four' => substr($plain, -4),
            'abilities' => ['read', 'mailboxes'],
            'domains' => 'all',
            'last_used_at' => null,
        ])
        ->and($response->json('api_token.expires_at'))->toBeString()
        ->and($response->json('api_token.created_at'))->toBeString()
        ->and($response->json('api_token.id'))->toBeInt()
        ->and(array_keys($response->json('api_token')))->not->toContain('token_hash');

    $list = $this->getJson('/api/v1/me/tokens')->assertOk();
    expect(json_encode($list->json()))->not->toContain($plain);
});

test('the plaintext is in no audit row, log line or queued mail', function () {
    Mail::fake();
    $this->actingAs($this->admin);
    $lines = [];
    Event::listen(MessageLogged::class, function (MessageLogged $e) use (&$lines) {
        $lines[] = $e->message.json_encode($e->context);
    });

    $plain = atrCreate()->assertCreated()->json('token');

    expect(json_encode(AuditEntry::query()->get()->toArray()))->not->toContain($plain)
        ->and(json_encode(DB::table('api_tokens')->get()))->not->toContain($plain)
        ->and(implode("\n", $lines))->not->toContain($plain);
    Mail::assertQueued(SecurityNotice::class, function (SecurityNotice $mail) use ($plain) {
        expect($mail->render())->not->toContain($plain)->and(serialize($mail))->not->toContain($plain);

        return true;
    });
});

test('creating queues a notice in the user\'s language that names the token', function () {
    Mail::fake();
    $this->admin->forceFill(['locale' => 'fi'])->save();
    $this->actingAs($this->admin);

    atrCreate(['name' => 'Kannettava'])->assertCreated();

    Mail::assertQueued(SecurityNotice::class, 1);
    Mail::assertQueued(SecurityNotice::class, fn (SecurityNotice $mail) => $mail->kind === 'api_token_created'
        && $mail->hasTo('ada@console.test') && $mail->locale === 'fi'
        && str_contains($mail->render(), 'Kannettava') && str_contains($mail->render(), 'API-tunnus'));
});

test('the notice escapes the token name', function () {
    $mail = (new SecurityNotice($this->admin, 'api_token_created', null, null, '<b>x</b> *y* [z](http://evil.test)'))->locale('en');

    $html = $mail->render();

    expect($html)->not->toContain('<b>x</b>')->and($html)->not->toContain('<a href="http://evil.test"')
        ->and($html)->toContain('&lt;b&gt;x&lt;/b&gt;')->and($html)->toContain('*y*');
});

test('creating needs step-up', function () {
    $this->actingAs($this->admin);

    $this->postJson('/api/v1/me/tokens', atrBody())->assertStatus(423)->assertJsonPath('code', 'step_up_required');
    expect(ApiToken::query()->count())->toBe(0);
});

test('a user who may have no tokens gets 403 api_tokens_disabled, before validation, in both languages', function (string $locale, string $detail) {
    config(['emailsquire.api_tokens' => 'off']);
    $this->actingAs($this->admin);
    confirmStepUp();

    $this->postJson('/api/v1/me/tokens', atrBody(), ['Accept-Language' => $locale])
        ->assertForbidden()->assertJsonPath('code', 'api_tokens_disabled')->assertJsonPath('detail', $detail);
    $this->postJson('/api/v1/me/tokens', [], ['Accept-Language' => $locale])
        ->assertForbidden()->assertJsonPath('code', 'api_tokens_disabled');
    expect(ApiToken::query()->count())->toBe(0);
})->with([
    ['en', 'API tokens are not available for your account.'],
    ['fi', 'API-tunnukset eivät ole käytössä tililläsi.'],
]);

test('step-up comes before the disabled answer', function () {
    config(['emailsquire.api_tokens' => 'off']);
    $this->actingAs($this->admin);

    $this->postJson('/api/v1/me/tokens', atrBody())->assertStatus(423);
});

test('a manager gets 403 when only admins may have tokens', function () {
    GuideFixture::load('trixie');
    $this->actingAs(atrManager());

    atrCreate()->assertForbidden()->assertJsonPath('code', 'api_tokens_disabled');
});

/** Runs $fn once, just before creating a token locks the user's row: what committed while the request waited. */
function atrWhileWaiting(Closure $fn): void
{
    $done = false;
    DB::connection()->beforeExecuting(function (string $sql) use (&$done, $fn) {
        if (! $done && str_contains($sql, 'from `users`') && str_ends_with($sql, 'for update')) {
            $done = true;
            $fn();
        }
    });
}

test('a request that waited while its session was ended answers like that session: 401', function (array $change) {
    config(['emailsquire.api_tokens' => 'everyone']);
    Mail::fake();
    $this->actingAs($this->admin);
    atrWhileWaiting(fn () => DB::table('users')->where('id', $this->admin->id)->update($change));

    atrCreate()->assertUnauthorized()->assertJsonPath('code', 'unauthenticated')->assertJsonMissingPath('token');

    expect(ApiToken::query()->count())->toBe(0);
    Mail::assertNothingQueued();
})->with([
    'password changed' => [['password' => 'another hash']],
    'role lost' => [['is_server_admin' => false]],
]);

test('a request that waited while its user lost the right to tokens gets 403', function (array $change) {
    $this->actingAs($this->admin);
    atrWhileWaiting(fn () => DB::table('users')->where('id', $this->admin->id)->update($change));

    atrCreate()->assertForbidden()->assertJsonPath('code', 'api_tokens_disabled');
    expect(ApiToken::query()->count())->toBe(0);
})->with([
    'role lost' => [['is_server_admin' => false]],
    'deactivated' => [['status' => 'deactivated']],
]);

test('signing in with a password hash that is renewed on the way does not stop the user from creating a token', function () {
    config(['emailsquire.api_tokens' => 'everyone', 'emailsquire.require_two_factor' => 'off']);
    $old = password_hash('the old passphrase 1', PASSWORD_BCRYPT, ['cost' => 6]);
    DB::table('users')->where('id', $this->admin->id)->update(['password' => $old]);

    // The console's own sign-in keeps the hash as it is today; the framework's renews one of another cost.
    expect(Auth::guard('web')->attempt(['email' => 'ada@console.test', 'password' => 'the old passphrase 1']))->toBeTrue();

    expect(DB::table('users')->where('id', $this->admin->id)->value('password'))->not->toBe($old);
    // The same user object that the sign-in left behind, then a new request.
    app(ApiTokens::class)->create(Auth::guard('web')->user(), 'First', [], null, 30);
    atrCreate()->assertCreated();
});

test('the eleventh live token is refused with 409 token_limit', function () {
    $this->actingAs($this->admin);
    ApiToken::factory()->count(ApiTokens::LIMIT)->create(['user_id' => $this->admin->id]);

    atrCreate()->assertStatus(409)->assertJsonPath('code', 'token_limit');
});

test('validates the name', function (mixed $name) {
    $this->actingAs($this->admin);

    atrCreate(['name' => $name])->assertStatus(422)->assertJsonValidationErrors('name', 'errors');
})->with([[null], [''], [str_repeat('a', 61)], [['x']]]);

test('accepts a name of 60 characters', function () {
    $this->actingAs($this->admin);

    atrCreate(['name' => str_repeat('a', 60)])->assertCreated();
});

test('validates the abilities', function (mixed $abilities, string $key = 'abilities') {
    $this->actingAs($this->admin);

    atrCreate(['abilities' => $abilities])->assertStatus(422)->assertJsonValidationErrors($key, 'errors');
})->with([
    'missing' => [null, 'abilities'],
    'unknown' => [['mailboxes', 'root'], 'abilities.1'],
    'not a list' => ['mailboxes', 'abilities'],
    'sensitive alone' => [['forwarding:sensitive'], 'abilities'],
    'sensitive with mailboxes' => [['mailboxes', 'forwarding:sensitive'], 'abilities'],
]);

test('forwarding:sensitive is accepted with forwarding', function () {
    $this->actingAs($this->admin);

    atrCreate(['abilities' => ['forwarding', 'forwarding:sensitive']])->assertCreated()
        ->assertJsonPath('api_token.abilities', ['read', 'forwarding', 'forwarding:sensitive']);
});

test('read alone is a valid token and an empty list means read only', function () {
    $this->actingAs($this->admin);

    atrCreate(['abilities' => []])->assertCreated()->assertJsonPath('api_token.abilities', ['read']);
});

test('validates days', function (mixed $days) {
    $this->actingAs($this->admin);

    atrCreate(['days' => $days])->assertStatus(422)->assertJsonValidationErrors('days', 'errors');
})->with([[null], [0], [60], [366], ['90x'], [[90]]]);

test('days may be 30, 90 or 365', function (int $days) {
    $this->actingAs($this->admin);

    $response = atrCreate(['days' => $days])->assertCreated();

    expect(ApiToken::query()->findOrFail($response->json('api_token.id'))->expires_at->isSameDay(now()->addDays($days)))->toBeTrue();
})->with([30, 90, 365]);

test('validates the shape of domains', function (mixed $domains) {
    GuideFixture::load('trixie');
    $this->actingAs($this->admin);

    atrCreate(['domains' => $domains])->assertStatus(422)->assertJsonValidationErrors('domains', 'errors');
})->with([
    'missing' => [null],
    'empty list' => [[]],
    'other string' => ['everything'],
    'not names' => [[1, 2]],
    'duplicates' => [['example.org', 'EXAMPLE.org']],
]);

/** Adds $count guide domains named d1.example.test … and answers their names. */
function atrManyDomains(int $count): array
{
    GuideFixture::load('trixie');
    $names = array_map(fn (int $i) => "d{$i}.example.test", range(1, $count));
    foreach ($names as $name) {
        DB::table(GuideSchema::table('virtual_domains'))->insert(['name' => $name]);
    }

    return $names;
}

test('201 existing domains are refused and exactly 200 are accepted', function () {
    $names = atrManyDomains(201);
    $this->actingAs($this->admin);

    atrCreate(['abilities' => ['forwarding'], 'domains' => $names])->assertStatus(422)->assertJsonValidationErrors('domains', 'errors');
    expect(ApiToken::query()->count())->toBe(0);

    $created = atrCreate(['abilities' => ['forwarding'], 'domains' => array_slice($names, 0, 200)])->assertCreated();
    expect($created->json('api_token.domains'))->toHaveCount(200);
});

test('a missing, null or empty domains list gets one message, also with domains or blocked asked for', function (mixed $domains, array $abilities) {
    GuideFixture::load('trixie');
    $this->actingAs($this->admin);
    $body = atrBody(['abilities' => $abilities]);
    if ($domains === 'absent') {
        unset($body['domains']);
    } else {
        $body['domains'] = $domains;
    }
    confirmStepUp();

    $response = $this->postJson('/api/v1/me/tokens', $body)->assertStatus(422);

    expect($response->json('errors.domains'))->toHaveCount(1)->and($response->json('errors'))->not->toHaveKey('abilities');
})->with([
    'absent' => ['absent'],
    'null' => [null],
    'empty' => [[]],
])->with([[['mailboxes']], [['domains']], [['blocked']]]);

test('a limited token lists its domains by name, and the list answers the names that still count', function () {
    GuideFixture::load('trixie');
    $this->actingAs($this->admin);

    $response = atrCreate(['abilities' => ['forwarding'], 'domains' => ['example.org']])->assertCreated()
        ->assertJsonPath('api_token.domains', ['example.org']);

    $this->getJson('/api/v1/me/tokens')->assertJsonPath('data.0.domains', ['example.org']);

    // The guide row goes away: nothing is left, which is never "all".
    Domain::query()->where('name', 'example.org')->delete();
    $this->getJson('/api/v1/me/tokens')->assertOk()->assertJsonPath('data.0.id', $response->json('api_token.id'))->assertJsonPath('data.0.domains', []);
});

test('domains and blocked need all domains', function (string $ability) {
    GuideFixture::load('trixie');
    $this->actingAs($this->admin);

    atrCreate(['abilities' => [$ability], 'domains' => ['example.org']])->assertStatus(422)->assertJsonValidationErrors('abilities', 'errors');
    atrCreate(['abilities' => [$ability], 'domains' => 'all'])->assertCreated();
})->with(['domains', 'blocked']);

test('a domain outside the user\'s scope answers like one that does not exist', function () {
    GuideFixture::load('trixie');
    // example.net must exist for real, or an unknown name would be compared with an unknown name.
    DB::table(GuideSchema::table('virtual_domains'))->insert(['name' => 'example.net']);
    $manager = atrManager('example.org');
    config(['emailsquire.api_tokens' => 'everyone']);
    $this->actingAs($manager);

    $outside = atrCreate(['abilities' => ['forwarding'], 'domains' => ['example.net']])->assertStatus(422);
    $missing = atrCreate(['abilities' => ['forwarding'], 'domains' => ['nowhere.test']])->assertStatus(422);

    expect($outside->json('errors'))->toHaveKey('domains')
        ->and(array_keys($outside->json('errors')))->toBe(array_keys($missing->json('errors')))
        ->and(array_values($outside->json('errors.domains')))->toBe(array_values($missing->json('errors.domains')));
    expect(ApiToken::query()->count())->toBe(0);

    atrCreate(['abilities' => ['forwarding'], 'domains' => ['example.org']])->assertCreated();
});

test('out-of-scope spellings answer exactly like an unknown name', function () {
    GuideFixture::load('trixie');
    DB::table(GuideSchema::table('virtual_domains'))->insert([['name' => 'xn--exmple-cua.fi'], ['name' => 'example.net']]);
    config(['emailsquire.api_tokens' => 'everyone']);
    $this->actingAs(atrManager('example.org'));

    $unknown = atrCreate(['abilities' => ['forwarding'], 'domains' => ['nowhere.test']])->assertStatus(422)->json();

    foreach (['EXAMPLE.NET', 'example.net.', 'exämple.fi', 'xn--exmple-cua.fi'] as $name) {
        expect(atrCreate(['abilities' => ['forwarding'], 'domains' => [$name]])->assertStatus(422)->json())->toBe($unknown, $name);
    }
    expect(ApiToken::query()->count())->toBe(0);
});

test('a manager may ask for all domains: the token never reaches further than its owner', function () {
    GuideFixture::load('trixie');
    config(['emailsquire.api_tokens' => 'everyone']);
    $this->actingAs(atrManager());

    // "all" is fine: a token never reaches further than its owner (DomainAccess narrows it per request).
    atrCreate()->assertCreated()->assertJsonPath('api_token.domains', 'all');
});

test('the list shows live tokens only, newest first, and nobody else\'s', function () {
    $this->actingAs($this->admin);
    $other = User::factory()->create();
    $old = ApiToken::factory()->create(['user_id' => $this->admin->id, 'name' => 'old', 'created_at' => now()->subDays(3)]);
    $new = ApiToken::factory()->create(['user_id' => $this->admin->id, 'name' => 'new', 'created_at' => now()->subDay()]);
    ApiToken::factory()->create(['user_id' => $this->admin->id, 'name' => 'revoked'])->forceFill(['revoked_at' => now()])->save();
    ApiToken::factory()->create(['user_id' => $this->admin->id, 'name' => 'expired', 'expires_at' => now()->subMinute()]);
    ApiToken::factory()->create(['user_id' => $other->id, 'name' => 'theirs']);

    $response = $this->getJson('/api/v1/me/tokens')->assertOk();

    expect(array_column($response->json('data'), 'id'))->toBe([$new->id, $old->id])
        ->and(array_keys($response->json('data.0')))->toBe(['id', 'name', 'last_four', 'abilities', 'domains', 'created_at', 'expires_at', 'last_used_at']);
});

test('listing and revoking still work when the setting no longer allows tokens', function () {
    $this->actingAs($this->admin);
    $token = ApiToken::factory()->create(['user_id' => $this->admin->id]);
    config(['emailsquire.api_tokens' => 'off']);

    $this->getJson('/api/v1/me/tokens')->assertOk()->assertJsonCount(1, 'data');
    $this->deleteJson("/api/v1/me/tokens/{$token->id}")->assertNoContent();
    expect($token->fresh()->revoked_at)->not->toBeNull();
});

test('a user the setting no longer covers lists and revokes their own tokens', function () {
    config(['emailsquire.api_tokens' => 'everyone']);
    $user = User::factory()->create(['is_server_admin' => false, 'password_set_at' => now()]);
    [$token, $plain] = app(ApiTokens::class)->create($user, 'Laptop', [], null, 30);
    config(['emailsquire.api_tokens' => 'admins']);
    $this->actingAs($user);

    $this->getJson('/api/v1/me')->assertOk()->assertJsonPath('capabilities.api_tokens', false);
    $this->getJson('/api/v1/me/tokens')->assertOk()->assertJsonPath('data.*.name', ['Laptop']);
    $this->deleteJson("/api/v1/me/tokens/{$token->id}")->assertNoContent();
    $this->getJson('/api/v1/me/tokens')->assertOk()->assertJsonCount(0, 'data');

    // Allowed again, the revoked token stays dead.
    config(['emailsquire.api_tokens' => 'everyone']);
    withToken($plain, 'GET', 'self')->assertUnauthorized();
});

test('a user who must set up two-factor first is refused the list, whatever the setting', function (string $setting) {
    config(['emailsquire.api_tokens' => $setting, 'emailsquire.require_two_factor' => 'admins']);
    $token = ApiToken::factory()->create(['user_id' => $this->admin->id]);
    $this->actingAs($this->admin);

    $this->getJson('/api/v1/me/tokens')->assertForbidden()->assertJsonPath('code', 'two_factor_required');
    $this->deleteJson("/api/v1/me/tokens/{$token->id}")->assertForbidden()->assertJsonPath('code', 'two_factor_required');
})->with(['off', 'admins']);

test('deleting revokes the token without step-up, audits it and answers 204', function () {
    $this->actingAs($this->admin);
    $token = ApiToken::factory()->create(['user_id' => $this->admin->id, 'name' => 'Laptop']);

    $this->deleteJson("/api/v1/me/tokens/{$token->id}")->assertNoContent();

    expect($token->fresh()->revoked_at)->not->toBeNull();
    $entry = AuditEntry::query()->where('action', 'api_token.revoked')->sole();
    expect($entry->changes)->toMatchArray(['name' => 'Laptop', 'reason' => 'user']);
    $this->getJson('/api/v1/me/tokens')->assertJsonCount(0, 'data');
});

test('deleting answers 404 for another user\'s, a revoked, an expired and an unknown token', function () {
    $this->actingAs($this->admin);
    $theirs = ApiToken::factory()->create(['user_id' => User::factory()->create()->id]);
    $revoked = ApiToken::factory()->create(['user_id' => $this->admin->id]);
    $revoked->forceFill(['revoked_at' => now()])->save();

    $this->deleteJson("/api/v1/me/tokens/{$theirs->id}")->assertNotFound();
    $this->deleteJson("/api/v1/me/tokens/{$revoked->id}")->assertNotFound();
    $expired = ApiToken::factory()->create(['user_id' => $this->admin->id, 'expires_at' => now()->subMinute()]);
    $this->deleteJson("/api/v1/me/tokens/{$expired->id}")->assertNotFound();
    $this->deleteJson('/api/v1/me/tokens/999999')->assertNotFound();
    $this->deleteJson('/api/v1/me/tokens/abc')->assertNotFound();
    expect($theirs->fresh()->revoked_at)->toBeNull();
    expect(AuditEntry::query()->where('action', 'api_token.revoked')->count())->toBe(0);
});

test('/me reports whether the user may have tokens', function () {
    $this->actingAs($this->admin);
    $this->getJson('/api/v1/me')->assertOk()->assertJsonPath('capabilities.api_tokens', true);

    config(['emailsquire.api_tokens' => 'off']);
    $this->getJson('/api/v1/me')->assertOk()->assertJsonPath('capabilities.api_tokens', false);
});

test('a token itself cannot manage tokens', function () {
    [, $plain] = app(ApiTokens::class)->create($this->admin, 'Script', ['mailboxes'], null, 30);

    $this->withToken($plain)->getJson('/api/v1/me/tokens')->assertUnauthorized();
    $this->withToken($plain)->postJson('/api/v1/me/tokens', atrBody())->assertUnauthorized();
});
