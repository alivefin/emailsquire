#!/usr/bin/env bash
# Build the EmailSquire release tarball from the committed tree (HEAD).
# Usage: scripts/build-release.sh [out-dir=dist]
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out_dir="${1:-dist}"
case "$out_dir" in
    /*) ;;
    *) out_dir="$PWD/$out_dir" ;;
esac

cd "$repo_root"
version="$(git describe --always --dirty)"
# The version becomes part of a file name and of the VERSION file.
case "$version" in
    '' | *[!A-Za-z0-9._-]*)
        echo "error: version '$version' may only contain letters, digits, dots, dashes and underscores" >&2
        exit 1
        ;;
esac

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

git archive HEAD | tar -x -C "$work"

test -f "$work/scripts/root-artisan"

(
    cd "$work"
    composer install --no-dev --classmap-authoritative --no-interaction
    npm ci
    npm run build
    rm -rf node_modules packages tests docs docker .github compose.yml phpunit.xml phpstan.neon psalm.xml pint.json AGENTS.md CLAUDE.md \
        .env.e2e playwright.config.ts vitest.config.ts
)

# The archive is extracted as root and read by the service users, so the modes in it are the
# modes on the server: mktemp -d would store the top directory as 0700. Nothing but the two
# scripts below is run directly; PHP and systemd start everything else through php.
printf '%s\n' "$version" > "$work/VERSION"
find "$work" -type d -exec chmod 0755 {} +
find "$work" -type f -exec chmod 0644 {} +
chmod 0755 "$work/scripts/root-artisan"
# The setup script arrives in a later change.
if [ -f "$work/scripts/emailsquire-setup" ]; then
    chmod 0755 "$work/scripts/emailsquire-setup"
fi

# Store every entry as root:root, as it will be on the server. bsdtar (macOS) and GNU tar spell it differently.
case "$(tar --version 2>/dev/null)" in
    bsdtar*) owner_options=(--uid 0 --gid 0 --uname root --gname root) ;;
    *) owner_options=(--owner=root:0 --group=root:0) ;;
esac

mkdir -p "$out_dir"
tarball="$out_dir/emailsquire-${version}.tar.gz"
# --no-xattrs: macOS tar would store extended attributes (com.apple.provenance) that GNU tar warns about.
# COPYFILE_DISABLE: macOS tar would also add an AppleDouble `._*` file beside every entry.
COPYFILE_DISABLE=1 tar --no-xattrs "${owner_options[@]}" -czf "$tarball" -C "$work" .
echo "Wrote $tarball"
