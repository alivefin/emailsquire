#!/usr/bin/env bash
# Check that a release tarball has what it needs and nothing it must not ship.
# Usage: scripts/verify-release.sh <tarball>
set -euo pipefail

if [ "$#" -ne 1 ]; then
    echo "usage: $0 <tarball>" >&2
    exit 2
fi

tarball="$1"
listing="$(mktemp)"
trap 'rm -f "$listing" "$listing".raw "$listing".meta "$listing".entries' EXIT
# bsdtar (macOS) hides AppleDouble `._` entries when listing unless its mac-ext option is off.
list_options=()
case "$(tar --version 2>/dev/null)" in
    bsdtar*) list_options=(--options '!mac-ext') ;;
esac
# Names and metadata come from two listings of the same archive, so line N of both is one entry.
# The metadata lists type and mode as ls shows them, then the numeric uid and gid (GNU tar prints
# "uid/gid" in the second column, bsdtar prints them in the third and fourth).
tar ${list_options[@]+"${list_options[@]}"} -tzf "$tarball" > "$listing.raw"
tar ${list_options[@]+"${list_options[@]}"} --numeric-owner -tvzf "$tarball" | awk '
    {
        if (index($2, "/") > 0) { split($2, ids, "/"); uid = ids[1]; gid = ids[2] } else { uid = $3; gid = $4 }
        mode = $1; octal = 0; special = 0
        for (i = 0; i < 3; i++) {
            triple = substr(mode, 2 + i * 3, 3)
            digit = (substr(triple, 1, 1) == "r" ? 4 : 0) + (substr(triple, 2, 1) == "w" ? 2 : 0)
            x = substr(triple, 3, 1)
            if (x == "x" || x == "s" || x == "t") digit += 1
            if (x == "s" || x == "S" || x == "t" || x == "T") special += (i == 0 ? 4 : (i == 1 ? 2 : 1))
            octal = octal * 8 + digit
        }
        printf "%s %d%03o %s %s\n", substr(mode, 1, 1), special, octal, uid, gid
    }' > "$listing.meta"
if [ "$(wc -l < "$listing.raw")" -ne "$(wc -l < "$listing.meta")" ]; then
    echo "FAIL: could not read the archive listing" >&2
    exit 1
fi
sed -e 's#^\./##' "$listing.raw" > "$listing"

# Names that are legitimate top-level entries of the app (or of a bad build).
# A single shared first path component outside this list is a wrapper directory
# (for example release-x/) and is stripped before any check.
known_roots="app bootstrap config database docker docs public resources routes scripts storage tests vendor node_modules private .superpowers .github"
roots="$(sed -e '/^\.\{0,1\}\/\{0,1\}$/d' "$listing" | cut -d/ -f1 | sort -u)"
wrapper=""
if [ "$(printf '%s\n' "$roots" | grep -c .)" -eq 1 ] \
    && grep -q -F -e "$roots/" "$listing" \
    && ! grep -q -x -F -e "$roots" <<< "${known_roots// /$'\n'}"; then
    echo "note: stripping wrapper directory $roots/"
    wrapper="$roots"
fi

# One line per entry: type, mode, uid, gid, then the name relative to the release root.
# The root directory itself has an empty name. Names contain no spaces in a release.
paste -d' ' "$listing.meta" "$listing.raw" | awk -v wrapper="$wrapper" '
    {
        name = $5
        sub(/^\.\//, "", name)
        if (wrapper != "") {
            if (name == wrapper "/" || name == wrapper) name = ""
            else if (index(name, wrapper "/") == 1) name = substr(name, length(wrapper) + 2)
        }
        if (name == ".") name = ""
        sub(/\/$/, "", name)
        print $1, $2, $3, $4, name
    }' > "$listing.entries"
awk 'NF > 4 { print $5 }' "$listing.entries" > "$listing"

status=0

for forbidden in packages/ tests/ docker/ node_modules/ private/ .superpowers/ vendor/pestphp/ vendor/larastan/ vendor/vimeo/ vendor/phpstan/phpstan/ vendor/psalm/; do
    if awk -v p="$forbidden" 'index($0, p) == 1 { found = 1 } END { exit !found }' "$listing"; then
        echo "FAIL: $forbidden must not be in the release" >&2
        status=1
    fi
done

# Exact top-level files: .env itself (not .env.example), AGENTS.md, CLAUDE.md and the e2e/test config.
for forbidden in .env .env.e2e AGENTS.md CLAUDE.md playwright.config.ts vitest.config.ts; do
    if grep -q -x -F -e "$forbidden" "$listing"; then
        echo "FAIL: $forbidden must not be in the release" >&2
        status=1
    fi
done

# macOS AppleDouble files (`._name`) beside each entry.
if grep -q -E '(^|/)\._[^/]*$' "$listing"; then
    echo "FAIL: AppleDouble ._ files must not be in the release" >&2
    status=1
fi

for required in vendor/autoload.php public/build/manifest.json scripts/root-artisan scripts/emailsquire-setup; do
    if ! grep -q -x -F "$required" "$listing"; then
        echo "FAIL: $required is missing from the release" >&2
        status=1
    fi
done

# VERSION names the release and must be one safe line.
if ! grep -q -x -F "VERSION" "$listing"; then
    echo "FAIL: VERSION is missing from the release" >&2
    status=1
else
    # awk reads to the end: stopping early would kill paste with SIGPIPE, which pipefail turns into a failure.
    # The raw name is whatever form tar stored (VERSION, ./VERSION or inside the wrapper).
    raw_version="$(paste -d' ' "$listing.entries" "$listing.raw" | awk '$5 == "VERSION" && !found { print $6; found = 1 }')"
    version="$(tar ${list_options[@]+"${list_options[@]}"} -xzOf "$tarball" "$raw_version" 2>/dev/null || true)"
    if [ -z "$version" ] || [ "$(printf '%s\n' "$version" | wc -l)" -ne 1 ] \
        || ! grep -q -E '^[A-Za-z0-9._-]+$' <<< "$version"; then
        echo "FAIL: VERSION must be one line of letters, digits, dots, dashes and underscores" >&2
        status=1
    fi
fi

# Owner and modes: everything is root's and readable by the service users. Only the two
# scripts are executable. Symlinks always show 0777, so only their owner is checked.
while read -r type mode uid gid name; do
    label="${name:-the top directory}"
    if [ "$uid" != "0" ] || [ "$gid" != "0" ]; then
        echo "FAIL: $label must be owned by root (is $uid:$gid)" >&2
        status=1
    fi
    case "$type" in
        l) continue ;;
        d) expected=0755 ;;
        *)
            case "$name" in
                scripts/root-artisan | scripts/emailsquire-setup) expected=0755 ;;
                *) expected=0644 ;;
            esac
            ;;
    esac
    if [ "$mode" != "$expected" ]; then
        echo "FAIL: $label must be $expected (is $mode)" >&2
        status=1
    fi
done < "$listing.entries"

if [ "$status" -eq 0 ]; then
    echo "OK: $tarball"
fi
exit "$status"
