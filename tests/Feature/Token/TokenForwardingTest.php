<?php

use App\MailServer\GuideSchema;
use App\MailServer\Models\Mailbox;
use App\MailServer\Repositories\MailboxRepository;
use App\Models\AuditEntry;
use App\Models\BlockedAddress;
use App\Models\DisabledMailbox;
use App\Models\User;
use Illuminate\Database\Connection;
use Illuminate\Database\Events\TransactionBeginning;
use Illuminate\Database\QueryException;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Event;
use Illuminate\Support\Facades\Http;
use Tests\Support\AuthorizationMatrix as Matrix;
use Tests\Support\TokenRoutes;

// Changing forwarding with a token. $this->plain is a server admin's token with `forwarding`, limited to
// a.org; $this->sensitive has `forwarding:sensitive` too.

beforeEach(function () {
    $this->admin = Matrix::seed()['admin'];
    config(['emailsquire.api_tokens' => 'everyone']);
    $this->plain = TokenRoutes::token($this->admin, ['forwarding'], [Matrix::A_ID]);
    $this->sensitive = TokenRoutes::token($this->admin, ['forwarding', 'forwarding:sensitive'], [Matrix::A_ID]);
});

/** @param  list<string>  $destinations */
function seedForwarding(string $source, array $destinations): void
{
    $domain = DB::table(GuideSchema::table('virtual_domains'))->where('name', substr($source, strrpos($source, '@') + 1))->value('id');
    foreach ($destinations as $destination) {
        DB::table(GuideSchema::table('virtual_aliases'))->insert(['domain_id' => $domain, 'source' => $source, 'destination' => $destination]);
    }
}

/** @return list<string> */
function tfTargets(string $source): array
{
    return DB::table(GuideSchema::table('virtual_aliases'))->where('source', $source)->orderBy('id')->pluck('destination')->all();
}

/** Every forwarding row and the number of audit rows: what a refused request must leave as it was. */
function tfState(): array
{
    return [
        DB::table(GuideSchema::table('virtual_aliases'))->orderBy('id')->get()->map(fn ($r) => (array) $r)->all(),
        AuditEntry::query()->count(),
    ];
}

/** Another connection, which gives up a row lock after a second. */
function tfOther(): Connection
{
    $other = DB::build(config('database.connections.'.config('database.default')));
    $other->statement('set innodb_lock_wait_timeout = 1');

    return $other;
}

test('a token creates, changes and removes forwarding inside its domains', function () {
    withToken($this->plain, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['john@a.org']])->assertCreated()
        ->assertJsonPath('targets', [['address' => 'john@a.org', 'kind' => 'mailbox']]);
    withToken($this->plain, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['John@A.org', 'jack@a.org']])->assertOk();
    expect(tfTargets('sales@a.org'))->toBe(['john@a.org', 'jack@a.org'])
        ->and(AuditEntry::query()->where('action', 'forwarding.replace')->pluck('api_token_name')->all())->toBe(['Laptop', 'Laptop']);

    withToken($this->plain, 'DELETE', 'domains/a.org/forwarding/sales')->assertNoContent();
    expect(tfTargets('sales@a.org'))->toBe([]);
    withToken($this->plain, 'DELETE', 'domains/a.org/forwarding/sales')->assertNotFound();
});

test('an old outside target may stay but a new one may not be added', function () {
    seedForwarding('sales@a.org', ['john@a.org', 'x@elsewhere.test']);
    withToken($this->plain, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['x@elsewhere.test']])->assertOk();
    withToken($this->plain, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['y@elsewhere.test']])
        ->assertForbidden()->assertJsonPath('code', 'forwarding_sensitive');
});

test('an old outside target may stay whatever the spelling of its row, and beside a new one inside', function () {
    seedForwarding('sales@a.org', ['X@Elsewhere.test', 'jack@b.org']);

    withToken($this->plain, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['x@elsewhere.test', 'jack@b.org', 'john@a.org']])->assertOk();
    expect(tfTargets('sales@a.org'))->toBe(['x@elsewhere.test', 'jack@b.org', 'john@a.org']);
});

