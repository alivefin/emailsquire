<?php

namespace App\OpenApi;

use Illuminate\Support\Facades\Route;

/**
 * Turns the export of the API token routes into the document an agent reads as its API reference: the
 * paths lose the `/token` prefix, which moves to the server URL, and what the console's document says
 * that is wrong for a token is replaced. A token has no session, cookie or CSRF check and no step-up
 * (so no 419 or 423), and its own 401, 403 and 429 answers. Each operation names the ability it needs,
 * read from the route's own `token-can:` middleware.
 */
final class TokenDocument
{
    public const HEADER = 'X-EmailSquire-Token';

    private const SCHEME = 'ApiToken';

    private const INFO = <<<'TXT'
The part of the EmailSquire API that an API token reaches, for scripts and AI agents. Errors are RFC 9457 `application/problem+json`: read `code`, which is stable, not the wording.

Send the token in the `X-EmailSquire-Token` header of every request. Nothing else is read: no cookie or `Authorization` header, and nothing else has to be sent with a write. Start with `GET /self`: it needs no ability and tells what the token may do (its abilities and domains) and when it expires.

What a request may do is the overlap of three things: the token's abilities (`read` always, and any of `mailboxes`, `forwarding`, `forwarding:sensitive`, `domains` and `blocked` chosen when the token was made), its domains, and the user's current role. Every operation below names its ability. A domain, mailbox or address outside the token's domains or the user's role answers 404, as one that does not exist does.

A token limited to some domains is never counted as a server admin's, even when its user is one: it is at most a manager on those domains, sees only their rows in the activity log (without account and server history), gets `server_storage: null` on the dashboard, and cannot hold the abilities `domains` and `blocked`, which need a token for all domains. Adding a domain, changing a domain's limits and blocking addresses also need a user who is a server admin, or they answer 403 `forbidden`; a DNS check needs only a manager.

Some things no token can do: deleting a domain or a mailbox, resetting a mailbox's password, welcome emails, bulk changes of mailboxes, the domains' self-service switches (they can only be read), changing DKIM keys, access, invitations and users, and the catch-all (`/forwarding/@`). A mailbox made with a token cannot be signed in to (`password_set: false`) until its password is reset in the console. If a task needs one of these, tell the user instead of looking for another way.

Limits: 120 requests a minute per token, of which 30 may be writes. Over them is 429 `too_many_requests` with a `Retry-After` header (seconds). Domain names in the examples are `example.org`.
TXT;

    private const FORWARDING_PUT = 'Without `forwarding:sensitive` a token may only change the forwarding of an address that is not a mailbox, and only add targets on domains it reaches (targets that are already there may stay); anything else is 403 `forwarding_sensitive`. The catch-all (`/forwarding/@`) is not available to tokens. With `forwarding:sensitive`, a mailbox may be forwarded too: send `keep_copy: true` to keep a copy in it, or `redirect_mailbox: true` to confirm that its mail goes only to the targets; neither is 422 `redirect_not_confirmed`.';

    private const FORWARDING_DELETE = 'Removes every forwarding row of the address at once, with no body and no confirmation step; 404 when it has none. The catch-all (`/forwarding/@`) is not available to tokens. Without `forwarding:sensitive` a token may not do this for a mailbox\'s address (403 `forwarding_sensitive`); with it, it may, and the mailbox then simply receives its own mail, with nothing forwarded and no copy sent on.';

