<?php

use App\Models\ApiToken;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Schema;
use Tests\Support\GuideFixture;

it('creates every app table', function () {
    $tables = [
        'users', 'domain_grants', 'invitations', 'domain_settings', 'mailbox_settings',
        'disabled_mailboxes', 'blocked_addresses', 'helper_tasks', 'audit_log',
        'sessions', 'cache', 'jobs', 'failed_jobs', 'password_reset_tokens', 'admin_setup_tokens',
        'domain_dkim', 'domain_dns_checks', 'passkeys', 'api_tokens', 'api_token_domains',
    ];

    foreach ($tables as $table) {
        expect(Schema::hasTable($table))->toBeTrue("missing table {$table}");
    }

    expect(Schema::hasColumns('users', ['is_server_admin', 'status', 'locale', 'last_login_at']))->toBeTrue()
        ->and(Schema::hasColumns('users', ['two_factor_secret', 'two_factor_recovery_codes', 'two_factor_confirmed_at']))->toBeTrue()
        ->and(Schema::hasColumns('helper_tasks', ['payload', 'note', 'result', 'applied_at']))->toBeTrue()
        ->and(Schema::hasColumns('passkeys', ['user_id', 'name', 'credential_id', 'credential', 'last_used_at', 'disabled_at']))->toBeTrue();
});

it('creates the usage, server storage and pinned domain tables', function () {
    expect(Schema::hasColumns('mailbox_usage', ['email', 'used_kib', 'limit_kib', 'checked_at']))->toBeTrue()
        ->and(Schema::hasColumns('server_storage', ['id', 'total_bytes', 'free_bytes', 'checked_at']))->toBeTrue()
        ->and(Schema::hasColumns('pinned_domains', ['id', 'user_id', 'domain_id', 'domain_name', 'position']))->toBeTrue()
        ->and(Schema::hasColumn('users', 'password_set_at'))->toBeTrue();

    // MariaDB reports display widths (bigint(20) unsigned); MySQL 8 does not. Compare without them.
    $type = fn (string $table, string $column) => preg_replace(
        '/^(tinyint|smallint|int|bigint)\(\d+\)/', '$1',
        collect(Schema::getColumns($table))->firstWhere('name', $column)['type'],
    );

    expect($type('mailbox_usage', 'used_kib'))->toBe('bigint unsigned')
        ->and($type('mailbox_usage', 'limit_kib'))->toBe('bigint unsigned')
        ->and($type('server_storage', 'id'))->toStartWith('tinyint')
        ->and($type('server_storage', 'total_bytes'))->toBe('bigint unsigned')
        ->and($type('server_storage', 'free_bytes'))->toBe('bigint unsigned')
        ->and($type('pinned_domains', 'position'))->toBe('smallint unsigned')
        ->and($type('pinned_domains', 'domain_name'))->toBe('varchar(50)')
        ->and($type('mailbox_usage', 'email'))->toBe('varchar(100)');

    $unique = collect(Schema::getIndexes('pinned_domains'))->first(fn ($i) => $i['unique'] && $i['columns'] === ['user_id', 'domain_id']);
    expect($unique)->not->toBeNull();
});

it('gives sessions an indexed mailbox_address beside user_id', function () {
    $column = collect(Schema::getColumns('sessions'))->firstWhere('name', 'mailbox_address');
    $index = collect(Schema::getIndexes('sessions'))->first(fn ($i) => $i['columns'] === ['mailbox_address']);

    expect($column['type'])->toBe('varchar(100)')
        ->and($column['nullable'])->toBeTrue()
        ->and($index)->not->toBeNull();
});

it('never touches the guide schema on migrate:fresh', function () {
    GuideFixture::load('trixie');
    $schema = config('emailsquire.guide_schema');

    Artisan::call('migrate:fresh');

    expect(DB::table("{$schema}.virtual_users")->count())->toBe(2);

    $names = collect(DB::select('SELECT table_name AS n FROM information_schema.tables WHERE table_schema = ?', [$schema]))
        ->pluck('n')->sort()->values()->all();

    expect($names)->toBe(['virtual_aliases', 'virtual_domains', 'virtual_users']);
});

