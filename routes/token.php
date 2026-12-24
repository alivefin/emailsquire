<?php

use App\Http\Controllers\AddressCheckController;
use App\Http\Controllers\AddressController;
use App\Http\Controllers\AuditLogController;
use App\Http\Controllers\BlockedAddressController;
use App\Http\Controllers\DashboardController;
use App\Http\Controllers\DomainController;
use App\Http\Controllers\DomainDkimController;
use App\Http\Controllers\DomainDnsController;
use App\Http\Controllers\DomainNameController;
use App\Http\Controllers\DomainSelfServiceController;
use App\Http\Controllers\DomainSettingsController;
use App\Http\Controllers\ForwardingController;
use App\Http\Controllers\MailboxController;
use App\Http\Controllers\MailboxStateController;
use App\Http\Controllers\MailboxUsageController;
use App\Http\Controllers\SearchController;
use App\Http\Controllers\Token\MailboxController as TokenMailboxController;
use App\Http\Controllers\Token\SelfController;
use App\MailServer\Models\Alias;
use App\MailServer\Models\Domain;
use App\MailServer\Models\Mailbox;
use App\Models\BlockedAddress;
use Illuminate\Support\Facades\Route;

// Mounted under /api/v1/token by routes/api.php, behind auth:token: no session, cookie or CSRF. `self`
// needs no ability; every other route has the can: of its console twin (routes/api.php) and after it
// token-can:<ability>, so a domain out of the token's reach stays a 404. The list is closed: a route the
// console guards with step-up never gets a twin here (Tests\Support\TokenRoutes holds the exact map).
Route::get('self', SelfController::class);

Route::get('dashboard', DashboardController::class)->middleware(['can:viewAny,'.Domain::class, 'token-can:read']);
Route::get('search', SearchController::class)->middleware(['can:viewAny,'.Domain::class, 'token-can:read']);
Route::get('addresses', AddressController::class)->middleware(['can:viewAny,'.Domain::class, 'token-can:read']);
Route::get('audit-log', [AuditLogController::class, 'index'])->middleware(['can:viewAny,'.Domain::class, 'token-can:read']);

Route::get('domains', [DomainController::class, 'index'])->middleware(['can:viewAny,'.Domain::class, 'token-can:read']);
Route::post('domains', [DomainController::class, 'store'])->middleware(['can:create,'.Domain::class, 'token-can:domains']);
Route::get('domains/names', DomainNameController::class)->middleware(['can:viewAny,'.Domain::class, 'token-can:read']);
Route::get('domains/{domain}/addresses/check', AddressCheckController::class)->middleware(['can:view,domain', 'token-can:read']);
Route::get('domains/{domain}/settings', [DomainSettingsController::class, 'show'])->middleware(['can:viewLimits,domain', 'token-can:read']);
Route::patch('domains/{domain}/settings', [DomainSettingsController::class, 'update'])->middleware(['can:updateLimits,domain', 'token-can:domains']);
Route::get('domains/{domain}/dns', [DomainDnsController::class, 'show'])->middleware(['can:viewDns,domain', 'token-can:read']);
Route::post('domains/{domain}/dns/recheck', [DomainDnsController::class, 'recheck'])->middleware(['can:recheckDns,domain', 'token-can:domains']);
Route::get('domains/{domain}/dkim', [DomainDkimController::class, 'show'])->middleware(['can:viewDkim,domain', 'token-can:read']);
Route::get('domains/{domain}/self-service', [DomainSelfServiceController::class, 'show'])->middleware(['can:viewSelfService,domain', 'token-can:read']);

Route::scopeBindings()->group(function () {
    Route::get('domains/{domain}/mailboxes', [MailboxController::class, 'index'])->middleware(['can:viewAny,'.Mailbox::class.',domain', 'token-can:read']);
    // Its own controller: a token neither sends nor receives a password.
    Route::post('domains/{domain}/mailboxes', [TokenMailboxController::class, 'store'])->middleware(['can:create,'.Mailbox::class.',domain', 'token-can:mailboxes']);
    Route::get('domains/{domain}/mailboxes/{mailbox}', [MailboxController::class, 'show'])->middleware(['can:view,mailbox', 'token-can:read']);
    Route::patch('domains/{domain}/mailboxes/{mailbox}', [MailboxController::class, 'update'])->middleware(['can:update,mailbox', 'token-can:mailboxes']);
    Route::get('domains/{domain}/mailboxes/{mailbox}/usage', MailboxUsageController::class)->middleware(['can:view,mailbox', 'token-can:read']);
    Route::post('domains/{domain}/mailboxes/{mailbox}/disable', [MailboxStateController::class, 'disable'])->middleware(['can:update,mailbox', 'token-can:mailboxes']);
    Route::post('domains/{domain}/mailboxes/{mailbox}/enable', [MailboxStateController::class, 'enable'])->middleware(['can:update,mailbox', 'token-can:mailboxes']);
});

Route::get('domains/{domain}/forwarding', [ForwardingController::class, 'index'])->middleware(['can:viewAny,'.Alias::class.',domain', 'token-can:read']);
// No token changes the catch-all, `/forwarding/@`: {local} takes no `@`, and is matched on the decoded
// path, so `%40` is a 404 too. Without `forwarding:sensitive` the controller limits what may change.
Route::put('domains/{domain}/forwarding/{local}', [ForwardingController::class, 'update'])
    ->where('local', '[^@/]+')->middleware(['can:update,'.Alias::class.',domain', 'token-can:forwarding']);
Route::delete('domains/{domain}/forwarding/{local}', [ForwardingController::class, 'destroy'])
    ->where('local', '[^@/]+')->middleware(['can:delete,'.Alias::class.',domain', 'token-can:forwarding']);

Route::get('blocked-addresses', [BlockedAddressController::class, 'index'])->middleware(['can:viewAny,'.BlockedAddress::class, 'token-can:read']);
Route::post('blocked-addresses', [BlockedAddressController::class, 'store'])->middleware(['can:create,'.BlockedAddress::class, 'token-can:blocked']);
Route::delete('blocked-addresses/{address}', [BlockedAddressController::class, 'destroy'])->middleware(['can:delete,'.BlockedAddress::class, 'token-can:blocked']);
