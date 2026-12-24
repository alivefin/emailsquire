<?php

use App\Auth\ApiTokens;
use App\Auth\CurrentApiToken;
use App\Auth\DomainAccess;
use App\MailServer\GuideSchema;
use App\MailServer\Models\Domain;
use App\Models\ApiToken;
use App\Models\AuditEntry;
use App\Models\DomainGrant;
use App\Models\ServerStorage;
use App\Models\User;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Route;
use Tests\Support\AuthorizationMatrix as Matrix;

// What a token may reach: its domains cut from its user's current roles. DomainAccess answers for every
// policy, list, search, dashboard and audit query, so the limit is tested there, then once through HTTP.

beforeEach(function () {
    ['admin' => $this->admin, 'manager' => $this->manager, 'viewer' => $this->viewer] = Matrix::seed();
    config(['emailsquire.api_tokens' => 'everyone']);
    $this->a = Domain::query()->findOrFail(Matrix::A_ID);
    $this->b = Domain::query()->findOrFail(Matrix::B_ID);
    $this->limitedToA = tdaToken($this->admin, [$this->a]);
});

/** @param  list<Domain>|null  $domains */
function tdaToken(User $user, ?array $domains): ApiToken
{
    return app(ApiTokens::class)->create($user, 'Laptop', ['mailboxes', 'domains', 'blocked'], $domains, 30)[0];
}

/** The console's own route $method $uri, controller and `can:` included, on a token route. */
function tdaRoute(string $method, string $uri): void
{
    $routes = collect(Route::getRoutes()->getRoutes());
    $self = $routes->sole(fn ($r) => $r->uri() === 'api/v1/token/self');
    $console = $routes->sole(fn ($r) => $r->uri() === "api/v1/{$uri}" && in_array($method, $r->methods(), true));
    $can = array_filter($console->gatherMiddleware(), fn (string $m) => str_starts_with($m, 'can:'));
    Route::match([$method], "api/v1/token/{$uri}", $console->getAction('uses'))->middleware([...$self->gatherMiddleware(), ...$can]);
}

test('a limited token of a server admin is a manager on its domains and nothing elsewhere', function () {
    app(CurrentApiToken::class)->set($this->limitedToA);
    $access = app(DomainAccess::class);
    expect($access->isServerAdmin($this->admin))->toBeFalse()
        ->and($access->role($this->admin, $this->a))->toBe('manager')
        ->and($access->role($this->admin, $this->b))->toBeNull()
        ->and($access->roleForId($this->admin, $this->a->id))->toBe('manager')
        ->and($access->roleForId($this->admin, $this->b->id))->toBeNull()
        ->and($access->scope($this->admin)->ids())->toBe([$this->a->id]);
});

test('a limited token of a server admin writes and shares as a manager would', function () {
    app(CurrentApiToken::class)->set($this->limitedToA);
    $access = app(DomainAccess::class);
    config(['emailsquire.managers_can_share' => false]);
    expect($access->canWrite($this->admin, $this->a))->toBeTrue()
        ->and($access->canWrite($this->admin, $this->b))->toBeFalse()
        ->and($access->canShare($this->admin, $this->a))->toBeFalse();

    config(['emailsquire.managers_can_share' => true]);
    expect($access->canShare($this->admin, $this->a))->toBeTrue()
        ->and($access->canShare($this->admin, $this->b))->toBeFalse();
});

test('an unlimited token leaves its user every role they have', function () {
    app(CurrentApiToken::class)->set(tdaToken($this->admin, null));
    $access = app(DomainAccess::class);
    expect($access->isServerAdmin($this->admin))->toBeTrue()
        ->and($access->role($this->admin, $this->b))->toBe('admin')
        ->and($access->scope($this->admin)->isAll())->toBeTrue();

    app(CurrentApiToken::class)->set(tdaToken($this->viewer, null));
    expect($access->role($this->viewer, $this->a))->toBe('viewer')
        ->and($access->role($this->viewer, $this->b))->toBeNull()
        ->and($access->scope($this->viewer)->ids())->toBe([$this->a->id]);
});

