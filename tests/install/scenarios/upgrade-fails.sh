#!/usr/bin/env bash
# Upgrades of v0.2.0 that fail. Before the database is changed, the old version goes on by itself. After that EmailSquire
# is off, and as v0.2.0 has no emailsquire-setup, the commands that setup prints lead back to it.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/serve-lib.sh
. "$(dirname "$0")/../serve-lib.sh"
# shellcheck source=tests/install/hand-install.sh
. "$(dirname "$0")/../hand-install.sh"
# shellcheck source=tests/install/upgrade-lib.sh
. "$(dirname "$0")/../upgrade-lib.sh"

DUMP_DIR=$BACKUPS/upgrade-v99.0.0
DUMP=$DUMP_DIR/emailsquire.sql

# goes_on_with_old TEXT...: the upgrade fails with these texts, and the old version runs as before.
goes_on_with_old() {
    local before
    before="$(active_units)"
    upgrade
    assert_eq 1 "$RC"
    says "$@" 'stopped before it changed the database' 'v0.2.0 is running again'
    runs_on "$OLD_DIR"
    [[ ! -e "$STATE_FILE" ]] || fail "there is a state: $(< "$STATE_FILE")"
    assert_eq "$before" "$(active_units)"
    assert_eq '' "$(find "$BACKUPS" -name '*.new')"
    ! table_exists upgrade_probe || fail 'a migration has run'
}

before_the_database() {
    local id
    echo '-- the copy of the database fails'
    stub /usr/bin/mariadb-dump 'echo "-- half of it"' 'echo "mariadb-dump: disk full" >&2' 'exit 5'
    goes_on_with_old 'disk full' 'Copying the database'
    unstub
    echo '-- it ends without its last line, and says nothing'
    stub /usr/bin/mariadb-dump 'echo "-- half of it"'
    goes_on_with_old 'not complete'
    unstub

    echo '-- a job does not end'
    install -d "$UNITS/emailsquire-dkim.service.d"
    printf '[Service]\nExecStart=\nExecStart=/bin/sleep 600\n' > "$UNITS/emailsquire-dkim.service.d/test.conf"
    systemctl daemon-reload
    systemctl start --no-block emailsquire-dkim.service
    sed -i 's/^JOBS_LIMIT=.*/JOBS_LIMIT=3/' "$RELEASE_DIR/scripts/setup/upgrade.sh"
    sleep 1
    id="$(systemctl show --property=MainPID --value emailsquire-dkim.service)"
    goes_on_with_old 'emailsquire-dkim.service' 'did not end within 3 seconds'
    assert_eq "$id" "$(systemctl show --property=MainPID --value emailsquire-dkim.service)"
    rm "$UNITS/emailsquire-dkim.service.d/test.conf"
    systemctl daemon-reload
    systemctl stop emailsquire-dkim.service

    echo '-- a unit would start in spite of the marker'
    install -d "$UNITS/emailsquire-queue.service.d"
    printf '[Unit]\nConditionPathExists=\n' > "$UNITS/emailsquire-queue.service.d/zz.conf"
    systemctl daemon-reload
    goes_on_with_old 'emailsquire-queue.service would also start' 'systemctl cat emailsquire-queue.service'
    rm "$UNITS/emailsquire-queue.service.d/zz.conf"
    systemctl daemon-reload
}

# fails_off TEXT...: the upgrade fails after it has begun to change the database.
fails_off() {
    upgrade
    assert_eq 1 "$RC"
    says "$@" 'EmailSquire is off' 'Mail is not affected' "$RELEASE_DIR/scripts/emailsquire-setup --upgrade"
    is_off
}

stopped_by_a_signal() {
    echo '-- somebody stops it in the middle of the migration'
    local pid code=0
    add_row one@example.org
    probe sleep
    setsid "$RELEASE_DIR/scripts/emailsquire-setup" --upgrade < /dev/null &> "$STATE_DIR/stopped-run" &
    pid=$!
    until table_exists upgrade_probe; do
        kill -0 "$pid" || fail "$(< "$STATE_DIR/stopped-run")"
        sleep 0.1
    done
    kill -TERM -- "-$pid"
    wait "$pid" 2> /dev/null || code=$?
    assert_eq 143 "$code"
    OUT="$(< "$STATE_DIR/stopped-run")"
    indent <<< "$OUT"
    says 'EmailSquire is off' 'Or go back to v0.2.0'
    is_off
    flock /run/lock/emailsquire-setup.lock true
}

migration_fails() {
    local hash
    echo '-- the migration fails, three times'
    probe fail
    fails_off 'The probe was told to fail'
    hash="$(sha256sum "$DUMP")"
    assert_mail_works
    fails_off 'The probe was told to fail'
    fails_off 'The probe was told to fail'
    assert_eq "$hash" "$(sha256sum "$DUMP")"
    table_exists upgrade_probe || fail 'the migration has left nothing, so this shows nothing'

    echo '-- back to v0.2.0, with the commands that were printed'
    follow 'Or go back to v0.2.0'
    assert_eq 0 "$RC"
    back_on_old one@example.org
}
back_on_old() {
    runs_on "$OLD_DIR"
    [[ ! -e "$STATE_FILE" ]] || fail 'there is still a state'
    ! table_exists upgrade_probe || fail 'the table of the new version is there'
    has_row "$1"
    assert_eq utf8mb4_unicode_ci "$(mariadb -NBe "SELECT DEFAULT_COLLATION_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = 'emailsquire'")"
    assert_eq "${#OUR_UNITS[@]}" "$(active_units)"
    cmp "$OLD_DIR/deploy/systemd/emailsquire-queue.service" "$UNITS/emailsquire-queue.service"
    signs_in
    assert_mail_works
}

# An upgrade to the same version must not take the copy of the one before: the old version has written since.
later_upgrade() {
    echo '-- v0.2.0 has gone on, and the same upgrade begins again'
    add_row two@example.org
    local old
    old="$(sha256sum < "$DUMP")"
    fails_off 'The probe was told to fail' "$DUMP_DIR-"
    assert_eq "$old" "$(sha256sum < "$DUMP_DIR"-*/emailsquire.sql)"
    probe ''

    echo '-- killed when it has replaced files in /etc'
    killed_when_it_says 'Reloading fail2ban' --upgrade
    # What it had started there goes on for a moment, and no other run may begin meanwhile.
    flock /run/lock/emailsquire-setup.lock true
    is_off
    ! cmp -s "$OLD_DIR/deploy/systemd/emailsquire-queue.service" "$UNITS/emailsquire-queue.service" || fail 'no file was replaced, so this shows nothing'
    stops 3 run_setup --yes
    says "cd $OLD_DIR/deploy/systemd && cp"
    follow 'Or go back to v0.2.0'
    assert_eq 0 "$RC"
    back_on_old two@example.org

    echo '-- and at last it works'
    upgrade
    upgraded_to "$RELEASE_DIR"
    has_row one@example.org
    has_row two@example.org
    app_can_read upgrade_probe
    signs_in
    assert_mail_works
    assert_modphp_works
    assert_no_secrets "$PRINTED" "$LOG_FILE"
}

fails() {
    install_old_release
    RELEASE_DIR="$(extract_release v99.0.0 "$FIRST_PROBE")"
    before_the_database
    stopped_by_a_signal
    migration_fails
    later_upgrade
}

run_parts fails
