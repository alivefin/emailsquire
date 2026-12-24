<?php

use App\MailServer\GuideSchema;
use App\Models\HelperTask;
use EmailSquire\Helpers\Dkim\DkimHelper;
use EmailSquire\Helpers\MaildirHelper;
use Illuminate\Database\QueryException;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\DB;
use Symfony\Component\Console\Output\BufferedOutput;
use Symfony\Component\Console\Output\OutputInterface;
use Tests\Support\GuideFixture;
use Tests\Support\TempTree;

it('prints per-table grants with audit_log insert-only', function () {
    expect(Artisan::call('emailsquire:grants'))->toBe(0);
    $sql = Artisan::output();

    expect($sql)
        ->toContain("-- If this account already exists, check SHOW GRANTS FOR 'emailsquire_app'@'localhost'; and revoke anything beyond the grants below.\nCREATE USER IF NOT EXISTS 'emailsquire_app'@'localhost' IDENTIFIED BY 'CHANGE-ME';")
        ->toContain("-- If this account already exists, check SHOW GRANTS FOR 'vmail'@'localhost'; and revoke anything beyond the grants below.\nCREATE USER IF NOT EXISTS 'vmail'@'localhost'")
        ->toContain("-- If this account already exists, check SHOW GRANTS FOR '_rspamd'@'localhost'; and revoke anything beyond the grants below.\nCREATE USER IF NOT EXISTS '_rspamd'@'localhost'")
        ->toContain('php artisan migrate --database=migrator')
        ->toContain("GRANT INSERT, SELECT ON `emailsquire_test`.`audit_log` TO 'emailsquire_app'@'localhost';")
        ->toContain("GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`domain_grants` TO 'emailsquire_app'@'localhost';")
        ->toContain("GRANT SELECT, INSERT, UPDATE, DELETE ON `mailserver_test`.`virtual_users` TO 'emailsquire_app'@'localhost';")
        ->toContain("CREATE USER IF NOT EXISTS 'vmail'@'localhost' IDENTIFIED VIA unix_socket;")
        ->toContain("GRANT SELECT, UPDATE (`status`, `attempts`, `last_error`, `note`, `result`, `run_after`, `updated_at`) ON `emailsquire_test`.`helper_tasks` TO 'vmail'@'localhost';")
        ->toContain('GRANT SELECT (`email`) ON `'.config('emailsquire.guide_schema').'`.`virtual_users` TO \'vmail\'@\'localhost\';')
        ->not->toContain('`virtual_users` TO \'vmail\'@\'localhost\';'."\n".'GRANT SELECT ON')
        ->not->toMatch('/GRANT SELECT ON `[^`]+`\.`virtual_users` TO \'vmail\'/')
        ->toContain("CREATE USER IF NOT EXISTS '_rspamd'@'localhost' IDENTIFIED VIA unix_socket;")
        ->toContain("GRANT SELECT ON `mailserver_test`.`virtual_domains` TO '_rspamd'@'localhost';")
        ->toContain("GRANT SELECT, UPDATE (`status`, `attempts`, `last_error`, `note`, `result`, `run_after`, `updated_at`) ON `emailsquire_test`.`helper_tasks` TO '_rspamd'@'localhost';")
        ->not->toMatch("/`virtual_(users|aliases)` TO '_rspamd'/")
        ->not->toMatch("/GRANT [^;]*(INSERT|DELETE)[^;]* TO '_rspamd'/")
        ->toContain("GRANT SELECT ON `emailsquire_test`.`migrations` TO 'emailsquire_app'@'localhost';")
        ->not->toMatch('/GRANT [^;]*(INSERT|UPDATE|DELETE)[^;]*`migrations`/')
        ->not->toContain('ALL PRIVILEGES')
        ->not->toMatch('/GRANT [^;]*UPDATE[^;]*`audit_log`/');
});

it('prints exactly the SQL kept in tests/fixtures/grants.sql', function () {
    expect(Artisan::call('emailsquire:grants'))->toBe(0);

    expect(Artisan::output())->toBe(file_get_contents(__DIR__.'/../fixtures/grants.sql'));
});

