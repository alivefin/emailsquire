<?php

namespace App\Auth;

use App\MailServer\AuditLog;
use App\MailServer\Exceptions\ApiTokensDisabled;
use App\MailServer\Exceptions\Conflict;
use App\MailServer\Models\Domain;
use App\Models\ApiToken;
use App\Models\ApiTokenDomain;
use App\Models\User;
use Illuminate\Auth\AuthenticationException;
use Illuminate\Support\Facades\DB;
use Illuminate\Validation\ValidationException;
use InvalidArgumentException;

/**
 * The only creator, finder and revoker of `api_tokens`: limited bearer tokens of a console user.
 *
 * A token is `esq_` and 32 random bytes, base64url without padding (47 characters); only its SHA-256
 * is stored, so the plaintext exists once, in create()'s answer. Every write audits in its transaction
 * (object type `user`, key the owner's email, no domain); no row holds the plaintext or the hash.
 * Whether tokens exist at all is `emailsquire.api_tokens`: `admins` (server admins), `everyone`, or
 * `off`, which any other value also means. A user has at most LIMIT live tokens.
 */
class ApiTokens
{
    public const LIMIT = 10;

    public const PREFIX = 'esq_';

    /** The reasons revokeAllFor() takes: something other than the user's own revoke() ended their tokens. */
    private const REASONS = ['sessions_ended', 'two_factor_reset'];

    public function __construct(private readonly AuditLog $audit) {}

    /** Whether $user may have tokens now: active, and permitted by the setting. */
    public function allowedFor(User $user): bool
    {
        if (! $user->isActive()) {
            return false;
        }

        return match (config('emailsquire.api_tokens')) {
            'everyone' => true,
            'admins' => $user->is_server_admin === true,
            default => false,
        };
    }

    /**
     * Creates a token for $user that expires in $days days and answers it with its plaintext, which
     * is not kept anywhere. `read` is always among the abilities, which are stored in canonical order.
     * $domains lists the guide domains it reaches, null for all of them.
     *
     * The domains are locked first, shared and in id order, as every write that adds rows under a domain
     * does: a delete either waits and then removes the new rows too, or went first, and the answer is the
     * validation's own 422 for a domain that does not exist.
     *
     * The owner's row is locked FOR UPDATE before the live tokens are counted, so two requests cannot
     * both take the last place. At the limit: 409 `token_limit`. $user is the user as the request signed
     * them in. What a change that committed while we waited for the lock did to their tokens holds for
     * this one too: 403 `api_tokens_disabled` when they may have none any more, and when their password or
     * role is another one now, 401 `unauthenticated`, because that change ended their sessions as well.
     *
     * @param  list<string>  $abilities
     * @param  list<Domain>|null  $domains
     * @return array{0: ApiToken, 1: string}
     *
     * @throws ApiTokensDisabled
     * @throws AuthenticationException
     * @throws Conflict
     * @throws ValidationException
     */
    public function create(User $user, string $name, array $abilities, ?array $domains, int $days): array
    {
        $unknown = array_diff($abilities, ApiToken::ABILITIES);
        if ($unknown !== []) {
            throw new InvalidArgumentException('Unknown API token ability: '.implode(', ', $unknown));
        }
        $abilities = array_values(array_filter(
            ApiToken::ABILITIES,
            fn (string $a): bool => $a === 'read' || in_array($a, $abilities, true),
        ));
        $plain = self::PREFIX.rtrim(strtr(base64_encode(random_bytes(32)), '+/', '-_'), '=');

        $token = DB::transaction(function () use ($user, $name, $abilities, $domains, $days, $plain): ApiToken {
            $domains = $domains === null ? null : $this->lockDomains($domains);
            $owner = User::query()->whereKey($user->getKey())->lockForUpdate()->firstOrFail();
            // The fresh row decides: a deactivation or demotion that committed while we waited for the lock.
            if (! $this->allowedFor($owner)) {
                throw new ApiTokensDisabled;
            }
            // A model that was only just saved may lack is_server_admin; the column's default is false.
            if ($owner->password !== $user->password || $owner->is_server_admin !== ($user->is_server_admin === true)) {
                throw new AuthenticationException;
            }
            if (ApiToken::query()->where('user_id', $owner->id)->whereNull('revoked_at')->where('expires_at', '>', now())->count() >= self::LIMIT) {
                throw new Conflict('token_limit', __('emailsquire.api_tokens.limit', ['max' => self::LIMIT]));
            }

            $token = new ApiToken;
            $token->forceFill([
                'user_id' => $owner->id,
                'name' => $name,
                'token_hash' => hash('sha256', $plain),
                'last_four' => substr($plain, -4),
                'abilities' => $abilities,
                'all_domains' => $domains === null,
                'expires_at' => now()->addDays($days),
            ])->save();
            foreach ($domains ?? [] as $domain) {
                ApiTokenDomain::query()->create(['api_token_id' => $token->id, 'domain_id' => $domain->id, 'domain_name' => $domain->name]);
            }

            $this->audit->record('api_token.created', 'user', $owner->email, null, [
                'name' => $name,
                'abilities' => $abilities,
                'domains' => $domains === null ? 'all' : array_map(fn (Domain $d): string => $d->name, $domains),
                'expires_at' => $token->expires_at->toIso8601String(),
            ]);

            return $token;
        });

        return [$token, $plain];
    }