    /** One line for every operation, "METHOD /path" => summary. An operation without one stops the export. */
    private const SUMMARIES = [
        'GET /self' => 'What this token may do',
        'GET /dashboard' => 'Counts, nearly full mailboxes and recent activity',
        'GET /search' => 'Find domains and addresses by text',
        'GET /addresses' => 'List mailboxes and forwarding addresses',
        'GET /audit-log' => 'List the activity log',
        'GET /domains' => 'List domains',
        'POST /domains' => 'Add a domain',
        'GET /domains/names' => 'List the names of the domains the token reaches',
        'GET /domains/{domain}/settings' => 'Read the limits of a domain',
        'PATCH /domains/{domain}/settings' => 'Change the limits of a domain',
        'GET /domains/{domain}/dns' => 'Read the latest DNS check of a domain',
        'POST /domains/{domain}/dns/recheck' => 'Ask for a new DNS check of a domain',
        'GET /domains/{domain}/dkim' => 'List the DKIM keys of a domain',
        'GET /domains/{domain}/self-service' => 'Read the self-service switches of a domain',
        'GET /domains/{domain}/addresses/check' => 'Check whether an address is free',
        'GET /domains/{domain}/mailboxes' => 'List the mailboxes of a domain',
        'POST /domains/{domain}/mailboxes' => 'Create a mailbox',
        'GET /domains/{domain}/mailboxes/{mailbox}' => 'Read a mailbox',
        'PATCH /domains/{domain}/mailboxes/{mailbox}' => 'Change the name, quota or switches of a mailbox',
        'GET /domains/{domain}/mailboxes/{mailbox}/usage' => 'Read the storage a mailbox uses now',
        'POST /domains/{domain}/mailboxes/{mailbox}/disable' => 'Stop all sign-ins to a mailbox',
        'POST /domains/{domain}/mailboxes/{mailbox}/enable' => 'Let a disabled mailbox sign in again',
        'GET /domains/{domain}/forwarding' => 'List the forwarding of a domain',
        'PUT /domains/{domain}/forwarding/{local}' => 'Set where an address forwards its mail',
        'DELETE /domains/{domain}/forwarding/{local}' => 'Remove the forwarding of an address',
        'GET /blocked-addresses' => 'List blocked addresses',
        'POST /blocked-addresses' => 'Block an address',
        'DELETE /blocked-addresses/{address}' => 'Unblock an address',
    ];

    /** What an operation does that its controller leaves out. */
    private const NOTES = [
        'POST /domains/{domain}/mailboxes/{mailbox}/disable' => 'Swaps the mailbox\'s password for one nobody knows, so every sign-in fails (IMAP, SMTP and the rest), and tries to end the connections it has open (best effort: if the mail server cannot be asked, they stay until they close). The old password is kept for `enable`. Mail to the address keeps arriving and waits in the mailbox: that is the difference from `receiving: false` in PATCH, which stops the mailbox receiving mail (and needs the server\'s optional `enabled` column). Disabling a disabled mailbox does nothing. Answers 204.',
        'POST /domains/{domain}/mailboxes/{mailbox}/enable' => 'Puts the kept password back, so signing in works again. Enabling a mailbox that is not disabled does nothing. Answers 204.',
    ];

    /** What the controllers' own descriptions say that is true only for the console, replaced in every description at once. Each must match something. */
    private const REPLACEMENTS = [
        ' (GET /audit-log/actors lists them)' => '',
        "\n(GET /audit-log/actors lists them)" => '',
        "\n(the 201 entry is added by App\\OpenApi\\ApiDocumentTransformer)" => '',
        ', translated by the SPA' => '',
        "follows the console's\ndomain rules" => 'follows the domain name rules',
        "the console's pending and active keys" => 'the pending and active keys',
        'as a stable value the console words in its own language: ' => '',
        '`mailbox` a mailbox owner in the portal.' => '`mailbox` a mailbox owner.',
        'a server admin sees every row' => 'a token for all domains of a server admin sees every row, any other token, a limited one always, only the rows of its domains',
        'Anyone else sees the rows of the domains they have a role on, without account and server' => 'Those rows are without account and server',
        '`server_storage` is for server admins only (null for anyone else).' => '`server_storage` is the server\'s disk, for a token for all domains of a server admin only; any other token, a limited one always, gets null.',
        "anyone but a server admin sees only their domains' rows,\nwithout account and server history." => "any token but a server admin's for all domains sees only the rows of its domains,\nwithout account and server history.",
        'The domain name' => 'The domain name, such as `example.org`',
        "What happened on the user's domains" => 'What happened on the domains the token reaches',
        "outside the user's domains gives an\nempty page" => "outside the token's domains gives an\nempty page",
        'an empty page when unknown or not yours.' => 'an empty page when unknown or not reached by the token.',
        'Figures for the domains the user has a role on' => 'Figures for the domains the token reaches (not the user\'s totals, when the token is limited)',
    ];