it('grants read and write on the usage, server storage and pinned domain tables', function () {
    Artisan::call('emailsquire:grants');
    $sql = Artisan::output();

    foreach (['mailbox_usage', 'server_storage', 'pinned_domains'] as $table) {
        expect($sql)->toContain("GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`{$table}` TO 'emailsquire_app'@'localhost';");
    }
});

it('grants read and write on the API token tables, and audit_log stays insert and select', function () {
    Artisan::call('emailsquire:grants');
    $sql = Artisan::output();

    foreach (['api_tokens', 'api_token_domains'] as $table) {
        expect($sql)->toContain("GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`{$table}` TO 'emailsquire_app'@'localhost';");
    }

    expect($sql)->toContain("GRANT INSERT, SELECT ON `emailsquire_test`.`audit_log` TO 'emailsquire_app'@'localhost';");
});

it('rejects an app user, host or connection that is not usable', function () {
    expect(Artisan::call('emailsquire:grants', ['--app-user' => "x'@'%"]))->toBe(1)
        ->and(Artisan::call('emailsquire:grants', ['--host' => "x' OR 1"]))->toBe(1)
        ->and(Artisan::call('emailsquire:grants', ['--database' => 'no_such_connection']))->toBe(1)
        ->and(Artisan::output())->not->toContain('GRANT');
});

it('refuses an invalid helper user name', function () {
    config(['emailsquire.vmail_user' => 'vm ail']);

    expect(Artisan::call('emailsquire:grants'))->toBe(1);
    expect(Artisan::output())->toContain('Invalid helper user name')->not->toContain('GRANT');
});

it('refuses when an app table it would grant is missing', function () {
    try {
        DB::statement('DROP TABLE `helper_tasks`');

        expect(Artisan::call('emailsquire:grants'))->toBe(1);
        expect(Artisan::output())->toContain('helper_tasks')->not->toContain('GRANT');
    } finally {
        DB::statement('DROP TABLE IF EXISTS `helper_tasks`');
        DB::statement("DELETE FROM `migrations` WHERE migration LIKE '%helper_tasks%'");
        Artisan::call('migrate');
    }
});

it('reads the table list through the --database connection', function () {
    config(['database.connections.grants_root' => config('database.connections.mysql')]);

    try {
        expect(Artisan::call('emailsquire:grants', ['--database' => 'grants_root']))->toBe(0)
            ->and(Artisan::output())->toContain('`emailsquire_test`.`audit_log`');
    } finally {
        DB::purge('grants_root');
    }
});

it('refuses to print grants before the app schema is migrated', function () {
    DB::statement('DROP DATABASE IF EXISTS `emailsquire_grants_empty`');
    DB::statement('CREATE DATABASE `emailsquire_grants_empty`');
    $original = config('database.connections.mysql');

    try {
        // A fresh install: the app schema exists but is empty, and the migrator connection is root.
        config([
            'database.connections.mysql.database' => 'emailsquire_grants_empty',
            'database.connections.grants_empty' => [...$original, 'database' => 'emailsquire_grants_empty'],
        ]);
        DB::purge('mysql');

        expect(Artisan::call('emailsquire:grants', ['--database' => 'grants_empty']))->toBe(1);
        expect(Artisan::output())
            ->not->toContain('GRANT')
            ->toContain('App tables not visible on connection "grants_empty": run php artisan migrate --database=grants_empty first, then re-run with --database=grants_empty.');
    } finally {
        config(['database.connections.mysql' => $original]);
        DB::purge('grants_empty');
        DB::purge('mysql');
        DB::statement('DROP DATABASE IF EXISTS `emailsquire_grants_empty`');
    }
});

it('refuses to print grants when the connection cannot see every app table', function () {
    DB::statement("DROP USER IF EXISTS 'grants_partial'@'%'");
    DB::statement("CREATE USER 'grants_partial'@'%' IDENTIFIED BY 'probe'");
    DB::statement("GRANT SELECT ON `emailsquire_test`.`migrations` TO 'grants_partial'@'%'");

    try {
        config(['database.connections.grants_probe_conn' => array_merge(
            config('database.connections.mysql'),
            ['username' => 'grants_partial', 'password' => 'probe'],
        )]);

        expect(Artisan::call('emailsquire:grants', ['--database' => 'grants_probe_conn']))->toBe(1);
        expect(Artisan::output())
            ->not->toContain('GRANT')
            ->toContain('App tables not visible on connection "grants_probe_conn"');
    } finally {
        DB::purge('grants_probe_conn');
        DB::statement("DROP USER IF EXISTS 'grants_partial'@'%'");
    }
});

