<?php

use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\Route;
use Tests\Support\TokenRoutes;

function openApiSpec(): array
{
    return json_decode((string) file_get_contents(base_path('resources/js/api/openapi.json')), true, 512, JSON_THROW_ON_ERROR);
}

test('passkey request bodies describe WebAuthn JSON credentials', function (string $path, string $field, bool $registration) {
    $credential = openApiSpec()['paths'][$path]['post']['requestBody']['content']['application/json']['schema']['properties'][$field];

    expect($credential['required'] ?? [])->toBe(['id', 'rawId', 'type', 'response'])
        ->and($credential['properties']['id']['type'])->toBe('string')
        ->and($credential['properties']['rawId']['type'])->toBe('string')
        ->and($credential['properties']['type']['enum'])->toBe(['public-key'])
        ->and($credential['properties']['authenticatorAttachment']['type'])->toBe(['string', 'null'])
        ->and($credential['properties']['clientExtensionResults']['additionalProperties'])->toBe([]);

    $response = $credential['properties']['response'];
    $required = $registration ? ['clientDataJSON', 'attestationObject'] : ['clientDataJSON', 'authenticatorData', 'signature'];
    expect($response['required'])->toBe($required);
    foreach ($required as $name) {
        expect($response['properties'][$name]['type'])->toBe('string');
    }
    if ($registration) {
        expect($response['properties']['transports']['type'])->toBe('array')
            ->and($response['properties']['transports']['items']['type'])->toBe('string');
    } else {
        expect($response['properties']['userHandle']['type'])->toBe(['string', 'null']);
    }
})->with([
    'registration' => ['/me/passkeys', 'credential', true],
    'passwordless' => ['/auth/passkey', 'credential', false],
    'two-factor' => ['/auth/two-factor-challenge', 'passkey', false],
    'step-up' => ['/auth/confirm-password', 'passkey', false],
]);

test('the exported spec lists every api route, without the modules’ and the API tokens’', function () {
    $paths = openApiSpec()['paths'];
    $missing = [];
    foreach (Route::getRoutes() as $route) {
        $uri = $route->uri();
        if (! str_starts_with($uri, 'api/v1/') || str_starts_with($uri, 'api/v1/modules/') || str_starts_with($uri, 'api/v1/token/') || $uri === 'api/v1/auth/csrf') {
            continue;
        }
        $path = '/'.substr($uri, strlen('api/v1/'));
        foreach (array_diff($route->methods(), ['HEAD', 'OPTIONS']) as $method) {
            if (! isset($paths[$path][strtolower($method)])) {
                $missing[] = "$method $path";
            }
        }
    }

    expect($missing)->toBe([])
        ->and(array_filter(array_keys($paths), fn (string $path) => str_starts_with($path, '/token/')))->toBe([]);
});

test('MailboxResource is fully typed in the spec', function () {
    $spec = openApiSpec();
    $keys = array_keys($spec['components']['schemas']['MailboxResource']['properties']);
    sort($keys);
    $expected = ['local', 'address', 'display_name', 'quota_bytes', 'quota_is_default', 'status', 'used_bytes', 'usage_checked_at', 'forwarding_count', 'receiving', 'sendonly'];
    sort($expected);
    expect($keys)->toBe($expected);

    foreach ($spec['components']['schemas'] as $name => $schema) {
        if ($name === 'MailboxResource') {
            continue;
        }
        expect(array_keys($schema['properties'] ?? []))->not->toContain('password', "schema $name");
    }
    foreach ($spec['paths'] as $path => $methods) {
        foreach ($methods as $method => $op) {
            $json = json_encode($op['responses'] ?? []);
            if (str_contains($json, '"password"') && ! str_ends_with($path, '/password')) {
                $this->fail("$method $path exposes password in a response");
            }
        }
    }
});

test('the committed spec is current', function () {
    $tmp = tempnam(sys_get_temp_dir(), 'openapi');
    Artisan::call('emailsquire:openapi', ['path' => $tmp]);
    $fresh = file_get_contents($tmp);
    unlink($tmp);

    expect($fresh)->toBe(file_get_contents(base_path('resources/js/api/openapi.json')));
});

