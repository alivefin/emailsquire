<?php

namespace App\Http\Controllers\Me;

use App\Auth\ApiTokens;
use App\Http\Controllers\Controller;
use App\Http\Requests\StoreApiTokenRequest;
use App\Http\Resources\ApiTokenResource;
use App\Mail\Notify;
use App\Models\ApiToken;
use App\Models\User;
use Illuminate\Database\Eloquent\Builder;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;
use Illuminate\Http\Response;

/**
 * The signed-in user's own API tokens (App\Auth\ApiTokens does the work). Creating one needs step-up and
 * answers its plaintext once; listing and revoking work even when the setting no longer allows tokens,
 * so they can be cleaned up.
 */
class ApiTokenController extends Controller
{
    /**
     * The user's live tokens, newest first.
     *
     * @response array{data: list<array{id: int, name: string, last_four: string, abilities: list<string>, domains: 'all'|list<string>, created_at: string|null, expires_at: string, last_used_at: string|null}>}
     */
    public function index(Request $request): JsonResponse
    {
        $tokens = $this->live($this->user($request))->orderByDesc('created_at')->orderByDesc('id')->get();

        return response()->json(['data' => $tokens->map(fn (ApiToken $t) => (new ApiTokenResource($t))->resolve($request))->all()]);
    }

    /**
     * Creates a token and answers it with its plaintext, shown only here.
     *
     * Needs step-up. `read` is always among the abilities. An email notice follows.
     *
     * @response array{token: string, api_token: array{id: int, name: string, last_four: string, abilities: list<string>, domains: 'all'|list<string>, created_at: string|null, expires_at: string, last_used_at: string|null}}
     */
    public function store(StoreApiTokenRequest $request, ApiTokens $tokens): JsonResponse
    {
        $user = $this->user($request);
        [$token, $plain] = $tokens->create($user, $request->string('name')->toString(), $request->abilities(), $request->domainList(), $request->days());
        Notify::security($user, 'api_token_created', detail: $token->name);

        return response()->json(['token' => $plain, 'api_token' => (new ApiTokenResource($token))->resolve($request)], 201)
            ->header('Cache-Control', 'no-store');
    }

    /** Revokes one of the user's live tokens. No step-up. 404 for another user's, an unknown, an already revoked or an expired one. */
    public function destroy(Request $request, ApiTokens $tokens, int $id): Response
    {
        $tokens->revoke($this->live($this->user($request))->findOrFail($id));

        return response()->noContent();
    }

    /** @return Builder<ApiToken> */
    private function live(User $user): Builder
    {
        return ApiToken::query()->where('user_id', $user->id)->whereNull('revoked_at')->where('expires_at', '>', now());
    }

    private function user(Request $request): User
    {
        $user = $request->user();

        return $user instanceof User ? $user : abort(401);
    }
}
