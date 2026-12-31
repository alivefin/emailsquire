<?php

namespace App\Auth;

use App\Mail\Notify;
use App\MailServer\AuditLog;
use App\MailServer\Exceptions\Conflict;
use App\Models\DomainGrant;
use App\Models\PinnedDomain;
use App\Models\User;
use Closure;
use Illuminate\Auth\Passwords\PasswordBroker;
use Illuminate\Database\Eloquent\ModelNotFoundException;
use Illuminate\Database\UniqueConstraintViolationException;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Password;
use Illuminate\Validation\ValidationException;

/**
 * The Users screen's writes (plan 2c, Task 5): a server admin changes another console user's name,
 * email, server-admin role or status, deletes them, or resets their two-factor. Each runs in one
 * transaction with its audit rows (object type `user`, key the user's email).
 *
 * Guards: nobody demotes, deactivates, deletes or resets the two-factor of themselves here (409
 * `cannot_change_self`), and the last active server admin is never demoted, deactivated or deleted
 * (409 `last_server_admin`).
 *
 * Locks, in this order: every active server admin's `users` row FOR UPDATE in id order, then the target's
 * row (already held when the target is one of them), then what hangs off the user (grants, pins, sessions,
 * API tokens, invitations they sent). Only a change the last-admin guard needs (role, status, delete) takes
 * the admins' rows; a name or email change and a two-factor reset lock the target's row FOR UPDATE and the
 * actor's in share mode, in id order. Two admins demoting each other at the same moment take the same rows
 * in the same order: the second waits for the first to commit, then counts one active admin and is refused.
 * Grant writes (Grants) hold one user row and then grant rows; they never wait for a second user row, so
 * they cannot close a cycle with this. The admin rows are read with an index-less filter, so under
 * REPEATABLE READ InnoDB locks every row it scans, still in primary-key order: the console's users table is
 * small, and these writes are rare.
 *
 * @phpstan-type Changes array{name?: string, email?: string, is_server_admin?: bool, status?: 'active'|'deactivated'}
 */
class ConsoleUsers
{
    public function __construct(
        private readonly AuditLog $audit,
        private readonly DomainAccess $access,
        private readonly Grants $grants,
        private readonly Invitations $invitations,
        private readonly TwoFactorAccount $twoFactor,
        private readonly ApiTokens $tokens,
    ) {}

    /**
     * Applies $changes to $target as $actor and returns the user as stored. A field that keeps its value
     * writes nothing. Audits `user.email_changed` `{email: [old, new]}` (and queues the `email_changed`
     * notice to the old address), `user.role_changed` `{is_server_admin: [old, new]}`, `user.deactivated`
     * and `user.reactivated`; a name is not audited. A role change or a deactivation ends all the target's
     * sessions and revokes their API tokens for good; losing the server-admin role or being deactivated
     * revokes every invitation the target sent (`invitation.revoked` each). Becoming a server admin removes
     * the target's grants (`grant.removed` each); losing the role drops their pins of domains they have no
     * grant on, which they can no longer see.
     *
     * @param  Changes  $changes
     */
    public function update(User $target, array $changes, User $actor): User
    {
        if ($target->id === $actor->id && (($changes['is_server_admin'] ?? true) === false || ($changes['status'] ?? null) === User::STATUS_DEACTIVATED)) {
            throw $this->cannotChangeSelf();
        }

        $oldEmail = null;
        // Only a role or status change can leave no active admin; a name or email change locks the target alone.
        $guard = isset($changes['is_server_admin']) || isset($changes['status']);
        $user = $this->locked($target, $actor, $guard, function (User $locked, int $activeAdmins) use ($changes, $actor, &$oldEmail): User {
            // A deadlock retry runs this again: only the attempt that commits may name an old address.
            $oldEmail = null;
            $wasAdmin = $locked->is_server_admin;
            $wasActive = $locked->isActive();
            $admin = $changes['is_server_admin'] ?? $wasAdmin;
            $active = ($changes['status'] ?? $locked->status) === User::STATUS_ACTIVE;
            if ($wasAdmin && $wasActive && ! ($admin && $active)) {
                $this->keepAnAdmin($activeAdmins);
            }

            if (isset($changes['name'])) {
                $locked->name = $changes['name'];
            }
            if (isset($changes['email']) && $changes['email'] !== $locked->email) {
                $oldEmail = $locked->email;
                $this->changeEmail($locked, $changes['email'], $actor);
            }
            $endSessions = false;
            if ($admin !== $wasAdmin) {
                $this->changeRole($locked, $admin);
                $endSessions = true;
            }
            if ($active !== $wasActive) {
                $locked->forceFill(['status' => $active ? User::STATUS_ACTIVE : User::STATUS_DEACTIVATED])->save();
                $this->audit->record($active ? 'user.reactivated' : 'user.deactivated', 'user', $locked->email);
                $endSessions = $endSessions || ! $active;
            }
            if (($wasAdmin && ! $admin) || ($wasActive && ! $active)) {
                // Their invitations stop for good: reactivating or re-promoting them brings none back.
                $this->invitations->revokeSentBy($locked, null, $actor);
            }
            $locked->save();
            if ($endSessions) {
                // Rolled back with the change only while the session connection is the default one
                // (session.connection unset, as in docs/backend-plan.md).
                OtherSessions::end($locked, null);
                $this->tokens->revokeAllFor($locked, 'sessions_ended', $actor);
            }

            return $locked;
        });

        if ($oldEmail !== null) {
            Notify::security($user, 'email_changed', to: $oldEmail);
        }

        return $user;
    }