test('forwarding to outside targets may be removed', function () {
    seedForwarding('sales@a.org', ['x@elsewhere.test']);

    withToken($this->plain, 'DELETE', 'domains/a.org/forwarding/sales')->assertNoContent();
});

test('a domain out of reach on this server and one outside it give the same answer', function () {
    // What the walk would say of b.org: a loop back to the source, and one of its own. The catch-all on
    // a.org turns on the check for unknown addresses.
    seedForwarding('back@b.org', ['sales@a.org']);
    seedForwarding('round@b.org', ['round2@b.org']);
    seedForwarding('round2@b.org', ['round@b.org']);
    seedForwarding('@a.org', ['john@a.org']);
    $before = tfState();

    $answers = [];
    foreach (['y@elsewhere.test', 'john@b.org', 'jack@b.org', 'nobody@b.org', 'back@b.org', 'round@b.org', 'Back@B.ORG', 'spam@b.org', 'x@sub.a.org'] as $target) {
        $answers[$target] = withToken($this->plain, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['john@a.org', $target]]);
    }

    foreach ($answers as $target => $answer) {
        expect($answer->status())->toBe(403, $target)
            ->and($answer->getContent())->toBe($answers['y@elsewhere.test']->getContent(), $target);
    }
    $answers['y@elsewhere.test']->assertHeader('Content-Type', 'application/problem+json')->assertExactJson([
        'type' => 'about:blank', 'title' => 'Forbidden', 'status' => 403,
        'detail' => __('emailsquire.api_tokens.forwarding_sensitive'), 'code' => 'forwarding_sensitive',
    ]);
    expect(tfState())->toBe($before);
});

test('a loop inside the token’s domains is still explained', function () {
    seedForwarding('back@a.org', ['sales@a.org']);

    withToken($this->plain, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['back@a.org']])
        ->assertUnprocessable()->assertJsonStructure(['errors' => ['targets.0']]);
    // With a target out of reach beside it, that comes first.
    withToken($this->plain, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['back@a.org', 'john@b.org']])
        ->assertForbidden()->assertJsonPath('code', 'forwarding_sensitive');
});

test('a token for all domains reaches every domain of the server, and nothing outside it', function () {
    $all = TokenRoutes::token($this->admin, ['forwarding']);

    withToken($all, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['john@b.org']])->assertCreated();
    withToken($all, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['y@elsewhere.test']])
        ->assertForbidden()->assertJsonPath('code', 'forwarding_sensitive');
});

test('a manager’s token for all domains reaches only the domains the manager has a role on', function () {
    $manager = TokenRoutes::token(User::query()->where('email', 'manager@console.test')->sole(), ['forwarding']);

    withToken($manager, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['john@a.org']])->assertCreated();
    withToken($manager, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['john@b.org']])
        ->assertForbidden()->assertJsonPath('code', 'forwarding_sensitive');
});

test('a reachable domain counts whatever the spelling of its row', function () {
    DB::table(GuideSchema::table('virtual_domains'))->where('id', Matrix::A_ID)->update(['name' => 'A.Org']);

    withToken($this->plain, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['john@a.org']])->assertCreated();
});

dataset('mailbox source requests', [
    'PUT' => ['PUT', ['targets' => ['jack@a.org']]],
    'PUT with keep_copy' => ['PUT', ['targets' => ['jack@a.org'], 'keep_copy' => true]],
    'PUT with redirect_mailbox' => ['PUT', ['targets' => ['jack@a.org'], 'redirect_mailbox' => true]],
    'DELETE' => ['DELETE', []],
]);

