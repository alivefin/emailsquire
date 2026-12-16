<?php

use Tests\Support\DeployFiles;

/** @return array<string, array<string, array<string, string>>> */
function systemdUnits(string $extension): array
{
    return DeployFiles::units($extension);
}

it('ships the four service and timer pairs, the queue worker and the console PHP-FPM', function () {
    expect(array_keys(systemdUnits('service')))->toBe([
        'emailsquire-dkim.service', 'emailsquire-fpm.service', 'emailsquire-maildir-purge.service', 'emailsquire-maildir.service', 'emailsquire-queue.service', 'emailsquire-schedule.service',
    ]);
});

it('gives every service a timer of the same name, except long-running Type=simple ones', function () {
    foreach (systemdUnits('service') as $service => $unit) {
        if ($unit['Service']['Type'] === 'simple') {
            expect(DeployFiles::path('systemd/'.basename($service, '.service').'.timer'))->not->toBeFile();

            continue;
        }
        expect(DeployFiles::path('systemd/'.basename($service, '.service').'.timer'))->toBeFile();
    }
});

it('runs files that exist in the repo', function () {
    foreach (systemdUnits('service') as $name => $unit) {
        if ($name === 'emailsquire-fpm.service') {
            continue; // Runs the packaged /usr/sbin/php-fpm8.4, not a file of ours.
        }
        expect($unit['Service']['ExecStart'])->toMatch('#^/usr/bin/php /opt/emailsquire/current/\S+#', $name);
        preg_match('#/opt/emailsquire/current/(\S+)#', $unit['Service']['ExecStart'], $match);
        expect(base_path($match[1]))->toBeFile();
    }
});

it('runs the maildir helper as vmail with unix sockets only', function (string $service, string $mode) {
    $unit = systemdUnits('service')[$service]['Service'];

    expect($unit['User'])->toBe('vmail')
        ->and($unit['Group'])->toBe('vmail')
        ->and($unit['Type'])->toBe('oneshot')
        ->and($unit['RestrictAddressFamilies'])->toBe('AF_UNIX')
        ->and($unit['ReadWritePaths'])->toBe('/var/vmail')
        ->and($unit['ExecStart'])->toBe("/usr/bin/php /opt/emailsquire/current/helpers/maildir.php {$mode}");
})->with([
    ['emailsquire-maildir.service', 'run'],
    ['emailsquire-maildir-purge.service', 'purge'],
]);

it('runs the dkim helper as _rspamd with unix sockets only, writing only the key dir and the map dir', function () {
    $unit = systemdUnits('service')['emailsquire-dkim.service']['Service'];

    expect($unit['User'])->toBe('_rspamd')
        ->and($unit['Group'])->toBe('_rspamd')
        ->and($unit['Type'])->toBe('oneshot')
        ->and($unit['RestrictAddressFamilies'])->toBe('AF_UNIX')
        ->and($unit['ReadWritePaths'])->toBe('/var/lib/rspamd/dkim /etc/rspamd/emailsquire')
        ->and(file_get_contents(DeployFiles::path('systemd/emailsquire-dkim.service')))->toContain('never /etc/rspamd')
        ->and($unit['ExecStart'])->toBe('/usr/bin/php /opt/emailsquire/current/helpers/dkim.php run');
});

it('runs the scheduler as emailsquire', function () {
    $unit = systemdUnits('service')['emailsquire-schedule.service']['Service'];

    expect($unit['User'])->toBe('emailsquire')
        ->and($unit['ExecStart'])->toBe('/usr/bin/php /opt/emailsquire/current/artisan schedule:run')
        ->and($unit['ReadWritePaths'])->toBe('/var/lib/emailsquire/storage')
        ->and($unit['RestrictAddressFamilies'])->toBe('AF_UNIX AF_INET AF_INET6');
});

it('runs the console PHP-FPM as emailsquire, with the socket in its runtime directory and the Apache group', function () {
    $unit = systemdUnits('service')['emailsquire-fpm.service']['Service'];

    expect($unit['Type'])->toBe('simple')
        ->and($unit['User'])->toBe('emailsquire')
        ->and($unit['Group'])->toBe('emailsquire')
        ->and($unit['SupplementaryGroups'])->toBe('www-data')
        ->and($unit['Restart'])->toBe('on-failure')
        ->and($unit['RuntimeDirectory'])->toBe('php/emailsquire')
        ->and($unit['RuntimeDirectoryMode'])->toBe('0755')
        ->and($unit['ReadWritePaths'])->toBe('/var/lib/emailsquire/storage')
        ->and($unit['ExecStart'])->toBe('/usr/sbin/php-fpm8.4 --nodaemonize --fpm-config /etc/emailsquire/php-fpm.conf -c /etc/emailsquire/php.ini');
});