test('the spec documents the conflict, origin and throttle problems the API really returns', function () {
    $paths = openApiSpec()['paths'];
    $expected = [
        'post /domains' => [409],
        'post /blocked-addresses' => [409],
        'post /domains/{domain}/mailboxes' => [409],
        'patch /domains/{domain}/mailboxes/{mailbox}' => [409],
        'delete /domains/{domain}/mailboxes/{mailbox}' => [409],
        'post /domains/{domain}/mailboxes/{mailbox}/password' => [409],
        'post /domains/{domain}/mailboxes/{mailbox}/disable' => [409],
        'post /domains/{domain}/mailboxes/{mailbox}/enable' => [409],
        'post /domains/{domain}/mailboxes/bulk' => [409],
        'post /domains/{domain}/mailboxes/{mailbox}/welcome' => [429],
        'put /domains/{domain}/forwarding/{local}' => [409],
        'delete /domains/{domain}/forwarding/{local}' => [409],
        'post /auth/login' => [403, 422, 429],
        'post /auth/setup' => [403, 422, 429],
        'post /auth/logout' => [401, 403],
        'post /auth/confirm-password' => [401, 403, 422, 429],
        'delete /domains/{domain}' => [423],
        'patch /domains/{domain}/access/{user}' => [409, 423],
        'delete /domains/{domain}/access/{user}' => [423],
        'post /auth/two-factor-challenge' => [403, 422, 429],
        'post /auth/forgot-password' => [403, 422, 429],
        'post /auth/reset-password' => [403, 422, 429],
        'post /auth/logout-all' => [401, 403, 429],
        'put /me/password' => [401, 403, 422, 429],
        'put /portal/password' => [401, 403, 422, 429, 503],
        'post /me/two-factor' => [401, 409, 423],
        'get /me/two-factor/setup' => [401, 404, 409, 423],
        'post /me/two-factor/confirm' => [401, 404, 409, 422, 423],
        'delete /me/two-factor' => [401, 409, 423],
        'get /me/recovery-codes' => [401, 404, 423],
        'post /me/recovery-codes' => [401, 404, 423],
        'get /me/passkeys' => [401],
        'post /me/passkeys/options' => [401, 422, 423, 429],
        'post /me/passkeys' => [401, 422, 423, 429],
        'patch /me/passkeys/{id}' => [401, 404, 422],
        'delete /me/passkeys/{id}' => [401, 404, 409, 423],
        'get /dashboard' => [403],
        'post /domains/{domain}/dkim/generate' => [409, 423],
        'post /domains/{domain}/dkim/inspect' => [409, 423],
        'post /domains/{domain}/dkim/{selector}/activate' => [404, 409, 422, 423],
        'post /domains/{domain}/dkim/{selector}/retire' => [404, 409, 423],
    ];

    $missing = [];
    foreach ($expected as $operation => $codes) {
        [$method, $path] = explode(' ', $operation, 2);
        foreach ($codes as $code) {
            $response = $paths[$path][$method]['responses'][(string) $code] ?? null;
            if (($response['content']['application/problem+json']['schema']['$ref'] ?? null) !== '#/components/schemas/Problem') {
                $missing[] = "{$operation} {$code}";
            }
        }
    }

    expect($missing)->toBe([]);
});

test('every state-changing operation documents the 419 csrf problem', function () {
    $missing = [];
    foreach (openApiSpec()['paths'] as $path => $operations) {
        foreach ($operations as $method => $operation) {
            if (! in_array($method, ['post', 'put', 'patch', 'delete'], true)) {
                continue;
            }
            $ref = $operation['responses']['419']['content']['application/problem+json']['schema']['$ref'] ?? null;
            if ($ref !== '#/components/schemas/Problem') {
                $missing[] = "{$method} {$path}";
            }
        }
    }

    expect($missing)->toBe([]);
});

test('every step-up route documents the 423 step_up_required problem', function () {
    $paths = openApiSpec()['paths'];
    $stepUp = collect(Route::getRoutes()->getRoutes())
        ->filter(fn ($route) => in_array('step-up', $route->gatherMiddleware(), true));
    expect($stepUp)->not->toBeEmpty();

    $missing = [];
    foreach ($stepUp as $route) {
        $path = '/'.substr($route->uri(), strlen('api/v1/'));
        foreach (array_diff($route->methods(), ['HEAD', 'OPTIONS']) as $method) {
            $response = $paths[$path][strtolower($method)]['responses']['423'] ?? null;
            if (($response['content']['application/problem+json']['schema']['$ref'] ?? null) !== '#/components/schemas/Problem'
                || ! str_contains($response['description'] ?? '', 'step_up_required')) {
                $missing[] = "{$method} {$path}";
            }
        }
    }

    expect($missing)->toBe([]);
});

