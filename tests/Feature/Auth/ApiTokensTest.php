<?php

use App\Auth\ApiTokens;
use App\MailServer\Exceptions\ApiTokensDisabled;
use App\MailServer\Exceptions\Conflict;
use App\MailServer\GuideSchema;
use App\MailServer\Models\Domain;
use App\Models\ApiToken;
use App\Models\AuditEntry;
use App\Models\User;
use Illuminate\Auth\AuthenticationException;
use Illuminate\Database\Events\QueryExecuted;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Event;
use Illuminate\Validation\ValidationException;
use Tests\Support\GuideFixture;

beforeEach(function () {
    config(['emailsquire.api_tokens' => 'admins']);
    $this->admin = User::factory()->create(['email' => 'ada@console.test', 'is_server_admin' => true, 'password_set_at' => now()]);
});

function atMake(User $user, array $attributes = []): ApiToken
{
    return ApiToken::factory()->create(array_merge(['user_id' => $user->id], $attributes));
}

test('create stores only the hash and returns the token once', function () {
    [$token, $plain] = app(ApiTokens::class)->create($this->admin, 'Laptop', ['mailboxes'], null, 90);
    expect($plain)->toMatch('/^esq_[A-Za-z0-9_-]{43}$/')
        ->and($token->token_hash)->toBe(hash('sha256', $plain))
        ->and($token->last_four)->toBe(substr($plain, -4))
        ->and($token->abilities)->toBe(['read', 'mailboxes'])
        ->and(json_encode(DB::table('api_tokens')->get()))->not->toContain($plain)
        ->and(json_encode(DB::table('audit_log')->get()))->not->toContain($plain);
});

test('create keeps the abilities in canonical order, once each, and always includes read', function () {
    [$token] = app(ApiTokens::class)->create($this->admin, 'Order', ['blocked', 'read', 'mailboxes', 'blocked'], null, 30);

    expect($token->abilities)->toBe(['read', 'mailboxes', 'blocked'])
        ->and($token->all_domains)->toBeTrue()
        ->and($token->expires_at->isSameDay(now()->addDays(30)))->toBeTrue();
});

test('create limits the token to the given domains and audits their names', function () {
    GuideFixture::load('trixie');
    $domain = Domain::query()->where('name', 'example.org')->firstOrFail();

    [$token] = app(ApiTokens::class)->create($this->admin, 'Scoped', ['forwarding'], [$domain], 30);

    expect($token->all_domains)->toBeFalse()
        ->and($token->domains()->get()->map(fn ($d) => [$d->domain_id, $d->domain_name])->all())->toBe([[$domain->id, 'example.org']]);
    $entry = AuditEntry::query()->where('action', 'api_token.created')->sole();
    expect($entry->object_type)->toBe('user')
        ->and($entry->object_key)->toBe('ada@console.test')
        ->and($entry->domain_name)->toBeNull()
        ->and($entry->changes)->toMatchArray(['name' => 'Scoped', 'abilities' => ['read', 'forwarding'], 'domains' => ['example.org']])
        ->and($entry->changes['expires_at'])->toBeString();
});

test('create audits "all" for a token without a domain list', function () {
    app(ApiTokens::class)->create($this->admin, 'Everything', [], null, 30);

    expect(AuditEntry::query()->where('action', 'api_token.created')->sole()->changes['domains'])->toBe('all');
});

test('find returns the live token of an allowed user', function () {
    [$token, $plain] = app(ApiTokens::class)->create($this->admin, 'Laptop', [], null, 30);

    expect(app(ApiTokens::class)->find($plain)?->is($token))->toBeTrue();
});

test('find returns the token of a non-admin when the setting is everyone', function () {
    config(['emailsquire.api_tokens' => 'everyone']);
    $ben = User::factory()->create(['is_server_admin' => false, 'password_set_at' => now()]);
    [, $plain] = app(ApiTokens::class)->create($ben, 'Mine', [], null, 30);

    expect(app(ApiTokens::class)->find($plain))->not->toBeNull();
});