it('keeps every unit off while the maintenance marker exists', function () {
    foreach ([...systemdUnits('service'), ...systemdUnits('timer')] as $name => $unit) {
        expect($unit['Unit']['ConditionPathExists'] ?? null)->toBe('!/var/lib/emailsquire/maintenance', $name);
    }
});

it('runs the queue worker as a restarting emailsquire service that may reach SMTP on 127.0.0.1', function () {
    $unit = systemdUnits('service')['emailsquire-queue.service']['Service'];

    expect($unit['Type'])->toBe('simple')
        ->and($unit['User'])->toBe('emailsquire')
        ->and($unit['Restart'])->toBe('always')
        ->and($unit['ExecStart'])->toBe('/usr/bin/php /opt/emailsquire/current/artisan queue:work --sleep=3 --max-time=3600')
        ->and($unit['ReadWritePaths'])->toBe('/var/lib/emailsquire/storage')
        ->and($unit['RestrictAddressFamilies'])->toContain('AF_INET')
        ->and(systemdUnits('service')['emailsquire-queue.service']['Install']['WantedBy'])->toBe('multi-user.target');
});

it('hardens the helper units further: private umask, no setuid, clock, kernel logs and hostname', function (string $service) {
    $unit = systemdUnits('service')[$service]['Service'];

    expect($unit)->toMatchArray([
        'UMask' => '0077', 'RestrictSUIDSGID' => 'yes', 'ProtectClock' => 'yes', 'ProtectKernelLogs' => 'yes', 'ProtectHostname' => 'yes',
    ]);
})->with(['emailsquire-dkim.service', 'emailsquire-maildir.service', 'emailsquire-maildir-purge.service']);

it('applies the hardening block and never denies write+execute memory', function () {
    foreach (systemdUnits('service') as $name => $parsed) {
        $unit = $parsed['Service'];
        expect($unit)->not->toHaveKey('MemoryDenyWriteExecute');
        foreach (['NoNewPrivileges' => 'yes', 'ProtectSystem' => 'strict', 'ProtectHome' => 'yes', 'PrivateTmp' => 'yes',
            'PrivateDevices' => 'yes', 'ProtectKernelTunables' => 'yes', 'ProtectKernelModules' => 'yes',
            'ProtectControlGroups' => 'yes', 'RestrictNamespaces' => 'yes', 'LockPersonality' => 'yes',
            'SystemCallArchitectures' => 'native'] as $key => $value) {
            expect($unit[$key] ?? null)->toBe($value, "{$name} {$key}");
        }
        expect($unit)->toHaveKey('CapabilityBoundingSet');
    }
});

it('schedules the timers', function () {
    $timers = systemdUnits('timer');

    expect($timers['emailsquire-maildir.timer']['Timer'])->toMatchArray(['OnBootSec' => '1min', 'OnUnitActiveSec' => '1min'])
        ->and($timers['emailsquire-dkim.timer']['Timer'])->toMatchArray(['OnBootSec' => '1min', 'OnUnitActiveSec' => '1min'])
        ->and($timers['emailsquire-maildir-purge.timer']['Timer'])->toMatchArray(['OnCalendar' => 'daily', 'Persistent' => 'true'])
        ->and($timers['emailsquire-schedule.timer']['Timer'])->toMatchArray(['OnCalendar' => 'minutely']);
    foreach ($timers as $timer) {
        expect($timer['Install']['WantedBy'])->toBe('timers.target');
    }
});

it('fires the minute timers within a second, so schedule:run never skips a */15 tick', function (string $timer) {
    // systemd's default AccuracySec=1min can start the minutely run in the next minute.
    expect(systemdUnits('timer')[$timer]['Timer']['AccuracySec'] ?? null)->toBe('1s');
})->with(['emailsquire-schedule.timer', 'emailsquire-maildir.timer', 'emailsquire-dkim.timer']);
