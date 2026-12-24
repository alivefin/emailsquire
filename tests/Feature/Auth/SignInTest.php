<?php

use App\Models\User;
use Illuminate\Support\Facades\Hash;
use Illuminate\Support\Facades\Log;
use Illuminate\Support\Facades\Route;
use Tests\Support\GuideFixture;

function consoleAdmin(array $attributes = []): User
{
    return User::factory()->create(array_merge([
        'email' => 'admin@example.org',
        'password' => 'correct horse battery',
        'is_server_admin' => true,
        'password_set_at' => now(),
        'remember_token' => null,
    ], $attributes));
}

function signIn(string $email = 'admin@example.org', string $password = 'correct horse battery', array $extra = [])
{
    test()->getJson('/api/v1/auth/csrf');

    return test()->postJson('/api/v1/auth/login', ['email' => $email, 'password' => $password] + $extra);
}

it('an admin signs in and gets their profile', function () {
    $user = consoleAdmin();

    signIn()->assertOk()->assertExactJson([
        'kind' => 'console', 'id' => $user->id, 'name' => $user->name, 'email' => 'admin@example.org', 'is_server_admin' => true, 'locale' => 'en',
        'two_factor' => ['enabled' => false, 'confirmed' => false, 'recovery_codes_left' => 0], 'second_factor' => false, 'passkeys' => 0, 'two_factor_required' => false,
        'managers_can_share' => false, 'landing' => null,
        'capabilities' => ['schema_extension' => ['receiving' => false, 'sendonly' => false], 'catch_all' => false, 'api_tokens' => true],
        'modules' => [],
    ]);

    $this->getJson('/api/v1/me')->assertOk()->assertJsonPath('is_server_admin', true);
    expect($user->refresh()->last_login_at)->not->toBeNull();
    expect(session('auth.signed_in_at'))->toBeInt();
});

it('email is matched case-insensitively', function () {
    consoleAdmin();

    signIn('Admin@Example.ORG')->assertOk();
    $this->getJson('/api/v1/me')->assertOk()->assertJsonPath('email', 'admin@example.org');
});

it('a wrong password is 422 validation_failed and is logged for fail2ban', function () {
    GuideFixture::load('trixie'); // example.org is hosted, but admin@ is no mailbox: kind=console
    consoleAdmin();
    Log::shouldReceive('channel')->with('stack')->andReturnSelf();
    Log::shouldReceive('warning')->once()->with('emailsquire auth failure kind=console user=admin@example.org ip=127.0.0.1');

    signIn(password: 'nope nope nope nope')
        ->assertStatus(422)
        ->assertHeader('Content-Type', 'application/problem+json')
        ->assertJsonPath('code', 'validation_failed')
        ->assertJsonPath('errors.email', ['Email or password is wrong.']);
});

it('an unknown email gets the identical response body as a wrong password', function () {
    consoleAdmin();

    $wrong = signIn(password: 'nope nope nope nope');
    $unknown = signIn('nobody@example.org', 'nope nope nope nope');

    $unknown->assertStatus(422);
    expect($unknown->getContent())->toBe($wrong->getContent());
});

it('a user who never set a password cannot sign in', function () {
    consoleAdmin(['password_set_at' => null]);

    signIn()->assertStatus(422)->assertJsonPath('errors.email', ['Email or password is wrong.']);
    $this->getJson('/api/v1/me')->assertStatus(401);
});

it('the sixth attempt in a minute for one email+ip is 429', function () {
    consoleAdmin();

    foreach (range(1, 5) as $_) {
        signIn(password: 'nope nope nope nope')->assertStatus(422);
    }

    $response = signIn(password: 'nope nope nope nope');
    $response->assertStatus(429)
        ->assertHeader('Content-Type', 'application/problem+json')
        ->assertJsonPath('code', 'too_many_requests');
    expect($response->headers->get('Retry-After'))->not->toBeNull();
});

it('an address spelled another way that finds the same account shares its login bucket', function (string $variant) {
    consoleAdmin();

    foreach (range(1, 5) as $_) {
        signIn(password: 'nope nope nope nope')->assertStatus(422);
    }

    // The collation matches the variant to admin@example.org, so it would sign in: it must be throttled.
    signIn($variant)->assertStatus(429)->assertJsonPath('code', 'too_many_requests');
    expect(auth('web')->check())->toBeFalse();
})->with([
    'zero-width space' => "admin\u{200B}@example.org",
    'upper case' => 'ADMIN@example.org',
]);

it('an address with no account keeps its own bucket per spelling', function () {
    foreach (range(1, 5) as $_) {
        signIn('nobody@example.org', 'nope nope nope nope')->assertStatus(422);
    }

    signIn('nobody@example.org', 'nope nope nope nope')->assertStatus(429);
    signIn('other@example.org', 'nope nope nope nope')->assertStatus(422);
});