test('a limited token gives no role its user does not have', function () {
    app(CurrentApiToken::class)->set(tdaToken($this->viewer, [$this->a, $this->b]));
    $access = app(DomainAccess::class);
    expect($access->role($this->viewer, $this->a))->toBe('viewer')
        ->and($access->canWrite($this->viewer, $this->a))->toBeFalse()
        ->and($access->role($this->viewer, $this->b))->toBeNull()
        ->and($access->scope($this->viewer)->ids())->toBe([$this->a->id]);

    DomainGrant::query()->where('user_id', $this->viewer->id)->delete();
    $access->forget($this->viewer);
    expect($access->role($this->viewer, $this->a))->toBeNull()
        ->and($access->scope($this->viewer)->ids())->toBe([]);
});

test('a limited token cuts away the user’s other grants', function () {
    DomainGrant::query()->forceCreate(['user_id' => $this->manager->id, 'domain_id' => $this->b->id, 'domain_name' => 'b.org', 'role' => 'viewer']);
    app(CurrentApiToken::class)->set(tdaToken($this->manager, [$this->b]));
    $access = app(DomainAccess::class);

    expect($access->scope($this->manager)->ids())->toBe([$this->b->id])
        ->and($access->role($this->manager, $this->a))->toBeNull()
        ->and($access->role($this->manager, $this->b))->toBe('viewer');
});

test('a deactivated user’s limited token reaches nothing', function () {
    $this->admin->forceFill(['status' => User::STATUS_DEACTIVATED])->save();
    app(CurrentApiToken::class)->set($this->limitedToA);

    expect(app(DomainAccess::class)->role($this->admin, $this->a))->toBeNull()
        ->and(app(DomainAccess::class)->scope($this->admin)->ids())->toBe([]);
});

test('a token whose only domain is gone, renamed or created again reaches none, never all', function (Closure $change) {
    $change(DB::table(GuideSchema::table('virtual_domains')));
    app(CurrentApiToken::class)->set($this->limitedToA);
    $access = app(DomainAccess::class);

    expect($access->scope($this->admin)->ids())->toBe([])
        ->and($access->scope($this->admin)->isAll())->toBeFalse()
        ->and($access->isServerAdmin($this->admin))->toBeFalse()
        ->and($access->role($this->admin, $this->a))->toBeNull()
        ->and($access->roleForId($this->admin, 77))->toBeNull();
})->with([
    'deleted' => [fn ($t) => $t->where('id', Matrix::A_ID)->delete()],
    'created again with a new id' => [function ($t) {
        (clone $t)->where('id', Matrix::A_ID)->delete();
        $t->insert(['id' => 77, 'name' => 'a.org']);
    }],
    'its id reused under another name' => [fn ($t) => $t->where('id', Matrix::A_ID)->update(['name' => 'other.org'])],
]);

test('a token domain counts whatever the spelling of its name', function () {
    DB::table(GuideSchema::table('virtual_domains'))->where('id', Matrix::A_ID)->update(['name' => 'A.org']);
    app(CurrentApiToken::class)->set($this->limitedToA);

    expect(app(DomainAccess::class)->scope($this->admin)->ids())->toBe([$this->a->id]);
});

test('the token limits its own user only', function () {
    $other = User::factory()->create(['is_server_admin' => true]);
    app(CurrentApiToken::class)->set($this->limitedToA);
    $access = app(DomainAccess::class);

    expect($access->isServerAdmin($other))->toBeTrue()
        ->and($access->role($other, $this->b))->toBe('admin')
        ->and($access->scope($other)->isAll())->toBeTrue();
});

test('a token set after the first answer, or another token, changes the next one', function () {
    $access = app(DomainAccess::class);
    expect($access->scope($this->admin)->isAll())->toBeTrue()
        ->and($access->role($this->manager, $this->a))->toBe('manager');

    app(CurrentApiToken::class)->set($this->limitedToA);
    expect($access->scope($this->admin)->ids())->toBe([$this->a->id]);

    app(CurrentApiToken::class)->set(tdaToken($this->admin, [$this->b]));
    expect($access->scope($this->admin)->ids())->toBe([$this->b->id])
        ->and($access->role($this->admin, $this->a))->toBeNull();

    app(CurrentApiToken::class)->set(tdaToken($this->manager, [$this->b]));
    expect($access->role($this->manager, $this->a))->toBeNull()
        ->and($access->scope($this->admin)->isAll())->toBeTrue();
});

