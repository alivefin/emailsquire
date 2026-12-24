<?php

use Dotenv\Dotenv;
use Tests\Support\DeployFiles;

const DEPLOY_PLACEHOLDERS = [
    'ADMIN_HOST', 'MAIL_HOST', 'WEBMAIL_URL', 'CERT_FILE', 'KEY_FILE', 'APP_KEY', 'DB_PASSWORD', 'DOVEADM_API_KEY', 'DOVEADM_PORT',
];

const DEPLOY_TEMPLATES = [
    'apache/emailsquire.conf.in', 'dovecot/99-emailsquire.conf.in', 'env.production.in',
];

/** @return array<string, string> */
function deployValues(): array
{
    return [
        'ADMIN_HOST' => 'admin.example.org',
        'MAIL_HOST' => 'mail.example.org',
        'WEBMAIL_URL' => 'https://webmail.example.org',
        'CERT_FILE' => '/etc/letsencrypt/live/admin.example.org/fullchain.pem',
        'KEY_FILE' => '/etc/letsencrypt/live/admin.example.org/privkey.pem',
        'APP_KEY' => 'base64:c2VjcmV0c2VjcmV0c2VjcmV0c2VjcmV0c2VjcmV0MDE=',
        'DB_PASSWORD' => 'db-secret-0123',
        'DOVEADM_API_KEY' => 'doveadm-secret-4567',
        'DOVEADM_PORT' => '8081',
    ];
}

it('uses only the documented placeholders in each template, and none in the plain files', function (string $file) {
    expect(array_diff(DeployFiles::placeholders($file), DEPLOY_PLACEHOLDERS))->toBe([]);
})->with(DEPLOY_TEMPLATES);

it('ships the PHP-FPM files and the unit as they are, without placeholders', function (string $file) {
    expect(DeployFiles::placeholders($file))->toBe([]);
})->with(['php/php-fpm.conf', 'php/php.ini.append', 'systemd/emailsquire-fpm.service']);

it('leaves no placeholder behind once every value is filled in', function (string $file) {
    expect(DeployFiles::fill($file, deployValues()))->not->toMatch('/@[A-Z][A-Z0-9_]*@/');
})->with(DEPLOY_TEMPLATES);

it('fills env.production.in into the .env of the quick install', function () {
    $env = Dotenv::parse(DeployFiles::fill('env.production.in', deployValues()));

    expect($env)->toEqual([
        'APP_NAME' => 'EmailSquire',
        'APP_ENV' => 'production',
        'APP_DEBUG' => 'false',
        'APP_URL' => 'https://admin.example.org',
        'APP_KEY' => 'base64:c2VjcmV0c2VjcmV0c2VjcmV0c2VjcmV0c2VjcmV0MDE=',
        'APP_LOCALE' => 'en',
        'APP_FALLBACK_LOCALE' => 'en',
        'APP_MAINTENANCE_DRIVER' => 'file',
        'DB_CONNECTION' => 'mysql',
        'DB_SOCKET' => '/run/mysqld/mysqld.sock',
        'DB_HOST' => 'localhost',
        'DB_PORT' => '3306',
        'DB_DATABASE' => 'emailsquire',
        'DB_USERNAME' => 'emailsquire_app',
        'DB_PASSWORD' => 'db-secret-0123',
        'DB_CHARSET' => 'utf8mb4',
        'DB_COLLATION' => 'utf8mb4_unicode_ci',
        'EMAILSQUIRE_GUIDE_SCHEMA' => 'mailserver',
        'SESSION_DRIVER' => 'database',
        'SESSION_LIFETIME' => '30',
        'SESSION_COOKIE' => '__Host-emailsquire',
        'SESSION_SECURE_COOKIE' => 'true',
        'SESSION_HTTP_ONLY' => 'true',
        'SESSION_SAME_SITE' => 'strict',
        'SESSION_PATH' => '/',
        'SESSION_DOMAIN' => 'null',
        'SESSION_ENCRYPT' => 'false',
        'CACHE_STORE' => 'database',
        'QUEUE_CONNECTION' => 'database',
        'DB_QUEUE_RETRY_AFTER' => '150',
        'FILESYSTEM_DISK' => 'local',
        'LOG_CHANNEL' => 'stack',
        'LOG_STACK' => 'single',
        'LOG_LEVEL' => 'info',
        'MAIL_MAILER' => 'smtp',
        'MAIL_HOST' => '127.0.0.1',
        'MAIL_PORT' => '25',
        'MAIL_FROM_NAME' => 'EmailSquire',
        'EMAILSQUIRE_MAIL_FROM' => 'emailsquire@mail.example.org',
        'EMAILSQUIRE_MAIL_HOST' => 'mail.example.org',
        'EMAILSQUIRE_WEBMAIL_URL' => 'https://webmail.example.org',
        'EMAILSQUIRE_HIBP' => 'true',
        'EMAILSQUIRE_REQUIRE_TWO_FACTOR' => 'admins',
        'EMAILSQUIRE_API_TOKENS' => 'admins',
        'DOVEADM_URL' => 'http://127.0.0.1:8081/doveadm/v1',
        'DOVEADM_API_KEY' => 'doveadm-secret-4567',
        'DOVECOT_AUTH_SOCKET' => '/run/dovecot/emailsquire-auth',
    ]);
});

