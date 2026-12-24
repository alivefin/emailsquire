<?php

use App\Auth\ApiTokens;
use App\Auth\CurrentApiToken;
use App\Auth\Mailbox\MailboxPrincipal;
use App\Http\Middleware\Authenticate;
use App\Http\Middleware\RequireTwoFactor;
use App\Http\Middleware\SetLocale;
use App\MailServer\Models\Domain;
use App\Models\ApiToken;
use App\Models\User;
use Illuminate\Auth\Events\Failed;
use Illuminate\Foundation\Http\Kernel;
use Illuminate\Log\Events\MessageLogged;
use Illuminate\Routing\Middleware\SubstituteBindings;
use Illuminate\Routing\Middleware\ThrottleRequests;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Event;
use Illuminate\Support\Facades\Log;
use Illuminate\Support\Facades\Route;
use Tests\Support\GuideFixture;

beforeEach(function () {
    config(['emailsquire.api_tokens' => 'admins', 'emailsquire.require_two_factor' => 'off']);
    $this->admin = User::factory()->create(['name' => 'Ada', 'email' => 'ada@console.test', 'is_server_admin' => true, 'password_set_at' => now()]);
    [$this->token, $this->plain] = app(ApiTokens::class)->create($this->admin, 'Laptop', ['mailboxes'], null, 90);
});

/** The middleware every token route runs behind, plus $extra, on a route of the test's own. */
function taRoute(string $method, string $uri, Closure $action, string ...$extra): void
{
    $self = collect(Route::getRoutes()->getRoutes())->sole(fn ($r) => $r->uri() === 'api/v1/token/self');
    Route::match([$method], "api/v1/token/{$uri}", $action)->middleware([...$self->gatherMiddleware(), ...$extra]);
}

test('a token signs in on token routes only', function () {
    withToken($this->plain, 'GET', 'self')->assertOk()
        ->assertJsonPath('name', 'Laptop')->assertJsonPath('domains', 'all');
    $this->getJson('/api/v1/domains', ['X-EmailSquire-Token' => $this->plain])
        ->assertUnauthorized()->assertJsonPath('code', 'unauthenticated');
    $this->getJson('/api/v1/portal/me', ['X-EmailSquire-Token' => $this->plain])
        ->assertUnauthorized()->assertJsonPath('code', 'unauthenticated');
});

test('a console session does not sign in on token routes', function () {
    $this->actingAs($this->admin, 'web')->getJson('/api/v1/token/self')
        ->assertUnauthorized()->assertJsonPath('code', 'token_invalid');
});

test('a portal session does not sign in on token routes', function () {
    $this->actingAs(new MailboxPrincipal('john@example.org', 1, 'example.org', 0, 'x'), 'mailbox')->getJson('/api/v1/token/self')
        ->assertUnauthorized()->assertJsonPath('code', 'token_invalid');
});

test('with a console session sent along, the token alone decides who is signed in', function () {
    $other = User::factory()->create(['email' => 'other@console.test', 'is_server_admin' => true, 'password_set_at' => now()]);

    $this->actingAs($other, 'web')->getJson('/api/v1/token/self', ['X-EmailSquire-Token' => $this->plain])
        ->assertOk()->assertJsonPath('user.email', 'ada@console.test');
});

test('token routes start no session, and answers set no cookie', function () {
    expect(withToken($this->plain, 'GET', 'self')->assertOk()->headers->getCookies())->toBe([])
        ->and(withToken('esq_wrong', 'GET', 'self')->assertUnauthorized()->headers->getCookies())->toBe([]);

    // After a request, when the router knows the kernel's groups and priorities.
    $route = collect(Route::getRoutes()->getRoutes())->sole(fn ($r) => $r->uri() === 'api/v1/token/self');
    expect(app('router')->gatherRouteMiddleware($route))->toBe([
        Authenticate::class.':token', ThrottleRequests::class.':api-token', SubstituteBindings::class, SetLocale::class, RequireTwoFactor::class,
    ]);
});

