<?php

namespace App\Auth;

use App\Models\ApiToken;

/**
 * The API token that signed this request in, set by ApiTokenGuard; null on every other request. Bound
 * `scoped` (AppServiceProvider), so it never outlives its request.
 */
final class CurrentApiToken
{
    private ?ApiToken $token = null;

    public function set(ApiToken $token): void
    {
        $this->token = $token;
    }

    public function get(): ?ApiToken
    {
        return $this->token;
    }
}
