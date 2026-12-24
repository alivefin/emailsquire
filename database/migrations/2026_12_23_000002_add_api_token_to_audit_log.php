<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

/**
 * Which API token made a change. No foreign key: the audit row outlives the token, and the name is
 * copied so the row still says which token it was.
 */
return new class extends Migration
{
    public function up(): void
    {
        Schema::table('audit_log', function (Blueprint $table) {
            $table->unsignedBigInteger('api_token_id')->nullable();
            $table->string('api_token_name', 60)->nullable();
        });
    }

    public function down(): void
    {
        Schema::table('audit_log', function (Blueprint $table) {
            $table->dropColumn(['api_token_id', 'api_token_name']);
        });
    }
};
