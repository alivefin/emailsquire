<?php

namespace App\Http\Controllers\Token;

use App\Auth\ApiTokens;
use App\Auth\CurrentApiToken;
use App\Http\Controllers\Controller;
use Illuminate\Auth\AuthenticationException;
use Illuminate\Http\JsonResponse;

/** What the API token in use may do, so a script or agent can ask before it tries. */
class SelfController extends Controller
{
    /**
     * The token's name, abilities, domains (`all`, or the names of those that still exist), expiry and user.
     *
     * @response array{name: string, abilities: list<string>, domains: "all"|list<string>, expires_at: string, user: array{name: string, email: string}}
     */
    public function __invoke(CurrentApiToken $current): JsonResponse
    {
        $token = $current->get();
        $user = $token?->user;
        if ($token === null || $user === null) {
            throw new AuthenticationException('Unauthenticated.', ['token']);
        }

        return response()->json([
            'name' => $token->name,
            'abilities' => $token->abilities,
            'domains' => $token->all_domains ? 'all' : array_values(ApiTokens::liveDomains($token)),
            'expires_at' => $token->expires_at->toIso8601String(),
            'user' => ['name' => $user->name, 'email' => $user->email],
        ]);
    }
}
