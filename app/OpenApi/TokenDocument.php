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

Some things no token can do: deleting a domain or a mailbox, resetting a mailbox's password, DKIM keys, access and users, and the catch-all (`/forwarding/@`). A mailbox made with a token cannot be signed in to (`password_set: false`) until its password is reset in the console. If a task needs one of these, tell the user instead of looking for another way.

Limits: 120 requests a minute per token, of which 30 may be writes. Over them is 429 `too_many_requests` with a `Retry-After` header (seconds). Domain names in the examples are `example.org`.
TXT;

    private const FORWARDING = 'Without `forwarding:sensitive` a token may only change the forwarding of an address that is not a mailbox, and only add targets on domains it reaches (targets that are already there may stay); anything else is 403 `forwarding_sensitive`. The catch-all (`/forwarding/@`) is not available to tokens.';

    /** What the controllers' own descriptions say that is true only for the console, replaced in every description at once. */
    private const REPLACEMENTS = [
        ' (GET /audit-log/actors lists them)' => '',
        "\n(GET /audit-log/actors lists them)" => '',
        "the console's pending and active keys" => 'the pending and active keys',
        'as a stable value the console words in its own language: ' => '',
        "\n(the 201 entry is added by App\\OpenApi\\ApiDocumentTransformer)" => '',
        ', translated by the SPA' => '',
        "follows the console's\ndomain rules" => 'follows the domain name rules',
        'The mailbox ID' => 'The mailbox\'s local part: `anna` for anna@example.org',
        'The domain name' => 'The domain name, such as `example.org`',
    ];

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

        return self::map(json_decode(self::scrub((string) json_encode($spec)), true, 512, JSON_THROW_ON_ERROR));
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
        $needs = match ($ability) {
            null => 'Needs no ability: any token may ask.',
            'read' => 'Needs the ability `read`, which every token has.',
            default => "Needs the ability `$ability`.",
        };
        $operation['description'] = trim(self::text($operation['description'] ?? null)."\n\n".($ability === 'forwarding' ? self::FORWARDING."\n\n" : '').$needs);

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
        $responses[403] = ['description' => self::forbidden($ability, $method, $forwarding), 'content' => $problem];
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
            $operation['description'] = trim("Creates a mailbox that receives mail at once. A token neither sends nor receives a password: sending `password` is a 422, and the answer is the mailbox with `password_set: false`. Nobody can sign in to it until somebody resets its password in the console.\n\n".$needs);
            unset($operation['summary']);
        }
        ksort($responses);
        $operation['responses'] = $responses;

        return $operation;
    }

    private static function forbidden(?string $ability, string $method, bool $forwarding): string
    {
        $reasons = [];
        if ($ability !== null && $ability !== 'read') {
            $reasons[] = "`token_ability`: the token lacks the ability `$ability` (`ability` names it); the user has to make a token that has it";
        }
        if ($ability !== null) {
            $reasons[] = '`forbidden`: the user\'s role does not allow it'.($ability === 'read' ? '' : ' (checked before the ability, so a domain out of reach is a 404 first)');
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
        return 'Too many requests (`too_many_requests`, with `Retry-After` in seconds): more than 120 requests a minute with this token, or more than 30 writes (any method but GET) a minute; or, for a request whose token is missing or wrong, more than 30 such requests a minute from the IP address'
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
            $mailbox['properties'] = $properties;
            $mailbox['description'] = 'A new mailbox. `password` is not accepted (422, `errors.password`): the mailbox gets a random password nobody sees.';
            $schemas['StoreTokenMailboxRequest'] = $mailbox;
        }

        return $schemas;
    }

    private static function scrub(string $json): string
    {
        foreach (self::REPLACEMENTS as $from => $to) {
            $json = str_replace(substr((string) json_encode($from), 1, -1), substr((string) json_encode($to), 1, -1), $json);
        }

        return $json;
    }
}