it('grants exactly what the app needs when executed', function () {
    GuideFixture::load('trixie');
    DB::statement("DROP USER IF EXISTS 'grants_probe'@'%'");

    Artisan::call('emailsquire:grants', ['--app-user' => 'grants_probe', '--host' => '%']);
    $statements = array_filter(
        explode("\n", Artisan::output()),
        fn (string $line) => str_contains($line, 'grants_probe') && ! str_starts_with($line, '--'),
    );

    expect($statements)->not->toBeEmpty();

    try {
        foreach ($statements as $statement) {
            DB::statement(str_replace('CHANGE-ME', 'probe', $statement));
        }

        config(['database.connections.grants_probe' => array_merge(
            config('database.connections.mysql'),
            ['username' => 'grants_probe', 'password' => 'probe'],
        )]);
        $probe = DB::connection('grants_probe');

        $probe->table('audit_log')->insert([
            'occurred_at' => now(), 'actor_type' => 'system', 'action' => 'probe',
            'object_type' => 'test', 'object_key' => 'grants',
        ]);
        expect(DB::table('audit_log')->where('action', 'probe')->count())->toBe(1);

        expect(fn () => $probe->update("UPDATE audit_log SET action = 'tampered'"))
            ->toThrow(fn (QueryException $e) => expect($e->getCode())->toBe('42000'));

        expect($probe->table('migrations')->count())->toBeGreaterThan(0);
        expect(fn () => $probe->table('migrations')->insert(['migration' => 'probe', 'batch' => 99]))
            ->toThrow(fn (QueryException $e) => expect($e->getCode())->toBe('42000'));

        expect($probe->table(GuideSchema::table('virtual_users'))->count())->toBe(2);

        expect(fn () => $probe->statement('CREATE TABLE '.GuideSchema::table('x').' (i int)'))
            ->toThrow(QueryException::class);
    } finally {
        DB::purge('grants_probe');
        DB::statement("DROP USER IF EXISTS 'grants_probe'@'%'");
    }
});

it('lets each helper finish its tasks with only its own grants, and change nothing a task asks for', function (string $osUser) {
    GuideFixture::load('trixie');
    DB::statement("DROP USER IF EXISTS 'helper_probe'@'%'");
    Artisan::call('emailsquire:grants');
    $statements = array_filter(
        explode("\n", Artisan::output()),
        fn (string $line) => str_contains($line, "TO '{$osUser}'@'localhost';") && str_starts_with($line, 'GRANT'),
    );
    $tmp = realpath(TempTree::create());
    mkdir("{$tmp}/dkim");
    mkdir("{$tmp}/map");

    try {
        DB::statement("CREATE USER 'helper_probe'@'%' IDENTIFIED BY 'probe'");
        foreach ($statements as $statement) {
            DB::statement(str_replace("'{$osUser}'@'localhost'", "'helper_probe'@'%'", $statement));
        }
        config(['database.connections.helper_probe' => array_merge(
            config('database.connections.mysql'),
            ['username' => 'helper_probe', 'password' => 'probe'],
        )]);
        $pdo = DB::connection('helper_probe')->getPdo();
        $guide = (string) config('emailsquire.guide_schema');
        $app = DB::connection()->getDatabaseName();
        $quiet = function (string $line): void {};

        $task = new HelperTask;
        $task->forceFill($osUser === 'vmail'
            ? ['type' => 'maildir.archive', 'address' => 'nobody@example.org', 'domain_name' => 'example.org', 'status' => 'running', 'run_after' => now()->subMinute()]
            : ['type' => 'dkim.generate', 'domain_name' => 'example.org', 'payload' => ['domain' => 'example.org'], 'status' => 'running', 'run_after' => now()->subMinute()])->save();

        $counts = $osUser === 'vmail'
            ? (new MaildirHelper($pdo, $guide, $app, $tmp, "{$tmp}/.trash", null, $quiet))->run()
            : (new DkimHelper($pdo, $guide, $app, "{$tmp}/dkim", "{$tmp}/map/dkim_selectors.map", null, $quiet))->run();

        expect($counts['done'])->toBe(1)
            ->and($task->refresh()->status)->toBe('done');
        foreach (['type', 'payload', 'domain_name', 'address'] as $column) {
            expect(fn () => DB::connection('helper_probe')->update("UPDATE `{$app}`.helper_tasks SET {$column} = NULL WHERE id = ?", [$task->id]))
                ->toThrow(fn (QueryException $e) => expect($e->getCode())->toBe('42000'));
        }
        expect(fn () => DB::connection('helper_probe')->insert("INSERT INTO `{$app}`.helper_tasks (type, status, run_after) VALUES ('x', 'pending', NOW())"))
            ->toThrow(fn (QueryException $e) => expect($e->getCode())->toBe('42000'));
    } finally {
        DB::purge('helper_probe');
        DB::statement("DROP USER IF EXISTS 'helper_probe'@'%'");
        TempTree::remove($tmp);
    }
})->with(['vmail', '_rspamd']);