    /** Keys whose empty value is an empty JSON object, which PHP's arrays cannot tell from an empty list. */
    private const OBJECTS = ['additionalProperties', 'properties', 'content', 'schemas', 'securitySchemes', 'paths', 'components', 'responses'];

    /**
     * @param  array<mixed>  $spec  the export of the routes under /api/v1/token
     * @return array<string, mixed>
     */
    public static function from(array $spec): array
    {
        $abilities = self::abilities();

        $spec['info'] = ['title' => 'EmailSquire API for tokens', 'version' => self::text(self::map($spec['info'] ?? null)['version'] ?? null, '0.1.0'), 'description' => self::INFO];
        $spec['servers'] = [['url' => '/api/v1/token']];
        $components = self::map($spec['components'] ?? null);
        $components['securitySchemes'] = [self::SCHEME => [
            'type' => 'apiKey',
            'in' => 'header',
            'name' => self::HEADER,
            'description' => 'An API token made in the console, on the profile page. It is shown once, when it is made.',
        ]];
        $components['schemas'] = self::schemas(self::map($components['schemas'] ?? null));
        $spec['components'] = $components;
        $spec['security'] = [[self::SCHEME => []]];

        $paths = [];
        foreach (self::map($spec['paths'] ?? null) as $path => $operations) {
            $path = '/'.ltrim(substr($path, strlen('/token')), '/');
            foreach (self::map($operations) as $method => $operation) {
                $paths[$path][$method] = self::operation(self::map($operation), $path, $method, $abilities[strtoupper($method).' '.$path] ?? null);
            }
        }
        $spec['paths'] = $paths;

        return self::map(self::objects(json_decode(self::scrub((string) json_encode($spec)), true, 512, JSON_THROW_ON_ERROR)));
    }

    /** @return array<string, mixed> $value when it is an array, else none */
    private static function map(mixed $value): array
    {
        /** @var array<string, mixed> */
        return is_array($value) ? $value : [];
    }

    private static function text(mixed $value, string $default = ''): string
    {
        return is_string($value) ? $value : $default;
    }

    /** Puts back the empty objects that decoding into arrays made lists. */
    private static function objects(mixed $value, string $key = ''): mixed
    {
        if (! is_array($value)) {
            return $value;
        }
        if ($value === [] && in_array($key, self::OBJECTS, true)) {
            return new \stdClass;
        }
        foreach ($value as $name => $item) {
            $value[$name] = self::objects($item, (string) $name);
        }

        return $value;
    }

    /**
     * "METHOD /path" => the ability the route's own `token-can:` middleware asks for.
     *
     * @return array<string, string>
     */
    private static function abilities(): array
    {
        $abilities = [];
        foreach (Route::getRoutes()->getRoutes() as $route) {
            if (! str_starts_with($route->uri(), 'api/v1/token/')) {
                continue;
            }
            foreach ($route->gatherMiddleware() as $middleware) {
                if (is_string($middleware) && str_starts_with($middleware, 'token-can:')) {
                    foreach (array_diff($route->methods(), ['HEAD', 'OPTIONS']) as $method) {
                        $abilities[$method.' /'.substr($route->uri(), strlen('api/v1/token/'))] = substr($middleware, strlen('token-can:'));
                    }
                }
            }
        }

        return $abilities;
    }

