<?php

namespace Database\Factories;

use App\Models\ApiToken;
use App\Models\User;
use Illuminate\Database\Eloquent\Factories\Factory;
use Illuminate\Support\Str;

/**
 * @extends Factory<ApiToken>
 */
class ApiTokenFactory extends Factory
{
    protected $model = ApiToken::class;

    /** @return array<string, mixed> */
    public function definition(): array
    {
        $plain = Str::random(40);

        return [
            'user_id' => User::factory(),
            'name' => fake()->words(2, true),
            'token_hash' => hash('sha256', $plain),
            'last_four' => substr($plain, -4),
            'abilities' => ['read'],
            'all_domains' => true,
            'expires_at' => now()->addDays(90),
        ];
    }
}
