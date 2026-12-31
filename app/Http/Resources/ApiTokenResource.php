<?php

namespace App\Http\Resources;

use App\Auth\ApiTokens;
use App\Models\ApiToken;
use Illuminate\Http\Request;
use Illuminate\Http\Resources\Json\JsonResource;

/**
 * One of the signed-in user's API tokens, never with its plaintext or hash.
 *
 * @property ApiToken $resource
 */
class ApiTokenResource extends JsonResource
{
    public static $wrap = null;

    /** @return array{id: int, name: string, last_four: string, abilities: list<string>, domains: 'all'|list<string>, created_at: string|null, expires_at: string, last_used_at: string|null} */
    public function toArray(Request $request): array
    {
        $t = $this->resource;

        return [
            'id' => $t->id,
            'name' => $t->name,
            /** The last four characters of the token, to tell tokens apart */
            'last_four' => $t->last_four,
            'abilities' => $t->abilities,
            /** `"all"`, or the names of the listed domains that still exist (none left: an empty list, never `"all"`) */
            'domains' => $t->all_domains ? 'all' : array_values(ApiTokens::liveDomains($t)),
            'created_at' => $t->created_at?->toIso8601String(),
            'expires_at' => $t->expires_at->toIso8601String(),
            'last_used_at' => $t->last_used_at?->toIso8601String(),
        ];
    }
}
