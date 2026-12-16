#!/usr/bin/env bash
# Runs the install tests: each scenario in a fresh Trixie container with systemd that is set up like a
# server made with ispmail.sh (docker/install-host). Works on macOS and Linux; needs Docker, PHP,
# Composer and Node.
#
#   tests/install/run.sh                 every scenario
#   tests/install/run.sh host fresh      only these
#   KEEP=1 tests/install/run.sh host     leave the container running, to look around in it
#
# It installs the working tree as it is now, uncommitted and new files included (ignored files are not).
# Composer and npm only run again when what they build from has changed.
#
# To write a scenario, add tests/install/scenarios/<name>.sh. It runs as root inside its container and
# starts by sourcing lib.sh, which describes the helpers and how to split a scenario around a restart.
# A scenario passes when it exits 0. Output, journal and /var/log/emailsquire-setup.log of every
# container are kept in dist/install-tests/logs/<name>/.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "$repo_root"

image=emailsquire-install-host
label=emailsquire.install-test
work_dir="$repo_root/dist/install-tests"
logs_dir="$work_dir/logs"
in_container=/srv/emailsquire-test
action_file=/var/lib/emailsquire-install-test/host-action
# A part of a scenario that hangs is stopped after this many seconds.
part_limit=1800

say() { printf '==> %s\n' "$*"; }
error() { printf 'error: %s\n' "$*" >&2; }

# ---------------------------------------------------------------------------------------------------
# The image

build_image() {
    local before after log="$logs_dir/image.log"
    before="$(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null || true)"
    say "Building the image $image"
    if ! docker build -t "$image" -f docker/install-host/Dockerfile . > "$log" 2>&1; then
        tail -n 40 "$log" >&2
        error "the image did not build; the whole output is in $log"
        return 1
    fi
    # A rebuilt image leaves its predecessor behind without a name.
    after="$(docker image inspect --format '{{.Id}}' "$image")"
    if [ -n "$before" ] && [ "$before" != "$after" ]; then
        docker image rm "$before" > /dev/null 2>&1 || true
    fi
}

# ---------------------------------------------------------------------------------------------------
# The release archive