it('creates domain_dkim with one row per selector of a domain, and domain_dns_checks with one row per domain', function () {
    expect(Schema::hasColumns('domain_dkim', ['id', 'domain_id', 'domain_name', 'selector', 'txt', 'state', 'created_at', 'updated_at']))->toBeTrue()
        ->and(Schema::hasColumns('domain_dns_checks', ['domain_id', 'domain_name', 'checked_at', 'results']))->toBeTrue();

    $unique = collect(Schema::getIndexes('domain_dkim'))->first(fn ($i) => $i['unique'] && $i['columns'] === ['domain_id', 'selector']);
    $primary = collect(Schema::getIndexes('domain_dns_checks'))->first(fn ($i) => $i['primary']);

    expect($unique)->not->toBeNull()
        ->and($primary['columns'])->toBe(['domain_id'])
        ->and(collect(Schema::getColumns('domain_dkim'))->firstWhere('name', 'txt')['type'])->toBe('text');
});

it('creates api_tokens and api_token_domains, and the token columns on audit_log', function () {
    expect(Schema::hasColumns('api_tokens', [
        'id', 'user_id', 'name', 'token_hash', 'last_four', 'abilities', 'all_domains',
        'expires_at', 'last_used_at', 'last_used_ip', 'revoked_at', 'created_at', 'updated_at',
    ]))->toBeTrue()
        ->and(Schema::hasColumns('api_token_domains', ['id', 'api_token_id', 'domain_id', 'domain_name']))->toBeTrue()
        ->and(Schema::hasColumn('api_token_domains', 'created_at'))->toBeFalse();

    $column = fn (string $table, string $name) => collect(Schema::getColumns($table))->firstWhere('name', $name);
    $type = fn (string $table, string $name) => preg_replace(
        '/^(tinyint|smallint|int|bigint)\(\d+\)/', '$1', $column($table, $name)['type'],
    );

    expect($type('api_tokens', 'name'))->toBe('varchar(60)')
        ->and($type('api_tokens', 'token_hash'))->toBe('char(64)')
        ->and($type('api_tokens', 'last_four'))->toBe('char(4)')
        ->and($type('api_tokens', 'last_used_ip'))->toBe('varchar(45)')
        ->and($column('api_tokens', 'last_used_at')['nullable'])->toBeTrue()
        ->and($column('api_tokens', 'last_used_ip')['nullable'])->toBeTrue()
        ->and($column('api_tokens', 'revoked_at')['nullable'])->toBeTrue()
        ->and($type('api_token_domains', 'domain_id'))->toBe('int')
        ->and($type('api_token_domains', 'domain_name'))->toBe('varchar(50)')
        ->and($type('audit_log', 'api_token_id'))->toBe('bigint unsigned')
        ->and($column('audit_log', 'api_token_id')['nullable'])->toBeTrue()
        ->and($type('audit_log', 'api_token_name'))->toBe('varchar(60)')
        ->and($column('audit_log', 'api_token_name')['nullable'])->toBeTrue();

    $hash = collect(Schema::getIndexes('api_tokens'))->first(fn ($i) => $i['unique'] && $i['columns'] === ['token_hash']);
    $pair = collect(Schema::getIndexes('api_token_domains'))->first(fn ($i) => $i['unique'] && $i['columns'] === ['api_token_id', 'domain_id']);

    expect($hash)->not->toBeNull()
        ->and($pair)->not->toBeNull()
        ->and(collect(Schema::getForeignKeys('audit_log'))->where('columns', ['api_token_id']))->toBeEmpty();
});

it('deletes a user\'s tokens and their domains with the user', function () {
    $token = ApiToken::factory()->create(['all_domains' => false]);
    $token->domains()->create(['domain_id' => 10, 'domain_name' => 'example.org']);

    $token->user->delete();

    expect(DB::table('api_tokens')->count())->toBe(0)
        ->and(DB::table('api_token_domains')->count())->toBe(0);
});