    /**
     * Deletes $target as $actor: their grants, pins and API tokens go with the row (foreign keys), their
     * sessions and any reset or setup link for their email are deleted, pending invitations to their email
     * are revoked (`invitation.revoked` each), and invitations they sent lose their inviter (so they read
     * as revoked). Audits `user.deleted`; the audit rows they wrote stay, naming them by id.
     */
    public function delete(User $target, User $actor): void
    {
        if ($target->id === $actor->id) {
            throw $this->cannotChangeSelf();
        }

        $this->locked($target, $actor, true, function (User $locked, int $activeAdmins) use ($actor): void {
            if ($locked->is_server_admin && $locked->isActive()) {
                $this->keepAnAdmin($activeAdmins);
            }

            $this->audit->record('user.deleted', 'user', $locked->email);
            $this->forgetLinks($locked);
            // An invitation to the address would create the account afresh on accept.
            $this->invitations->revokeAllFor($locked->email, $actor);
            // Rolled back with the delete only while the session connection is the default one
            // (session.connection unset, as in docs/backend-plan.md).
            OtherSessions::end($locked, null);
            $locked->delete();
        });
        $this->access->forget($target);
    }

    /**
     * Turns $target's second factors off as $actor: confirmed TOTP, every passkey and the recovery codes,
     * and revokes their API tokens (TwoFactorAccount::reset(): audited as `user.two_factor_reset`, with the
     * security notice). 409 `two_factor_not_enabled` when they have neither confirmed TOTP nor a passkey;
     * 404 when $actor is no longer an active server admin.
     */
    public function resetTwoFactor(User $target, User $actor): void
    {
        if ($target->id === $actor->id) {
            throw $this->cannotChangeSelf();
        }
        // Under the target's lock and the actor's shared one, so an actor demoted or deactivated meanwhile
        // resets nothing (404). The reset's own transaction is a savepoint inside this one; its notice
        // waits for the commit.
        $reset = $this->locked($target, $actor, false, fn (User $locked): bool => $this->twoFactor->reset($locked));
        if (! $reset) {
            throw new Conflict('two_factor_not_enabled', __('emailsquire.two_factor.not_enabled'));
        }
    }