test('the forwarding of a mailbox is refused, whatever else is wrong with the request', function (string $method, array $body) {
    $send = fn (string $local = 'john') => withToken($this->plain, $method, "domains/a.org/forwarding/{$local}", $body);
    $before = tfState();
    $first = $send()->assertForbidden()->assertJsonPath('code', 'forwarding_sensitive');
    expect(tfState())->toBe($before);

    // It forwards already, also to the very same target, and it is blocked.
    seedForwarding('john@a.org', ['jack@a.org', 'john@a.org']);
    BlockedAddress::query()->forceCreate(['address' => 'john@a.org', 'reason' => 'left']);
    $before = tfState();
    expect($send()->assertForbidden()->getContent())->toBe($first->getContent())
        ->and($send('John')->assertForbidden()->getContent())->toBe($first->getContent())
        ->and(tfState())->toBe($before);
})->with('mailbox source requests');

test('a disabled mailbox and one stored in mixed case are mailboxes too', function (string $method, array $body, string $stored, bool $disabled, array $locals) {
    $id = DB::table(GuideSchema::table('virtual_users'))->insertGetId(['domain_id' => Matrix::A_ID, 'email' => $stored, 'password' => '{BLF-CRYPT}x', 'quota' => 0]);
    if ($disabled) {
        Http::fake();
        app(MailboxRepository::class)->disable(Mailbox::query()->findOrFail($id));
        expect(DisabledMailbox::query()->where('mailbox_email', $stored)->exists())->toBeTrue();
    }
    foreach ([false, true] as $forwards) {
        if ($forwards) {
            seedForwarding(strtolower($stored), ['jack@a.org', $stored]);
        }
        $before = tfState();
        foreach ($locals as $local) {
            withToken($this->plain, $method, "domains/a.org/forwarding/{$local}", $body)
                ->assertForbidden()->assertJsonPath('code', 'forwarding_sensitive');
            expect(tfState())->toBe($before, $local);
        }
    }
})->with('mailbox source requests')->with([
    'disabled' => ['anna@a.org', true, ['anna', 'Anna']],
    'mixed case' => ['Anna@A.org', false, ['anna', 'Anna']],
    'mixed case and disabled' => ['Anna@A.org', true, ['anna', 'Anna']],
]);

test('with forwarding:sensitive a token forwards anywhere, a mailbox’s mail too, by the console’s rules', function () {
    $put = fn (string $local, array $body) => withToken($this->sensitive, 'PUT', "domains/a.org/forwarding/{$local}", $body);

    $put('sales', ['targets' => ['y@elsewhere.test', 'john@b.org']])->assertCreated();
    $put('john', ['targets' => ['y@elsewhere.test'], 'keep_copy' => true])->assertCreated()->assertJsonPath('keep_copy', true);
    $put('john', ['targets' => ['z@elsewhere.test'], 'redirect_mailbox' => true])->assertOk()->assertJsonPath('keep_copy', false);
    // The console asks for one of the two flags; so does the token route.
    $put('john', ['targets' => ['z@elsewhere.test']])->assertUnprocessable()->assertJsonPath('code', 'redirect_not_confirmed');
    withToken($this->sensitive, 'DELETE', 'domains/a.org/forwarding/john')->assertNoContent();
    expect(tfTargets('sales@a.org'))->toBe(['y@elsewhere.test', 'john@b.org'])->and(tfTargets('john@a.org'))->toBe([]);
});

test('no token reaches the catch-all', function (string $method, string $path) {
    seedForwarding('@a.org', ['john@a.org']);
    $before = tfState();

    withToken($this->sensitive, $method, "domains/a.org/{$path}", ['targets' => ['jack@a.org']])->assertNotFound();
    expect(tfState())->toBe($before);
})->with(['PUT', 'DELETE'])->with(['forwarding/@', 'forwarding/%40', 'forwarding/@a.org', 'forwarding/%40a.org', 'forwarding/%20@']);