test('find returns null unless the token is live and its user may have one', function (string $case) {
    [$token, $plain] = app(ApiTokens::class)->create($this->admin, 'Laptop', [], null, 30);
    match ($case) {
        'unknown' => $plain = 'esq_'.str_repeat('a', 43),
        'expired' => $token->forceFill(['expires_at' => now()->subSecond()])->save(),
        'revoked' => $token->forceFill(['revoked_at' => now()])->save(),
        'deactivated' => $this->admin->forceFill(['status' => 'deactivated'])->save(),
        'off' => config(['emailsquire.api_tokens' => 'off']),
        'typo' => config(['emailsquire.api_tokens' => 'typo']),
        'non-admin' => $this->admin->forceFill(['is_server_admin' => false])->save(),
    };

    expect(app(ApiTokens::class)->find($plain))->toBeNull();
})->with(['unknown', 'expired', 'revoked', 'deactivated', 'off', 'typo', 'non-admin']);

test('allowedFor follows the setting and the user', function () {
    $api = app(ApiTokens::class);
    $plain = User::factory()->create(['is_server_admin' => false, 'password_set_at' => now()]);
    $inactive = User::factory()->create(['is_server_admin' => true, 'status' => 'deactivated', 'password_set_at' => now()]);

    expect($api->allowedFor($this->admin))->toBeTrue()
        ->and($api->allowedFor($plain))->toBeFalse()
        ->and($api->allowedFor($inactive))->toBeFalse();
    config(['emailsquire.api_tokens' => 'everyone']);
    expect($api->allowedFor($plain))->toBeTrue()
        ->and($api->allowedFor($inactive))->toBeFalse();
    config(['emailsquire.api_tokens' => 'off']);
    expect($api->allowedFor($this->admin))->toBeFalse();
});

test('the eleventh live token is refused; expired and revoked ones do not count', function () {
    atMake($this->admin, ['expires_at' => now()->subDay()]);
    atMake($this->admin, ['revoked_at' => now()]);
    foreach (range(1, 10) as $i) {
        app(ApiTokens::class)->create($this->admin, "Token {$i}", [], null, 30);
    }

    try {
        app(ApiTokens::class)->create($this->admin, 'One too many', [], null, 30);
        $this->fail('Expected a Conflict.');
    } catch (Conflict $e) {
        expect($e->errorCode)->toBe('token_limit');
    }
    expect(ApiToken::query()->where('name', 'One too many')->exists())->toBeFalse()
        ->and(AuditEntry::query()->where('action', 'api_token.created')->count())->toBe(10);
});

test('another user\'s tokens do not count towards the limit', function () {
    $ben = User::factory()->create(['is_server_admin' => true, 'password_set_at' => now()]);
    foreach (range(1, 10) as $i) {
        atMake($ben);
    }

    app(ApiTokens::class)->create($this->admin, 'Mine', [], null, 30);

    expect(ApiToken::query()->where('user_id', $this->admin->id)->count())->toBe(1);
});

test('create locks the user row FOR UPDATE before counting the tokens', function () {
    $queries = [];
    Event::listen(QueryExecuted::class, function (QueryExecuted $q) use (&$queries) {
        $queries[] = strtolower($q->sql);
    });

    app(ApiTokens::class)->create($this->admin, 'Laptop', [], null, 30);

    $lock = collect($queries)->search(fn (string $sql) => str_contains($sql, 'from `users`') && str_ends_with($sql, 'for update'));
    $count = collect($queries)->search(fn (string $sql) => str_contains($sql, 'from `api_tokens`') && str_contains($sql, 'count('));
    $insert = collect($queries)->search(fn (string $sql) => str_starts_with($sql, 'insert into `api_tokens`'));
    expect($lock)->not->toBeFalse()->and($count)->not->toBeFalse()
        ->and($lock)->toBeLessThan($count)->and($count)->toBeLessThan($insert);
});

test('revoke marks the token and audits it once', function () {
    [$token] = app(ApiTokens::class)->create($this->admin, 'Laptop', [], null, 30);

    app(ApiTokens::class)->revoke($token);
    app(ApiTokens::class)->revoke($token->fresh());

    expect($token->fresh()->revoked_at)->not->toBeNull();
    $entry = AuditEntry::query()->where('action', 'api_token.revoked')->sole();
    expect($entry->object_type)->toBe('user')
        ->and($entry->object_key)->toBe('ada@console.test')
        ->and($entry->changes)->toBe(['name' => 'Laptop', 'reason' => 'user']);
});

