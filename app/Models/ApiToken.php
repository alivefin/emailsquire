<?php

namespace App\Models;

use Database\Factories\ApiTokenFactory;
use Illuminate\Database\Eloquent\Factories\HasFactory;
use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\Relations\BelongsTo;
use Illuminate\Database\Eloquent\Relations\HasMany;
use Illuminate\Support\Carbon;

/**
 * A limited API token of a console user. Only the SHA-256 of the token is stored. `read` is always
 * allowed; the other abilities are listed in `abilities`. Without `all_domains`, the token reaches only
 * the domains in `domains()`.
 *
 * @property int $id
 * @property int $user_id
 * @property string $name
 * @property string $token_hash
 * @property string $last_four
 * @property list<string> $abilities
 * @property bool $all_domains
 * @property Carbon $expires_at
 * @property Carbon|null $last_used_at
 * @property string|null $last_used_ip
 * @property Carbon|null $revoked_at
 * @property Carbon|null $created_at
 * @property Carbon|null $updated_at
 */
class ApiToken extends Model
{
    /** @use HasFactory<ApiTokenFactory> */
    use HasFactory;

    public const ABILITIES = ['read', 'mailboxes', 'forwarding', 'forwarding:sensitive', 'domains', 'blocked'];

    protected $table = 'api_tokens';

    protected $guarded = ['*'];

    protected $hidden = ['token_hash'];

    protected function casts(): array
    {
        return [
            'user_id' => 'integer',
            'abilities' => 'array',
            'all_domains' => 'boolean',
            'expires_at' => 'datetime',
            'last_used_at' => 'datetime',
            'revoked_at' => 'datetime',
        ];
    }

    /** @return BelongsTo<User, $this> */
    public function user(): BelongsTo
    {
        return $this->belongsTo(User::class);
    }

    /** @return HasMany<ApiTokenDomain, $this> */
    public function domains(): HasMany
    {
        return $this->hasMany(ApiTokenDomain::class);
    }

    public function isLive(): bool
    {
        return $this->revoked_at === null && $this->expires_at->isFuture();
    }

    public function can(string $ability): bool
    {
        return $ability === 'read' || in_array($ability, $this->abilities, true);
    }
}
