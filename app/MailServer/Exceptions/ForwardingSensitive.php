<?php

namespace App\MailServer\Exceptions;

use RuntimeException;

/**
 * An API token without `forwarding:sensitive` asked to change a mailbox's forwarding, or to add a target
 * on a domain it does not reach; rendered as 403 `forwarding_sensitive`, worded in the request's
 * language. It names neither the reason nor the target, so a domain of this server that the token does
 * not reach looks like any outside one.
 */
class ForwardingSensitive extends RuntimeException
{
    public function __construct()
    {
        parent::__construct('The API token may not make this forwarding change.');
    }
}
