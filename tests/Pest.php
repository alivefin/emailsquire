<?php

use App\Doctor\SmtpProbe;
use App\MailServer\Dns\DnsResolver;
use App\MailServer\Dovecot\DoveadmClient;
use App\MailServer\Dovecot\DovecotAuthClient;
use App\MailServer\Dovecot\PasswordChecker;
use App\Models\ApiToken;
use App\Models\Passkey;
use App\Models\User;
use Illuminate\Foundation\Testing\DatabaseTruncation;
use Illuminate\Http\Client\ConnectionException;
use Illuminate\Support\Collection;
use Illuminate\Support\Facades\Auth;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Http;
use Illuminate\Testing\TestResponse;
use Laravel\Fortify\Fortify;
use Laravel\Fortify\RecoveryCode;
use Laravel\Passkeys\Support\WebAuthn;
use PragmaRX\Google2FA\Google2FA;
use Symfony\Component\Uid\Uuid;
use Tests\Support\FakeAuthenticator;
use Tests\Support\FakePasswordChecker;
use Tests\Support\StubDnsResolver;
use Tests\TestCase;
use Webauthn\CredentialRecord;
use Webauthn\TrustPath\EmptyTrustPath;

// Truncation instead of transactions: fixture DDL commits implicitly.
uses(TestCase::class, DatabaseTruncation::class)->in('Feature', 'MailTruth');
uses(TestCase::class)->in('Unit');

// Mail-truth tests talk to the real doveadm API in the container; TestCase prevents stray requests.
pest()->beforeEach(fn () => Http::allowStrayRequests())->in('MailTruth');

// Feature tests never reach a Dovecot auth socket: mailbox passwords are checked by a fake that
// accepts only what a test tells it to (app(PasswordChecker::class)->accept(...)). Mail truth uses the real one.
pest()->beforeEach(fn () => app()->instance(PasswordChecker::class, new FakePasswordChecker))->in('Feature');

// Nor a DNS resolver: every name answers like NXDOMAIN until a test sets records (app(DnsResolver::class)->set(...)).
pest()->beforeEach(fn () => app()->instance(DnsResolver::class, new StubDnsResolver))->in('Feature');

/**
 * Points every server check at paths, a socket and a doveadm URL that don't exist, so doctor
 * tests that run all checks never read the developer's own host. With $fakeDoveadm, doveadm
 * also answers as unreachable; leave it off where a test fakes doveadm itself, since a throwing
 * fake would run before (and break) any later one.
 */
function isolateDoctorFromHost(bool $fakeDoveadm = true): void
{
    $missing = '/nonexistent/emailsquire-test';

    config()->set([
        'emailsquire.paths.postfix_main_cf' => "{$missing}/main.cf",
        'emailsquire.paths.mail_root' => "{$missing}/vmail",
        'emailsquire.paths.trash_dir' => "{$missing}/vmail/.emailsquire-trash",
        'emailsquire.paths.dkim_dir' => "{$missing}/dkim",
        'emailsquire.paths.dkim_selector_map' => "{$missing}/rspamd/emailsquire/dkim_selectors.map",
        'emailsquire.paths.rspamd_config_dir' => "{$missing}/rspamd",
        'emailsquire.paths.fpm_php_ini' => "{$missing}/php.ini",
        'emailsquire.dovecot_auth.socket' => "{$missing}/auth.sock",
        'emailsquire.doveadm.url' => 'http://doveadm.invalid/doveadm/v1',
    ]);
    app()->forgetInstance(DoveadmClient::class);
    app()->forgetInstance(DovecotAuthClient::class);
    // No real Postfix in tests: the SMTP check sees a server that accepts the sender.
    app()->instance(SmtpProbe::class, new class extends SmtpProbe
    {
        public function refusal(string $sender, float $timeout = 3.0): ?string
        {
            return null;
        }
    });

    if ($fakeDoveadm) {
        Http::fake(fn () => throw new ConnectionException('doveadm is not reachable in tests'));
    }
}

/**
 * Marks the session as freshly step-up confirmed (RequireStepUp), as a successful
 * POST /auth/confirm-password would; StepUpTest covers the real confirmation.
 */
function confirmStepUp(): void
{
    test()->withSession(['auth.password_confirmed_at' => now()->timestamp]);
}

/**
 * Inserts a `sessions` row as the database session driver would for a signed-in browser of $user
 * (or, with null, a browser nobody is signed in to yet, such as a pending two-factor sign-in).
 */
function insertSessionRow(?int $userId, string $id): void
{
    DB::table('sessions')->insert([
        'id' => $id,
        'user_id' => $userId,
        'ip_address' => '203.0.113.7',
        'user_agent' => 'test',
        'payload' => base64_encode(serialize([])),
        'last_activity' => now()->getTimestamp(),
    ]);
}

