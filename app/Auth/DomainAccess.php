<?php

namespace App\Auth;

use App\MailServer\Models\Domain;
use App\Models\ApiToken;
use App\Models\DomainGrant;
use App\Models\User;

/**
 * The one source of a console user's role on a guide domain (backend plan §6). A server admin is
 * `admin` on every domain; anyone else has the role their `domain_grants` row gives, or none. A user
 * who is not active has no role anywhere.
 *
 * On a request signed in with an API token that is limited to certain domains, the answers about the
 * token's own user are cut to those domains: no role elsewhere, never a server admin, and `manager`
 * where a server admin would be `admin`. When none of the domains is left, that is no domain, not all.
 *
 * Bound `scoped`: the grants are read once per request and forgotten when it ends (AppServiceProvider),
 * so a grant removed between two requests is gone on the second one.
 */
class DomainAccess
{
    /** @var array<int, array<int, 'manager'|'viewer'>> user id => (domain id => role) */
    private array $grants = [];

    /** @var array{0: ApiToken, 1: list<int>}|null the limited token last asked about, and the domain ids it reaches */
    private ?array $tokenDomains = null;

    public function isServerAdmin(User $u): bool
    {
        return $u->is_server_admin && $u->isActive() && $this->tokenLimit($u) === null;
    }

    /** @return 'admin'|'manager'|'viewer'|null */
    public function role(User $u, Domain $d): ?string
    {
        return $this->roleForId($u, $d->id);
    }

    /** @return 'admin'|'manager'|'viewer'|null by guide `virtual_domains.id` */
    public function roleForId(User $u, int $domainId): ?string
    {
        if (! $u->isActive()) {
            return null;
        }

        $limit = $this->tokenLimit($u);
        if ($limit !== null && ! in_array($domainId, $limit, true)) {
            return null;
        }
        if ($u->is_server_admin) {
            return $limit === null ? 'admin' : 'manager';
        }

        return $this->grants($u)[$domainId] ?? null;
    }

    public function scope(User $u): DomainScope
    {
        if (! $u->isActive()) {
            return DomainScope::only([]);
        }

        $limit = $this->tokenLimit($u);
        if ($u->is_server_admin) {
            return $limit === null ? DomainScope::all() : DomainScope::only($limit);
        }
        $ids = array_keys($this->grants($u));

        return DomainScope::only($limit === null ? $ids : array_intersect($ids, $limit));
    }

    /** Mailbox and forwarding writes: admins and managers. */
    public function canWrite(User $u, Domain $d): bool
    {
        return in_array($this->role($u, $d), ['admin', 'manager'], true);
    }

    /** Grants and invitations: admins, and managers while `emailsquire.managers_can_share` is on. */
    public function canShare(User $u, Domain $d): bool
    {
        return match ($this->role($u, $d)) {
            'admin' => true,
            'manager' => config()->boolean('emailsquire.managers_can_share'),
            default => false,
        };
    }

    /** Drops what this request read of $u's grants, so a grant written meanwhile (Grants) is seen. */
    public function forget(User $u): void
    {
        unset($this->grants[$u->id]);
    }

    /**
     * The domain ids this request's API token limits $u to, or null for no limit: there is no token, it
     * is another user's or it reaches all domains. CurrentApiToken is asked every time, because the token
     * may be set after the first question; only the ids of that very token are remembered.
     *
     * @return list<int>|null
     */
    private function tokenLimit(User $u): ?array
    {
        $token = app(CurrentApiToken::class)->get();
        if ($token === null || $token->user_id !== $u->id || $token->all_domains) {
            return null;
        }
        if ($this->tokenDomains === null || $this->tokenDomains[0] !== $token) {
            $this->tokenDomains = [$token, array_keys(ApiTokens::liveDomains($token))];
        }

        return $this->tokenDomains[1];
    }

    /**
     * The user's grants that still point at the domain they were given on: a grant whose guide row is
     * gone, or now carries another name (an id reused outside the console), grants nothing.
     *
     * @return array<int, 'manager'|'viewer'>
     */
    private function grants(User $u): array
    {
        if (isset($this->grants[$u->id])) {
            return $this->grants[$u->id];
        }

        $rows = DomainGrant::query()->where('user_id', $u->id)->get(['domain_id', 'domain_name', 'role']);
        $names = [];
        foreach ($rows as $grant) {
            $names[$grant->domain_id] = $grant->domain_name;
        }
        $unchanged = Domain::unchanged($names);

        $grants = [];
        foreach ($rows as $grant) {
            if (isset($unchanged[$grant->domain_id]) && in_array($grant->role, DomainGrant::ROLES, true)) {
                $grants[$grant->domain_id] = $grant->role;
            }
        }

        return $this->grants[$u->id] = $grants;
    }
}
