<?php

use App\Models\AuditEntry;
use Tests\Support\AuthorizationMatrix as Matrix;
use Tests\Support\TokenRoutes;

// The console's role matrix through the token routes: each principal's token, with every ability, on
// a.org and b.org, on a fresh world. Once reaching all domains, once limited to a.org.

beforeEach(function () {
    $this->principals = Matrix::seed();
    config(['emailsquire.api_tokens' => 'everyone']);
    fakeDoveadmBatch(fn (string $command) => $command === 'quotaGet'
        ? ['doveadmResponse', [['type' => 'STORAGE', 'value' => '1024', 'limit' => '5242880']]]
        : ['doveadmResponse', []]);
});

/** @return array<string, array{0: string, 1: string}> */
function tmCases(): array
{
    $cases = [];
    foreach (array_keys(TokenRoutes::limited()) as $route) {
        foreach (Matrix::PRINCIPALS as $principal) {
            $cases["{$route} as {$principal}"] = [$route, $principal];
        }
    }

    return $cases;
}

/** Sends $route with $token on both domains and expects what the matrix says of $as. */
function tmCase(string $route, string $token, string $as): void
{
    $row = Matrix::routes()[$route];
    [$method, $uri] = explode(' ', $route, 2);
    foreach (Matrix::DOMAINS as $i => $domain) {
        $query = isset($row['query']) ? '?'.http_build_query($row['query']) : '';
        $body = Matrix::body($row, $domain);
        unset($body['password']); // refused on the token route (TokenMailboxTest)
        $response = withToken($token, $method, TokenRoutes::uri($uri, $domain).$query, $body);

        $expected = $row['expect'][$as][$i];
        expect($response->status())->toBe($expected, "{$route} as {$as} on {$domain}: ".$response->getContent());
        if ($expected === 403 || $expected === 404) {
            expect($response->json('code'))->toBe($expected === 403 ? 'forbidden' : 'not_found', "{$route} as {$as} on {$domain}");
        }
    }
}

it('answers a token for all domains as the role matrix says of its user', function (string $route, string $principal) {
    tmCase($route, TokenRoutes::token($this->principals[$principal]), $principal);
})->with(tmCases());

it('answers a token limited to a.org as its user there, and a server admin’s as a manager’s', function (string $route, string $principal) {
    tmCase($route, TokenRoutes::token($this->principals[$principal], domains: [Matrix::A_ID]), $principal === 'admin' ? 'manager' : $principal);
})->with(tmCases());

it('shows a limited token nothing of the other domain in lists, search, the dashboard and the audit log', function () {
    foreach (['a.org', 'b.org'] as $domain) {
        AuditEntry::query()->create([
            'occurred_at' => now(), 'actor_type' => 'cli', 'actor_id' => 'root', 'action' => 'mailbox.create',
            'object_type' => 'mailbox', 'object_key' => "john@{$domain}", 'domain_name' => $domain,
        ]);
    }
    $all = TokenRoutes::token($this->principals['admin']);
    $limited = TokenRoutes::token($this->principals['admin'], domains: [Matrix::A_ID]);

    foreach (['domains', 'domains/names', 'addresses', 'search?q=.org', 'search?q=john', 'dashboard', 'audit-log', 'blocked-addresses'] as $uri) {
        // The other domain is there to be seen: a token for all domains shows it.
        expect(withToken($all, 'GET', $uri)->assertOk()->getContent())->toContain('b.org')
            ->and(withToken($limited, 'GET', $uri)->assertOk()->getContent())->toContain('a.org')->not->toContain('b.org');
    }
});

it('answers a limited token on another domain byte for byte as on one that does not exist', function () {
    $limited = TokenRoutes::token($this->principals['admin'], domains: [Matrix::A_ID]);

    foreach (array_keys(TokenRoutes::limited()) as $route) {
        [$method, $uri] = explode(' ', $route, 2);
        if (! str_contains($uri, '{domain}')) {
            continue;
        }
        $hidden = withToken($limited, $method, TokenRoutes::uri($uri, 'b.org'));
        $missing = withToken($limited, $method, TokenRoutes::uri($uri, 'nowhere.org'));

        expect($hidden->status())->toBe(404, $route)
            ->and($hidden->getContent())->toBe($missing->getContent(), $route);
    }
});