/** @return list<string> */
function sessionRowIds(): array
{
    return DB::table('sessions')->orderBy('id')->pluck('id')->all();
}

/** Confirmed two-factor with 8 fresh recovery codes; returns the plain secret. */
function tfaEnrol(User $user): string
{
    $secret = app(Google2FA::class)->generateSecretKey();
    $user->forceFill([
        'two_factor_secret' => Fortify::currentEncrypter()->encrypt($secret),
        'two_factor_recovery_codes' => Fortify::currentEncrypter()->encrypt(json_encode(Collection::times(8, fn () => RecoveryCode::generate())->all())),
        'two_factor_confirmed_at' => now(),
    ])->save();

    return $secret;
}

function tfaOtp(string $secret): string
{
    return app(Google2FA::class)->getCurrentOtp($secret);
}

/**
 * Stores $authenticator's credential as $user's passkey, as a registration would (counter 0, the
 * user's handle), without a ceremony.
 */
function passkeyEnrol(User $user, FakeAuthenticator $authenticator, string $name = 'Laptop', bool $disabled = false): Passkey
{
    $record = CredentialRecord::create(
        publicKeyCredentialId: $authenticator->credentialId,
        type: 'public-key',
        transports: ['internal'],
        attestationType: 'none',
        trustPath: EmptyTrustPath::create(),
        aaguid: Uuid::fromString('00000000-0000-0000-0000-000000000000'),
        credentialPublicKey: $authenticator->coseKey(),
        userHandle: $user->getPasskeyUserHandle(),
        counter: 0,
    );
    $passkey = new Passkey;
    $passkey->forceFill([
        'user_id' => $user->id,
        'name' => $name,
        'credential_id' => $authenticator->id(),
        'credential' => json_decode(WebAuthn::toJson($record), true),
        'disabled_at' => $disabled ? now() : null,
    ])->save();

    // Recovery codes come with the first second factor.
    if ($user->two_factor_recovery_codes === null) {
        $user->forceFill(['two_factor_recovery_codes' => Fortify::currentEncrypter()->encrypt(json_encode(['aaaa-bbbb', 'cccc-dddd']))])->save();
    }

    return $passkey;
}

/**
 * Sends a request to /api/v1/token/$uri with $token in the header, as a new request to a fresh PHP-FPM
 * worker would arrive: one test's requests share an application, and a cached user would hide a
 * revocation. Anyone signed in with actingAs() is forgotten.
 *
 * Of a model only the hash is known, so it is first given a plaintext the helper knows; the plaintext
 * ApiTokens::create() answered stops working then.
 *
 * @param  array<string, mixed>  $body
 */
function withToken(ApiToken|string $token, string $method, string $uri, array $body = []): TestResponse
{
    if ($token instanceof ApiToken) {
        $plain = "esq_test_{$token->id}";
        DB::table('api_tokens')->where('id', $token->id)->update(['token_hash' => hash('sha256', $plain)]);
        $token = $plain;
    }
    $default = Auth::getDefaultDriver();
    Auth::forgetGuards();
    app()->forgetScopedInstances();

    try {
        return test()->json($method, "/api/v1/token/{$uri}", $body, ['X-EmailSquire-Token' => $token]);
    } finally {
        // auth:token made `token` the default guard; the next request starts with the usual one.
        Auth::forgetGuards();
        Auth::shouldUse($default);
    }
}

/** A fixture module's directory, as an operator would list it (relative to the app's base directory). */
function fixtureModule(string $name): string
{
    return 'tests/fixtures/modules/'.$name;
}

/** Boots a fresh application with EMAILSQUIRE_MODULES set to $modules, as PHP-FPM would. */
function bootWithModules(string $modules): void
{
    $previous = [$_ENV['EMAILSQUIRE_MODULES'] ?? null, $_SERVER['EMAILSQUIRE_MODULES'] ?? null, getenv('EMAILSQUIRE_MODULES')];
    $_ENV['EMAILSQUIRE_MODULES'] = $_SERVER['EMAILSQUIRE_MODULES'] = $modules;
    putenv("EMAILSQUIRE_MODULES={$modules}");
    try {
        test()->refreshApplication();
    } finally {
        [$env, $server, $put] = $previous;
        if ($env === null) {
            unset($_ENV['EMAILSQUIRE_MODULES']);
        } else {
            $_ENV['EMAILSQUIRE_MODULES'] = $env;
        }
        if ($server === null) {
            unset($_SERVER['EMAILSQUIRE_MODULES']);
        } else {
            $_SERVER['EMAILSQUIRE_MODULES'] = $server;
        }
        putenv($put === false ? 'EMAILSQUIRE_MODULES' : "EMAILSQUIRE_MODULES={$put}");
    }
}
