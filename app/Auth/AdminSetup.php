<?php

namespace App\Auth;

use App\Models\User;
use Illuminate\Auth\Passwords\PasswordBroker;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Password;
use Illuminate\Support\Str;
use Illuminate\Validation\ValidationException;

/** One-time setup links for console users: a password-reset token on the `admin_setup` broker. */
class AdminSetup
{
    public function __construct(private readonly ApiTokens $tokens) {}

    /** Creates (replacing any earlier) setup token for the user and returns its plaintext. */
    public function issue(User $user): string
    {
        return $this->broker()->createToken($user);
    }

    /**
     * Sets the user's password if the token is valid for that email and the user is active, revokes their
     * API tokens in the same transaction, and spends the token. The caller ends the other sessions.
     *
     * @throws ValidationException
     */
    public function complete(string $email, string $token, string $password): User
    {
        $completed = null;

        $status = $this->broker()->reset(
            ['email' => Str::lower($email), 'token' => $token, 'password' => $password],
            function (User $user, string $password) use (&$completed): void {
                // A deactivated user's link is spent but sets nothing, and answers like a spent link,
                // after the same token check, so the response says nothing about the account's state.
                if (! $user->isActive()) {
                    return;
                }
                DB::transaction(function () use ($user, $password): void {
                    $user->forceFill(['password' => $password, 'password_set_at' => now(), 'remember_token' => null])->save();
                    // Nobody is signed in on this request; the user acted, with the link.
                    $this->tokens->revokeAllFor($user, 'sessions_ended', $user);
                });
                $completed = $user;
            },
        );

        if ($status !== Password::PASSWORD_RESET || ! $completed instanceof User) {
            // One message for a wrong, spent or expired token, and for an unknown email.
            throw ValidationException::withMessages(['token' => [__('emailsquire.setup.invalid_link')]]);
        }

        return $completed;
    }

    private function broker(): PasswordBroker
    {
        /** @var PasswordBroker */
        return Password::broker('admin_setup');
    }
}
