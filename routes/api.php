<?php

use App\Http\Controllers\AddressCheckController;
use App\Http\Controllers\AddressController;
use App\Http\Controllers\AuditLogController;
use App\Http\Controllers\Auth\ConfirmPasswordController;
use App\Http\Controllers\Auth\CsrfController;
use App\Http\Controllers\Auth\ForgotPasswordController;
use App\Http\Controllers\Auth\InvitationController;
use App\Http\Controllers\Auth\LogoutAllController;
use App\Http\Controllers\Auth\LogoutController;
use App\Http\Controllers\Auth\MeController;
use App\Http\Controllers\Auth\PasskeySignInController;
use App\Http\Controllers\Auth\ResetPasswordController;
use App\Http\Controllers\Auth\SetupController;
use App\Http\Controllers\Auth\TwoFactorChallengeController;
use App\Http\Controllers\BlockedAddressController;
use App\Http\Controllers\CatchAllController;
use App\Http\Controllers\DashboardController;
use App\Http\Controllers\DomainAccessController;
use App\Http\Controllers\DomainController;
use App\Http\Controllers\DomainDkimController;
use App\Http\Controllers\DomainDnsController;
use App\Http\Controllers\DomainInvitationController;
use App\Http\Controllers\DomainNameController;
use App\Http\Controllers\DomainSelfServiceController;
use App\Http\Controllers\DomainSettingsController;
use App\Http\Controllers\ForwardingController;
use App\Http\Controllers\MailboxBulkController;
use App\Http\Controllers\MailboxController;
use App\Http\Controllers\MailboxPasswordController;
use App\Http\Controllers\MailboxStateController;
use App\Http\Controllers\MailboxUsageController;
use App\Http\Controllers\MailboxWelcomeController;
use App\Http\Controllers\Me\ApiTokenController;
use App\Http\Controllers\Me\PasskeyController;
use App\Http\Controllers\Me\PasswordController;
use App\Http\Controllers\Me\RecoveryCodesController;
use App\Http\Controllers\Me\TwoFactorController;
use App\Http\Controllers\PinnedDomainController;
use App\Http\Controllers\Portal\AliasController as PortalAliasController;
use App\Http\Controllers\Portal\ForwardingController as PortalForwardingController;
use App\Http\Controllers\Portal\MeController as PortalMeController;
use App\Http\Controllers\Portal\PasswordController as PortalPasswordController;
use App\Http\Controllers\SearchController;
use App\Http\Controllers\UserController;
use App\Http\Controllers\UserGrantController;
use App\Http\Controllers\UserInvitationController;
use App\Http\Middleware\AbsoluteSessionLimit;
use App\Http\Middleware\EnsureActiveUser;
use App\Http\Middleware\EnsureSameOrigin;
use App\Http\Middleware\RequireSelfService;
use App\Http\Middleware\RequireTwoFactor;
use App\Http\Middleware\SetLocale;
use App\MailServer\Dkim;
use App\MailServer\Models\Alias;
use App\MailServer\Models\Domain;
use App\MailServer\Models\Mailbox;
use App\Models\BlockedAddress;
use App\Models\User;
use Illuminate\Support\Facades\Route;
use Laravel\Fortify\Http\Controllers\AuthenticatedSessionController;

