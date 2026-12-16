<?php

namespace Tests\Support;

/** Reads the files under deploy/ for the tests that check what the installer writes to /etc. */
final class DeployFiles
{
    public static function path(string $relative = ''): string
    {
        return dirname(__DIR__, 2).'/deploy'.($relative === '' ? '' : '/'.$relative);
    }

    public static function read(string $relative): string
    {
        $contents = file_get_contents(self::path($relative));
        expect($contents)->toBeString();

        return $contents;
    }

    /** @return array<string, array<string, array<string, string>>> Parsed systemd units of one extension, by file name. */
    public static function units(string $extension): array
    {
        $units = [];
        foreach (glob(self::path("systemd/*.{$extension}")) ?: [] as $path) {
            $parsed = parse_ini_file($path, true, INI_SCANNER_RAW);
            expect($parsed)->toBeArray();
            $units[basename($path)] = $parsed;
        }

        return $units;
    }

    /** @return list<string> The distinct @NAME@ placeholders in a file, sorted. */
    public static function placeholders(string $relative): array
    {
        preg_match_all('/@([A-Z][A-Z0-9_]*)@/', self::read($relative), $matches);
        $names = array_values(array_unique($matches[1]));
        sort($names);

        return $names;
    }

    /** @param array<string, string> $values Placeholder names without the at signs. */
    public static function fill(string $relative, array $values): string
    {
        $search = array_map(fn (string $name) => "@{$name}@", array_keys($values));

        return str_replace($search, array_values($values), self::read($relative));
    }
}