test('self describes the token and its user', function () {
    withToken($this->plain, 'GET', 'self')->assertOk()->assertExactJson([
        'name' => 'Laptop',
        'abilities' => ['read', 'mailboxes'],
        'domains' => 'all',
        'expires_at' => $this->token->expires_at->toIso8601String(),
        'user' => ['name' => 'Ada', 'email' => 'ada@console.test'],
    ]);
});

test('self lists the domains of a limited token by name', function () {
    GuideFixture::load('trixie');
    DB::connection((new Domain)->getConnectionName())->table((new Domain)->getTable())->insert(['name' => 'a.example']);
    $domains = Domain::query()->whereIn('name', ['example.org', 'a.example'])->orderByDesc('name')->get()->all();
    [, $plain] = app(ApiTokens::class)->create($this->admin, 'Scoped', [], $domains, 30);

    withToken($plain, 'GET', 'self')->assertOk()->assertJsonPath('domains', ['a.example', 'example.org']);
});

test('self leaves out a domain that was deleted, also when it was created again', function () {
    GuideFixture::load('trixie');
    $guide = fn () => DB::connection((new Domain)->getConnectionName())->table((new Domain)->getTable());
    $guide()->insert([['id' => 60, 'name' => 'a.example'], ['id' => 61, 'name' => 'b.example']]);
    [, $plain] = app(ApiTokens::class)->create($this->admin, 'Scoped', [], Domain::query()->findMany([60, 61])->all(), 30);

    $guide()->where('id', 60)->delete();
    withToken($plain, 'GET', 'self')->assertOk()->assertJsonPath('domains', ['b.example']);
    $guide()->insert(['id' => 62, 'name' => 'a.example']);
    withToken($plain, 'GET', 'self')->assertOk()->assertJsonPath('domains', ['b.example']);
    $guide()->where('id', 61)->delete();
    withToken($plain, 'GET', 'self')->assertOk()->assertJsonPath('domains', []);
});

test('every refused token gets the same 401, byte for byte', function () {
    $user = fn (array $with = []) => User::factory()->create(['is_server_admin' => true, 'password_set_at' => now(), ...$with]);
    $answers = [
        'missing' => $this->getJson('/api/v1/token/self'),
        'empty' => withToken('', 'GET', 'self'),
        'unknown' => withToken('esq_'.str_repeat('a', 43), 'GET', 'self'),
        'expired' => withToken(ApiToken::factory()->create(['user_id' => $user()->id, 'expires_at' => now()->subSecond()]), 'GET', 'self'),
        'revoked' => withToken(ApiToken::factory()->create(['user_id' => $user()->id, 'revoked_at' => now()]), 'GET', 'self'),
        'deactivated' => withToken(ApiToken::factory()->create(['user_id' => $user(['status' => 'deactivated'])->id]), 'GET', 'self'),
        'finnish user' => withToken(ApiToken::factory()->create(['user_id' => $user(['locale' => 'fi'])->id, 'revoked_at' => now()]), 'GET', 'self'),
    ];
    config(['emailsquire.api_tokens' => 'off']);
    $answers['off'] = withToken($this->plain, 'GET', 'self');

    foreach ($answers as $case => $answer) {
        expect($answer->status())->toBe(401, $case)
            ->and($answer->headers->get('Content-Type'))->toBe('application/problem+json', $case)
            ->and($answer->getContent())->toBe($answers['missing']->getContent(), $case);
    }
    $answers['missing']->assertExactJson([
        'type' => 'about:blank', 'title' => 'Unauthorized', 'status' => 401,
        'detail' => 'The API token is missing or not valid.', 'code' => 'token_invalid',
    ]);
});

test('revoking a token takes effect on the very next request', function () {
    withToken($this->plain, 'GET', 'self')->assertOk();
    app(ApiTokens::class)->revoke($this->token);
    withToken($this->plain, 'GET', 'self')->assertUnauthorized()->assertJsonPath('code', 'token_invalid');
});

