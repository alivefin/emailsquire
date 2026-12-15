<?php

namespace App\Support;

/** Whether a configured host is this machine itself, so that a connection to it never leaves the host. */
final class LoopbackHost
{
    public static function matches(string $host): bool
    {
        $host = strtolower(trim($host));

        if (filter_var($host, FILTER_VALIDATE_IP, FILTER_FLAG_IPV4) !== false) {
            return str_starts_with($host, '127.');
        }

        return in_array($host, ['localhost', '::1', '[::1]'], true);
    }
}
