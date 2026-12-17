#!/usr/bin/env bash
# Upgrades of a server that emailsquire-setup has installed: back with the --upgrade of the old release, on with another
# new one, when the copy of the database may be put back and when not, and `current` that leads nowhere.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/serve-lib.sh
. "$(dirname "$0")/../serve-lib.sh"
# shellcheck source=tests/install/hand-install.sh
. "$(dirname "$0")/../hand-install.sh"
# shellcheck source=tests/install/upgrade-lib.sh
. "$(dirname "$0")/../upgrade-lib.sh"

RELEASES=/opt/emailsquire/releases
WORKER=emailsquire-queue.service
THIRD_PROBE=2099_01_03_000000_third_probe
FOURTH_PROBE=2099_01_04_000000_fourth_probe
DKIM_TIMER=emailsquire-dkim.timer

release() { RELEASE_DIR="$(extract_release "$@")"; }
# What a way back has to leave as it was. The names of releases and their caches, and the backups, may be more.
the_rest() { snapshot | grep -vE '^/(opt/emailsquire/releases/v99\.[1-9]|var/lib/emailsquire/cache|var/backups/emailsquire|var/log/emailsquire-setup.log)'; }

refuses() {
    local before
    before="$(snapshot)"
    upgrade
    assert_eq 3 "$RC"
    says "$@"
    assert_same_snapshot "$before" "$(snapshot)"
}

installed_by_setup() {
    delete_john
    release v99.0.0
    # shellcheck disable=SC2119 # no more options than its own
    setup
    assert_eq 0 "$RC"
    assert_console_works

    echo '-- the own certificate expires soon, which an upgrade does not change'
    local cert="$CERT_DIR/$ADMIN_HOST.crt" before
    cp -p "$cert" "$STATE_DIR/console.crt"
    openssl req -x509 -new -key "$CERT_DIR/$ADMIN_HOST.key" -subj "/CN=$ADMIN_HOST" -addext "subjectAltName=DNS:$ADMIN_HOST" \
        -not_after "$(in_days '+20 hours')" -out "$cert" 2> /dev/null
    release v99.1.0 "$FIRST_PROBE"
    before="$(snapshot)"
    run_setup --upgrade --dry-run
    assert_eq 0 "$RC"
    says 'will expire within a day' '/opt/emailsquire/current/scripts/emailsquire-setup --cert=FILE --key=FILE'
    assert_same_snapshot "$before" "$(snapshot)"
    cp -p "$STATE_DIR/console.crt" "$cert"
}

old_release_goes_back() {
    echo '-- back with the old release'
    local before
    add_row one@example.org
    before="$(the_rest)"
    release v99.1.0 "$FIRST_PROBE"
    probe fail
    upgrade
    assert_eq 1 "$RC"
    is_off
    follow 'Or go back to v99.0.0'
    assert_eq 0 "$RC"
    says 'EmailSquire runs the release v99.0.0 again'
    runs_on "$RELEASES/v99.0.0"
    ! table_exists upgrade_probe || fail 'the table of the new version is there'
    has_row one@example.org
    assert_same_snapshot "$before" "$(the_rest)"
    RELEASE_DIR=$RELEASES/v99.0.0
    run_setup --yes
    assert_eq 0 "$RC"
}

another_release_takes_over() {
    echo '-- while an upgrade has not finished'
    add_row two@example.org
    RELEASE_DIR=$RELEASES/v99.1.0
    upgrade
    assert_eq 1 "$RC"
    is_off

    echo '-- an older third release'
    release v98.0.0
    refuses 'older than v99.0.0' "$RELEASES/v99.1.0/scripts/emailsquire-setup --upgrade" "$RELEASES/v99.0.0/scripts/emailsquire-setup --upgrade"

    echo '-- somebody has removed the marker'
    RELEASE_DIR=$RELEASES/v99.1.0
    rm "$MAINTENANCE"
    refuses 'is missing' 'lacks what was written since'
    follow 'put it back and run the upgrade again'
    assert_eq 0 "$RC"
    is_off

    echo '-- the copy of the database is cut off'
    cp -p "$BACKUPS/upgrade-v99.1.0/emailsquire.sql" "$STATE_DIR/dump"
    sed -i '$d' "$BACKUPS/upgrade-v99.1.0/emailsquire.sql"
    refuses 'missing or not complete'
    cp -p "$STATE_DIR/dump" "$BACKUPS/upgrade-v99.1.0/emailsquire.sql"

    echo '-- a third release, with the mistake repaired'
    release v99.2.0 "$SECOND_PROBE"
    probe ''
    upgrade
    upgraded_to "$RELEASE_DIR"
    assert_not_contains "$OUT" 'leaves alone'
    table_exists second_probe || fail 'the migration did not run'
    ! table_exists upgrade_probe || fail 'there is something of v99.1.0'
    has_row one@example.org
    has_row two@example.org
}

