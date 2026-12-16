<?php

namespace App\Support;

/**
 * One SQL statement of `emailsquire:grants`. `sql` carries GrantsPlaceholder::PASSWORD in quotes for
 * the app account only. `table` is the table a GRANT is on, or null for CREATE USER.
 */
final readonly class GrantStatement
{
    public function __construct(
        public string $account,
        public ?string $table,
        public string $sql,
    ) {}
}
