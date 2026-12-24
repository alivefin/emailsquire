<?php

namespace App\Http\Middleware;

use App\Auth\CurrentApiToken;
use App\Http\Problem;
use Closure;
use Illuminate\Http\Request;
use Symfony\Component\HttpFoundation\Response;

/**
 * `token-can:<ability>` on a token route: the request's API token must have the ability (one of
 * ApiToken::ABILITIES), or the answer is 403 `token_ability`, which names it. A request that no token
 * signed in is refused too.
 */
class RequireTokenAbility
{
    public function __construct(private readonly CurrentApiToken $current) {}

    /** @param  Closure(Request): Response  $next */
    public function handle(Request $request, Closure $next, string $ability): Response
    {
        if ($this->current->get()?->can($ability) !== true) {
            return Problem::response(403, 'Forbidden', trans()->string('emailsquire.api_tokens.ability', ['ability' => $ability]), 'token_ability', ['ability' => $ability]);
        }

        return $next($request);
    }
}