test('revoke does not touch a token a concurrent request already revoked', function () {
    [$token] = app(ApiTokens::class)->create($this->admin, 'Laptop', [], null, 30);
    $stale = ApiToken::query()->findOrFail($token->id);
    DB::table('api_tokens')->where('id', $token->id)->update(['revoked_at' => now()->subHour()]);

    app(ApiTokens::class)->revoke($stale);

    expect(AuditEntry::query()->where('action', 'api_token.revoked')->count())->toBe(0);
});

test('revokeAllFor revokes only the live tokens of that user, one audit row each', function (string $reason) {
    $ben = User::factory()->create(['email' => 'ben@console.test', 'is_server_admin' => true, 'password_set_at' => now()]);
    $live = [atMake($this->admin, ['name' => 'One']), atMake($this->admin, ['name' => 'Two'])];
    $expired = atMake($this->admin, ['name' => 'Old', 'expires_at' => now()->subDay()]);
    $revokedAt = now()->subDay()->startOfSecond();
    $revoked = atMake($this->admin, ['name' => 'Gone', 'revoked_at' => $revokedAt]);
    $other = atMake($ben, ['name' => 'Bens']);

    $count = app(ApiTokens::class)->revokeAllFor($this->admin, $reason, $ben);

    expect($count)->toBe(2)
        ->and($live[0]->fresh()->revoked_at)->not->toBeNull()
        ->and($live[1]->fresh()->revoked_at)->not->toBeNull()
        ->and($expired->fresh()->revoked_at)->toBeNull()
        ->and($revoked->fresh()->revoked_at->equalTo($revokedAt))->toBeTrue()
        ->and($other->fresh()->revoked_at)->toBeNull();
    $rows = AuditEntry::query()->where('action', 'api_token.revoked')->orderBy('id')->get();
    expect($rows)->toHaveCount(2)
        ->and($rows->pluck('changes')->all())->toBe([['name' => 'One', 'reason' => $reason], ['name' => 'Two', 'reason' => $reason]])
        ->and($rows->pluck('object_key')->unique()->all())->toBe(['ada@console.test'])
        ->and($rows->pluck('actor_id')->unique()->all())->toBe([(string) $ben->id]);
})->with(['sessions_ended', 'two_factor_reset']);

test('revokeAllFor works inside the caller\'s transaction and answers 0 when there is nothing to revoke', function () {
    atMake($this->admin);

    $counts = DB::transaction(fn () => [
        app(ApiTokens::class)->revokeAllFor($this->admin, 'sessions_ended'),
        app(ApiTokens::class)->revokeAllFor($this->admin, 'sessions_ended'),
    ]);

    expect($counts)->toBe([1, 0]);
});

test('a rollback by the caller undoes the revocations and their audit rows', function () {
    $token = atMake($this->admin);

    try {
        DB::transaction(function () {
            app(ApiTokens::class)->revokeAllFor($this->admin, 'sessions_ended');
            throw new RuntimeException('rollback');
        });
    } catch (RuntimeException) {
    }

    expect($token->fresh()->revoked_at)->toBeNull()
        ->and(AuditEntry::query()->where('action', 'api_token.revoked')->count())->toBe(0);
});

test('the limit message is worded in the request language', function () {
    foreach (range(1, 10) as $i) {
        atMake($this->admin);
    }
    app()->setLocale('fi');

    try {
        app(ApiTokens::class)->create($this->admin, 'Yksi liikaa', [], null, 30);
        $this->fail('Expected a Conflict.');
    } catch (Conflict $e) {
        expect($e->getMessage())->toBe('Sinulla on jo 10 API-tunnusta. Poista yksi ensin.');
    }
});

