#!/usr/bin/env bash
# Runs the install tests: each scenario in a fresh Trixie container with systemd that is set up like a
# server made with ispmail.sh (docker/install-host). Works on macOS and Linux; needs Docker, PHP,
# Composer and Node.
#
#   tests/install/run.sh                 every scenario
#   tests/install/run.sh host fresh      only these
#   KEEP=1 tests/install/run.sh host     leave the container running, to look around in it
#   tests/install/run.sh --save-logs     only save the logs of containers that a killed run left behind
#
# It installs the working tree as it is now, uncommitted and new files included (ignored files are not).
# Composer and npm only run again when what they build from has changed.
#
# To write a scenario, add tests/install/scenarios/<name>.sh. It runs as root inside its container and
# starts by sourcing lib.sh, which describes the helpers and how to split a scenario around a restart.
# A scenario passes when its last part finished and no check or command failed on the way. Output, journal and /var/log/emailsquire-setup.log of every
# container are kept in dist/install-tests/logs/<name>/.
#
# tests/install/self-test.sh checks that this runner and lib.sh notice what they should. It sets
# SCENARIO_DIR=self-test to run the scenarios in tests/install/self-test/ instead.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "$repo_root"

image=emailsquire-install-host
label=emailsquire.install-test
work_dir="$repo_root/dist/install-tests"
logs_dir="$work_dir/logs"
in_container=/srv/emailsquire-test
state_dir=/var/lib/emailsquire-install-test
scenario_dir="${SCENARIO_DIR:-scenarios}"
# A part of a scenario that hangs is stopped after this many seconds. Keep it well under the time limit
# of the CI job, or the logs are lost.
part_limit=1200

no_lets_encrypt=()
for name in acme-v01.api.letsencrypt.org acme-v02.api.letsencrypt.org acme-staging.api.letsencrypt.org \
    acme-staging-v02.api.letsencrypt.org; do
    no_lets_encrypt+=(--add-host "$name:127.0.0.1" --add-host "$name:::1")
done

# Setup asks one more question if the console's name has no address, and what a name under .test gets depends on the
# DNS server of the computer that runs the tests. preflight.sh changes this entry to test the other cases.
console_name=(--add-host admin.example.test:127.0.0.1)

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

# $work_dir holds the latest result of each kind in a directory with a fixed name (vendor, frontend and
# release), and beside it, in <name>.key, what it was built from. The key is written last, so a result
# without one is not used.
is_current() { [ "$(cat "$work_dir/$1.key" 2>/dev/null)" = "$2" ]; }
keep_result() {
    rm -f "$work_dir/$1.key"
    rm -rf "${work_dir:?}/$1"
    mv "$3" "$work_dir/$1"
    printf '%s\n' "$2" > "$work_dir/$1.key"
}