    /**
     * Runs $fn in a transaction with the locks (see the class comment), passing the locked target and,
     * with $guard, how many active server admins there are (0 without: only the last-admin guard of a
     * role or status change, or a delete, needs the count). An actor who is no longer an active server
     * admin by then (demoted or deactivated by a request that committed first) gets the policy's 404. A
     * deadlock is retried; the retry sees the other side's change.
     *
     * Without $guard only the target's row is locked FOR UPDATE; the actor's row is read in share mode
     * (in id order with the target's), so a demotion of the actor that is still running finishes first.
     *
     * @template T
     *
     * @param  Closure(User, int): T  $fn
     * @return T
     */
    private function locked(User $target, User $actor, bool $guard, Closure $fn): mixed
    {
        return DB::transaction(function () use ($target, $actor, $guard, $fn) {
            if ($guard) {
                $admins = User::query()
                    ->where('is_server_admin', true)
                    ->where('status', User::STATUS_ACTIVE)
                    ->orderBy('id')
                    ->lockForUpdate()
                    ->pluck('id')
                    ->map(fn (mixed $id): int => is_numeric($id) ? (int) $id : 0)
                    ->all();
                $locked = User::query()->whereKey($target->id)->lockForUpdate()->first();
                $actorIsAdmin = in_array($actor->id, $admins, true);
                $activeAdmins = count($admins);
            } else {
                $locked = null;
                $actorRow = null;
                $ids = array_unique([$target->id, $actor->id]);
                sort($ids);
                foreach ($ids as $id) {
                    if ($id === $target->id) {
                        $locked = User::query()->whereKey($id)->lockForUpdate()->first();
                        $actorRow = $id === $actor->id ? $locked : $actorRow;
                    } else {
                        $actorRow = User::query()->whereKey($id)->sharedLock()->first();
                    }
                }
                $actorIsAdmin = $actorRow !== null && $actorRow->is_server_admin && $actorRow->isActive();
                $activeAdmins = 0;
            }
            if ($locked === null) {
                throw (new ModelNotFoundException)->setModel(User::class);
            }

            $result = $fn($locked, $activeAdmins);
            // After the guards, so a refused change answers why even to an actor demoted meanwhile.
            if (! $actorIsAdmin) {
                throw (new ModelNotFoundException)->setModel(User::class);
            }
            $this->access->forget($locked);

            return $result;
        }, 3);
    }

    private function keepAnAdmin(int $activeAdmins): void
    {
        if ($activeAdmins <= 1) {
            throw new Conflict('last_server_admin', __('emailsquire.users.last_server_admin'));
        }
    }

    private function changeEmail(User $locked, string $email, User $actor): void
    {
        $old = $locked->email;
        // A link sent to the old address must not reset the account, nor any later one with that address,
        // and an invitation to it must not create a new account for whoever holds the address now.
        $this->forgetLinks($locked);
        $this->invitations->revokeAllFor($old, $actor);
        try {
            $locked->forceFill(['email' => $email])->save();
        } catch (UniqueConstraintViolationException) {
            // Taken by a change that committed after validation.
            throw ValidationException::withMessages(['email' => [__('validation.unique', ['attribute' => 'email'])]]);
        }
        $this->audit->record('user.email_changed', 'user', $email, null, ['email' => [$old, $email]]);
    }

    private function changeRole(User $locked, bool $admin): void
    {
        $changes = ['is_server_admin' => [! $admin, $admin]];
        if ($admin) {
            $removed = $this->grants->removeAllForPromotion($locked);
            if ($removed > 0) {
                $changes['grants_removed'] = $removed;
            }
        } else {
            // A pin of a domain they no longer see would count toward their pin limit, and can't be undone.
            PinnedDomain::query()
                ->where('user_id', $locked->id)
                ->whereNotIn('domain_id', DomainGrant::query()->where('user_id', $locked->id)->select('domain_id'))
                ->delete();
        }
        $locked->forceFill(['is_server_admin' => $admin])->save();
        $this->audit->record('user.role_changed', 'user', $locked->email, null, $changes);
    }

    /** Deletes the forgotten-password and setup tokens of the user's current email. */
    private function forgetLinks(User $user): void
    {
        foreach (['users', 'admin_setup'] as $name) {
            $broker = Password::broker($name);
            if ($broker instanceof PasswordBroker) {
                $broker->deleteToken($user);
            }
        }
    }

    private function cannotChangeSelf(): Conflict
    {
        return new Conflict('cannot_change_self', __('emailsquire.users.cannot_change_self'));
    }
}