test('create refuses a user who may no longer have tokens, by their fresh row, and writes nothing', function (string $case) {
    $stale = User::query()->findOrFail($this->admin->id);
    match ($case) {
        'deactivated' => DB::table('users')->where('id', $stale->id)->update(['status' => 'deactivated']),
        'demoted' => DB::table('users')->where('id', $stale->id)->update(['is_server_admin' => false]),
        'off' => config(['emailsquire.api_tokens' => 'off']),
    };

    expect(fn () => app(ApiTokens::class)->create($stale, 'Late', [], null, 30))->toThrow(ApiTokensDisabled::class)
        ->and(ApiToken::query()->count())->toBe(0)
        ->and(AuditEntry::query()->where('action', 'api_token.created')->count())->toBe(0);
})->with(['deactivated', 'demoted', 'off']);

test('create refuses a user whose password or role changed since the request signed them in, and writes nothing', function (bool $admin, array $change) {
    // Each of these revoked the tokens the user had. Everyone may have tokens, so only the change can refuse this one.
    config(['emailsquire.api_tokens' => 'everyone']);
    $this->admin->forceFill(['is_server_admin' => $admin])->save();
    $stale = User::query()->findOrFail($this->admin->id);
    DB::table('users')->where('id', $stale->id)->update($change);

    expect(fn () => app(ApiTokens::class)->create($stale, 'Late', [], null, 30))->toThrow(AuthenticationException::class)
        ->and(ApiToken::query()->count())->toBe(0)
        ->and(AuditEntry::query()->where('action', 'api_token.created')->count())->toBe(0);

    app(ApiTokens::class)->create($stale->refresh(), 'Again', [], null, 30);
    expect(ApiToken::query()->pluck('name')->all())->toBe(['Again']);
})->with([
    'password' => [true, ['password' => 'another hash']],
    'demoted' => [true, ['is_server_admin' => false]],
    'promoted' => [false, ['is_server_admin' => true]],
]);

test('create takes a user it was just given, before the row is read back', function () {
    config(['emailsquire.api_tokens' => 'everyone']);
    // Without is_server_admin, which the model then does not know; the column's default is false.
    $user = new User;
    $user->forceFill(['name' => 'Ben', 'email' => 'ben@console.test', 'password' => 'a passphrase of ben', 'status' => User::STATUS_ACTIVE])->save();

    app(ApiTokens::class)->create($user, 'Laptop', [], null, 30);

    expect(ApiToken::query()->where('user_id', $user->id)->count())->toBe(1);
});

test('create refuses a domain that was deleted or renamed meanwhile, and writes nothing', function (Closure $change) {
    GuideFixture::load('trixie');
    $domain = Domain::query()->where('name', 'example.org')->sole();
    $change(DB::table(GuideSchema::table('virtual_domains'))->where('id', $domain->id));

    try {
        app(ApiTokens::class)->create($this->admin, 'Late', [], [$domain], 30);
        $this->fail('Expected a ValidationException.');
    } catch (ValidationException $e) {
        expect($e->errors())->toBe(['domains' => [__('emailsquire.api_tokens.domains_unknown')]]);
    }
    expect(ApiToken::query()->count())->toBe(0)->and(AuditEntry::query()->where('action', 'api_token.created')->count())->toBe(0);
})->with([
    'deleted' => [fn ($row) => $row->delete()],
    'renamed' => [fn ($row) => $row->update(['name' => 'other.org'])],
]);

test('create locks the domains shared, in id order, before the user', function () {
    GuideFixture::load('trixie');
    DB::table(GuideSchema::table('virtual_domains'))->insert(['id' => 11, 'name' => 'example.net']);
    $domains = Domain::query()->orderByDesc('id')->get()->all();
    $locks = [];
    DB::listen(function (QueryExecuted $q) use (&$locks) {
        if (preg_match('/lock in share mode|for update/', $q->sql) === 1) {
            $locks[] = $q->sql;
        }
    });

    app(ApiTokens::class)->create($this->admin, 'Scoped', [], $domains, 30);

    expect($locks)->toHaveCount(2)
        ->and($locks[0])->toContain('virtual_domains')->toContain('order by `id` asc lock in share mode')
        ->and($locks[1])->toContain('`users`')->toEndWith('for update');
});

test('revokeAllFor refuses a reason it does not know', function () {
    app(ApiTokens::class)->revokeAllFor($this->admin, 'because');
})->throws(InvalidArgumentException::class);
