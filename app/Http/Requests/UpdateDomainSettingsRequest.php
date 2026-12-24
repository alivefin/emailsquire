<?php

namespace App\Http\Requests;

use Illuminate\Foundation\Http\FormRequest;

class UpdateDomainSettingsRequest extends FormRequest
{
    public const MAX_MAILBOXES = 100000;

    /** 1 PiB. */
    public const MAX_QUOTA_TOTAL = 1125899906842624;

    /** @return array<string, list<string>> */
    public function rules(): array
    {
        return [
            /** How many mailboxes the domain may have, 1 to 100000; `null` is no limit. */
            'max_mailboxes' => ['sometimes', 'nullable', 'integer', 'min:1', 'max:'.self::MAX_MAILBOXES],
            /** The most storage, in bytes, the domain's mailboxes may be given together, from 1 MiB to 1 PiB; `null` is no limit. */
            'max_quota_bytes_total' => ['sometimes', 'nullable', 'integer', 'min:'.StoreMailboxRequest::MIN_QUOTA, 'max:'.self::MAX_QUOTA_TOTAL],
        ];
    }

    /** @return array{max_mailboxes?: ?int, max_quota_bytes_total?: ?int} */
    public function limits(): array
    {
        $values = [];
        foreach (['max_mailboxes', 'max_quota_bytes_total'] as $field) {
            if ($this->has($field)) {
                $values[$field] = $this->input($field) === null ? null : $this->integer($field);
            }
        }

        return $values;
    }
}
