<?php

namespace App\MailServer\Exceptions;

use RuntimeException;

/**
 * The user may not have API tokens (deactivated, no longer allowed by `emailsquire.api_tokens`);
 * rendered as 403 `api_tokens_disabled`, worded in the request's language.
 */
class ApiTokensDisabled extends RuntimeException
{
    public function __construct()
    {
        parent::__construct('API tokens are not available to this user.');
    }
}