it('defines the migrator connection over the local socket', function () {
    $migrator = config('database.connections.migrator');

    expect($migrator)->toBeArray()
        ->and($migrator['driver'])->toBe('mysql')
        ->and($migrator['unix_socket'])->toBe('/run/mysqld/mysqld.sock')
        ->and($migrator['username'])->toBe('root')
        ->and($migrator['database'])->toBe('emailsquire_test')
        ->and($migrator['collation'])->toBe(config('database.connections.mysql.collation'));
});

/**
 * Runs $test against throwaway accounts (es_apply_test, es_vmail_test, es_rspamd_test) and a root
 * connection named grants_apply_root. CREATE USER and GRANT commit implicitly, so the accounts are
 * dropped in finally. The configured password of the app's own connection is $password: the command
 * reads it from there and never needs to log in with it.
 */
function withGrantsApplyAccounts(Closure $test, string $password = 'Apply-Test-Pw-1'): void
{
    GuideFixture::load('trixie');
    $drop = function (): void {
        foreach (["'es_apply_test'@'%'", "'es_apply_test'@'localhost'", "'CHANGE-ME'@'%'", "'es_vmail_test'@'localhost'", "'es_rspamd_test'@'localhost'"] as $account) {
            DB::statement("DROP USER IF EXISTS {$account}");
        }
    };
    $drop();
    $original = config('database.connections.mysql');
    config([
        'database.connections.grants_apply_root' => $original,
        'database.connections.mysql.password' => $password,
        'emailsquire.vmail_user' => 'es_vmail_test',
        'emailsquire.rspamd_user' => 'es_rspamd_test',
    ]);

    try {
        $test($password);
    } finally {
        DB::purge('grants_apply_root');
        DB::purge('grants_apply_login');
        DB::purge('grants_apply_limited');
        DB::purge('grants_apply_down');
        $drop();
    }
}

/** @return array<string, mixed> */
function grantsApplyArguments(array $extra = []): array
{
    return ['--database' => 'grants_apply_root', '--app-user' => 'es_apply_test', '--host' => '%', '--apply' => true, ...$extra];
}

it('applies the grants with the password from the configuration', function () {
    withGrantsApplyAccounts(function (string $password) {
        expect(Artisan::call('emailsquire:grants', grantsApplyArguments()))->toBe(0);
        expect(Artisan::output())->toBe("Grants applied for 3 accounts.\n");

        config(['database.connections.grants_apply_login' => [
            ...config('database.connections.grants_apply_root'), 'username' => 'es_apply_test', 'password' => $password,
        ]]);
        $login = DB::connection('grants_apply_login');

        expect($login->table(GuideSchema::table('virtual_domains'))->count())->toBeGreaterThan(0);
        expect(fn () => $login->update("UPDATE audit_log SET action = 'tampered'"))
            ->toThrow(fn (QueryException $e) => expect($e->getCode())->toBe('42000'));
        expect(DB::select("SELECT COUNT(*) AS n FROM mysql.user WHERE User IN ('es_vmail_test', 'es_rspamd_test')")[0]->n)->toBe(2);
    });
});

