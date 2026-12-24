<?php

use Illuminate\Filesystem\Filesystem;
use Symfony\Component\Process\Process;

/**
 * Builds a small archive with everything verify-release.sh requires, applies one change
 * and returns the verifier's result. Owners are set through tar's own options, because the
 * test runner is not root.
 *
 * @param  array{
 *     modes?: array<string, int>,
 *     remove?: list<string>,
 *     version?: string|null,
 *     wrapper?: string|null,
 *     foreign?: bool,
 *     link?: bool,
 *     many?: bool,
 * }  $change
 * @return array{int|null, string, string}
 */
function verifyReleaseArchive(array $change = []): array
{
    $root = sys_get_temp_dir().'/release-archive-'.bin2hex(random_bytes(8));
    $files = new Filesystem;
    $content = $root.'/content';
    $files->makeDirectory($content.'/vendor', 0755, true);
    $files->makeDirectory($content.'/public/build', 0755, true);
    $files->makeDirectory($content.'/scripts', 0755, true);
    $files->makeDirectory($content.'/foreign', 0755, true);
    file_put_contents($content.'/vendor/autoload.php', '<?php');
    file_put_contents($content.'/public/build/manifest.json', '{}');
    file_put_contents($content.'/scripts/root-artisan', "#!/bin/bash\n");
    file_put_contents($content.'/scripts/emailsquire-setup', "#!/bin/bash\n");
    file_put_contents($content.'/artisan', '<?php');
    file_put_contents($content.'/VERSION', array_key_exists('version', $change) ? $change['version'] : "v1.2.3-dirty\n");
    file_put_contents($content.'/foreign/file', 'x');
    if (! empty($change['many'])) {
        $files->makeDirectory($content.'/vendor/many', 0755, true);
        for ($i = 0; $i < 5000; $i++) {
            file_put_contents($content."/vendor/many/file-$i.php", '');
        }
    }
    if (! empty($change['link'])) {
        symlink('artisan', $content.'/link');
    }

    $modes = ['.' => 0755, 'vendor' => 0755, 'public' => 0755, 'public/build' => 0755, 'scripts' => 0755, 'foreign' => 0755,
        'vendor/autoload.php' => 0644, 'public/build/manifest.json' => 0644, 'artisan' => 0644, 'VERSION' => 0644,
        'foreign/file' => 0644, 'scripts/root-artisan' => 0755, 'scripts/emailsquire-setup' => 0755];
    foreach (($change['modes'] ?? []) + $modes as $path => $mode) {
        chmod($content.'/'.$path, $mode);
    }
    foreach ($change['remove'] ?? [] as $path) {
        $files->delete($content.'/'.$path);
    }

    $bsd = str_contains((new Process(['tar', '--version']))->mustRun()->getOutput(), 'bsdtar');
    $owner = fn (int $uid): array => $bsd
        ? ['--uid', (string) $uid, '--gid', (string) $uid, '--uname', 'x', '--gname', 'x']
        : ["--owner=$uid", "--group=$uid"];
    $tar = $root.'/release.tar';
    $env = ['COPYFILE_DISABLE' => '1'];
    $prefix = isset($change['wrapper']) ? ['--transform', 's#^\.#'.$change['wrapper'].'#'] : [];
    if ($bsd && $prefix !== []) {
        $prefix = ['-s', '#^\.#'.$change['wrapper'].'#'];
    }
    // The foreign directory is added separately, owned by uid 1000 when asked to.
    (new Process(['tar', ...$prefix, '--no-xattrs', ...$owner(0), '--exclude=./foreign', '-cf', $tar, '-C', $content, '.'], null, $env))->mustRun();
    (new Process(['tar', ...$prefix, '--no-xattrs', ...$owner(empty($change['foreign']) ? 0 : 1000), '-rf', $tar, '-C', $content, './foreign/file'], null, $env))->mustRun();
    (new Process(['gzip', '-f', $tar]))->mustRun();

    $process = new Process(['bash', base_path('scripts/verify-release.sh'), $tar.'.gz']);
    $process->run();
    $files->deleteDirectory($root);

    return [$process->getExitCode(), $process->getOutput(), $process->getErrorOutput()];
}

it('accepts a release with the owner, modes and VERSION a server needs', function () {
    [$code, $out, $err] = verifyReleaseArchive();

    expect($code)->toBe(0, $err)->and($out)->toContain('OK:');
});

it('accepts a release inside one wrapper directory', function () {
    [$code, $out, $err] = verifyReleaseArchive(['wrapper' => 'emailsquire-v1.2.3']);

    expect($code)->toBe(0, $err)->and($out)->toContain('OK:');
});

it('accepts a release with thousands of entries', function () {
    [$code, , $err] = verifyReleaseArchive(['many' => true]);

    expect($code)->toBe(0, $err);
});

it('accepts symlinks, whatever mode tar shows for them', function () {
    [$code, , $err] = verifyReleaseArchive(['link' => true]);

    expect($code)->toBe(0, $err);
});

it('has no agent client in the release: it belongs on the computer of whoever uses the API', function () {
    $tree = sys_get_temp_dir().'/release-tree-'.bin2hex(random_bytes(8));
    $files = new Filesystem;
    // With vendor/ and public/build/ given, build-release.sh runs neither Composer nor npm.
    $files->makeDirectory($tree.'/built/vendor', 0755, true);
    $files->makeDirectory($tree.'/built/public/build', 0755, true);
    file_put_contents($tree.'/built/vendor/autoload.php', '<?php');
    file_put_contents($tree.'/built/public/build/manifest.json', '{}');

    try {
        (new Process(['bash', base_path('scripts/build-release.sh'), $tree.'/out', 'HEAD', $tree.'/built'], timeout: 120))->mustRun();
        $entries = (new Process(['tar', '-tzf', $files->glob($tree.'/out/*.tar.gz')[0]]))->mustRun()->getOutput();
    } finally {
        $files->deleteDirectory($tree);
    }

    expect($entries)->toContain('./artisan')->not->toContain('./clients/');
});

it('refuses a release that breaks one rule', function (array $change, string $message) {
    [$code, , $err] = verifyReleaseArchive($change);

    expect($code)->toBe(1)->and($err)->toContain($message);
})->with([
    'no VERSION' => [['remove' => ['VERSION']], 'VERSION is missing'],
    'empty VERSION' => [['version' => ''], 'VERSION must be one line'],
    'two-line VERSION' => [['version' => "a\nb\n"], 'VERSION must be one line'],
    'path in VERSION' => [['version' => "../x\n"], 'VERSION must be one line'],
    'top directory 0700' => [['modes' => ['.' => 0700]], 'must be 0755'],
    'wrapper directory 0700' => [['wrapper' => 'w', 'modes' => ['.' => 0700]], 'must be 0755'],
    'subdirectory 0750' => [['modes' => ['vendor' => 0750]], 'must be 0755'],
    'artisan 0664' => [['modes' => ['artisan' => 0664]], 'must be 0644'],
    'artisan 0755' => [['modes' => ['artisan' => 0755]], 'must be 0644'],
    'root-artisan 0644' => [['modes' => ['scripts/root-artisan' => 0644]], 'must be 0755'],
    'no root-artisan' => [['remove' => ['scripts/root-artisan']], 'scripts/root-artisan is missing'],
    'no emailsquire-setup' => [['remove' => ['scripts/emailsquire-setup']], 'scripts/emailsquire-setup is missing'],
    'emailsquire-setup 0644' => [['modes' => ['scripts/emailsquire-setup' => 0644]], 'must be 0755'],
    'entry owned by uid 1000' => [['foreign' => true], 'must be owned by root'],
]);
