<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

/**
 * A console user's API tokens. Only the SHA-256 of a token is stored (`token_hash`); `last_four` lets the
 * owner tell tokens apart. A token that is not `all_domains` lists its domains in `api_token_domains`,
 * by id and by the name the domain had then, like `domain_grants`.
 */
return new class extends Migration
{
    public function up(): void
    {
        Schema::create('api_tokens', function (Blueprint $table) {
            $table->id();
            $table->foreignId('user_id')->constrained('users')->cascadeOnDelete();
            $table->string('name', 60);
            $table->char('token_hash', 64)->unique();
            $table->char('last_four', 4);
            $table->json('abilities');
            $table->boolean('all_domains');
            $table->timestamp('expires_at');
            $table->timestamp('last_used_at')->nullable();
            $table->string('last_used_ip', 45)->nullable();
            $table->timestamp('revoked_at')->nullable();
            $table->timestamps();
        });

        Schema::create('api_token_domains', function (Blueprint $table) {
            $table->id();
            $table->foreignId('api_token_id')->constrained('api_tokens')->cascadeOnDelete();
            $table->integer('domain_id');
            $table->string('domain_name', 50);
            $table->unique(['api_token_id', 'domain_id']);
        });
    }

    public function down(): void
    {
        Schema::dropIfExists('api_token_domains');
        Schema::dropIfExists('api_tokens');
    }
};