test('the token’s domains are read once for many answers', function () {
    app(CurrentApiToken::class)->set($this->limitedToA);
    $access = app(DomainAccess::class);
    $access->scope($this->admin);

    DB::enableQueryLog();
    foreach (range(1, 20) as $id) {
        $access->roleForId($this->admin, $id);
    }
    expect(DB::getQueryLog())->toBe([]);
});

test('lists, search, the dashboard and the audit log show a server admin’s limited token its domain only', function () {
    ServerStorage::query()->forceCreate(['id' => 1, 'total_bytes' => 1000, 'free_bytes' => 400, 'checked_at' => now()]);
    AuditEntry::query()->delete();
    foreach ([['mailbox.create', 'a.org'], ['mailbox.create', 'b.org'], ['user.deactivated', 'a.org'], ['admin.create', null]] as [$action, $domain]) {
        AuditEntry::query()->create([
            'occurred_at' => now(), 'actor_type' => 'cli', 'actor_id' => $domain ?? 'root',
            'action' => $action, 'object_type' => 'mailbox', 'object_key' => "{$action} {$domain}", 'domain_name' => $domain,
        ]);
    }
    foreach (['dashboard', 'search', 'addresses', 'audit-log', 'domains', 'domains/names', 'blocked-addresses'] as $uri) {
        tdaRoute('GET', $uri);
    }
    $get = fn (string $uri) => withToken($this->limitedToA, 'GET', $uri)->assertOk();

    expect($get('domains')->json('data.*.name'))->toBe(['a.org'])
        ->and($get('domains')->json('data.0.role'))->toBe('manager')
        ->and($get('domains/names')->json('data.*.name'))->toBe(['a.org'])
        ->and($get('addresses')->json('data.*.address'))->toEqualCanonicalizing(['john@a.org', 'jack@a.org'])
        ->and($get('addresses?domain=b.org')->json('data'))->toBe([])
        ->and($get('search?q=.org')->json('domains'))->toBe([['name' => 'a.org']])
        ->and($get('search?q=john')->json('addresses.*.address'))->toBe(['john@a.org'])
        ->and($get('blocked-addresses')->json('data.*.address'))->toBe(['spam@a.org'])
        ->and($get('audit-log')->json('data.*.object_key'))->toBe(['mailbox.create a.org'])
        ->and($get('dashboard')->json('counts.domains'))->toBe(1)
        ->and($get('dashboard')->json('recent_activity.*.object_key'))->toBe(['mailbox.create a.org'])
        ->and($get('dashboard')->json('server_storage'))->toBeNull();
});

test('a server admin’s limited token does no admin’s work, and other domains are 404', function () {
    foreach ([['GET', 'domains/{domain}/settings'], ['PATCH', 'domains/{domain}/settings'], ['POST', 'domains'], ['POST', 'blocked-addresses'], ['GET', 'domains/{domain}/mailboxes'], ['GET', 'domains/{domain}/forwarding']] as [$method, $uri]) {
        tdaRoute($method, $uri);
    }

    foreach (['settings', 'mailboxes', 'forwarding'] as $under) {
        withToken($this->limitedToA, 'GET', "domains/a.org/{$under}")->assertOk();
        withToken($this->limitedToA, 'GET', "domains/b.org/{$under}")->assertNotFound();
    }
    withToken($this->limitedToA, 'PATCH', 'domains/a.org/settings', ['max_mailboxes' => 5])->assertForbidden();
    withToken($this->limitedToA, 'PATCH', 'domains/b.org/settings', ['max_mailboxes' => 5])->assertNotFound();
    withToken($this->limitedToA, 'POST', 'domains', ['name' => 'new.org'])->assertForbidden();
    withToken($this->limitedToA, 'POST', 'blocked-addresses', ['address' => 'new@a.org'])->assertForbidden();
});

test('a change made with a token names the token in its audit row', function () {
    tdaRoute('PATCH', 'domains/{domain}/settings');
    $token = tdaToken($this->admin, null);

    withToken($token, 'PATCH', 'domains/a.org/settings', ['max_mailboxes' => 5])->assertOk();

    $row = AuditEntry::query()->where('action', 'domain.limits_changed')->sole();
    expect($row->actor_type)->toBe('user')
        ->and($row->actor_id)->toBe((string) $this->admin->id)
        ->and($row->api_token_id)->toBe($token->id)
        ->and($row->api_token_name)->toBe('Laptop');
});