# Once the new version may have written something, the copy is of no use any more. A newer release begins an upgrade of
# its own from there, and its way back leads to the release that was opened, never further back.
no_way_back() {
    echo '-- a service does not start at the end'
    release v99.3.0 "$SECOND_PROBE" "$FIRST_PROBE"
    sed -i 's|^ExecStart=.*|ExecStart=/bin/false|' "$RELEASE_DIR/deploy/systemd/$WORKER"
    upgrade
    assert_eq 1 "$RC"
    says "did not start, or did not go on running: $WORKER" 'is complete. Not all of EmailSquire runs. These are off: ' 'There is no way back to v99.2.0' \
        'A newer release can take over'
    [[ ! -e "$MAINTENANCE" ]] || fail 'the marker is still there'
    assert_console_works
    add_row three@example.org
    # Its first run makes a lock file, and the timer could start it in the middle of a comparison.
    systemctl start emailsquire-dkim.service

    RELEASE_DIR=$RELEASES/v99.2.0
    refuses 'There is no way back to v99.2.0' "$RELEASES/v99.3.0/scripts/emailsquire-setup --upgrade"
    echo '-- the same version in another directory'
    cp -al "$RELEASES/v99.3.0" "$RELEASES/v99.3.0-again"
    RELEASE_DIR=$RELEASES/v99.3.0-again
    refuses "$RELEASES/v99.3.0/scripts/emailsquire-setup --upgrade"
    rm -r "${RELEASES:?}/v99.3.0-again"

    echo '-- a newer release repairs it, and fails in its own migration'
    release v99.4.0 "$SECOND_PROBE" "$FIRST_PROBE" "$FOURTH_PROBE"
    systemctl disable -q --now "$DKIM_TIMER"
    probe fail
    upgrade
    assert_eq 1 "$RC"
    is_off
    says 'from v99.3.0 to v99.4.0' "Or go back to v99.3.0, with the database as it was before the upgrade:" \
        "$RELEASES/v99.3.0/scripts/emailsquire-setup --upgrade"
    assert_not_contains "$OUT" 'v99.2.0'
    [[ -e "$BACKUPS/upgrade-v99.4.0/emailsquire.sql" ]] || fail 'there is no new copy'
    follow 'Or go back to v99.3.0'
    assert_eq 1 "$RC"
    says "did not start, or did not go on running: $WORKER" 'v99.3.0 is in use again' "$RELEASES/v99.4.0/scripts/emailsquire-setup --upgrade"
    assert_eq "$RELEASES/v99.3.0" "$(realpath "$CURRENT")"
    ! table_exists fourth_probe || fail 'the table of v99.4.0 is there'
    has_row three@example.org

    echo '-- and then it works'
    probe ''
    follow 'Or try the upgrade again'
    upgraded_to "$RELEASES/v99.4.0"
    RELEASE_DIR=$RELEASES/v99.4.0
    table_exists fourth_probe || fail 'the migration did not run'
    has_row three@example.org
    assert_eq 'enabled active' "$(states_of "$WORKER")"
    assert_eq 'disabled inactive' "$(states_of "$DKIM_TIMER")"
    systemctl enable -q --now "$DKIM_TIMER"
    changes_nothing run_setup --yes
}

# The normal run refuses to change the tables and says what to run.
same_release() {
    echo '-- the installed release has a migration that the tables do not, and current leads nowhere'
    local target command
    for target in '' "$RELEASES/gone" "$RELEASE_DIR"; do
        echo "-- current: ${target:-missing}"
        rm "$CURRENT"
        if [[ -n "$target" ]]; then ln -s "$target" "$CURRENT"; fi
        cp "$TEST_DIR/install/fixtures/$FIRST_PROBE.php" "$RELEASE_DIR/database/migrations/$THIRD_PROBE.php"
        stops 3 run_setup --yes
        command="$(grep -oE '/opt/[^ ]+/scripts/emailsquire-setup --upgrade' <<< "$OUT" | head -n 1)"
        [[ -n "$command" ]] || fail 'the refusal does not say what to run'
        probe fail
        RC=0
        OUT="$(bash -c "$command" < /dev/null 2>&1)" || RC=$?
        indent <<< "$OUT"
        assert_eq 1 "$RC"
        says 'There is no older release to go back to' 'The database as it was before is in'
        if [[ "$target" == "$RELEASE_DIR" ]]; then is_off 503; else is_off 403; fi
        probe ''
        upgrade
        upgraded_to "$RELEASE_DIR"
        table_exists third_probe || fail 'the migration did not run'
        has_row three@example.org
        mariadb emailsquire -e "DROP TABLE third_probe; DELETE FROM migrations WHERE migration = '$THIRD_PROBE'"
    done
}

# Only the newest copies stay.
old_copies() {
    echo '-- old copies of the database'
    local number
    for number in 1 2 3 4 5 6; do
        install -d -m 0700 "$BACKUPS/upgrade-v1.$number"
        echo '-- Dump completed' > "$BACKUPS/upgrade-v1.$number/emailsquire.sql"
        touch -d "$number years ago" "$BACKUPS/upgrade-v1.$number/emailsquire.sql"
    done
    echo mine > "$BACKUPS/upgrade-v1.6/note"
    release v99.5.0 "$SECOND_PROBE" "$FIRST_PROBE" "$FOURTH_PROBE"
    echo '# newer' >> "$RELEASE_DIR/deploy/apache/emailsquire.conf.in"
    upgrade
    upgraded_to "$RELEASE_DIR"
    says "This release would change $SITE_CONF, which an upgrade leaves alone" "$RELEASE_DIR/scripts/emailsquire-setup"
    run_setup --yes
    assert_eq 0 "$RC"
    assert_contains "$(< "$SITE_CONF")" '# newer'
    assert_eq 5 "$(find "$BACKUPS" -name emailsquire.sql | wc -l)"
    [[ -e "$BACKUPS/upgrade-v99.5.0/emailsquire.sql" ]] || fail 'the newest copy is gone'
    [[ ! -e "$BACKUPS/upgrade-v1.5" && -e "$BACKUPS/upgrade-v1.6/note" ]] || fail 'not what was to be removed'
}

back_and_on() {
    installed_by_setup
    old_release_goes_back
    another_release_takes_over
    no_way_back
    same_release
    old_copies
    assert_mail_works
    assert_modphp_works
    assert_no_secrets "$PRINTED" "$LOG_FILE"
}

run_parts back_and_on
