<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\Relations\BelongsTo;

/**
 * One domain a limited API token reaches. `domain_name` is the name the domain had when it was added.
 *
 * @property int $id
 * @property int $api_token_id
 * @property int $domain_id
 * @property string $domain_name
 */
class ApiTokenDomain extends Model
{
    protected $table = 'api_token_domains';

    public $timestamps = false;

    protected $guarded = [];

    protected function casts(): array
    {
        return [
            'api_token_id' => 'integer',
            'domain_id' => 'integer',
        ];
    }

    /** @return BelongsTo<ApiToken, $this> */
    public function apiToken(): BelongsTo
    {
        return $this->belongsTo(ApiToken::class);
    }
}
