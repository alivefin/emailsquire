<?php

namespace App\Console\Commands;

use App\MailServer\GuideSchema;
use App\Support\GrantsPlaceholder;
use App\Support\GrantStatement;
use Illuminate\Console\Command;
use Illuminate\Database\QueryException;
use Illuminate\Support\Facades\DB;
use PDOException;
use Symfony\Component\Console\Formatter\OutputFormatter;
use Symfony\Component\Console\Output\OutputInterface;

/**
 * Prints the least-privilege SQL from backend plan section 4.1. The app
 * schema is granted per table so that audit_log can be INSERT, SELECT only:
 * MariaDB can't revoke a table privilege from a schema-wide grant.
 */
final class GrantsCommand extends Command
{
    protected $signature = 'emailsquire:grants
        {--app-user=emailsquire_app : DB user for the web app, queue and scheduler}
        {--host=localhost : Host part of the app user}
        {--database= : Connection that reads the app table list and runs the statements (default: the default connection); use migrator}
        {--apply : Run the statements instead of printing them; the app password comes from the default connection\'s configuration}';

    protected $description = 'Print or apply the least-privilege GRANT statements for the EmailSquire database users';

    /**
     * Every table the app's migrations create, plus `migrations`. Grants prints a
     * statement per table, so it refuses to run against a schema missing one.
     */
    public const REQUIRED_TABLES = [
        'users', 'password_reset_tokens', 'admin_setup_tokens', 'sessions', 'cache', 'cache_locks',
        'jobs', 'job_batches', 'failed_jobs',
        'domain_grants', 'invitations', 'domain_settings', 'mailbox_settings',
        'disabled_mailboxes', 'blocked_addresses', 'helper_tasks', 'audit_log',
        'mailbox_usage', 'server_storage', 'pinned_domains', 'passkeys', 'api_tokens', 'api_token_domains',
        'migrations',
    ];

    private const USER_NAME_PATTERN = '/^[a-z_][a-z0-9_-]{0,31}$/';

    private const READ_WRITE = 'SELECT, INSERT, UPDATE, DELETE';

    /**
     * The helper_tasks columns a helper writes when it claims and finishes a task. Neither helper may
     * change what a task asks for (type, payload, domain_name, address): the web app alone sets those.
     */
    private const HELPER_TASK_UPDATE = 'UPDATE (`status`, `attempts`, `last_error`, `note`, `result`, `run_after`, `updated_at`)';

    public function handle(): int
    {
        $user = $this->option('app-user');
        $host = $this->option('host');

        if (! is_string($user) || preg_match('/^[A-Za-z0-9_.-]{1,80}$/', $user) !== 1) {
            return $this->refuse('--app-user must be a plain user name (letters, digits, _ . -).');
        }

        if (! is_string($host) || preg_match('/^[A-Za-z0-9_.%:-]{1,255}$/', $host) !== 1) {
            return $this->refuse('--host must be a plain host name, IP address or pattern.');
        }

        $database = $this->option('database');
        $connection = is_string($database) ? $database : DB::getDefaultConnection();

        if (preg_match('/^[A-Za-z0-9_-]+$/', $connection) !== 1 || ! is_array(config("database.connections.{$connection}"))) {
            return $this->refuse('--database must name a connection configured in config/database.php.');
        }

        $app = DB::connection()->getDatabaseName();
        $guide = GuideSchema::name();
        $appUser = "'{$user}'@'{$host}'";
        $vmailName = config('emailsquire.vmail_user');
        $rspamdName = config('emailsquire.rspamd_user');

        if (! is_string($vmailName) || ! is_string($rspamdName)
            || preg_match(self::USER_NAME_PATTERN, $vmailName) !== 1
            || preg_match(self::USER_NAME_PATTERN, $rspamdName) !== 1) {
            return $this->refuse('Invalid helper user name in config emailsquire.vmail_user / rspamd_user: use a Unix user name (lowercase letters, digits, _ -, at most 32 characters).');
        }

        $vmail = "'{$vmailName}'@'localhost'";
        $rspamd = "'{$rspamdName}'@'localhost'";

        // Read through --database: the app user can't see tables it has no grant on yet,
        // so its own view would silently drop grants (or all of them, before migrating).
        try {
            $tables = $this->visibleTables($connection, $app);
        } catch (QueryException|PDOException $e) {
            if ($this->option('apply') !== true) {
                throw $e;
            }

            return $this->refuse(self::connectionFailure($connection, $e));
        }

        $missing = array_values(array_diff(self::REQUIRED_TABLES, $tables));

        if ($missing !== []) {
            return $this->refuse("App tables not visible on connection \"{$connection}\": run php artisan migrate --database={$connection} first, then re-run with --database={$connection}. Missing: ".implode(', ', $missing).'.');
        }

        $statements = self::statements($guide, $app, $tables, $appUser, $vmail, $rspamd);

        if ($this->option('apply') === true) {
            return $this->apply($connection, $app, $guide, $statements);
        }

        foreach (self::printable($statements) as $line) {
            $this->output->writeln($line, OutputInterface::OUTPUT_RAW);
        }

        return self::SUCCESS;
    }

    /**
     * Every statement, in order, for all three accounts. The printing mode adds comments and blank
     * lines around them; --apply runs them as they are.
     *
     * @param  list<string>  $tables
     * @return list<GrantStatement>
     */
    private static function statements(string $guide, string $app, array $tables, string $appUser, string $vmail, string $rspamd): array
    {
        $statements = [
            new GrantStatement($appUser, null, "CREATE USER IF NOT EXISTS {$appUser} IDENTIFIED BY '".GrantsPlaceholder::PASSWORD."';"),
        ];

        foreach (['virtual_domains', 'virtual_users', 'virtual_aliases'] as $table) {
            $statements[] = new GrantStatement($appUser, $table, 'GRANT '.self::READ_WRITE.' ON '.self::qualify($guide, $table)." TO {$appUser};");
        }

        foreach (array_diff($tables, ['migrations']) as $table) {
            $privileges = $table === 'audit_log' ? 'INSERT, SELECT' : self::READ_WRITE;
            $statements[] = new GrantStatement($appUser, $table, "GRANT {$privileges} ON ".self::qualify($app, $table)." TO {$appUser};");
        }

        // Read-only, so `emailsquire:doctor` (which uses these credentials) can see pending migrations.
        $statements[] = new GrantStatement($appUser, 'migrations', 'GRANT SELECT ON '.self::qualify($app, 'migrations')." TO {$appUser};");

        array_push(
            $statements,
            new GrantStatement($vmail, null, "CREATE USER IF NOT EXISTS {$vmail} IDENTIFIED VIA unix_socket;"),
            // The helper only checks that an address exists; it must not read password hashes.
            new GrantStatement($vmail, 'virtual_users', 'GRANT SELECT (`email`) ON '.self::qualify($guide, 'virtual_users')." TO {$vmail};"),
            new GrantStatement($vmail, 'helper_tasks', 'GRANT SELECT, '.self::HELPER_TASK_UPDATE.' ON '.self::qualify($app, 'helper_tasks')." TO {$vmail};"),
            new GrantStatement($rspamd, null, "CREATE USER IF NOT EXISTS {$rspamd} IDENTIFIED VIA unix_socket;"),
            new GrantStatement($rspamd, 'virtual_domains', 'GRANT SELECT ON '.self::qualify($guide, 'virtual_domains')." TO {$rspamd};"),
            new GrantStatement($rspamd, 'helper_tasks', 'GRANT SELECT, '.self::HELPER_TASK_UPDATE.' ON '.self::qualify($app, 'helper_tasks')." TO {$rspamd};"),
        );

        return $statements;
    }

    /**
     * The review text: the statements with the comments for the operator.
     *
     * @param  list<GrantStatement>  $statements
     * @return list<string>
     */
    private static function printable(array $statements): array
    {
        $lines = [
            '-- EmailSquire least-privilege grants. Order: 1. php artisan migrate --database=migrator',
            '-- 2. php artisan emailsquire:grants --database=migrator  3. run this output as MariaDB root.',
            '-- Replace '.GrantsPlaceholder::PASSWORD.' first.',
            '',
        ];
        $accounts = 0;

        foreach ($statements as $statement) {
            // Each account starts at its CREATE USER, also when two accounts share a name.
            if ($statement->table === null) {

                if ($accounts === 1) {
                    array_push($lines, '', '-- Helpers: unix_socket auth, DB user name = OS user name, no password');
                } elseif ($accounts === 0) {
                    $lines[] = '-- Web, queue and scheduler (put the password in .env)';
                }

                $lines[] = self::existingAccountNote($statement->account);
                $accounts++;
            }

            $lines[] = $statement->sql;
        }

        return $lines;
    }

    /**
     * Runs the statements through $connection. The output and the log get the account, the table and the
     * driver's error number, never the SQL, the exception or the password.
     *
     * @param  list<GrantStatement>  $statements
     */
    private function apply(string $connection, string $app, string $guide, array $statements): int
    {
        $password = config('database.connections.'.DB::getDefaultConnection().'.password');

        if (! is_string($password) || $password === '' || $password === GrantsPlaceholder::PASSWORD) {
            return $this->refuse('--apply needs a real app database password in DB_PASSWORD, not an empty one or '.GrantsPlaceholder::PASSWORD.'.');
        }

        if ($app === $guide) {
            return $this->refuse('--apply refuses to run when the app schema is the guide schema.');
        }

        // Quote with the connection that runs the statements: it knows the server's string escaping.
        // PDO runs them directly: the connection's query events and log would carry the password.
        try {
            $pdo = DB::connection($connection)->getPdo();
        } catch (QueryException|PDOException $e) {
            return $this->refuse(self::connectionFailure($connection, $e));
        }

        $quoted = $pdo->quote($password);
        $accounts = [];

        foreach ($statements as $statement) {
            $accounts[$statement->account] = true;
            // Only the trailing password literal: an account may itself be named like the placeholder.
            $literal = " IDENTIFIED BY '".GrantsPlaceholder::PASSWORD."';";
            $sql = str_ends_with($statement->sql, $literal)
                ? substr($statement->sql, 0, -strlen($literal))." IDENTIFIED BY {$quoted};"
                : $statement->sql;

            try {
                $pdo->exec($sql);
            } catch (PDOException $e) {
                $errorNumber = is_int($e->errorInfo[1] ?? null) ? $e->errorInfo[1] : 'unknown';

                return $this->refuse(sprintf(
                    'Could not apply the grants for %s%s (database error %s). Any earlier statements stay applied; it is safe to run the command again.',
                    $statement->account,
                    $statement->table === null ? ' (CREATE USER)' : " on table {$statement->table}",
                    $errorNumber,
                ));
            }
        }

        $this->info('Grants applied for '.count($accounts).' accounts.');

        return self::SUCCESS;
    }

    /**
     * The app schema's base tables that the given connection can see.
     * `migrations` is in the list but only ever gets SELECT: only the
     * migrator (root) writes it.
     *
     * @return list<string>
     */
    private function visibleTables(string $connection, string $schema): array
    {
        $rows = DB::connection($connection)->select(
            "SELECT TABLE_NAME AS name FROM information_schema.TABLES
              WHERE TABLE_SCHEMA = ? AND TABLE_TYPE = 'BASE TABLE'
              ORDER BY TABLE_NAME",
            [$schema],
        );

        $tables = [];
        foreach ($rows as $row) {
            /** @var object{name: string} $row */
            $tables[] = (string) $row->name;
        }

        return $tables;
    }

    /** The error number only: the exception text can carry connection details. */
    private static function connectionFailure(string $connection, \Throwable $e): string
    {
        $info = $e instanceof PDOException ? $e->errorInfo : ($e->getPrevious() instanceof PDOException ? $e->getPrevious()->errorInfo : null);
        $number = is_array($info) && is_int($info[1] ?? null) ? $info[1] : ($e->getPrevious() ?? $e)->getCode();

        return "Could not use connection \"{$connection}\" (database error {$number}).";
    }

    /** Writes the error to stderr (stdout stays empty) and returns the failure code. */
    private function refuse(string $message): int
    {
        $this->output->getErrorStyle()->writeln('<error>'.OutputFormatter::escape($message).'</error>');

        return self::FAILURE;
    }

    /** CREATE USER IF NOT EXISTS keeps an existing account's extra privileges; say so. */
    private static function existingAccountNote(string $account): string
    {
        return "-- If this account already exists, check SHOW GRANTS FOR {$account}; and revoke anything beyond the grants below.";
    }

    private static function qualify(string $schema, string $table): string
    {
        return '`'.str_replace('`', '``', $schema).'`.`'.str_replace('`', '``', $table).'`';
    }
}