test('messages follow the language of the token’s user', function () {
    $this->admin->forceFill(['locale' => 'fi'])->save();
    taRoute('GET', 'test-ability', fn () => 'ok', 'token-can:domains');

    withToken($this->plain, 'GET', 'test-ability')->assertForbidden()
        ->assertJsonPath('detail', __('emailsquire.api_tokens.ability', ['ability' => 'domains'], 'fi'))
        ->assertHeader('Vary', 'Accept-Language');
});

test('a user who must have a second factor and has none gets 403', function () {
    config(['emailsquire.require_two_factor' => 'admins']);
    withToken($this->plain, 'GET', 'self')->assertForbidden()->assertJsonPath('code', 'two_factor_required');

    tfaEnrol($this->admin);
    withToken($this->plain, 'GET', 'self')->assertOk();
});

test('token-can answers 403 with the missing ability', function () {
    taRoute('GET', 'test-read', fn () => 'ok', 'token-can:read');
    taRoute('GET', 'test-mailboxes', fn () => 'ok', 'token-can:mailboxes');
    taRoute('GET', 'test-sensitive', fn () => 'ok', 'token-can:forwarding:sensitive');

    withToken($this->plain, 'GET', 'test-read')->assertOk();
    withToken($this->plain, 'GET', 'test-mailboxes')->assertOk();
    $answer = withToken($this->plain, 'GET', 'test-sensitive')->assertForbidden()
        ->assertHeader('Content-Type', 'application/problem+json')
        ->assertJsonPath('code', 'token_ability')->assertJsonPath('ability', 'forwarding:sensitive');
    expect($answer->json('detail'))->toContain('forwarding:sensitive');
});

test('token-can refuses a request without a token', function () {
    Route::get('api/v1/test-no-token', fn () => 'ok')->middleware('token-can:read');

    $this->actingAs($this->admin)->getJson('/api/v1/test-no-token')->assertForbidden()->assertJsonPath('code', 'token_ability');
});

test('the current token is known during its own request and forgotten after it', function () {
    taRoute('GET', 'test-current', fn () => ['id' => app(CurrentApiToken::class)->get()?->id]);

    withToken($this->plain, 'GET', 'test-current')->assertOk()->assertJsonPath('id', $this->token->id);
    expect(app(CurrentApiToken::class)->get())->toBeNull();
});

test('a token makes 120 requests a minute, and another token has its own count', function () {
    $this->freezeTime();
    foreach (range(1, 120) as $n) {
        withToken($this->plain, 'GET', 'self')->assertOk();
    }
    withToken($this->plain, 'GET', 'self')->assertTooManyRequests()
        ->assertJsonPath('code', 'too_many_requests')->assertHeader('Retry-After', '60');

    withToken(ApiToken::factory()->create(['user_id' => $this->admin->id]), 'GET', 'self')->assertOk();
    $this->travel(61)->seconds();
    withToken($this->plain, 'GET', 'self')->assertOk();
});

test('a token makes 30 writes a minute, and may still read after them', function () {
    $this->freezeTime();
    taRoute('POST', 'test-write', fn () => 'ok');
    foreach (range(1, 30) as $n) {
        withToken($this->plain, 'POST', 'test-write')->assertOk();
    }

    withToken($this->plain, 'POST', 'test-write')->assertTooManyRequests()->assertJsonPath('code', 'too_many_requests');
    withToken($this->plain, 'GET', 'self')->assertOk();
});