    /** The live token whose plaintext is $plain, when its user may still have tokens; otherwise null. */
    public function find(#[\SensitiveParameter] string $plain): ?ApiToken
    {
        $token = ApiToken::query()->where('token_hash', hash('sha256', $plain))->first();
        if ($token === null || ! $token->isLive()) {
            return null;
        }
        $user = $token->user;

        return $user !== null && $this->allowedFor($user) ? $token : null;
    }

    /**
     * The domains listed on $token that still count, by name: one whose guide row is gone or now carries
     * another name counts for nothing, as with grants. For a token without `all_domains`.
     *
     * @return array<int, string> domain id => name
     */
    public static function liveDomains(ApiToken $token): array
    {
        $names = [];
        foreach ($token->domains()->orderBy('domain_name')->get() as $row) {
            $names[$row->domain_id] = $row->domain_name;
        }

        return Domain::unchanged($names);
    }

    /** Revokes $token for the reason `user` and audits it; does nothing when it is already revoked. */
    public function revoke(ApiToken $token): void
    {
        DB::transaction(function () use ($token): void {
            // Reread under the lock: a concurrent revoke must not write a second audit row.
            $locked = ApiToken::query()->whereKey($token->getKey())->lockForUpdate()->first();
            if ($locked === null || $locked->revoked_at !== null) {
                return;
            }
            $this->end($locked, 'user', null);
        });
        // The row may be gone (a deleted user); the closure tolerates that, so does this.
        if (ApiToken::query()->whereKey($token->getKey())->exists()) {
            $token->refresh();
        }
    }

    /**
     * Revokes every live token of $user for $reason (`sessions_ended` or `two_factor_reset`), one audit
     * row each in the name of $actor (null: whoever is signed in, or the command line), and answers how
     * many. Runs inside the caller's transaction when there is one.
     */
    public function revokeAllFor(User $user, string $reason, ?User $actor = null): int
    {
        if (! in_array($reason, self::REASONS, true)) {
            throw new InvalidArgumentException("Unknown API token revocation reason {$reason}.");
        }

        return DB::transaction(function () use ($user, $reason, $actor): int {
            $live = ApiToken::query()->where('user_id', $user->getKey())
                ->whereNull('revoked_at')->where('expires_at', '>', now())
                ->orderBy('id')->lockForUpdate()->get();
            foreach ($live as $token) {
                $this->end($token, $reason, $actor);
            }

            return $live->count();
        });
    }

    /**
     * The guide rows of $domains, locked in share mode; a domain that is gone or renamed is a 422.
     *
     * @param  list<Domain>  $domains
     * @return list<Domain> in id order
     */
    private function lockDomains(array $domains): array
    {
        $names = [];
        foreach ($domains as $domain) {
            $names[$domain->id] = strtolower($domain->name);
        }
        $live = [];
        foreach (Domain::query()->whereIn('id', array_keys($names))->orderBy('id')->sharedLock()->get() as $domain) {
            if (strtolower($domain->name) === $names[$domain->id]) {
                $live[] = $domain;
            }
        }
        if (count($live) !== count($names)) {
            throw ValidationException::withMessages(['domains' => [__('emailsquire.api_tokens.domains_unknown')]]);
        }

        return $live;
    }

    /** Marks a token revoked and audits it; the caller holds the row's lock inside a transaction. */
    private function end(ApiToken $token, string $reason, ?User $actor): void
    {
        $email = User::query()->whereKey($token->user_id)->value('email');
        $token->forceFill(['revoked_at' => now()])->save();
        $this->audit->record('api_token.revoked', 'user', is_string($email) ? $email : (string) $token->user_id, null, [
            'name' => $token->name,
            'reason' => $reason,
        ], $actor);
    }
}
