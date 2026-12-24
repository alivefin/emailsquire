<?php

namespace App\Http\Requests;

/** A new mailbox asked for with an API token: as from the console, but a password is refused, also an empty one. */
class StoreTokenMailboxRequest extends StoreMailboxRequest
{
    /** @return array<string, list<mixed>> */
    public function rules(): array
    {
        return ['password' => ['missing']] + parent::rules();
    }
}