it('can be applied twice', function () {
    withGrantsApplyAccounts(function () {
        expect(Artisan::call('emailsquire:grants', grantsApplyArguments()))->toBe(0);
        expect(Artisan::call('emailsquire:grants', grantsApplyArguments()))->toBe(0);
    });
});

it('refuses --apply with an empty or placeholder password', function (string $password) {
    withGrantsApplyAccounts(function () {
        expect(Artisan::call('emailsquire:grants', grantsApplyArguments()))->toBe(1);
        expect(Artisan::output())->not->toContain('IDENTIFIED BY');
        expect(DB::select("SELECT COUNT(*) AS n FROM mysql.user WHERE User IN ('es_apply_test', 'es_vmail_test', 'es_rspamd_test')")[0]->n)->toBe(0);
    }, $password);
})->with(['', 'CHANGE-ME']);

it('refuses --apply when the app schema is the guide schema', function () {
    withGrantsApplyAccounts(function () {
        config(['emailsquire.guide_schema' => DB::connection()->getDatabaseName()]);

        expect(Artisan::call('emailsquire:grants', grantsApplyArguments()))->toBe(1);
        expect(DB::select("SELECT COUNT(*) AS n FROM mysql.user WHERE User IN ('es_apply_test', 'es_vmail_test', 'es_rspamd_test')")[0]->n)->toBe(0);
    });
});

it('applies a password with quotes and backslashes', function () {
    withGrantsApplyAccounts(function (string $password) {
        expect(Artisan::call('emailsquire:grants', grantsApplyArguments()))->toBe(0);

        config(['database.connections.grants_apply_login' => [
            ...config('database.connections.grants_apply_root'), 'username' => 'es_apply_test', 'password' => $password,
        ]]);

        expect(DB::connection('grants_apply_login')->table(GuideSchema::table('virtual_domains'))->count())->toBeGreaterThan(0);
    }, "p'w\\\"x");
});

it('never shows the password or the SQL when a statement fails', function () {
    $logFile = tempnam(sys_get_temp_dir(), 'grants-log-');

    withGrantsApplyAccounts(function (string $password) use ($logFile) {
        // This user may read the tables but cannot create accounts.
        DB::statement("DROP USER IF EXISTS 'es_apply_limited'@'%'");
        DB::statement("CREATE USER 'es_apply_limited'@'%' IDENTIFIED BY 'limited-pw'");
        DB::statement("GRANT SELECT ON `emailsquire_test`.* TO 'es_apply_limited'@'%'");
        DB::statement("GRANT SELECT ON `mailserver_test`.* TO 'es_apply_limited'@'%'");
        config([
            'database.connections.grants_apply_limited' => [
                ...config('database.connections.grants_apply_root'), 'username' => 'es_apply_limited', 'password' => 'limited-pw',
            ],
            'logging.default' => 'grants_apply_file',
            'logging.channels.grants_apply_file' => ['driver' => 'single', 'path' => $logFile, 'level' => 'debug'],
        ]);

        try {
            $output = new BufferedOutput(OutputInterface::VERBOSITY_DEBUG);
            $exit = Artisan::call('emailsquire:grants', grantsApplyArguments(['--database' => 'grants_apply_limited']), $output);
            $text = $output->fetch();

            expect($exit)->toBe(1)
                ->and($text)->toContain('es_apply_test')->toContain('database error 1227')->not->toContain($password)->not->toContain('IDENTIFIED BY');
            expect((string) file_get_contents($logFile))->not->toContain($password);
            expect(DB::select("SELECT COUNT(*) AS n FROM mysql.user WHERE User = 'es_apply_test'")[0]->n)->toBe(0);
        } finally {
            DB::statement("DROP USER IF EXISTS 'es_apply_limited'@'%'");
            @unlink($logFile);
        }
    });
});

