#!/usr/bin/env bash
# What comes after an upgrade that failed: the printed way back pasted again, also much later, a copy of the database that is
# missing, cut off or out of date, units that their owner has turned off meanwhile, and what setup says about what runs.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/serve-lib.sh
. "$(dirname "$0")/../serve-lib.sh"
# shellcheck source=tests/install/hand-install.sh
. "$(dirname "$0")/../hand-install.sh"
# shellcheck source=tests/install/upgrade-lib.sh
. "$(dirname "$0")/../upgrade-lib.sh"

RELEASES=/opt/emailsquire/releases
DUMP=$BACKUPS/upgrade-v99.0.0/emailsquire.sql
FPM=emailsquire-fpm.service
WORKER=emailsquire-queue.service
PURGE=emailsquire-maildir-purge.timer
DKIM=emailsquire-dkim.timer
JOB=emailsquire-dkim.service
BACK='Or go back to'

# fails_off: the upgrade to RELEASE_DIR fails in the middle of its migration.
fails_off() {
    probe fail
    upgrade
    assert_eq 1 "$RC"
    says 'The probe was told to fail' 'EmailSquire is off'
    is_off
}
# does_not_start UNIT, starts_again UNIT
does_not_start() {
    install -d "$UNITS/$1.d"
    printf '[Service]\nExecStartPre=/bin/false\n' > "$UNITS/$1.d/test.conf"
    systemctl daemon-reload
}
starts_again() {
    rm "${UNITS:?}/${1:?}.d/test.conf"
    systemctl daemon-reload
    systemctl reset-failed "$1" 2> /dev/null || true
}
# Which tables there are and since when, and the worker that runs.
what_a_paste_changes() {
    mariadb -NBe "SELECT TABLE_NAME, CREATE_TIME FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'emailsquire'"
    systemctl show --property=ActiveState,MainPID "$WORKER"
}
# refused_paste COMMANDS TEXT...: they change nothing and say so.
refused_paste() {
    local before
    before="$(what_a_paste_changes)"
    paste_in "$1"
    [[ "$RC" != 0 ]] || fail 'the commands ran'
    assert_eq "$before" "$(what_a_paste_changes)"
    says "${@:2}"
}
# saved_has ROW...: each is in a file that the last output names, in which the database was saved before the copy was put back.
saved_has() {
    local files row
    mapfile -t files < <(grep -oE "$BACKUPS/upgrade-[A-Za-z0-9._-]+/saved-[0-9-]+\.sql" <<< "$OUT" | sort -u)
    ((${#files[@]} > 0)) || fail 'no file with the database is named'
    says 'written since'
    assert_eq '600 root' "$(stat -c '%a %U' "${files[@]}" | sort -u)"
    for row in "$@"; do grep -qF "'$row@example.org'" "${files[@]}" || fail "$row is in none of: ${files[*]}"; done
}
# with_the_worker_meanwhile ROW: the marker is moved away, the worker runs, the row is written, and the marker is moved back.
with_the_worker_meanwhile() {
    mv "$MAINTENANCE" "$STATE_DIR/marker"
    sleep 1
    systemctl start "$WORKER"
    add_row "$1@example.org"
    systemctl stop "$WORKER"
    mv "$STATE_DIR/marker" "$MAINTENANCE"
}
all_run() { assert_eq "${#OUR_UNITS[@]}" "$(active_units)"; }
run_has_ended() { flock /run/emailsquire-setup.lock true; }

# ---------------------------------------------------------------------------------------------------
# v0.2.0, which has no setup: the way back is a block of commands

copy_not_complete() {
    echo '-- the copy of the database is cut off after the commands were printed'
    local commands
    add_row one@example.org
    fails_off
    commands="$(commands_after "$BACK")"
    cp -p "$DUMP" "$STATE_DIR/dump"
    sed -i '$d' "$DUMP"
    refused_paste "$commands" 'Nothing was changed' "$DUMP" 'not complete'
    is_off

    echo '-- before they are printed, and then it is missing'
    stops 3 run_setup --yes
    assert_not_contains "$OUT" 'DROP DATABASE'
    says "$DUMP" 'not complete' 'from your own backups' 'EmailSquire is off'
    mv "$DUMP" "$STATE_DIR/cut-off"
    stops 3 run_setup --yes
    assert_not_contains "$OUT" 'DROP DATABASE'
    follow 'as it is now'
    assert_eq 0 "$RC"
    refused_paste "$commands" 'Nothing was changed' 'not complete'
    cp -p "$STATE_DIR/dump" "$DUMP"
}

pasted_twice() {
    echo '-- the way back ends with a service that does not start'
    local commands
    stops 3 run_setup --yes
    commands="$(commands_after "$BACK")"
    does_not_start "$FPM"
    paste_in "$commands"
    [[ "$RC" != 0 ]] || fail 'PHP-FPM has started'
    [[ ! -e "$MAINTENANCE" && ! -e "$STATE_FILE" ]] || fail 'the way back did not get that far'
    within_seconds 10 is_active "$WORKER"
    add_row two@example.org

    echo '-- and the same commands again'
    starts_again "$FPM"
    refused_paste "$commands" 'Nothing was changed' "systemctl start $FPM"
    has_row one@example.org
    has_row two@example.org
    ! table_exists upgrade_probe || fail 'the database is not that of v0.2.0'
    follow 'did not start'
    assert_eq 0 "$RC"
    runs_on "$OLD_DIR"
    all_run
}

# blocks_out_of_date COMMANDS: these went back from the upgrade before.
blocks_out_of_date() {
    echo '-- an old block while the next upgrade is unfinished'
    local newer
    fails_off
    newer="$(commands_after "$BACK")"
    refused_paste "$1" 'Nothing was changed' 'has gone on' "$RELEASE_DIR/scripts/emailsquire-setup"
    is_off
    echo '-- and one that an earlier run of the same upgrade has printed'
    fails_off
    refused_paste "$newer" 'Nothing was changed' 'has gone on'
    is_off

    echo '-- the commands are stopped after the one for the state'
    stops 3 run_setup --yes
    newer="$(commands_after "$BACK")"
    paste_in "$(sed '/^rm -f .*maintenance &&$/,$d' <<< "$newer") true"
    assert_eq 0 "$RC"
    [[ -e "$MAINTENANCE" && ! -e "$STATE_FILE" ]] || fail 'this shows nothing'
    refused_paste "$newer" "$MAINTENANCE"
    [[ -e "$MAINTENANCE" ]] || fail 'the marker is gone'
    follow 'stopped before its last commands'
    assert_eq 0 "$RC"
    runs_on "$OLD_DIR"
    all_run
    has_row one@example.org
    has_row two@example.org
}

# The copy lacks what was written while somebody had moved the marker away, so the commands save the database first.
pasted_after_a_row() {
    echo '-- the database cannot be saved before the copy is put back'
    local commands
    fails_off
    commands="$(commands_after "$BACK")"
    with_the_worker_meanwhile moved
    stub /usr/bin/mariadb-dump 'exit 5'
    refused_paste "$commands" 'Nothing was changed' 'could not be saved'
    unstub
    stub /usr/bin/mariadb-dump "echo '-- half of it'"
    refused_paste "$commands" 'Nothing was changed' 'could not be saved'
    unstub
    stub /usr/bin/df "printf 'Avail\n1000\n'"
    refused_paste "$commands" 'Nothing was changed' 'room' "$BACKUPS"
    unstub
    is_off
    has_row moved@example.org
    assert_eq emailsquire.sql "$(ls "${DUMP%/*}")"
    echo '-- a background job is at work'
    mv "$MAINTENANCE" "$STATE_DIR/marker"
    install -d "$UNITS/$JOB.d"
    printf '[Service]\nExecStart=\nExecStart=/bin/sleep 600\n' > "$UNITS/$JOB.d/test.conf"
    systemctl daemon-reload
    systemctl start --no-block "$JOB"
    mv "$STATE_DIR/marker" "$MAINTENANCE"
    refused_paste "$commands" 'Nothing was changed' 'background job'
    systemctl stop "$JOB"
    rm -r "${UNITS:?}/${JOB:?}.d"
    systemctl daemon-reload
    echo '-- and then it can, but the commands are stopped once the database is dropped'
    paste_in "$(sed '/^mariadb < /,$d' <<< "$commands") true"
    assert_eq 0 "$RC"
    saved_has moved one two
    echo '-- and pasted again'
    paste_in "$commands"
    assert_eq 0 "$RC"
    saved_has moved one two
    runs_on "$OLD_DIR"
    all_run
    has_row two@example.org
}

says_still_off() {
    says 'EmailSquire is off' 'Mail is not affected' "$RELEASE_DIR/scripts/emailsquire-setup --upgrade" "$BACK v0.2.0"
    assert_not_contains "$OUT" 'on running'
    is_off
}
refused_while_off() {
    echo '-- killed while it copies the database, and then refused'
    probe ''
    killed_when_it_says 'Copying the database' --upgrade
    run_has_ended
    is_off
    cp -p "$ENV_FILE" "$STATE_DIR/env"
    echo 'EMAILSQUIRE_REQUIRE_TWO_FACTOR=off' >> "$ENV_FILE"
    upgrade
    assert_eq 3 "$RC"
    says 'EMAILSQUIRE_REQUIRE_TWO_FACTOR is off'
    says_still_off
    echo '-- by the checks before that one'
    cp -p "$STATE_DIR/env" "$ENV_FILE"
    sed -i 's/^APP_ENV=.*/APP_ENV=local/' "$ENV_FILE"
    upgrade
    assert_eq 3 "$RC"
    says APP_ENV
    says_still_off
    cp -p "$STATE_DIR/env" "$ENV_FILE"
}

# One of them deletes mail, so it must never be started against its owner's will.
turned_off_meanwhile() {
    echo '-- two units are disabled while the upgrade is unfinished, and a third one after the commands were printed'
    local commands unit
    fails_off
    systemctl disable --now "$PURGE" "$WORKER"
    stops 3 run_setup --yes
    commands="$(commands_after "$BACK")"
    systemctl disable "$DKIM"
    paste_in "$commands"
    assert_eq 0 "$RC"
    runs_on "$OLD_DIR"
    for unit in "$PURGE" "$WORKER" "$DKIM"; do assert_eq 'disabled inactive' "$(states_of "$unit")"; done
    assert_eq 3 "$(active_units)"
    systemctl enable --now "$PURGE" "$WORKER" "$DKIM"

    echo '-- while the upgrade copies the database, which then fails'
    probe ''
    stub /usr/bin/mariadb-dump "systemctl disable $PURGE $WORKER" 'exit 5'
    upgrade
    unstub
    assert_eq 1 "$RC"
    says 'These stay off, because they have been turned off' "$PURGE" "$WORKER"
    runs_on "$OLD_DIR"
    for unit in "$PURGE" "$WORKER"; do assert_eq 'disabled inactive' "$(states_of "$unit")"; done
    assert_eq 4 "$(active_units)"
    systemctl enable --now "$PURGE" "$WORKER"

    echo '-- the same, and the upgrade is tried again'
    fails_off
    systemctl disable --now "$PURGE" "$WORKER"
    stops 3 run_setup --yes
    commands="$(commands_after "$BACK")"
    run_setup --upgrade --dry-run
    assert_eq 0 "$RC"
    says 'Leave these off' "$PURGE is disabled" "$WORKER is disabled"
    probe ''
    upgrade
    upgraded_to "$RELEASE_DIR"
    for unit in "$PURGE" "$WORKER"; do assert_eq 'disabled inactive' "$(states_of "$unit")"; done
    assert_contains "${OUT#*Please note:}" "$PURGE is disabled"
    assert_contains "${OUT#*Please note:}" "$WORKER is disabled"
    systemctl enable --now "$PURGE" "$WORKER"

    echo '-- the old commands after the upgrade'
    add_row three@example.org
    refused_paste "$commands" 'Nothing was changed'
    has_row three@example.org
    runs_on "$RELEASE_DIR"
    all_run
}

# ---------------------------------------------------------------------------------------------------
# A release with a setup of its own

# goes_back CODE: with the setup of the old release.
goes_back() {
    RELEASE_DIR=$RELEASES/v99.0.0
    upgrade
    assert_eq "$1" "$RC"
}

# The old version has run after the copy was made, and nothing may bring that copy back.
copy_out_of_date() {
    echo '-- the way back ends with a service that does not start'
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    does_not_start "$WORKER"
    goes_back 1
    [[ ! -e "$MAINTENANCE" ]] || fail 'the marker is still there'
    assert_console_works
    says "$WORKER" 'v99.0.0 is in use again' "$RELEASES/v99.0.0/scripts/emailsquire-setup --upgrade" "$RELEASES/v99.1.0/scripts/emailsquire-setup --upgrade"
    # The plan says it, and then it was true.
    assert_not_contains "${OUT##*error:}" 'is off'
    assert_not_contains "${OUT##*error:}" 'stays off'
    add_row four@example.org
    starts_again "$WORKER"

    echo '-- the owner makes a marker, and the upgrade fails again'
    touch "$MAINTENANCE"
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    assert_not_contains "$OUT" 'Keeping the copy'
    goes_back 0
    runs_on "$RELEASES/v99.0.0"
    has_row four@example.org
    all_run

    echo '-- the way back is killed as soon as the marker is gone'
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    RELEASE_DIR=$RELEASES/v99.0.0
    killed_when_it_says "Starting EmailSquire's services" --upgrade
    run_has_ended
    [[ ! -e "$MAINTENANCE" ]] || fail 'the marker is still there'
    grep -qx state=upgrading "$STATE_FILE" || fail 'it came too late'
    add_row five@example.org
    touch "$MAINTENANCE"
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    goes_back 0
    has_row five@example.org
    all_run
}

# EmailSquire has run since the copy was made. What setup notices it refuses, until the owner says that this may be lost.
marker_put_back() {
    echo '-- EmailSquire has run without the marker while the database was half changed'
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    rm "${MAINTENANCE:?}"
    sleep 1
    systemctl start "$WORKER"
    add_row six@example.org
    touch "$MAINTENANCE"
    upgrade
    assert_eq 3 "$RC"
    says "$WORKER" 'lacks what was written since'
    systemctl stop "$WORKER"
    upgrade
    assert_eq 3 "$RC"
    has_row six@example.org
    follow 'may be lost'
    assert_eq 0 "$RC"
    goes_back 0
    saved_has five six
    has_row five@example.org
    all_run

    echo '-- the same, and the marker itself is put back'
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    with_the_worker_meanwhile a
    goes_back 3
    says "$WORKER" 'lacks what was written since'
    has_row a@example.org
    follow 'may be lost'
    assert_eq 0 "$RC"
    goes_back 0
    saved_has a
    all_run

    echo '-- what has run is a background job'
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    rm "${MAINTENANCE:?}"
    sleep 1
    systemctl start emailsquire-schedule.service
    add_row c@example.org
    touch "$MAINTENANCE"
    goes_back 3
    says emailsquire-schedule.service
    follow 'may be lost'
    goes_back 0
    saved_has c
    all_run
}

# systemd may have forgotten that a unit ran, if it is disabled. Then nothing but the saved database has the row.
unit_is_forgotten() {
    echo '-- what has run is a unit that is disabled'
    RELEASE_DIR=$RELEASES/v99.1.0
    systemctl disable "$WORKER"
    fails_off
    rm "${MAINTENANCE:?}"
    sleep 1
    systemctl start "$WORKER"
    add_row b@example.org
    systemctl stop "$WORKER"
    touch "$MAINTENANCE"
    goes_back 0
    saved_has b
    systemctl enable "$WORKER"
    all_run
}

not_saved() {
    echo '-- the database cannot be saved before the way back'
    local before tables="SELECT TABLE_NAME, CREATE_TIME FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'emailsquire'"
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    before="$(mariadb -NBe "$tables")"
    stub /usr/bin/mariadb-dump 'exit 5'
    goes_back 1
    unstub
    says 'Saving the database' 'EmailSquire is off' "$RELEASE_DIR/scripts/emailsquire-setup --upgrade"
    is_off
    stub /usr/bin/df "printf 'Avail\n1000\n'"
    goes_back 3
    unstub
    says room "$BACKUPS" 'EmailSquire is off'
    is_off
    assert_eq "$before" "$(mariadb -NBe "$tables")"
    echo '-- a run was stopped after it had dropped the database, so there is nothing to save'
    mariadb -e 'DROP DATABASE emailsquire'
    goes_back 0
    assert_not_contains "$OUT" 'Saving the database'
    has_row one@example.org
    all_run
}

# The old version has written to the database after it was put back, and then the copy is out of date again.
way_back_killed_late() {
    echo '-- the way back is killed after the database was put back, and the old version runs without the marker'
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    RELEASE_DIR=$RELEASES/v99.0.0
    killed_when_it_says 'Checking with doctor whether' --upgrade
    run_has_ended
    is_off
    grep -qx migration=none "$STATE_FILE" || fail 'it came too early'
    mv "$MAINTENANCE" "$STATE_DIR/marker"
    sleep 1
    systemctl start "${OUR_UNITS[@]}"
    add_row late@example.org
    mv "$STATE_DIR/marker" "$MAINTENANCE"
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    assert_not_contains "$OUT" 'Keeping the copy'
    goes_back 0
    has_row late@example.org
    all_run
}

# A failure before a migration starts the old version again, also if it did not run wholly before.
fails_after_the_way_back() {
    echo '-- an upgrade after a way back that ended with a service that did not start'
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    does_not_start "$WORKER"
    goes_back 1
    starts_again "$WORKER"
    RELEASE_DIR=$RELEASES/v99.1.0
    probe ''
    stub /usr/bin/mariadb-dump 'exit 5'
    upgrade
    unstub
    assert_eq 1 "$RC"
    says 'stopped before it changed the database' 'v99.0.0 is running again'
    runs_on "$RELEASES/v99.0.0"
    all_run
}

# What is printed ends up in a shell.
name_with_a_quote() {
    echo '-- a release with a quote in its name, while an upgrade is unfinished'
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    cp -al "$RELEASE_DIR" "$RELEASES/v99'2"
    RELEASE_DIR="$RELEASES/v99'2"
    upgrade
    assert_eq 3 "$RC"
    assert_not_contains "$OUT" "v99'2/scripts/emailsquire-setup --upgrade"
    says "$RELEASES/v99.1.0/scripts/emailsquire-setup --upgrade"
    rm -r "${RELEASES:?}/v99'2"
    goes_back 0
}

# systemd forgets at a restart what has run before it, so only the saved database has the row.
half_changed_before_the_restart() {
    echo '-- EmailSquire has run without the marker, and then the server restarts'
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    rm "${MAINTENANCE:?}"
    systemctl start "$WORKER"
    add_row seven@example.org
    systemctl stop "$WORKER"
    touch "$MAINTENANCE"
}
half_changed_after_the_restart() {
    RELEASE_DIR=$RELEASES/v99.1.0
    is_off
    goes_back 0
    saved_has seven
    has_row three@example.org
    all_run
}

back_with_units_off() {
    echo '-- units are disabled before the way back, and one runs that no release knows'
    local unit other=emailsquire-other.service job=emailsquire-once.service
    # This one counts as active when it has ended.
    printf '[Unit]\nDescription=Of the owner\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/bin/true\n[Install]\nWantedBy=multi-user.target\n' > "$UNITS/$job"
    printf '[Unit]\nDescription=Of another release\n[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n' > "$UNITS/$other"
    systemctl daemon-reload
    systemctl enable --now "$other" "$job"
    RELEASE_DIR=$RELEASES/v99.1.0
    fails_off
    assert_eq 'enabled inactive' "$(states_of "$other")"
    systemctl start "$other"
    assert_eq 'enabled inactive' "$(states_of "$other")"
    systemctl disable "$PURGE" "$WORKER" "$FPM"
    goes_back 0
    runs_on "$RELEASES/v99.0.0"
    for unit in "$PURGE" "$WORKER"; do assert_eq 'disabled inactive' "$(states_of "$unit")"; done
    # The console does not work without this one.
    assert_eq 'enabled active' "$(states_of "$FPM")"
    assert_eq 'enabled active' "$(states_of "$other")"
    says "$PURGE is disabled" "$WORKER is disabled"
    systemctl enable --now "$PURGE" "$WORKER"
    assert_eq 'enabled active' "$(states_of "$job")"
    systemctl disable --now "$other" "$job"
    rm "${UNITS:?}/${other:?}" "${UNITS:?}/${job:?}"
    systemctl daemon-reload
}

names_and_new_units() {
    echo '-- the installed release has a name that cannot be in a command'
    local number
    RELEASE_DIR="$(extract_release v99.2.0)"
    cp -al "$RELEASES/v99.0.0" "$RELEASES/v99 0"
    ln -sfnT "$RELEASES/v99 0" "$CURRENT"
    upgrade
    assert_eq 3 "$RC"
    says "$RELEASES/v99 0" 'other characters'
    [[ ! -e "$MAINTENANCE" ]] || fail 'there is a marker'
    ln -sfnT "$RELEASES/v99.0.0" "$CURRENT"

    echo '-- systemd cannot enable a unit that is new'
    systemctl disable --now "$DKIM"
    rm "${UNITS:?}/${DKIM:?}"
    systemctl daemon-reload
    cp -p /usr/bin/systemctl "$STATE_DIR/systemctl"
    stub /usr/bin/systemctl "if [[ \"\$1\" == enable && \" \$* \" == *' $DKIM '* ]]; then echo 'it does not work' >&2; exit 1; fi" "exec $STATE_DIR/systemctl \"\$@\""
    upgrade
    unstub
    assert_eq 1 "$RC"
    says "could not enable $DKIM" 'is complete' 'Not all of EmailSquire runs'
    assert_eq 5 "$(active_units)"
    upgrade
    upgraded_to "$RELEASE_DIR"
    assert_eq 'enabled active' "$(states_of "$DKIM")"
    for number in one two three four five; do has_row "$number@example.org"; done
}

in_parts() {
    echo '-- a refusal after a change that was undone first'
    library "NOTHING_CHANGED='Apart from what is described above, nothing was changed.'; link_release() { :; }; check_files() { refuse 'Not this.'; }; prepare_release"
    assert_eq 3 "$RC"
    says 'Apart from what is described above, nothing else was changed than in' 'the old version goes on running'
    echo '-- the copy of the database is private, and what is written after it is not'
    library "timeout() { :; }; write_dump $STATE_DIR/private; umask"
    assert_eq '0022 600' "$OUT $(stat -c %a "$STATE_DIR/private")"
    echo '-- the database that was saved goes with the copy, and not before'
    local number all="$STATE_DIR/copies"
    for number in 1 2 3 4 5 6; do
        install -D /dev/null "$all/upgrade-v$number/emailsquire.sql"
        touch -d "2026-01-0$number" "$all/upgrade-v$number/emailsquire.sql"
        touch "$all/upgrade-v$number/saved-1.sql"
    done
    library "BACKUP_ROOT=$all; DUMP=$all/upgrade-v6; prune_dumps"
    assert_eq 0 "$RC"
    assert_eq '2 3 4 5 6' "$(cd "$all" && printf '%s\n' */saved-1.sql | tr -dc '2-9\n' | paste -s -d ' ')"
    [[ ! -e "$all/upgrade-v1" ]] || fail 'the oldest one is still there'
    echo '-- the old version is started again, and the database that was saved in an earlier run is named'
    library "LOG_FILE=/dev/null DUMP=$all/upgrade-v6 START=(); let_it_run() { :; }; choose_units() { :; }; end_state() { :; }
        set +e; start_old_version"
    says 'stopped before it changed the database' "$all/upgrade-v6/saved-1.sql"
}

after_v0_2_0() {
    local first
    install_old_release
    RELEASE_DIR="$(extract_release v99.0.0 "$FIRST_PROBE")"
    copy_not_complete
    stops 3 run_setup --yes
    first="$(commands_after "$BACK")"
    pasted_twice
    blocks_out_of_date "$first"
    pasted_after_a_row
    refused_while_off
    turned_off_meanwhile
    extract_release v99.1.0 "$FIRST_PROBE" "$SECOND_PROBE" > /dev/null
    half_changed_before_the_restart
    on_host restart
}
after_setup() {
    half_changed_after_the_restart
    copy_out_of_date
    marker_put_back
    unit_is_forgotten
    not_saved
    way_back_killed_late
    fails_after_the_way_back
    name_with_a_quote
    back_with_units_off
    names_and_new_units
    in_parts
    signs_in
    assert_mail_works
    assert_modphp_works
    assert_no_secrets "$PRINTED" "$LOG_FILE"
}

run_parts after_v0_2_0 after_setup
