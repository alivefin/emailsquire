<?php

use App\Http\Controllers\Token\MailboxController;
use App\Http\Middleware\RequireTokenAbility;
use Illuminate\Auth\Middleware\Authorize;
use Illuminate\Routing\Route as LaravelRoute;
use Illuminate\Support\Facades\Route;
use Tests\Support\AuthorizationMatrix as Matrix;
use Tests\Support\TokenRoutes;

/** @return array<string, LaravelRoute> "METHOD uri" (without $prefix) => route */
function trRoutes(string $prefix): array
{
    $routes = [];
    foreach (Route::getRoutes()->getRoutes() as $route) {
        if (str_starts_with($route->uri(), $prefix)) {
            foreach (array_diff($route->methods(), ['HEAD']) as $method) {
                $routes[$method.' '.substr($route->uri(), strlen($prefix))] = $route;
            }
        }
    }

    return $routes;
}

/** @return list<string> $route's middleware that starts with $prefix */
function trMiddleware(LaravelRoute $route, string $prefix): array
{
    return array_values(array_filter($route->gatherMiddleware(), fn (string $m) => str_starts_with($m, $prefix)));
}

test('the token routes are exactly these, each with its ability', function () {
    $actual = array_map(fn (LaravelRoute $r) => trMiddleware($r, 'token-can:'), trRoutes('api/v1/token/'));
    $expected = array_map(fn (?string $ability) => $ability === null ? [] : ["token-can:{$ability}"], TokenRoutes::ABILITIES);
    ksort($actual);
    ksort($expected);

    expect($actual)->toBe($expected);
});

test('every token route but self does what its console twin does, behind the same policy and without step-up', function () {
    $console = trRoutes('api/v1/');
    foreach (trRoutes('api/v1/token/') as $key => $route) {
        if ($key === 'GET self') {
            continue;
        }
        $twin = $console[$key];
        $own = $key === 'POST domains/{domain}/mailboxes';

        expect(trMiddleware($twin, 'can:'))->toHaveCount(1, $key)
            ->and(trMiddleware($route, 'can:'))->toBe(trMiddleware($twin, 'can:'), $key)
            ->and(trMiddleware($twin, 'step-up'))->toBe([], $key)
            ->and($route->getActionName())->toBe($own ? MailboxController::class.'@store' : $twin->getActionName(), $key)
            ->and($route->enforcesScopedBindings())->toBe($twin->enforcesScopedBindings(), $key);
    }
});

test('the ability is checked last, after the policy, so a domain out of reach stays a 404', function () {
    // After a request, when the router knows the aliases and priorities.
    withToken('', 'GET', 'self')->assertUnauthorized();
    foreach (trRoutes('api/v1/token/') as $key => $route) {
        if ($key === 'GET self') {
            continue;
        }
        $names = array_map(fn (string $m) => explode(':', $m)[0], app('router')->gatherRouteMiddleware($route));

        expect(array_slice($names, -2))->toBe([Authorize::class, RequireTokenAbility::class], $key);
    }
});

test('a token with one ability gets 403 token_ability on every write that needs another', function (string $ability) {
    $admin = Matrix::seed()['admin'];
    config(['emailsquire.api_tokens' => 'everyone']);
    $token = TokenRoutes::token($admin, [$ability]);

    foreach (TokenRoutes::writes() as $key => $needed) {
        if ($needed === $ability) {
            continue;
        }
        [$method, $uri] = explode(' ', $key, 2);
        $answer = withToken($token, $method, TokenRoutes::uri($uri, 'a.org'), Matrix::body(Matrix::routes()[$key], 'a.org'));

        expect($answer->status())->toBe(403, $key)
            ->and($answer->json('code'))->toBe('token_ability', $key)
            ->and($answer->json('ability'))->toBe($needed, $key);
    }
})->with(['read', 'mailboxes', 'forwarding', 'domains', 'blocked']);

test('a token without the ability still gets 404 for a write on a domain out of reach', function () {
    $admin = Matrix::seed()['admin'];
    config(['emailsquire.api_tokens' => 'everyone']);

    withToken(TokenRoutes::token($admin, ['read'], [Matrix::A_ID]), 'PUT', 'domains/b.org/forwarding/jack', ['targets' => ['john@b.org']])
        ->assertNotFound()->assertJsonPath('code', 'not_found');
});