// Mounted under /api/v1. The SPA authenticates with the session cookie, so these routes use the
// `web` group (sessions, CSRF), not the stateless `api` group.
Route::middleware(['web', EnsureSameOrigin::class])->group(function () {
    Route::get('auth/csrf', CsrfController::class);
    // Fortify's controller and login pipeline (see AppServiceProvider); its own routes are off.
    // No guest middleware: it answers a signed-in client with a redirect. Signing in again is harmless.
    Route::post('auth/login', [AuthenticatedSessionController::class, 'store'])->middleware('throttle:login');
    // Either kind of session signs out here: invalidating the session ends whichever guard it holds.
    Route::post('auth/logout', LogoutController::class)->middleware('auth:web,mailbox');
    Route::post('auth/setup', SetupController::class)->middleware('throttle:10,1');
    // Second sign-in step for a user with a second factor; POST /auth/login left `login.id` in the
    // session. A passkey answer also counts against `passkey-login` (TwoFactorChallengeController).
    Route::post('auth/two-factor-challenge', TwoFactorChallengeController::class)->middleware('throttle:two-factor');
    Route::post('auth/two-factor-challenge/passkey-options', [TwoFactorChallengeController::class, 'passkeyOptions'])->middleware('throttle:passkey-login');
    // Passwordless sign-in with a passkey (PasskeySignInController): ten requests a minute per IP.
    Route::post('auth/passkey/options', [PasskeySignInController::class, 'options'])->middleware('throttle:passkey-login');
    Route::post('auth/passkey', [PasskeySignInController::class, 'store'])->middleware('throttle:passkey-login');
    // Forgotten password: a link by email, then a new password. Neither signs anyone in.
    Route::post('auth/forgot-password', ForgotPasswordController::class)->middleware('throttle:forgot-password');
    Route::post('auth/reset-password', ResetPasswordController::class)->middleware('throttle:reset-password');
    // An invitation link: the token is the credential, sent in the body (never in a URL a server
    // logs). Accepting signs a new person in; an existing user must already be signed in as the
    // invited email.
    Route::post('auth/invitations/lookup', [InvitationController::class, 'show'])->middleware('throttle:invitation-lookup');
    Route::post('auth/invitations/accept', [InvitationController::class, 'accept'])->middleware('throttle:invitation-accept');

    // The mailbox portal: mailbox owners only (`mailbox` guard). A console session gets 401 here, as a
    // portal session does on every console route (auth:web). `auth` ends a session whose mailbox was
    // deleted or disabled since sign-in (Authenticate); AbsoluteSessionLimit gives it 2 hours.
    Route::middleware(['auth:mailbox', AbsoluteSessionLimit::class])->prefix('portal')->group(function () {
        Route::get('me', PortalMeController::class);
        // The owner's own mail password; it checks the current one, so every attempt counts (6 a minute).
        Route::put('password', [PortalPasswordController::class, 'update'])->middleware('throttle:mailbox-password');
        // The owner's own forwarding and aliases. Reads always work. Writes count against 30 a minute
        // per mailbox and need the domain's switch (RequireSelfService answers 403
        // `self_service_disabled` before validation; the repository checks it again under the domain
        // row's lock).
        Route::get('forwarding', [PortalForwardingController::class, 'show']);
        Route::put('forwarding', [PortalForwardingController::class, 'update'])->middleware('throttle:portal-writes', RequireSelfService::class.':forwarding');
        Route::get('aliases', [PortalAliasController::class, 'index']);
        Route::post('aliases', [PortalAliasController::class, 'store'])->middleware('throttle:portal-writes', RequireSelfService::class.':aliases');
        Route::delete('aliases/{local}', [PortalAliasController::class, 'destroy'])->middleware('throttle:portal-writes', RequireSelfService::class.':aliases');
    });

    // The console: console users only (`web` guard).
    // EnsureActiveUser: a session of a user deactivated since sign-in answers 401 and ends.
    // RequireTwoFactor: a user who must have two-factor and has no second factor (confirmed TOTP or a
    // usable passkey) reaches only their profile, two-factor and passkey setup and auth/* until they have.
    Route::middleware(['auth:web', EnsureActiveUser::class, AbsoluteSessionLimit::class, RequireTwoFactor::class])->group(function () {
        Route::get('me', MeController::class);
        Route::patch('me', [MeController::class, 'update']);
        // Step-up: opens the 300 s window that `step-up` routes need (RequireStepUp).
        Route::post('auth/confirm-password', ConfirmPasswordController::class)->middleware('throttle:step-up');
        Route::post('auth/confirm-password/passkey-options', [ConfirmPasswordController::class, 'passkeyOptions'])->middleware('throttle:step-up');
        // "Sign out everywhere": ends the user's other sessions.
        Route::post('auth/logout-all', LogoutAllController::class)->middleware('throttle:logout-all');
        // Own password change; it checks the current password, so it shares step-up's guess limit.
        Route::put('me/password', [PasswordController::class, 'update'])->middleware('throttle:step-up');

        // The signed-in user's own two-factor; /me routes need no can: (RouteAuthorizationTest). Setup
        // and confirm need step-up too, so a stolen session can neither read the secret of an
        // unconfirmed setup nor confirm it with an attacker's app; one window covers the whole flow.
        Route::post('me/two-factor', [TwoFactorController::class, 'store'])->middleware('step-up');
        Route::get('me/two-factor/setup', [TwoFactorController::class, 'setup'])->middleware('step-up');
        Route::post('me/two-factor/confirm', [TwoFactorController::class, 'confirm'])->middleware('step-up');
        Route::delete('me/two-factor', [TwoFactorController::class, 'destroy'])->middleware('step-up');
        Route::get('me/recovery-codes', [RecoveryCodesController::class, 'index'])->middleware('step-up');
        Route::post('me/recovery-codes', [RecoveryCodesController::class, 'store'])->middleware('step-up');
        // The signed-in user's own passkeys (App\Auth\Passkeys). Adding and removing one need step-up,
        // renaming doesn't. The two adding requests also count against step-up's limit (6 a minute).
        // {id} rather than {passkey}: laravel/passkeys binds `passkey` to any user's passkey.
        Route::get('me/passkeys', [PasskeyController::class, 'index']);
        Route::post('me/passkeys/options', [PasskeyController::class, 'options'])->middleware(['step-up', 'throttle:step-up']);
        Route::post('me/passkeys', [PasskeyController::class, 'store'])->middleware(['step-up', 'throttle:step-up']);
        Route::patch('me/passkeys/{id}', [PasskeyController::class, 'update'])->where('id', '[0-9]{1,18}');
        Route::delete('me/passkeys/{id}', [PasskeyController::class, 'destroy'])->where('id', '[0-9]{1,18}')->middleware('step-up');

        // The signed-in user's own API tokens (App\Auth\ApiTokens). Creating one needs step-up, revoking doesn't.
        Route::get('me/tokens', [ApiTokenController::class, 'index']);
        Route::post('me/tokens', [ApiTokenController::class, 'store'])->middleware('step-up');
        Route::delete('me/tokens/{id}', [ApiTokenController::class, 'destroy'])->where('id', '[0-9]{1,18}');

        // Every route below carries a can: middleware (RouteAuthorizationTest enforces it) and a row in
        // the role matrix (Tests\Support\AuthorizationMatrix). Collections every signed-in user may open
        // (viewAny) hold only the domains they have a role on (DomainAccess::scope()).
        Route::get('dashboard', DashboardController::class)->middleware('can:viewAny,'.Domain::class);
        Route::get('search', SearchController::class)->middleware('can:viewAny,'.Domain::class);
        Route::get('addresses', AddressController::class)->middleware('can:viewAny,'.Domain::class);
        // The activity log: the rows each user may read (AuditVisibility), so a role on no domain reads none.
        Route::get('audit-log', [AuditLogController::class, 'index'])->middleware('can:viewAny,'.Domain::class);
        Route::get('audit-log/actors', [AuditLogController::class, 'actors'])->middleware('can:viewAny,'.Domain::class);
        Route::get('me/pinned-domains', [PinnedDomainController::class, 'index'])->middleware('can:viewAny,'.Domain::class);
        Route::put('me/pinned-domains/{domain}', [PinnedDomainController::class, 'store'])->middleware('can:view,domain');
        Route::delete('me/pinned-domains/{domain}', [PinnedDomainController::class, 'destroy'])->middleware('can:view,domain');

        Route::get('domains', [DomainController::class, 'index'])->middleware('can:viewAny,'.Domain::class);
        Route::post('domains', [DomainController::class, 'store'])->middleware('can:create,'.Domain::class);
        Route::get('domains/names', DomainNameController::class)->middleware('can:viewAny,'.Domain::class);
        // can: before step-up, so an out-of-scope domain stays a 404 rather than a 423.
        Route::delete('domains/{domain}', [DomainController::class, 'destroy'])->middleware(['can:delete,domain', 'step-up']);
        Route::get('domains/{domain}/addresses/check', AddressCheckController::class)->middleware('can:view,domain');
        // Limits: anyone with a role reads them, only admins change them (no step-up).
        Route::get('domains/{domain}/settings', [DomainSettingsController::class, 'show'])->middleware('can:viewLimits,domain');
        Route::patch('domains/{domain}/settings', [DomainSettingsController::class, 'update'])->middleware('can:updateLimits,domain');
        // DNS health: any role reads the last check; admins and managers ask for a new one, one a minute
        // per domain (the dns-recheck limiter, counted in the controller after authorization).
        Route::get('domains/{domain}/dns', [DomainDnsController::class, 'show'])->middleware('can:viewDns,domain');
        Route::post('domains/{domain}/dns/recheck', [DomainDnsController::class, 'recheck'])->middleware('can:recheckDns,domain');
        // DKIM keys: any role reads them; server admins, with step-up, queue the DKIM helper's tasks.
        // {selector} is one the helper can act on (esYYYYMMDD plus an optional letter); any other is a 404.
        Route::get('domains/{domain}/dkim', [DomainDkimController::class, 'show'])->middleware('can:viewDkim,domain');
        Route::post('domains/{domain}/dkim/generate', [DomainDkimController::class, 'generate'])->middleware(['can:manageDkim,domain', 'step-up']);
        Route::post('domains/{domain}/dkim/inspect', [DomainDkimController::class, 'inspect'])->middleware(['can:manageDkim,domain', 'step-up']);
        Route::post('domains/{domain}/dkim/{selector}/activate', [DomainDkimController::class, 'activate'])
            ->where('selector', trim(Dkim::SELECTOR, '^$'))->middleware(['can:manageDkim,domain', 'step-up']);
        Route::post('domains/{domain}/dkim/{selector}/retire', [DomainDkimController::class, 'retire'])
            ->where('selector', trim(Dkim::SELECTOR, '^$'))->middleware(['can:manageDkim,domain', 'step-up']);
        // Self-service switches for mailbox owners: any role reads them, admins and managers set them.
        Route::get('domains/{domain}/self-service', [DomainSelfServiceController::class, 'show'])->middleware('can:viewSelfService,domain');
        Route::patch('domains/{domain}/self-service', [DomainSelfServiceController::class, 'update'])->middleware('can:manageSelfService,domain');
        // Access: anyone with a role sees who has it. {user} is a user id; one without a grant on this
        // domain answers 404 like an id nobody has, from the policy, before step-up.
        Route::get('domains/{domain}/access', [DomainAccessController::class, 'index'])->middleware('can:view,domain');
        Route::patch('domains/{domain}/access/{user}', [DomainAccessController::class, 'update'])
            ->whereNumber('user')->middleware(['can:changeAccess,domain,user', 'step-up']);
        Route::delete('domains/{domain}/access/{user}', [DomainAccessController::class, 'destroy'])
            ->whereNumber('user')->middleware(['can:removeAccess,domain,user', 'step-up']);
        // Invitations to a domain: sharing. {invitation} must be one of this domain's (404 otherwise,
        // from the policy, before step-up). Creating and resending share one hourly limit per user.
        Route::post('domains/{domain}/access/invitations', [DomainInvitationController::class, 'store'])
            ->middleware(['can:share,domain', 'step-up', 'throttle:invitations']);
        Route::post('domains/{domain}/access/invitations/{invitation}/resend', [DomainInvitationController::class, 'resend'])
            ->whereNumber('invitation')->middleware(['can:manageInvitation,domain,invitation', 'step-up', 'throttle:invitations']);
        Route::delete('domains/{domain}/access/invitations/{invitation}', [DomainInvitationController::class, 'destroy'])
            ->whereNumber('invitation')->middleware(['can:manageInvitation,domain,invitation', 'step-up']);

        // Invitations from the Users screen: server admins, to the server or to any domain.
        Route::get('users/invitations', [UserInvitationController::class, 'index'])->middleware('can:create,'.User::class);
        Route::post('users/invitations', [UserInvitationController::class, 'store'])
            ->middleware(['can:create,'.User::class, 'step-up', 'throttle:invitations']);
        Route::post('users/invitations/{invitation}/resend', [UserInvitationController::class, 'resend'])
            ->whereNumber('invitation')->middleware(['can:create,'.User::class, 'step-up', 'throttle:invitations']);
        Route::delete('users/invitations/{invitation}', [UserInvitationController::class, 'destroy'])
            ->whereNumber('invitation')->middleware(['can:create,'.User::class, 'step-up']);

        // The Users screen: server admins; to anyone else the users and the screen do not exist (404).
        // {user} is a user id. PATCH checks step-up itself: a name alone needs none, an email, role or
        // status does (UserController::update). Grants and the two-factor reset change the user, so
        // they share the update policy.
        Route::get('users', [UserController::class, 'index'])->middleware('can:viewAny,'.User::class);
        Route::get('users/{user}', [UserController::class, 'show'])->whereNumber('user')->middleware('can:view,user');
        Route::patch('users/{user}', [UserController::class, 'update'])->whereNumber('user')->middleware('can:update,user');
        Route::delete('users/{user}', [UserController::class, 'destroy'])->whereNumber('user')->middleware(['can:delete,user', 'step-up']);
        Route::post('users/{user}/grants', [UserGrantController::class, 'store'])->whereNumber('user')->middleware(['can:update,user', 'step-up']);
        Route::delete('users/{user}/grants/{domain}', [UserGrantController::class, 'destroy'])->whereNumber('user')->middleware(['can:update,user', 'step-up']);
        Route::post('users/{user}/two-factor/reset', [UserController::class, 'resetTwoFactor'])->whereNumber('user')->middleware(['can:update,user', 'step-up']);

        Route::scopeBindings()->group(function () {
            Route::get('domains/{domain}/mailboxes', [MailboxController::class, 'index'])->middleware('can:viewAny,'.Mailbox::class.',domain');
            Route::post('domains/{domain}/mailboxes', [MailboxController::class, 'store'])->middleware('can:create,'.Mailbox::class.',domain');
            Route::get('domains/{domain}/mailboxes/{mailbox}', [MailboxController::class, 'show'])->middleware('can:view,mailbox');
            Route::patch('domains/{domain}/mailboxes/{mailbox}', [MailboxController::class, 'update'])->middleware('can:update,mailbox');
            Route::get('domains/{domain}/mailboxes/{mailbox}/usage', MailboxUsageController::class)->middleware('can:view,mailbox');
            Route::post('domains/{domain}/mailboxes/{mailbox}/password', MailboxPasswordController::class)->middleware('can:update,mailbox');
            // The mailbox's setup instructions (never the password) to an address the sender types. The
            // controller limits them to 10 sent an hour per user, counting only mails that were queued.
            Route::post('domains/{domain}/mailboxes/{mailbox}/welcome', MailboxWelcomeController::class)->middleware('can:update,mailbox');
            Route::post('domains/{domain}/mailboxes/{mailbox}/disable', [MailboxStateController::class, 'disable'])->middleware('can:update,mailbox');
            Route::post('domains/{domain}/mailboxes/{mailbox}/enable', [MailboxStateController::class, 'enable'])->middleware('can:update,mailbox');
            Route::delete('domains/{domain}/mailboxes/{mailbox}', [MailboxStateController::class, 'destroy'])->middleware('can:delete,mailbox');
            Route::post('domains/{domain}/mailboxes/bulk', MailboxBulkController::class)->middleware('can:bulkUpdate,'.Mailbox::class.',domain');
        });

        Route::get('domains/{domain}/forwarding', [ForwardingController::class, 'index'])->middleware('can:viewAny,'.Alias::class.',domain');
        // The catch-all (`@domain`) is the forwarding of the empty local part, `/forwarding/@` (or `%40`).
        // Registered before `{local}`, which would also match `@`, so it gets its own request and controller.
        Route::put('domains/{domain}/forwarding/@', [CatchAllController::class, 'update'])->middleware('can:update,'.Alias::class.',domain');
        Route::delete('domains/{domain}/forwarding/@', [CatchAllController::class, 'destroy'])->middleware('can:delete,'.Alias::class.',domain');
        Route::put('domains/{domain}/forwarding/{local}', [ForwardingController::class, 'update'])->middleware('can:update,'.Alias::class.',domain');
        Route::delete('domains/{domain}/forwarding/{local}', [ForwardingController::class, 'destroy'])->middleware('can:delete,'.Alias::class.',domain');

        Route::get('blocked-addresses', [BlockedAddressController::class, 'index'])->middleware('can:viewAny,'.BlockedAddress::class);
        Route::post('blocked-addresses', [BlockedAddressController::class, 'store'])->middleware('can:create,'.BlockedAddress::class);
        Route::delete('blocked-addresses/{address}', [BlockedAddressController::class, 'destroy'])->middleware('can:delete,'.BlockedAddress::class);
    });
});

// API tokens (X-EmailSquire-Token), outside the `web` group: no session, cookie or CSRF, and a session
// cookie sent along is ignored. SetLocale comes after auth:token, because it reads the user's language.
Route::prefix('token')
    ->middleware(['auth:token', SetLocale::class, RequireTwoFactor::class, 'throttle:api-token'])
    ->group(base_path('routes/token.php'));
