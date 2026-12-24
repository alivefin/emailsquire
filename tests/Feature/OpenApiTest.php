<?php

use App\OpenApi\TokenDocument;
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

function tokenSpecText(): string
{
    return (string) file_get_contents(base_path('clients/agent/emailsquire/reference/openapi.json'));
}

function tokenSpec(): array
{
    return json_decode(tokenSpecText(), true, 512, JSON_THROW_ON_ERROR);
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

/** Pest's `not->toContain(a, b)` passes when one needle is missing; this checks each. */
function expectNoneOf(string $haystack, array $needles, string $where = ''): void
{
    foreach ($needles as $needle) {
        expect(str_contains($haystack, $needle))->toBeFalse("$where contains `$needle`");
    }
}

test('the token document has exactly the token routes, under the token server', function () {
    $spec = tokenSpec();
    $expected = array_map(fn (string $key) => str_replace(' ', ' /', $key), array_keys(TokenRoutes::ABILITIES));
    $actual = array_keys(tokenOperations($spec));
    sort($expected);
    sort($actual);

    expect($actual)->toBe($expected)
        ->and($spec['servers'])->toBe([['url' => '/api/v1/token']])
        ->and($spec['security'])->toBe([['ApiToken' => []]])
        ->and($spec['components']['securitySchemes']['ApiToken'])->toMatchArray(['type' => 'apiKey', 'in' => 'header', 'name' => 'X-EmailSquire-Token']);
});

test('both documents keep their empty objects objects', function (string $text) {
    // Decoded into objects, so that {} and [] differ.
    $walk = function (mixed $value, string $key) use (&$walk): void {
        if (in_array($key, ['additionalProperties', 'properties', 'content', 'schemas', 'securitySchemes', 'paths', 'components', 'responses'], true)) {
            expect(is_array($value))->toBeFalse("`$key` is a list");
        }
        foreach (is_object($value) ? get_object_vars($value) : (is_array($value) ? $value : []) as $name => $item) {
            $walk($item, (string) $name);
        }
    };
    $walk(json_decode($text, false, 512, JSON_THROW_ON_ERROR), '');
})->with([
    'console' => fn () => (string) file_get_contents(base_path('resources/js/api/openapi.json')),
    'token' => fn () => tokenSpecText(),
]);

test('the token document has no session answers, and every operation answers a bad token', function () {
    foreach (tokenOperations(tokenSpec()) as $key => $operation) {
        $codes = array_keys($operation['responses']);
        foreach ([419, 423] as $code) {
            expect(in_array($code, $codes, false))->toBeFalse("$key answers $code");
        }
        expect($operation['responses']['401']['description'])->toContain('token_invalid');
        expect($operation['responses']['429']['description'])->toContain('too_many_requests')->toContain('120')->toContain('30')->toContain('with no token at all is not counted');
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
        $forbidden = $operation['responses']['403']['description'];
        if ($ability === null) {
            expect($key)->toBe('GET /self');
            expect($operation['description'])->toContain('no ability');
            expect($forbidden)->not->toContain('token_ability')->not->toContain('`forbidden`');

            continue;
        }
        expect($operation['description'])->toContain("`$ability`");
        // Every token can read, and a read policy only ever answers 404: neither 403 can happen.
        if ($ability === 'read') {
            expect($forbidden)->not->toContain('token_ability')->not->toContain('`forbidden`');
        } else {
            expect($forbidden)->toContain('token_ability')->toContain("`$ability`")->toContain('`forbidden`');
        }
    }
});

test('the token document says what a token cannot do', function () {
    $operations = tokenOperations(tokenSpec());
    $create = $operations['POST /domains/{domain}/mailboxes'];
    $schemas = tokenSpec()['components']['schemas'];

    expect($schemas['StoreTokenMailboxRequest']['properties'])->not->toHaveKey('password')
        ->and($create['requestBody']['content']['application/json']['schema']['$ref'])->toBe('#/components/schemas/StoreTokenMailboxRequest')
        ->and($create['description'])->toContain('password_set')
        ->and($create['responses']['201']['content']['application/json']['schema']['allOf'][1]['properties']['password_set']['enum'])->toBe([false])
        ->and($operations['PUT /domains/{domain}/forwarding/{local}']['responses']['403']['description'])->toContain('forwarding_sensitive')
        ->and($operations['DELETE /domains/{domain}/forwarding/{local}']['responses']['403']['description'])->toContain('forwarding_sensitive')
        ->and($operations['PUT /domains/{domain}/forwarding/{local}']['description'])->toContain('catch-all');

    expectNoneOf(tokenSpecText(), ['step_up', 'csrf', 'session', 'confirm-password', '\/auth\/', 'actors', 'SPA', 'ApiDocumentTransformer', 'portal', 'passkey', 'backend plan', 'Not signed in'], 'the token document');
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

    expect($fresh)->toBe(tokenSpecText())
        ->and(Artisan::call('emailsquire:openapi', ['--token' => true, '--module' => 'x', '--output' => '/dev/null']))->not->toBe(0);
});

test('the mailbox path parameter is the local part, a string, in both documents', function (array $spec, string $prefix) {
    $found = 0;
    foreach ($spec['paths'] as $path => $methods) {
        foreach ($methods as $operation) {
            foreach ($operation['parameters'] ?? [] as $parameter) {
                if ($parameter['in'] === 'path' && $parameter['name'] === 'mailbox') {
                    $found++;
                    expect($parameter['schema']['type'])->toBe('string')
                        ->and($parameter['description'])->toContain('local part');
                }
            }
        }
    }
    expect($found)->toBeGreaterThanOrEqual(5);
})->with([
    'console' => fn () => [openApiSpec(), ''],
    'token' => fn () => [tokenSpec(), ''],
]);

test('the 422 answers name the codes the claims and the forwarding can give', function () {
    foreach ([openApiSpec(), tokenSpec()] as $spec) {
        $paths = $spec['paths'];
        $mailbox = $paths['/domains/{domain}/mailboxes']['post']['responses']['422']['description'];
        $forwarding = $paths['/domains/{domain}/forwarding/{local}']['put']['responses']['422']['description'];
        foreach (['blocked', 'exists_mailbox', 'exists_forwarding', 'domain_limit'] as $code) {
            expect($mailbox)->toContain("`$code`");
        }
        foreach (['blocked', 'redirect_not_confirmed', 'validation_failed'] as $code) {
            expect($forwarding)->toContain("`$code`");
        }
        $body = $spec['components']['schemas']['PutForwardingRequest']['properties'];
        expect($body['keep_copy']['description'])->toContain('no copy is kept')
            ->and($body['redirect_mailbox']['description'])->toContain('redirect_not_confirmed');
    }
});

test('every query parameter of the token operations is described, and fixed values are enums', function () {
    $enums = ['/addresses' => ['type' => ['all', 'mailbox', 'forward']], '/domains/{domain}/forwarding' => ['kind' => ['all', 'local', 'external']], '/domains/{domain}/mailboxes' => ['status' => ['all', 'active', 'disabled', 'full'], 'sort' => ['asc', 'desc']]];
    $seen = 0;
    foreach (tokenSpec()['paths'] as $path => $methods) {
        foreach ($methods as $method => $operation) {
            foreach ($operation['parameters'] ?? [] as $parameter) {
                if ($parameter['in'] !== 'query') {
                    continue;
                }
                $seen++;
                expect(trim($parameter['description'] ?? ''))->not->toBe('', "$method $path `{$parameter['name']}` has no description");
                $fixed = $enums[$path][$parameter['name']] ?? null;
                if ($fixed !== null) {
                    expect($parameter['schema']['enum'])->toBe($fixed);
                    expect($parameter['description'])->toContain('read as');
                }
            }
        }
    }
    expect($seen)->toBe(32);
});

test('what a limited token cannot be or see is said, not the console admin\'s view', function () {
    $spec = tokenSpec();
    $operations = tokenOperations($spec);

    expect($spec['info']['description'])->toContain('limited to some domains is never counted as a server admin')
        ->toContain('need a token for all domains')
        ->toContain('self-service switches')->toContain('welcome emails')->toContain('bulk');
    expect($operations['GET /audit-log']['description'])->toContain('a limited one always')->toContain('`api_token.*`');
    expect($operations['GET /dashboard']['description'])->toContain('a limited one always');
    expectNoneOf(json_encode($operations['GET /audit-log']).json_encode($operations['GET /dashboard']), ['server admins only', 'Anyone else sees'], 'the audit log and dashboard');
});

test('the 403 lists `forbidden` only where a policy can answer it, with its reason', function () {
    $operations = tokenOperations(tokenSpec());
    $forbidden = fn (string $key): string => $operations[$key]['responses']['403']['description'];

    expect($forbidden('GET /domains'))->not->toContain('`forbidden`')
        ->and($forbidden('GET /domains/{domain}/mailboxes'))->not->toContain('`forbidden`')
        ->and($forbidden('GET /domains/{domain}/forwarding'))->not->toContain('`forbidden`')
        ->and($forbidden('POST /domains/{domain}/mailboxes'))->toContain('role on the domain is viewer')
        ->and($forbidden('PUT /domains/{domain}/forwarding/{local}'))->toContain('role on the domain is viewer')
        ->and($forbidden('POST /domains/{domain}/dns/recheck'))->toContain('role on the domain is viewer')
        ->and($forbidden('POST /domains'))->toContain('not a server admin')
        ->and($forbidden('PATCH /domains/{domain}/settings'))->toContain('not a server admin')
        ->and($forbidden('POST /blocked-addresses'))->toContain('not a server admin')
        ->and($forbidden('DELETE /blocked-addresses/{address}'))->toContain('not a server admin');
});

test('the problem schema names the ability and leaves out the invitation state', function () {
    $problem = tokenSpec()['components']['schemas']['Problem']['properties'];

    expect($problem)->toHaveKey('ability')->not->toHaveKey('state')
        ->and($problem['ability']['description'])->toContain('token_ability')
        ->and(openApiSpec()['components']['schemas']['Problem']['properties'])->toHaveKey('state');
});

test('every token operation has a one-line summary, and disable and enable say what they do', function () {
    $operations = tokenOperations(tokenSpec());
    foreach ($operations as $key => $operation) {
        expect(trim($operation['summary'] ?? ''))->not->toBe('', "$key has no summary");
        expect($operation['summary'])->not->toContain("\n");
    }
    expect($operations['POST /domains/{domain}/mailboxes/{mailbox}/disable']['description'])->toContain('keeps arriving')->toContain('`receiving: false`')
        ->and($operations['POST /domains/{domain}/mailboxes/{mailbox}/enable']['description'])->toContain('kept password');
});

test('the token export stops on an operation without a summary', function () {
    $spec = ['info' => [], 'paths' => ['/token/nowhere' => ['get' => ['responses' => ['401' => ['description' => '', 'content' => []]]]]], 'components' => ['schemas' => []]];

    expect(fn () => TokenDocument::from($spec))->toThrow(LogicException::class, 'has no summary for GET /nowhere');
});

test('the token export stops on a replacement that matches nothing', function () {
    // /self has a summary, but the tiny spec holds none of the console wording the replacements look for.
    $spec = ['info' => [], 'paths' => ['/token/self' => ['get' => ['responses' => ['401' => ['description' => '', 'content' => []]]]]], 'components' => ['schemas' => []]];

    expect(fn () => TokenDocument::from($spec))->toThrow(LogicException::class, 'replacement matches nothing');
});

test('removing forwarding is described as removing, not as setting', function () {
    $operations = tokenOperations(tokenSpec());
    $delete = json_encode($operations['DELETE /domains/{domain}/forwarding/{local}']);
    $put = json_encode($operations['PUT /domains/{domain}/forwarding/{local}']);

    expectNoneOf($delete, ['keep_copy', 'redirect_mailbox', 'redirect_not_confirmed', 'only add targets'], 'DELETE forwarding');
    expect($delete)->toContain('at once')->toContain('no confirmation')->toContain('forwarding_sensitive')
        ->and($put)->toContain('keep_copy')->toContain('redirect_not_confirmed');
});

test('the token document speaks of the token\'s domains, not the user\'s', function () {
    $text = tokenSpecText();

    expectNoneOf($text, ["on the user's domains", 'domains the user has a role on', 'outside the user\'s domains', 'not yours'], 'the token document');
    expect(tokenSpec()['components']['schemas']['StoreTokenMailboxRequest']['properties']['quota_bytes']['description'])->toContain('1 TiB');
});