    /**
     * @param  array<string, mixed>  $operation
     * @return array<string, mixed>
     */
    private static function operation(array $operation, string $path, string $method, ?string $ability): array
    {
        $key = strtoupper($method).' '.$path;
        $summary = self::SUMMARIES[$key] ?? throw new \LogicException("The token document has no summary for $key.");
        $needs = match ($ability) {
            null => 'Needs no ability: any token may ask.',
            'read' => 'Needs the ability `read`, which every token has.',
            default => "Needs the ability `$ability`.",
        };
        // What the controller wrote as its summary or description stays, as description.
        $written = array_filter([self::text($operation['summary'] ?? null), self::NOTES[$key] ?? null, self::text($operation['description'] ?? null), $ability === 'forwarding' ? ($method === 'put' ? self::FORWARDING_PUT : self::FORWARDING_DELETE) : null, $needs]);
        $operation['summary'] = $summary;
        $operation['description'] = implode("\n\n", $written);

        $operation['parameters'] = array_map(fn (mixed $parameter) => self::map($parameter) + (match (true) {
            self::map($parameter)['in'] !== 'path' => [],
            self::map($parameter)['name'] === 'local' => ['description' => 'The part of the address before the `@`, such as `sales`. Never `@`: the catch-all is not available to tokens, and a `local` with an `@` is a 404.'],
            self::map($parameter)['name'] === 'address' => ['description' => 'The blocked address, such as `spam@example.net`.'],
            default => [],
        }), array_values(self::map($operation['parameters'] ?? null)));

        $given = self::map($operation['responses'] ?? null);
        /** @var array<int, array<string, mixed>> $responses */
        $responses = [];
        foreach ($given as $code => $response) {
            if (! in_array((int) $code, [419, 423], true)) {
                $responses[(int) $code] = self::map($response);
            }
        }
        $problem = $responses[401]['content'] ?? null;
        foreach ($responses as $code => $response) {
            // Scramble's own placeholders for a response it read from a resource class.
            $description = self::text($response['description'] ?? null);
            if ($description === '' || preg_match('/^`\w+Resource`$/', $description) === 1) {
                $responses[$code]['description'] = match ($code) {
                    201 => 'Created',
                    202 => 'Accepted',
                    default => 'OK',
                };
            }
        }

        $forwarding = $ability === 'forwarding';
        $responses[401]['description'] = 'The token is missing, unknown, expired or revoked, its user is deactivated, or tokens are turned off for the user (`token_invalid`: one answer for all of these, so it tells nothing of which). It goes in the `'.self::HEADER.'` header; a cookie or `Authorization` header is not read.';
        $responses[403] = ['description' => self::forbidden($ability, $path, $method, $forwarding), 'content' => $problem];
        $responses[429] = ['description' => self::throttled($path === '/domains/{domain}/dns/recheck'), 'content' => $problem];
        if (isset($responses[404])) {
            $responses[404]['description'] = self::notFound(self::text($responses[404]['description'] ?? null), $forwarding);
        }
        if (isset($responses[422]) && ($responses[422]['description'] ?? null) === 'Validation failed') {
            $responses[422]['description'] = 'Validation failed (`validation_failed`): `errors` names the fields';
        }
        if (isset($responses[503])) {
            $responses[503]['description'] = 'The mail server could not tell the storage in use (`usage_unavailable`)';
        }
        if ($method === 'post' && $path === '/domains/{domain}/mailboxes') {
            $responses[422]['description'] = self::text($responses[422]['description'] ?? null).', or a `password` is sent (`errors.password`: not accepted)';
            $responses[201]['content'] = ['application/json' => ['schema' => ['allOf' => [
                ['$ref' => '#/components/schemas/MailboxResource'],
                ['type' => 'object', 'properties' => ['password_set' => ['type' => 'boolean', 'enum' => [false], 'description' => 'Always `false`: nobody can sign in to the mailbox until its password is reset in the console.']], 'required' => ['password_set']],
            ]]]];
            $operation['description'] = "Creates a mailbox that receives mail at once. A token neither sends nor receives a password: sending `password` is a 422, and the answer is the mailbox with `password_set: false`. Nobody can sign in to it until somebody resets its password in the console.\n\n".$needs;
        }
        ksort($responses);
        $operation['responses'] = $responses;

        return $operation;
    }