it('keeps the account name when --app-user is the placeholder', function () {
    withGrantsApplyAccounts(function (string $password) {
        expect(Artisan::call('emailsquire:grants', grantsApplyArguments(['--app-user' => 'CHANGE-ME'])))->toBe(0);

        config(['database.connections.grants_apply_login' => [
            ...config('database.connections.grants_apply_root'), 'username' => 'CHANGE-ME', 'password' => $password,
        ]]);

        expect(DB::connection('grants_apply_login')->table(GuideSchema::table('virtual_domains'))->count())->toBeGreaterThan(0);
        expect(DB::select("SELECT COUNT(*) AS n FROM mysql.user WHERE User = 'CHANGE-ME'")[0]->n)->toBe(1);
    });
});

it('prints the same sections when two accounts share a name', function () {
    config(['emailsquire.rspamd_user' => 'vmail']);
    Artisan::call('emailsquire:grants');
    $sql = Artisan::output();

    expect(substr_count($sql, "-- If this account already exists, check SHOW GRANTS FOR 'vmail'@'localhost';"))->toBe(2)
        ->and(substr_count($sql, '-- Helpers: unix_socket auth'))->toBe(1)
        ->and($sql)->toContain("-- Helpers: unix_socket auth, DB user name = OS user name, no password\n-- If this account already exists, check SHOW GRANTS FOR 'vmail'@'localhost'; and revoke anything beyond the grants below.\nCREATE USER IF NOT EXISTS 'vmail'@'localhost' IDENTIFIED VIA unix_socket;");

    Artisan::call('emailsquire:grants', ['--app-user' => 'vmail']);
    $sql = Artisan::output();
    expect($sql)->toContain("-- Web, queue and scheduler (put the password in .env)\n-- If this account already exists, check SHOW GRANTS FOR 'vmail'@'localhost';")
        ->and(substr_count($sql, '-- Helpers: unix_socket auth'))->toBe(1);
});

it('refuses --apply in one line when the connection fails', function () {
    $logFile = tempnam(sys_get_temp_dir(), 'grants-log-');

    withGrantsApplyAccounts(function (string $password) use ($logFile) {
        config([
            'database.connections.grants_apply_down' => [...config('database.connections.grants_apply_root'), 'port' => 1, 'host' => '127.0.0.1'],
            'logging.default' => 'grants_apply_file',
            'logging.channels.grants_apply_file' => ['driver' => 'single', 'path' => $logFile, 'level' => 'debug'],
        ]);

        $output = new BufferedOutput(OutputInterface::VERBOSITY_DEBUG);
        $exit = Artisan::call('emailsquire:grants', grantsApplyArguments(['--database' => 'grants_apply_down']), $output);
        $text = trim($output->fetch());

        expect($exit)->toBe(1)
            ->and($text)->toContain('grants_apply_down')->toContain('database error')
            ->and(substr_count($text, "\n"))->toBe(0)
            ->and($text)->not->toContain($password)->not->toContain('#0');
        expect((string) file_get_contents($logFile))->toBe('');
    });
    @unlink($logFile);
});

it('says earlier statements may stay applied without claiming any ran', function () {
    withGrantsApplyAccounts(function () {
        DB::statement("DROP USER IF EXISTS 'es_apply_limited'@'%'");
        DB::statement("CREATE USER 'es_apply_limited'@'%' IDENTIFIED BY 'limited-pw'");
        DB::statement("GRANT SELECT ON `emailsquire_test`.* TO 'es_apply_limited'@'%'");
        DB::statement("GRANT SELECT ON `mailserver_test`.* TO 'es_apply_limited'@'%'");
        config(['database.connections.grants_apply_limited' => [
            ...config('database.connections.grants_apply_root'), 'username' => 'es_apply_limited', 'password' => 'limited-pw',
        ]]);

        try {
            Artisan::call('emailsquire:grants', grantsApplyArguments(['--database' => 'grants_apply_limited']));

            expect(Artisan::output())->toContain('Any earlier statements stay applied')->not->toContain('Earlier statements were applied');
        } finally {
            DB::statement("DROP USER IF EXISTS 'es_apply_limited'@'%'");
        }
    });
});