# Builds the archive of the working tree with scripts/build-release.sh, into $work_dir/release-<key>/.
# Runs in a subshell of its own because it points Git at a temporary index and object store: the
# developer's index stays untouched, and no objects are left in the repository.
build_archive() (
    # Beside the results, so that a finished one is moved into place in one step.
    rm -rf "$work_dir"/build.*
    scratch="$(mktemp -d "$work_dir/build.XXXXXX")"
    trap 'rm -rf "$scratch"' EXIT
    cp "$(git rev-parse --path-format=absolute --git-path index)" "$scratch/index"
    mkdir "$scratch/objects"
    GIT_ALTERNATE_OBJECT_DIRECTORIES="$(git rev-parse --path-format=absolute --git-path objects)"
    GIT_OBJECT_DIRECTORY="$scratch/objects"
    GIT_INDEX_FILE="$scratch/index"
    export GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_OBJECT_DIRECTORY GIT_INDEX_FILE
    git add -A
    tree="$(git write-tree)"

    key() { git hash-object --stdin | cut -c1-12; }
    # Composer writes a class map of app/ and database/, so a new or renamed file needs a new one and
    # an edited file does not.
    vendor="$work_dir/vendor-$({
        git ls-tree -r "$tree" -- composer.json composer.lock scripts/build-release.sh
        git ls-tree -r --name-only "$tree" -- app database
    } | key)"
    frontend="$work_dir/frontend-$(git ls-tree -r "$tree" -- package.json package-lock.json .npmrc \
        tsconfig.json vite.config.js resources packages scripts/build-release.sh | key)"
    # These three directories are not in a release, so a change there needs no new archive.
    release="$work_dir/release-$({
        git describe --always --dirty
        git ls-tree -r "$tree" | awk -F '\t' '$2 !~ /^(tests|docs|docker)\//'
    } | key)"

    if [ ! -d "$release" ]; then
        built=()
        for dir in "$vendor" "$frontend"; do
            if [ -d "$dir" ]; then built+=("$dir"); fi
        done
        log="$logs_dir/archive.log"
        say "Building the release archive (reusing ${#built[@]} of 2: Composer's and npm's output)"
        if ! { scripts/build-release.sh "$scratch/release" "$tree" ${built[@]+"${built[@]}"} \
            && scripts/verify-release.sh "$scratch"/release/*.tar.gz; } > "$log" 2>&1; then
            tail -n 40 "$log" >&2
            error "the release archive did not build; the whole output is in $log"
            exit 1
        fi
        # Keep what was built for the next run, and only the latest of each: they are large.
        for kept in "$vendor ./vendor ./bootstrap/cache" "$frontend ./public/build"; do
            read -r dir paths <<< "$kept"
            if [ ! -d "$dir" ]; then
                rm -rf "${dir%-*}"-*
                mkdir "$scratch/kept"
                # shellcheck disable=SC2086 # a list of paths without spaces, from the line above
                tar -xzf "$scratch"/release/*.tar.gz -C "$scratch/kept" $paths
                mv "$scratch/kept" "$dir"
            fi
        done
        rm -rf "$work_dir"/release-*
        mv "$scratch/release" "$release"
    fi
    say "Testing $(basename "$release"/*.tar.gz)"
)

# ---------------------------------------------------------------------------------------------------
# Scenarios

# Removes a container of an earlier run, but never one that this checkout did not start.
remove_container() {
    local owner
    owner="$(docker container inspect --format "{{index .Config.Labels \"$label\"}}" "$1" 2>/dev/null)" || return 0
    if [ "$owner" != "$repo_root" ]; then
        error "a container $1 exists that this checkout did not start (${owner:-no label}); remove it yourself"
        return 1
    fi
    docker rm -f -v "$1" > /dev/null
}

save_logs() {
    local container="$1" dir="$2"
    docker logs "$container" > "$dir/console.log" 2>&1 || true
    if [ "$(docker container inspect --format '{{.State.Running}}' "$container")" != true ]; then
        echo "the container is not running, so its journal could not be read" | tee "$dir/journal.log" >&2
    else
        docker exec "$container" journalctl --no-pager -o short-precise > "$dir/journal.log" 2>&1 || true
    fi
    # Only there once emailsquire-setup has run.
    docker cp "$container:/var/log/emailsquire-setup.log" "$dir/" > /dev/null 2>&1 || true
}

# What a scenario asks for with on_host, because a container cannot do it to itself.
host_action() {
    case "$2" in
        restart)
            say "Restarting the container"
            docker restart -t 90 "$1" > /dev/null
            ;;
        *)
            error "on_host: unknown action '$2' (known: restart)"
            return 1
            ;;
    esac
}

current_container=''
cleanup() {
    if [ -n "$current_container" ] && [ "${KEEP:-}" != 1 ]; then
        docker rm -f -v "$current_container" > /dev/null 2>&1 || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Runs the parts of one scenario until one fails or none is left. Returns 0 if all passed.
run_parts_of() {
    local scenario="$1" container="$2" output="$3" part=1 action
    while true; do
        docker exec -e "PART=$part" "$container" timeout --kill-after=10 "$part_limit" \
            bash "$in_container/install/scenarios/$scenario.sh" 2>&1 | tee -a "$output"
        case "${PIPESTATUS[0]}" in
            0) ;;
            124 | 137)
                error "part $part did not finish within $part_limit seconds, or was killed"
                return 1
                ;;
            *) return 1 ;;
        esac
        action="$(docker exec "$container" sh -c "if [ -f $action_file ]; then cat $action_file && rm $action_file; fi")" || return 1
        if [ -z "$action" ]; then return 0; fi
        host_action "$container" "$action" || return 1
        part=$((part + 1))
    done
}

run_scenario() {
    local scenario="$1" container="emailsquire-install-$1" logs="$logs_dir/$1" started="$SECONDS" result=0
    say "Scenario $scenario"
    remove_container "$container" || return 1
    rm -rf "$logs"
    mkdir -p "$logs"
    current_container="$container"
    # The files are copied, not mounted, so that editing them does not disturb a run.
    { docker create --name "$container" --hostname mail.example.test --label "$label=$repo_root" \
        --privileged --cgroupns=private --tmpfs /run --tmpfs /tmp "$image" \
        && docker cp tests/install "$container:$in_container/" \
        && docker cp "$work_dir"/release-*/. "$container:$in_container/release/" \
        && docker start "$container"; } > "$logs/start.log" 2>&1 || {
        cat "$logs/start.log" >&2
        error "the container did not start"
        return 1
    }
    run_parts_of "$scenario" "$container" "$logs/output.log" || result=1
    save_logs "$container" "$logs"
    if [ "$result" -eq 0 ]; then
        say "PASS $scenario ($((SECONDS - started)) s)"
    else
        say "FAIL $scenario ($((SECONDS - started)) s); logs are in ${logs#"$repo_root/"}/"
    fi
    if [ "${KEEP:-}" = 1 ]; then
        say "Kept: docker exec -it $container bash   (remove it with: docker rm -f $container)"
    else
        remove_container "$container"
    fi
    current_container=''
    return "$result"
}

# ---------------------------------------------------------------------------------------------------

if [ "$#" -eq 0 ]; then
    for file in tests/install/scenarios/*.sh; do
        set -- "$@" "$(basename "$file" .sh)"
    done
fi
for scenario in "$@"; do
    if [ ! -f "tests/install/scenarios/$scenario.sh" ]; then
        error "there is no scenario '$scenario' in tests/install/scenarios/"
        echo "usage: [KEEP=1] tests/install/run.sh [scenario...]" >&2
        exit 2
    fi
done

mkdir -p "$logs_dir"
build_image
build_archive

failed=''
for scenario in "$@"; do
    run_scenario "$scenario" || failed="$failed $scenario"
done
if [ -n "$failed" ]; then
    say "FAILED:$failed"
    exit 1
fi
say "All passed: $*"