    private static function forbidden(?string $ability, string $path, string $method, bool $forwarding): string
    {
        $reasons = [];
        if ($ability !== null && $ability !== 'read') {
            $reasons[] = "`token_ability`: the token lacks the ability `$ability` (`ability` names it); the user has to make a token that has it";
        }
        // The policies answer 404 to a domain out of reach and 403 only to a role that may read but not write.
        $role = match (true) {
            $ability === 'blocked', $ability === 'domains' && $path !== '/domains/{domain}/dns/recheck' => 'the user is not a server admin (a token limited to some domains is never a server admin\'s)',
            in_array($ability, ['mailboxes', 'forwarding', 'domains'], true) => 'the user\'s role on the domain is viewer, and only admins and managers write',
            default => null,
        };
        if ($role !== null) {
            $reasons[] = "`forbidden`: $role";
        }
        if ($forwarding) {
            $reasons[] = '`forwarding_sensitive`: the token lacks `forwarding:sensitive` and '.($method === 'put'
                ? 'the address is a mailbox, or `targets` adds an address on a domain the token does not reach (a domain of this server out of its reach is refused like an outside one; targets already there may stay)'
                : 'the address is a mailbox');
        }
        $reasons[] = '`two_factor_required`: the user must first set up two-factor authentication in the console, which the server requires of them';

        return 'Not allowed: '.implode('; ', $reasons);
    }

    private static function notFound(string $description, bool $forwarding): string
    {
        if ($description !== 'Not found') {
            return $description;
        }

        return 'Not found (`not_found`): it does not exist, or is outside the token\'s domains or the user\'s role (one answer for both)'
            .($forwarding ? ', or `local` contains an `@`' : '');
    }

    private static function throttled(bool $dnsCheck): string
    {
        return 'Too many requests (`too_many_requests`, with `Retry-After` in seconds): more than 120 requests a minute with this token, or more than 30 writes (any method but GET) a minute; or more than 30 requests a minute from one IP address with a token that is unknown, expired or revoked (a request with no token at all is not counted)'
            .($dnsCheck ? '; or a DNS check asked for less than a minute after the last one on the domain, whoever asked' : '');
    }

    /**
     * @param  array<string, mixed>  $schemas
     * @return array<string, mixed>
     */
    private static function schemas(array $schemas): array
    {
        if (isset($schemas['StoreTokenMailboxRequest'])) {
            // A token does not send a password: the route refuses one.
            $mailbox = self::map($schemas['StoreTokenMailboxRequest']);
            $properties = self::map($mailbox['properties'] ?? null);
            unset($properties['password']);
            foreach (['local' => 'The part of the new address before the `@`, such as `anna`; it is saved in lowercase.', 'display_name' => 'A name shown for the mailbox, up to 100 characters.', 'quota_bytes' => 'The storage limit in bytes, from 1 MiB to 1 TiB.'] as $field => $description) {
                $properties[$field] = ['description' => $description] + self::map($properties[$field] ?? null);
            }
            $mailbox['properties'] = $properties;
            $mailbox['description'] = 'A new mailbox. `password` is not accepted (422, `errors.password`): the mailbox gets a random password nobody sees.';
            $schemas['StoreTokenMailboxRequest'] = $mailbox;
        }
        if (isset($schemas['Problem'])) {
            // No token route answers 410, and a 403 `token_ability` names the ability.
            $problem = self::map($schemas['Problem']);
            $properties = self::map($problem['properties'] ?? null);
            unset($properties['state']);
            $properties['ability'] = ['type' => 'string', 'enum' => ['mailboxes', 'forwarding', 'domains', 'blocked'], 'description' => 'On 403 `token_ability`: the ability the token lacks.'];
            $problem['properties'] = $properties;
            $schemas['Problem'] = $problem;
        }

        return $schemas;
    }

    /** Applies REPLACEMENTS; one that matches nothing means a description was reworded and console wording may be back. */
    private static function scrub(string $json): string
    {
        foreach (self::REPLACEMENTS as $from => $to) {
            $search = substr((string) json_encode($from), 1, -1);
            if (! str_contains($json, $search)) {
                throw new \LogicException('The token document\'s replacement matches nothing: '.$from);
            }
            $json = str_replace($search, substr((string) json_encode($to), 1, -1), $json);
        }

        return $json;
    }
}