test('the spec documents two_factor_required on gated routes only, and the two-factor login answer', function () {
    $paths = openApiSpec()['paths'];

    expect($paths['/dashboard']['get']['responses']['403']['description'])->toContain('two_factor_required')
        ->and($paths['/domains/{domain}']['delete']['responses']['403']['description'])->toContain('two_factor_required');
    foreach (['/me' => 'get', '/me/two-factor/setup' => 'get', '/me/recovery-codes' => 'get', '/auth/confirm-password' => 'post'] as $path => $method) {
        expect($paths[$path][$method]['responses']['403']['description'] ?? '')->not->toContain('two_factor_required');
    }

    $login = $paths['/auth/login']['post']['responses']['200']['content']['application/json']['schema'];
    expect($login['anyOf'])->toHaveCount(3)
        ->and($login['anyOf'][0]['required'])->toContain('kind', 'two_factor', 'two_factor_required', 'locale')
        ->and($login['anyOf'][0]['properties']['kind']['enum'])->toBe(['console'])
        ->and($login['anyOf'][1])->toBe(['type' => 'object', 'properties' => ['kind' => ['type' => 'string', 'enum' => ['mailbox']]], 'required' => ['kind']])
        ->and($login['anyOf'][2]['properties']['two_factor']['enum'])->toBe([true]);
});

test('the setup answer is the me payload or the pending two-factor sign-in, as a console login is without its kind', function () {
    $paths = openApiSpec()['paths'];
    $setup = $paths['/auth/setup']['post']['responses']['200']['content']['application/json']['schema'];
    $login = $paths['/auth/login']['post']['responses']['200']['content']['application/json']['schema'];
    $console = $login['anyOf'][0];
    unset($console['properties']['kind']);
    $console['required'] = array_values(array_diff($console['required'], ['kind']));

    expect($setup['anyOf'])->toBe([$console, $login['anyOf'][2]])
        ->and(array_keys($paths['/auth/setup']['post']['responses']))->toBe([200, 403, 419, 422, 429]);
});

test('the portal routes document their 401', function () {
    $responses = openApiSpec()['paths']['/portal/me']['get']['responses'];

    expect(array_keys($responses))->toBe([200, 401])
        ->and($responses['401']['description'])->toContain('session_expired')
        ->and($responses['200']['content']['application/json']['schema']['required'])
        ->toBe(['address', 'domain', 'domain_unicode', 'quota_bytes', 'used_bytes', 'self_service', 'managers', 'support_contact', 'client_settings']);
});

test('the welcome email answers 202 Queued.', function () {
    $responses = openApiSpec()['paths']['/domains/{domain}/mailboxes/{mailbox}/welcome']['post']['responses'];

    expect($responses['202']['description'])->toBe('Queued.')
        ->and($responses['202'])->not->toHaveKey('content');
});

test('the login body documents the mailbox flag, and its 429 the per-IP mailbox cap', function () {
    $spec = openApiSpec();
    $login = $spec['paths']['/auth/login']['post'];
    $ref = $login['requestBody']['content']['application/json']['schema']['$ref'];
    $body = $spec['components']['schemas'][substr($ref, strlen('#/components/schemas/'))];

    expect($body['properties']['mailbox']['type'])->toBe('boolean')
        ->and($body['properties']['mailbox']['description'])->toContain('console')
        ->and($body['required'])->toBe(['email', 'password'])
        ->and($login['responses']['429']['description'])->toContain('30 a minute per IP address');
});

function tokenSpec(): array
{
    return json_decode((string) file_get_contents(base_path('clients/agent/emailsquire/reference/openapi.json')), true, 512, JSON_THROW_ON_ERROR);
}

/** "METHOD /path" of every operation in the token document. */
function tokenOperations(array $spec): array
{
    $operations = [];
    foreach ($spec['paths'] as $path => $methods) {
        foreach ($methods as $method => $operation) {
            $operations[strtoupper($method).' '.$path] = $operation;
        }
    }

    return $operations;
}

test('the token document has exactly the token routes, under the token server', function () {
    $spec = tokenSpec();
    $expected = array_map(fn (string $key) => preg_replace('/^(\w+) /', '$1 /', $key), array_keys(TokenRoutes::ABILITIES));
    $actual = array_keys(tokenOperations($spec));
    sort($expected);
    sort($actual);

    expect($actual)->toBe($expected)
        ->and($spec['servers'])->toBe([['url' => '/api/v1/token']])
        ->and($spec['security'])->toBe([['ApiToken' => []]])
        ->and($spec['components']['securitySchemes'])->toBe(['ApiToken' => ['type' => 'apiKey', 'in' => 'header', 'name' => 'X-EmailSquire-Token', 'description' => $spec['components']['securitySchemes']['ApiToken']['description']]]);
});