it('lets the webmail address stay empty', function () {
    $env = Dotenv::parse(DeployFiles::fill('env.production.in', [...deployValues(), 'WEBMAIL_URL' => '']));

    expect($env['EMAILSQUIRE_WEBMAIL_URL'])->toBe('');
});

it('restricts the shared doveadm key to quota reads, kicks and user lookups, on loopback only', function () {
    $conf = DeployFiles::fill('dovecot/99-emailsquire.conf.in', deployValues());

    expect($conf)->toContain('doveadm_api_key = doveadm-secret-4567')
        ->toContain('doveadm_allowed_commands = "quota get" kick user')
        ->toContain("listen = 127.0.0.1\n")
        ->toContain('port = 8081')
        ->toContain('unix_listener emailsquire-auth')
        ->toContain('user = emailsquire');
});

it('keeps Roundcube on mod_php and the console on FPM, with token-free access logs', function () {
    $conf = DeployFiles::fill('apache/emailsquire.conf.in', deployValues());

    expect($conf)->toContain('php_admin_flag engine off')
        ->and(substr_count($conf, 'CustomLog /dev/null combined'))->toBe(2)
        ->and($conf)->toContain('IncludeOptional /etc/letsencrypt/options-ssl-apache.conf')
        ->toContain('SSLCertificateFile /etc/letsencrypt/live/admin.example.org/fullchain.pem')
        ->toContain('SSLCertificateKeyFile /etc/letsencrypt/live/admin.example.org/privkey.pem')
        ->toContain('SetHandler "proxy:unix:/run/php/emailsquire/fpm.sock|fcgi://localhost"')
        ->and(substr_count($conf, 'ServerName admin.example.org'))->toBe(2)
        ->and($conf)->toContain('RewriteRule ^ https://admin.example.org%{REQUEST_URI} [R=301,L,NE]');
});

it('ships the PHP-FPM pool with the socket group Apache needs', function () {
    $conf = parse_ini_string(DeployFiles::read('php/php-fpm.conf'), true, INI_SCANNER_RAW);

    expect($conf['emailsquire'])->toMatchArray([
        'user' => 'emailsquire', 'group' => 'emailsquire', 'listen' => '/run/php/emailsquire/fpm.sock',
        'listen.owner' => 'emailsquire', 'listen.group' => 'www-data', 'listen.mode' => '0660', 'clear_env' => 'yes',
        'security.limit_extensions' => '.php',
    ])->and($conf['global']['error_log'])->toBe('/var/lib/emailsquire/storage/logs/fpm.log');
});

it('appends the FPM hardening directives that doctor expects', function () {
    $lines = array_map('trim', explode("\n", DeployFiles::read('php/php.ini.append')));

    foreach ([
        'disable_functions = exec,shell_exec,system,passthru,proc_open,popen,pcntl_exec', 'expose_php = Off',
        'zend.exception_ignore_args = On', 'allow_url_include = Off', 'session.use_strict_mode = 1',
        'post_max_size = 64K', 'opcache.validate_timestamps = 0',
    ] as $directive) {
        expect($lines)->toContain($directive);
    }
});
