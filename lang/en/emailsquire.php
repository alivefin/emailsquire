<?php

// Server messages shown to the admin console. Values such as addresses and names are data and are
// passed in as placeholders; they are never translated. Problem `code` values never change.
return [
    'address' => [
        'empty' => 'Enter an address.',
        'local_chars' => 'Only letters, numbers, dots, hyphens and underscores — no spaces.',
        'domain_format' => 'That doesn’t look like a domain name.',
        'too_long' => 'Addresses can be at most 100 characters and domains 50.',
        'not_ascii' => 'Use letters a–z in the part before @.',
    ],
    'claims' => [
        'exists_mailbox' => ':address already exists.',
        'exists_forwarding' => ':address already forwards somewhere — remove that first.',
        'redirect_not_confirmed' => ':address is a mailbox. Confirm that its mail should be forwarded only.',
        'blocked' => ':address is blocked.',
        'blocked_reason' => ':address is blocked — reason: “:reason”.',
        'archiving' => ':address was deleted recently and its mail is still being archived. Try again in a few minutes.',
    ],
    'access' => [
        'server_admin' => 'Server admins already have access to every domain.',
    ],
    'users' => [
        'cannot_change_self' => 'You can’t do this to your own account. Ask another server admin.',
        'last_server_admin' => 'At least one active server admin must remain.',
    ],
    'invitation' => [
        'has_access' => ':email already has access to this domain.',
        'pending' => ':email already has a pending invitation.',
        'user_deactivated' => ':email belongs to a deactivated user.',
        'closed' => 'This invitation has already been accepted or revoked.',
        'not_found' => 'This invitation link is not valid.',
        'sign_in_required' => 'Sign in as :email to accept this invitation.',
        'wrong_account' => 'This invitation is for :email. Sign out first, then open the link again.',
        'domain_required' => 'Choose a domain for this role.',
        'domain_unknown' => 'There is no such domain on this server.',
        'state' => [
            'expired' => 'This invitation has expired. Ask for a new one.',
            'used' => 'This invitation has already been used.',
            'revoked' => 'This invitation is no longer valid.',
            'valid' => 'This invitation is valid.',
        ],
    ],
    'conflict' => [
        'busy' => 'Someone else is changing this address. Try again.',
        'not_failed' => 'Task :id is not a failed maildir task.',
    ],
    'dkim' => [
        'busy' => 'A DKIM task for :domain is still waiting for the server. Try again when it has finished.',
        'active' => ':selector is the active DKIM key of :domain.',
        'not_published' => 'DNS doesn\'t show the record of :selector yet. Publish it and check DNS again, or confirm that you want to activate it anyway.',
        'recently_activated' => 'A key was activated less than 15 minutes ago, and rspamd may still sign with the previous one. Try again later.',
    ],
    'check' => [
        'mailbox' => ':address is already a mailbox.',
        'forwarding' => ':address already forwards mail.',
        'available' => ':address is available.',
    ],
    'problem' => [
        'csrf' => 'The CSRF token is missing or does not match.',
        'too_many_requests' => 'Too many requests. Try again later.',
        'server_error' => 'Something went wrong.',
        'unauthenticated' => 'Authentication is required.',
        'session_expired' => 'Your session has expired. Sign in again.',
        'cross_origin' => 'Cross-origin requests are not allowed.',
        'usage_unavailable' => 'Storage usage is unavailable right now.',
        'password_check_unavailable' => 'Your current password can\'t be checked right now. Try again in a moment.',
        'step_up_required' => 'Confirm your password, two-factor code or passkey to continue.',
        'two_factor_required' => 'Set up two-factor authentication to continue.',
    ],
    'domain' => [
        'exists' => ':name is already on this server.',
        'confirm_name' => 'Type :name to confirm.',
        'confirm_name_idn' => 'Type :unicode (or :ascii) to confirm.',
        'pin_limit' => 'You can pin at most :max domains.',
    ],
    'domain_limit' => [
        'mailboxes' => 'This domain can have at most :max mailbox.|This domain can have at most :max mailboxes.',
        'quota' => 'The mailboxes of this domain can have at most :max of storage in total.',
    ],
    // Sizes as the console shows them (QuotaFormat::size()).
    'units' => [
        'gb' => ':n GB',
        'mb' => ':n MB',
        'decimal_separator' => '.',
    ],
    'mailbox' => [
        'password_weak' => 'Too weak — use 12+ characters with a number or symbol.',
        'password_too_long' => 'Use at most 72 bytes.',
        'password_nul' => 'Remove the NUL character from the password.',
        'unknown' => 'Unknown mailbox: :locals.',
        'schema_extension_missing' => 'This server does not have the optional database columns for this setting. The server admin adds them first (backend plan, section 10).',
    ],
    'forwarding' => [
        'targets_required' => 'Add at least one destination.',
        'targets_max' => 'A source can forward to at most 50 destinations.',
        'target_incomplete' => '“:value” is not a complete address.',
        'target_self' => 'An address can’t deliver to itself.',
        'catch_all_keep_copy' => 'A catch-all has no mailbox to keep a copy in.',
        'catch_all_unsupported' => 'Catch-all forwarding is off on this server: Postfix’s virtual_alias_maps has no email2email map, so a catch-all would also take the mail of existing mailboxes. Ask a server admin to run emailsquire:doctor.',
        'catch_all_target_unknown' => ':address has no mailbox or forwarding on this domain, so the catch-all would catch its mail again. Use an existing address.',
        'catch_all_target_loops' => 'Mail to :address goes round in a loop, so mail to the catch-all would never arrive.',
        'target_loops' => 'Mail to :address goes round in a loop, so mail to :source would never arrive.',
        'target_unknown' => ':address has no mailbox or forwarding on this domain, so the catch-all would take its mail. Check the address for a typo.',
        'target_too_large' => 'Mail to :address passes through more than :max addresses, more than EmailSquire can check. Forward to an address nearer the end of the chain.',
        'catch_all_unreadable' => 'Catch-all forwarding is off: EmailSquire can’t read the Postfix configuration to check for the email2email map that keeps existing mailboxes receiving their own mail. Ask a server admin to run emailsquire:doctor.',
    ],
    'blocked' => [
        'already_blocked' => 'Already blocked.',
    ],
    // The mailbox portal: what a mailbox owner may change, within the domain's switches.
    'portal' => [
        'self_service_disabled' => 'Your administrator has turned this off.',
        'address_unavailable' => 'This address isn’t available.',
        'external_forwarding_disabled' => 'Forwarding to addresses outside this server is turned off. Remove :address.',
        'too_many_targets' => 'You can forward to at most :max addresses.',
        'too_many_aliases' => 'You can have at most :max aliases.',
        'target_loops' => ':address already delivers mail to this mailbox, so forwarding to it would loop.',
    ],
    'step_up' => [
        'code_invalid' => 'The code is wrong or has expired.',
        'no_two_factor' => 'Two-factor authentication is not turned on for your account. Use your password.',
    ],
    'api_tokens' => [
        'limit' => 'You already have :max API tokens. Revoke one first.',
        'disabled' => 'API tokens are not available for your account.',
        'invalid' => 'The API token is missing or not valid.',
        'ability' => 'This API token does not have the permission “:ability”.',
        'domains_invalid' => 'Use "all" or a list of 1 to :max different domain names.',
        'domains_unknown' => 'One of the domains does not exist or is not one you can use.',
        'sensitive_needs_forwarding' => 'The permission “forwarding:sensitive” needs the permission “forwarding”.',
        'needs_all_domains' => 'The permissions “domains” and “blocked” are only for tokens that reach all domains.',
        'forwarding_sensitive' => 'This API token can’t change a mailbox’s forwarding or add a destination outside the token’s domains. That needs the permission “forwarding:sensitive”.',
    ],
    'two_factor' => [
        'code_invalid' => 'The code is wrong or has expired.',
        'recovery_code_invalid' => 'That recovery code is wrong or has already been used.',
        'no_pending_sign_in' => 'Sign in with your email and password first.',
        'pending_expired' => 'Your sign-in has expired. Enter your email and password again.',
        'not_enabled' => 'Two-factor authentication is not turned on.',
        'already_confirmed' => 'Two-factor authentication is already on.',
        'last_second_factor' => 'Your account must have two-factor authentication, so you can’t remove your last way to use it. Add a passkey or an authenticator app first.',
    ],
    'passkeys' => [
        'failed' => 'The passkey could not be verified. Try again.',
        'too_many' => 'You can have at most :max passkeys.',
        'cloned' => 'This passkey looks copied, so it was turned off. Sign in another way, then remove it.',
    ],
    'setup' => [
        'invalid_link' => 'This setup link is invalid or has expired.',
    ],
    'reset' => [
        'invalid_link' => 'This reset link is invalid or has expired.',
    ],
];