test('the token document has no session answers, and every operation answers a bad token', function () {
    foreach (tokenOperations(tokenSpec()) as $key => $operation) {
        $codes = array_keys($operation['responses']);
        expect($codes)->not->toContain(419, 423, "$key");
        expect($operation['responses']['401']['description'])->toContain('token_invalid');
        expect($operation['responses']['429']['description'])->toContain('too_many_requests', '120', '30');
    }
});

test('each token operation names the ability its route needs, from the route itself', function () {
    $abilities = [];
    foreach (Route::getRoutes() as $route) {
        if (! str_starts_with($route->uri(), 'api/v1/token/')) {
            continue;
        }
        foreach ($route->gatherMiddleware() as $middleware) {
            if (is_string($middleware) && str_starts_with($middleware, 'token-can:')) {
                foreach (array_diff($route->methods(), ['HEAD']) as $method) {
                    $abilities[$method.' /'.substr($route->uri(), strlen('api/v1/token/'))] = substr($middleware, strlen('token-can:'));
                }
            }
        }
    }

    foreach (tokenOperations(tokenSpec()) as $key => $operation) {
        $ability = $abilities[$key] ?? null;
        if ($ability === null) {
            expect($key)->toBe('GET /self');
            expect($operation['description'])->toContain('no ability');
            expect($operation['responses']['403']['description'])->not->toContain('token_ability');

            continue;
        }
        expect($operation['description'])->toContain("`$ability`");
        // Every token can read, so a read has no ability to lack.
        $ability === 'read'
            ? expect($operation['responses']['403']['description'])->not->toContain('token_ability')
            : expect($operation['responses']['403']['description'])->toContain('token_ability', "`$ability`");
    }
});

test('the token document says what a token cannot do', function () {
    $operations = tokenOperations(tokenSpec());
    $spec = json_encode(tokenSpec());
    $create = $operations['POST /domains/{domain}/mailboxes'];

    expect(tokenSpec()['components']['schemas']['StoreTokenMailboxRequest']['properties'])->not->toHaveKey('password')
        ->and($create['requestBody']['content']['application/json']['schema']['$ref'])->toBe('#/components/schemas/StoreTokenMailboxRequest')
        ->and($create['description'])->toContain('password_set')
        ->and($create['responses']['201']['content']['application/json']['schema']['allOf'][1]['properties']['password_set']['enum'])->toBe([false])
        ->and($operations['PUT /domains/{domain}/forwarding/{local}']['responses']['403']['description'])->toContain('forwarding_sensitive')
        ->and($operations['DELETE /domains/{domain}/forwarding/{local}']['responses']['403']['description'])->toContain('forwarding_sensitive')
        ->and($operations['PUT /domains/{domain}/forwarding/{local}']['description'])->toContain('catch-all')
        ->and($spec)->not->toContain('step_up', 'csrf', 'session', 'confirm-password', '\/auth\/', 'actors', 'SPA', 'ApiDocumentTransformer', 'portal', 'passkey');
});

test('the token document is self-contained: every reference resolves and every component is used', function () {
    $spec = tokenSpec();
    $used = [];
    array_walk_recursive($spec['paths'], function ($value, $key) use (&$used) {
        if ($key === '$ref') {
            $used[$value] = true;
        }
    });
    // A component may be used by another one.
    $changed = true;
    while ($changed) {
        $changed = false;
        foreach ($spec['components']['schemas'] as $name => $schema) {
            if (! isset($used["#/components/schemas/$name"])) {
                continue;
            }
            array_walk_recursive($schema, function ($value, $key) use (&$used, &$changed) {
                if ($key === '$ref' && ! isset($used[$value])) {
                    $used[$value] = true;
                    $changed = true;
                }
            });
        }
    }
    $defined = array_map(fn (string $name) => "#/components/schemas/$name", array_keys($spec['components']['schemas']));

    expect(array_diff(array_keys($used), $defined))->toBe([])
        ->and(array_diff($defined, array_keys($used)))->toBe([]);
});

test('the committed token document is current, and --token refuses --module', function () {
    $tmp = tempnam(sys_get_temp_dir(), 'openapi');
    expect(Artisan::call('emailsquire:openapi', ['--token' => true, '--output' => $tmp]))->toBe(0);
    $fresh = file_get_contents($tmp);
    unlink($tmp);

    expect($fresh)->toBe(file_get_contents(base_path('clients/agent/emailsquire/reference/openapi.json')))
        ->and(Artisan::call('emailsquire:openapi', ['--token' => true, '--module' => 'x', '--output' => '/dev/null']))->not->toBe(0);
});