it('a finished sign-in clears the account bucket whatever spelling counted the attempts', function () {
    // On a domain this server doesn't host, so no attempt also counts against `mailbox-login`.
    consoleAdmin(['email' => 'ops@console.test']);

    foreach (range(1, 4) as $_) {
        signIn('ops@console.test', 'nope nope nope nope')->assertStatus(422);
    }
    signIn("ops\u{200B}@console.test")->assertOk();
    auth('web')->logout();

    foreach (range(1, 5) as $_) {
        signIn('ops@console.test', 'nope nope nope nope')->assertStatus(422);
    }
    signIn('ops@console.test', 'nope nope nope nope')->assertStatus(429);
});

it('sign-in regenerates the session id', function () {
    consoleAdmin();
    $this->getJson('/api/v1/auth/csrf');
    $before = session()->getId();

    $this->postJson('/api/v1/auth/login', ['email' => 'admin@example.org', 'password' => 'correct horse battery'])->assertOk();

    expect(session()->getId())->not->toBe($before);
});

it('logout invalidates the session', function () {
    consoleAdmin();
    signIn()->assertOk();

    $this->postJson('/api/v1/auth/logout')->assertNoContent();
    $this->getJson('/api/v1/me')->assertStatus(401)->assertJsonPath('code', 'unauthenticated');
});

it('a non-admin console user can sign in but /me shows is_server_admin false', function () {
    consoleAdmin(['is_server_admin' => false]);

    signIn()->assertOk()->assertJsonPath('is_server_admin', false);
    $this->getJson('/api/v1/me')->assertOk()->assertJsonPath('is_server_admin', false);
});

it('refuses a cross-origin login attempt', function () {
    consoleAdmin();

    $this->withHeader('Origin', 'https://evil.example')
        ->postJson('/api/v1/auth/login', ['email' => 'admin@example.org', 'password' => 'correct horse battery'])
        ->assertStatus(403)
        ->assertJsonPath('code', 'cross_origin');
});

it('never issues a remember-me cookie or token', function () {
    $user = consoleAdmin();

    $response = signIn(extra: ['remember' => true])->assertOk();

    $names = collect($response->headers->getCookies())->map->getName()->all();
    foreach ($names as $name) {
        expect($name)->not->toStartWith('remember_web_');
    }
    expect($user->refresh()->remember_token)->toBeNull();
});

it('console failure paths do one hash check and no hash make on the first attempt', function (array $attributes, string $email) {
    if ($attributes !== []) {
        consoleAdmin($attributes);
    }

    Hash::spy();
    signIn($email, 'nope nope nope nope')->assertStatus(422);

    Hash::shouldHaveReceived('check')->once();
    Hash::shouldNotHaveReceived('make');
})->with([
    'unknown' => [[], 'nobody@example.org'],
    'deactivated' => [['email' => 'gone@example.org', 'status' => 'deactivated'], 'gone@example.org'],
    'setup pending' => [['email' => 'new@example.org', 'password_set_at' => null], 'new@example.org'],
]);

it('registers exactly the auth routes the console needs', function () {
    $routes = collect(Route::getRoutes()->getRoutes())
        ->filter(fn ($r) => str_starts_with($r->uri(), 'api/v1/auth/'))
        ->flatMap(fn ($r) => collect($r->methods())->reject(fn ($m) => $m === 'HEAD')->map(fn ($m) => $m.' '.$r->uri()))
        ->sort()->values()->all();

    expect($routes)->toBe([
        'GET api/v1/auth/csrf',
        'POST api/v1/auth/confirm-password',
        'POST api/v1/auth/confirm-password/passkey-options',
        'POST api/v1/auth/forgot-password',
        'POST api/v1/auth/invitations/accept',
        'POST api/v1/auth/invitations/lookup',
        'POST api/v1/auth/login',
        'POST api/v1/auth/logout',
        'POST api/v1/auth/logout-all',
        'POST api/v1/auth/passkey',
        'POST api/v1/auth/passkey/options',
        'POST api/v1/auth/reset-password',
        'POST api/v1/auth/setup',
        'POST api/v1/auth/two-factor-challenge',
        'POST api/v1/auth/two-factor-challenge/passkey-options',
    ]);
});

it('a non-string email or password is a 422 problem, not a server error', function (array $body) {
    consoleAdmin();

    $this->postJson('/api/v1/auth/login', $body)->assertStatus(422)
        ->assertHeader('Content-Type', 'application/problem+json')
        ->assertJsonPath('code', 'validation_failed');
})->with([
    'email array' => [['email' => ['admin@example.org'], 'password' => 'correct horse battery']],
    'password array' => [['email' => 'admin@example.org', 'password' => ['correct horse battery']]],
]);

it('signing in again while signed in answers with JSON, never a redirect', function () {
    $user = consoleAdmin();
    signIn()->assertOk();

    $this->postJson('/api/v1/auth/login', ['email' => 'admin@example.org', 'password' => 'correct horse battery'])
        ->assertOk()->assertJsonPath('id', $user->id);
    $this->postJson('/api/v1/auth/login', ['email' => 'admin@example.org', 'password' => 'nope nope nope nope'])
        ->assertStatus(422)->assertJsonPath('code', 'validation_failed');
});