test('the refusal is in the language of the token’s user', function () {
    $this->admin->forceFill(['locale' => 'fi'])->save();

    $detail = withToken($this->plain, 'DELETE', 'domains/a.org/forwarding/john')->assertForbidden()->json('detail');
    expect($detail)->toBe(__('emailsquire.api_tokens.forwarding_sensitive', [], 'fi'))
        ->not->toBe(__('emailsquire.api_tokens.forwarding_sensitive', [], 'en'));
});

test('a mailbox created just before the change begins is seen', function (string $method, array $body) {
    seedForwarding('sales@a.org', ['jack@a.org']);
    $other = tfOther();
    $created = false;
    // Another writer's mailbox commits after route binding, just as this write opens its transaction.
    Event::listen(TransactionBeginning::class, function () use ($other, &$created) {
        if (! $created) {
            $created = true;
            $other->table(GuideSchema::table('virtual_users'))->insert(['domain_id' => Matrix::A_ID, 'email' => 'sales@a.org', 'password' => 'x', 'quota' => 0]);
        }
    });

    try {
        withToken($this->plain, $method, 'domains/a.org/forwarding/sales', $body)->assertForbidden()->assertJsonPath('code', 'forwarding_sensitive');
    } finally {
        $other->disconnect();
    }
    expect($created)->toBeTrue()->and(tfTargets('sales@a.org'))->toBe(['jack@a.org']);
})->with('mailbox source requests');

test('until the change commits, no mailbox can appear at the source and no target’s domain can go', function () {
    DB::table(GuideSchema::table('virtual_domains'))->insert(['id' => 40, 'name' => 'c.org']);
    $plain = TokenRoutes::token($this->admin, ['forwarding'], [Matrix::A_ID, 40]);
    $other = tfOther();
    $blocked = [];
    // Straight into the tables, as a script beside the console would: SourceLock does not stop it.
    $attempts = [
        'mailbox' => fn () => $other->table(GuideSchema::table('virtual_users'))->insert(['domain_id' => Matrix::A_ID, 'email' => 'sales@a.org', 'password' => 'x', 'quota' => 0]),
        'domain' => fn () => $other->table(GuideSchema::table('virtual_domains'))->where('id', 40)->delete(),
    ];
    DB::listen(function ($query) use ($attempts, &$blocked) {
        if ($blocked === [] && $query->connectionName === config('database.default') && str_starts_with($query->sql, 'insert into') && str_contains($query->sql, 'virtual_aliases')) {
            foreach ($attempts as $name => $attempt) {
                $blocked[$name] = false;
                try {
                    $attempt();
                } catch (QueryException $e) {
                    $blocked[$name] = ($e->errorInfo[1] ?? null) === 1205;
                }
            }
        }
    });

    try {
        withToken($plain, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['info@c.org']])->assertCreated();
    } finally {
        $other->disconnect();
    }
    expect($blocked)->toBe(['mailbox' => true, 'domain' => true]);
});

test('locks are taken in order: domains, mailboxes, aliases; removing takes no mailbox lock', function () {
    seedForwarding('sales@a.org', ['jack@a.org']);
    $locks = [];
    DB::listen(function ($query) use (&$locks) {
        if (preg_match('/lock in share mode|for update/', $query->sql) === 1 && preg_match('/virtual_(domains|users|aliases)/', $query->sql, $m) === 1) {
            $locks[] = $m[1];
        }
    });

    withToken($this->plain, 'PUT', 'domains/a.org/forwarding/sales', ['targets' => ['john@a.org']])->assertOk();
    expect(array_values(array_unique($locks)))->toBe(['domains', 'users', 'aliases'])
        ->and($locks)->toBe(['domains', 'domains', 'users', 'users', 'aliases']);

    $locks = [];
    withToken($this->plain, 'DELETE', 'domains/a.org/forwarding/sales')->assertNoContent();
    expect($locks)->toBe(['aliases']);
});
