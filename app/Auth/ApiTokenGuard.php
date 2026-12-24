<?php

namespace App\Auth;

use App\Models\ApiToken;
use App\Models\User;
use Illuminate\Cache\RateLimiter;
use Illuminate\Contracts\Database\Query\Builder;
use Illuminate\Http\Exceptions\ThrottleRequestsException;
use Illuminate\Http\Request;

/**
 * The `api-token` guard driver (guard `token`): signs in the user of the live API token in the
 * X-EmailSquire-Token header, for one request. It reads nothing else: no cookie, session or
 * Authorization header.
 *
 * A failed token fires no Failed event, so fail2ban never bans an address for a script with an old
 * token. Instead, 30 a minute are counted per IP address and any further failure is 429; a valid token
 * is never held up by that count.
 */
final class ApiTokenGuard
{
    public const HEADER = 'X-EmailSquire-Token';

    private const MAX_FAILURES = 30;

    /** Seconds: both the failure count's window and how often a token's use is recorded. */
    private const WINDOW = 60;

    public function __construct(
        private readonly ApiTokens $tokens,
        private readonly CurrentApiToken $current,
        private readonly RateLimiter $limiter,
    ) {}

    /** @throws ThrottleRequestsException */
    public function __invoke(Request $request): ?User
    {
        $plain = $request->header(self::HEADER);
        if (! is_string($plain) || $plain === '') {
            return null;
        }

        $token = $this->tokens->find($plain);
        if ($token === null) {
            $this->countFailure($request);

            return null;
        }

        $this->recordUse($token, $request);
        $this->current->set($token);

        return $token->user;
    }

    /** @throws ThrottleRequestsException */
    private function countFailure(Request $request): void
    {
        $key = 'api-token-fail:'.$request->ip();
        if ($this->limiter->hit($key, self::WINDOW) > self::MAX_FAILURES) {
            throw new ThrottleRequestsException('Too Many Attempts.', null, ['Retry-After' => $this->limiter->availableIn($key)]);
        }
    }

    /**
     * Notes when and from where the token was used, at most once a minute. The condition is in the
     * UPDATE too, so of several simultaneous requests one writes. `updated_at` stays as it was.
     */
    private function recordUse(ApiToken $token, Request $request): void
    {
        $before = now()->subSeconds(self::WINDOW);
        if ($token->last_used_at?->isAfter($before)) {
            return;
        }

        ApiToken::query()->whereKey($token->id)
            ->where(fn (Builder $q) => $q->whereNull('last_used_at')->orWhere('last_used_at', '<=', $before))
            ->toBase()
            ->update(['last_used_at' => now(), 'last_used_ip' => $request->ip()]);
    }
}
