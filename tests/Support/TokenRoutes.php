<?php

namespace Tests\Support;

use App\Auth\ApiTokens;
use App\MailServer\Models\Domain;
use App\Models\ApiToken;
use App\Models\User;

/** The API token routes as data, shared by TokenRoutesTest (which compares them with the router) and TokenMatrixTest. */
final class TokenRoutes
{
    /** Every route under /api/v1/token, "METHOD uri" => the ability it needs; `self` alone needs none. */
    public const ABILITIES = [
        'GET self' => null,
        'GET dashboard' => 'read', 'GET search' => 'read', 'GET addresses' => 'read', 'GET audit-log' => 'read',
        'GET domains' => 'read', 'GET domains/names' => 'read',
        'GET domains/{domain}/settings' => 'read', 'GET domains/{domain}/dns' => 'read',
        'GET domains/{domain}/dkim' => 'read', 'GET domains/{domain}/self-service' => 'read',
        'GET domains/{domain}/addresses/check' => 'read',
        'GET domains/{domain}/mailboxes' => 'read', 'GET domains/{domain}/mailboxes/{mailbox}' => 'read',
        'GET domains/{domain}/mailboxes/{mailbox}/usage' => 'read',
        'GET domains/{domain}/forwarding' => 'read', 'GET blocked-addresses' => 'read',
        'POST domains/{domain}/mailboxes' => 'mailboxes', 'PATCH domains/{domain}/mailboxes/{mailbox}' => 'mailboxes',
        'POST domains/{domain}/mailboxes/{mailbox}/disable' => 'mailboxes',
        'POST domains/{domain}/mailboxes/{mailbox}/enable' => 'mailboxes',
        'PUT domains/{domain}/forwarding/{local}' => 'forwarding', 'DELETE domains/{domain}/forwarding/{local}' => 'forwarding',
        'POST domains' => 'domains', 'PATCH domains/{domain}/settings' => 'domains', 'POST domains/{domain}/dns/recheck' => 'domains',
        'POST blocked-addresses' => 'blocked', 'DELETE blocked-addresses/{address}' => 'blocked',
    ];

    /** @return array<string, string> the routes that need an ability, with it */
    public static function limited(): array
    {
        return array_filter(self::ABILITIES);
    }

    /** @return array<string, string> the routes that change something, with their ability */
    public static function writes(): array
    {
        return array_filter(self::limited(), fn (string $ability) => $ability !== 'read');
    }

    /**
     * A new token's plaintext; $domains null reaches all domains.
     *
     * @param  list<string>  $abilities
     * @param  list<int>|null  $domains  guide domain ids
     */
    public static function token(User $user, array $abilities = ApiToken::ABILITIES, ?array $domains = null): string
    {
        $limit = $domains === null ? null : array_values(Domain::query()->whereIn('id', $domains)->get()->all());

        return app(ApiTokens::class)->create($user, 'Laptop', $abilities, $limit, 30)[1];
    }

    /** The matrix's url of $uri, as withToken() takes it. */
    public static function uri(string $uri, string $domain): string
    {
        return substr(AuthorizationMatrix::url($uri, $domain, []), strlen('/api/v1/'));
    }
}