test('the 31st failed token in a minute from one address is 429, and a valid token still works', function () {
    $this->freezeTime();
    // Requests without a token are not guesses and count for nothing.
    foreach (range(1, 31) as $n) {
        withToken('', 'GET', 'self')->assertUnauthorized();
    }
    foreach (range(1, 30) as $n) {
        withToken("esq_wrong{$n}", 'GET', 'self')->assertUnauthorized();
    }

    withToken('esq_wrong31', 'GET', 'self')->assertTooManyRequests()
        ->assertJsonPath('code', 'too_many_requests')->assertHeader('Retry-After', '60');
    withToken($this->plain, 'GET', 'self')->assertOk();
    $this->withServerVariables(['REMOTE_ADDR' => '198.51.100.9']);
    withToken('esq_wrong32', 'GET', 'self')->assertUnauthorized();
    $this->withServerVariables(['REMOTE_ADDR' => '127.0.0.1']);
    $this->travel(61)->seconds();
    withToken('esq_wrong33', 'GET', 'self')->assertUnauthorized();
});

test('a refused token is no sign-in failure: no Failed event and nothing in the log', function () {
    Event::fake([Failed::class]);
    Log::spy();

    withToken('esq_wrong', 'GET', 'self')->assertUnauthorized();
    withToken($this->plain, 'GET', 'self')->assertOk();

    Event::assertNotDispatched(Failed::class);
    Log::shouldNotHaveReceived('channel');
    foreach (['emergency', 'alert', 'critical', 'error', 'warning', 'notice', 'info', 'debug', 'log'] as $level) {
        Log::shouldNotHaveReceived($level);
    }
});

test('a request that fails puts the token in no log line and no stack-trace argument', function (string $where) {
    $logged = [];
    Event::listen(MessageLogged::class, function (MessageLogged $e) use (&$logged) {
        $logged[] = $e->message.' '.json_encode(array_diff_key($e->context, ['exception' => 1]));
        // The app's own frames only: below the kernel is this test, which was given the token.
        foreach ($e->context['exception']->getTrace() as $frame) {
            if (($frame['class'] ?? null) === Kernel::class && $frame['function'] === 'handle') {
                break;
            }
            $logged[] = $frame['function'].' '.json_encode(array_filter($frame['args'] ?? [], is_scalar(...)));
        }
    });
    if ($where === 'guard') {
        ApiToken::retrieved(fn () => throw new RuntimeException('while finding the token'));
    } else {
        taRoute('GET', 'test-boom', fn () => throw new RuntimeException('in the controller'));
    }

    // As on a server whose php.ini keeps arguments in stack traces.
    $previous = ini_set('zend.exception_ignore_args', '0');
    try {
        $answer = withToken($this->plain, 'GET', $where === 'guard' ? 'self' : 'test-boom');
    } finally {
        ini_set('zend.exception_ignore_args', (string) $previous);
    }

    $answer->assertServerError()->assertJsonPath('code', 'server_error')->assertDontSee($this->plain);
    expect(count($logged))->toBeGreaterThan(5)
        ->and(implode("\n", $logged))->not->toContain($this->plain);
})->with(['guard', 'controller']);

test('use is recorded at most once a minute, with the address', function () {
    $this->freezeTime();
    $start = now()->startOfSecond();
    $used = fn () => ApiToken::query()->findOrFail($this->token->id);
    $updatedAt = $used()->updated_at;
    expect($used()->last_used_at)->toBeNull();

    withToken($this->plain, 'GET', 'self')->assertOk();
    expect($used()->last_used_at->equalTo($start))->toBeTrue()
        ->and($used()->last_used_ip)->toBe('127.0.0.1');

    $this->travelTo($start->copy()->addSeconds(30));
    withToken($this->plain, 'GET', 'self')->assertOk();
    expect($used()->last_used_at->equalTo($start))->toBeTrue();

    $this->travelTo($start->copy()->addSeconds(61));
    withToken($this->plain, 'GET', 'self')->assertOk();
    expect($used()->last_used_at->equalTo($start->copy()->addSeconds(61)))->toBeTrue()
        ->and($used()->updated_at->equalTo($updatedAt))->toBeTrue();
});

test('a refused token records no use', function () {
    app(ApiTokens::class)->revoke($this->token);
    withToken($this->plain, 'GET', 'self')->assertUnauthorized();

    expect(DB::table('api_tokens')->where('id', $this->token->id)->value('last_used_at'))->toBeNull();
});