# Builds the archive of the working tree with scripts/build-release.sh, into $work_dir/release/.
# Runs in a subshell of its own because it points Git at a temporary index and object store: the
# developer's index stays untouched, and no objects are left in the repository.
build_archive() (
    scratch="$work_dir/build"
    rm -rf "$scratch"
    mkdir "$scratch" "$scratch/objects"
    trap 'rm -rf "$scratch"' EXIT
    # With its time (-p): Git compares that with the files' times to find edits of the same second.
    cp -p "$(git rev-parse --path-format=absolute --git-path index)" "$scratch/index"
    GIT_ALTERNATE_OBJECT_DIRECTORIES="$(git rev-parse --path-format=absolute --git-path objects)"
    GIT_OBJECT_DIRECTORY="$scratch/objects"
    GIT_INDEX_FILE="$scratch/index"
    export GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_OBJECT_DIRECTORY GIT_INDEX_FILE
    git add -A
    tree="$(git write-tree)"

    # Composer writes a class map of app/ and database/, so a new or renamed file needs a new one and
    # an edited file does not.
    vendor_key="$({
        git ls-tree -r "$tree" -- composer.json composer.lock scripts/build-release.sh
        git ls-tree -r --name-only "$tree" -- app database
    } | git hash-object --stdin)"
    frontend_key="$(git ls-tree -r "$tree" -- package.json package-lock.json .npmrc tsconfig.json \
        vite.config.js resources packages scripts/build-release.sh | git hash-object --stdin)"
    # These three directories are not in a release, so a change there needs no new archive.
    release_key="$({
        git describe --always --dirty
        git ls-tree -r "$tree" | awk -F '\t' '$2 !~ /^(tests|docs|docker)\//'
    } | git hash-object --stdin)"

    if ! is_current release "$release_key"; then
        built=()
        if is_current vendor "$vendor_key"; then built+=("$work_dir/vendor"); fi
        if is_current frontend "$frontend_key"; then built+=("$work_dir/frontend"); fi
        log="$logs_dir/archive.log"
        say "Building the release archive (reusing ${#built[@]} of 2: Composer's and npm's output)"
        if ! { scripts/build-release.sh "$scratch/release" "$tree" ${built[@]+"${built[@]}"} \
            && scripts/verify-release.sh "$scratch"/release/*.tar.gz; } > "$log" 2>&1; then
            tail -n 40 "$log" >&2
            error "the release archive did not build; the whole output is in $log"
            exit 1
        fi
        # Keep what was built for the next run.
        mkdir "$scratch/vendor" "$scratch/frontend"
        if ! is_current vendor "$vendor_key"; then
            tar -xzf "$scratch"/release/*.tar.gz -C "$scratch/vendor" ./vendor ./bootstrap/cache
            keep_result vendor "$vendor_key" "$scratch/vendor"
        fi
        if ! is_current frontend "$frontend_key"; then
            tar -xzf "$scratch"/release/*.tar.gz -C "$scratch/frontend" ./public/build
            keep_result frontend "$frontend_key" "$scratch/frontend"
        fi
        keep_result release "$release_key" "$scratch/release"
    fi
    say "Testing $(basename "$work_dir"/release/*.tar.gz)"
)

# The sources of v0.2.0, which people installed by hand: hand-install.sh follows its guide, and old_archive in that
# file makes an archive of it. That one takes vendor/ from the release that is tested.
old_tag=v0.2.0
export_old_release() {
    if ! git rev-parse --verify --quiet "$old_tag^{commit}" > /dev/null; then
        error "the tag $old_tag is missing, and hand-install.sh needs that release. Get it with: git fetch origin tag $old_tag"
        return 1
    fi
    rm -rf "${work_dir:?}/$old_tag"
    mkdir "$work_dir/$old_tag"
    git archive "$old_tag" | tar -xf - -C "$work_dir/$old_tag"
}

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

# Interrupted in the middle of a scenario: its logs are still wanted, the container is not.
current_container=''
current_logs=''
cleanup() {
    if [ -n "$current_container" ]; then
        save_logs "$current_container" "$current_logs" || true
        if [ "${KEEP:-}" != 1 ]; then
            docker rm -f -v "$current_container" > /dev/null 2>&1 || true
        fi
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Prints what Bash itself reported about a file of tests/install. An unset variable or another error in an
# expansion inside "$(...)" ends only that subshell, without the ERR trap, and the scenario goes on; this
# message is all there is. Not errors: a job that was killed ("line 5:   123 Killed ...") and warnings.
# The path keeps out what the scripts under test print.
bash_errors() {
    grep -aE "$in_container/install/[^ :]+\.sh: line [0-9]+: " "$1" \
        | grep -avE '\.sh: line [0-9]+: +([0-9]+ [A-Z]|warning: )' || true
}

# Runs the parts of one scenario until one fails or none is left. Returns 0 if all passed. The exit code
# alone does not say so: Bash goes on after a failure in "$(...)" used as an argument, and a part can
# exit too early. lib.sh therefore leaves files in $state_dir: failed, host-action and finished.
run_parts_of() {
    local scenario="$1" container="$2" output="$3" part=1 code failures action
    while true; do
        # In the background, because Bash runs a trap during `wait` but not during a command: when a CI job
        # is cancelled, cleanup has only seconds to save the logs.
        docker exec -e "PART=$part" "$container" timeout --kill-after=10 "$part_limit" \
            bash "$in_container/install/$scenario_dir/$scenario.sh" 2>&1 | tee -a "$output" &
        code=0
        wait "$!" || code="$?"
        case "$code" in
            0) ;;
            124 | 137)
                error "part $part did not finish within $part_limit seconds, or was killed"
                return 1
                ;;
            *) return 1 ;;
        esac
        # The file counts even if it is empty, as it is when the disk is full.
        failures="$(docker exec "$container" sh -c "if [ -e $state_dir/failed ]; then echo failed; cat $state_dir/failed; fi")" || return 1
        if [ -n "$failures" ]; then
            error "the scenario went on after a failure:"
            grep '^FAIL' <<< "$failures" >&2 || echo 'it could not be recorded (is the disk full?); see above' >&2
            return 1
        fi
        failures="$(bash_errors "$output")"
        if [ -n "$failures" ]; then
            error "the scenario went on after an error that Bash reported:"
            printf '%s\n' "$failures" >&2
            return 1
        fi
        action="$(docker exec "$container" sh -c "if [ -e $state_dir/host-action ]; then cat $state_dir/host-action && rm $state_dir/host-action; fi")" || return 1
        if [ -z "$action" ]; then
            if docker exec "$container" test -e "$state_dir/finished"; then return 0; fi
            error "the scenario exited 0 before its last part was finished (does it end with run_parts?)"
            return 1
        fi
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
    current_logs="$logs"
    # The files are copied, not mounted, so that editing them does not disturb a run. The names of Let's Encrypt
    # lead nowhere, also after a restart: see the certbot stand-in in lib.sh.
    { docker create --name "$container" --hostname mail.example.test --label "$label=$repo_root" \
        "${no_lets_encrypt[@]}" "${console_name[@]}" --privileged --cgroupns=private --tmpfs /run --tmpfs /tmp "$image" \
        && docker cp tests/install "$container:$in_container/" \
        && docker cp "$work_dir/release/." "$container:$in_container/release/" \
        && docker cp "$work_dir/$old_tag" "$container:$in_container/" \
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

# For CI: when a job is cancelled, the runner kills run.sh before it can save anything, but the container
# goes on running.
if [ "$*" = --save-logs ]; then
    for container in $(docker ps -a --filter "label=$label=$repo_root" --format '{{.Names}}'); do
        scenario="${container#emailsquire-install-}"
        mkdir -p "$logs_dir/$scenario"
        save_logs "$container" "$logs_dir/$scenario"
        say "Saved the logs of $container"
    done
    exit 0
fi

if [ "$#" -eq 0 ]; then
    for file in "tests/install/$scenario_dir"/*.sh; do
        set -- "$@" "$(basename "$file" .sh)"
    done
fi
for scenario in "$@"; do
    # The name becomes part of paths and of the container's name.
    case "$scenario" in
        '' | *[!a-z0-9-]*) known=no ;;
        *) known=yes ;;
    esac
    if [ "$known" = no ] || [ ! -f "tests/install/$scenario_dir/$scenario.sh" ]; then
        error "there is no scenario '$scenario' in tests/install/$scenario_dir/"
        echo "usage: [KEEP=1] tests/install/run.sh [scenario...]" >&2
        exit 2
    fi
done

mkdir -p "$logs_dir"
export_old_release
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
