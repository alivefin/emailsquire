#!/usr/bin/env bash
# emailsquire-setup on a server where EmailSquire was installed by hand and whose owner has turned something off or
# arranged it in another way. Setup must not undo that, above all not where it could cost mail, and must not touch what
# it cannot take over.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/serve-lib.sh
. "$(dirname "$0")/../serve-lib.sh"
# shellcheck source=tests/install/hand-install.sh
. "$(dirname "$0")/../hand-install.sh"

RELEASE_DIR=/opt/emailsquire/releases/by-hand
CURRENT=/opt/emailsquire/current
TRASH_DIR=/var/vmail/.emailsquire-trash
PURGE=emailsquire-maildir-purge.timer
UNITS=/etc/systemd/system
# Deleted for good as soon as the timer for it starts: it is older than 30 days.
ARCHIVE=$TRASH_DIR/example.org/anna-20260101000000

state_of() { systemctl is-enabled "$1" || true; }
states_of() { printf '%s %s' "$(state_of "$1")" "$(systemctl is-active "$1" || true)"; }
run() { run_setup --yes "$@"; }
finishes() {
    run
    assert_eq 0 "$RC"
    says "$DONE"
    assert_console_works
    archive_is_there
}
# refused TEXT...: also in a dry run, with no change.
refused() {
    local before option
    before="$(snapshot)"
    for option in '' --dry-run; do
        run ${option:+"$option"}
        assert_eq 3 "$RC"
        says "$@" 'Nothing was changed.'
    done
    assert_same_snapshot "$before" "$(snapshot)"
}
# The helper that deletes needs a moment.
archive_is_there() {
    sleep 2
    [[ -e "$ARCHIVE/cur/mail" ]] || fail "the archived mail is gone:"$'\n'"$(journalctl -q -o cat -u emailsquire-maildir-purge)"
}
# As if the timer had last run three days ago, so that it catches up as soon as it starts.
purge_is_due() {
    install -d /var/lib/systemd/timers
    touch -d '3 days ago' "/var/lib/systemd/timers/stamp-$PURGE"
}

installed_by_hand() {
    delete_john
    hand_install
    # shellcheck disable=SC2016 # the inner shell expands it
    (cd / && runuser -u vmail -- bash -euc 'umask 077; mkdir -p "$1/cur"; echo precious > "$1/cur/mail"' - "$ARCHIVE")
}

# ---------------------------------------------------------------------------------------------------

units_that_are_off() {
    echo '-- units that the owner has turned off'
    local unit plan worker modes directories text
    systemctl disable --now "$PURGE" emailsquire-dkim.timer
    # These two run, but would not start with the server.
    systemctl disable emailsquire-queue.service emailsquire-fpm.service
    # And this one is gone.
    systemctl disable --now emailsquire-maildir.timer
    rm "${UNITS:?}/emailsquire-maildir.timer"
    systemctl daemon-reload
    purge_is_due
    worker="$(systemctl show --property=MainPID --value emailsquire-queue)"

    # What the owner has closed to others stays closed.
    install -d -m 0700 "$UNITS/emailsquire-schedule.service.d"
    printf '[Service]\nEnvironment=TOKEN=hush\n' > "$UNITS/emailsquire-schedule.service.d/owner.conf"
    chmod 0750 "$TRASH_DIR"
    chmod 0711 /var/lib/emailsquire /opt/emailsquire/releases
    directories=("$UNITS/emailsquire-schedule.service.d" /var/lib/emailsquire /var/lib/emailsquire/{storage,cache} "$TRASH_DIR"
        /opt/emailsquire /opt/emailsquire/releases /etc/emailsquire /etc/rspamd/emailsquire)
    modes="$(stat -c '%n %a %U:%G' "${directories[@]}")"

    finishes
    assert_eq "$modes" "$(stat -c '%n %a %U:%G' "${directories[@]}")"
    assert_eq 'disabled inactive' "$(states_of "$PURGE")"
    assert_eq 'disabled inactive' "$(states_of emailsquire-dkim.timer)"
    assert_eq 'disabled active' "$(states_of emailsquire-queue.service)"
    for unit in emailsquire-fpm.service emailsquire-maildir.timer emailsquire-schedule.timer; do
        assert_eq "$unit enabled active" "$unit $(states_of "$unit")"
    done
    # It runs what is installed now.
    [[ "$(systemctl show --property=MainPID --value emailsquire-queue)" != "$worker" ]] || fail 'the worker was not restarted'

    plan="${OUT%%Creating the user*}"
    for text in "$plan" "${OUT##*"$DONE"}"; do
        for unit in "$PURGE" emailsquire-dkim.timer emailsquire-queue.service; do
            assert_contains "$text" "systemctl enable --now $unit"
        done
        assert_contains "$text" 'older than 30 days'
        assert_contains "$text" 'DKIM'
        assert_contains "$text" 'invitations'
        assert_not_contains "$text" 'enable --now emailsquire-schedule.timer'
    done
    assert_contains "$plan" 'emailsquire-fpm.service is disabled'
    changes_nothing finishes

    echo '-- the purge timer is not there at all'
    rm "${UNITS:?}/${PURGE:?}"
    systemctl daemon-reload
    purge_is_due
    finishes
    assert_eq 'disabled inactive' "$(states_of "$PURGE")"
    says "systemctl enable --now $PURGE" 'older than 30 days'

    echo '-- it is on, and was stopped for now'
    systemctl enable "$PURGE"
    finishes
    assert_eq 'enabled inactive' "$(states_of "$PURGE")"
    says "systemctl start $PURGE"
    systemctl disable "$PURGE"
}

# Stopped between installing the units and enabling them, setup must not take them for units that the owner turned off.
killed_before_they_are_on() {
    echo '-- killed before the missing units are on'
    local pid code=0 unit
    systemctl disable --now emailsquire-schedule.timer emailsquire-maildir.timer
    rm "${UNITS:?}/emailsquire-schedule.timer" "${UNITS:?}/emailsquire-maildir.timer"
    systemctl daemon-reload
    setsid "$RELEASE_DIR/scripts/emailsquire-setup" --yes < /dev/null &> "$STATE_DIR/killed-run" &
    pid=$!
    until grep -q 'Checking the installation with doctor' "$STATE_DIR/killed-run"; do
        kill -0 "$pid" || fail "$(< "$STATE_DIR/killed-run")"
        sleep 0.02
    done
    kill -9 -- "-$pid"
    wait "$pid" 2> /dev/null || code=$?
    assert_eq 137 "$code"
    assert_eq 'disabled inactive' "$(states_of emailsquire-schedule.timer)"
    finishes
    for unit in emailsquire-schedule.timer emailsquire-maildir.timer; do
        assert_eq "$unit enabled active" "$unit $(states_of "$unit")"
    done
    assert_eq 'disabled inactive' "$(states_of "$PURGE")"
    assert_eq 'disabled inactive' "$(states_of emailsquire-dkim.timer)"

    echo '-- from now on the owner decides about these as well'
    systemctl disable --now emailsquire-schedule.timer
    changes_nothing finishes
    says 'systemctl enable --now emailsquire-schedule.timer'
    systemctl enable --now emailsquire-schedule.timer
}

# ---------------------------------------------------------------------------------------------------

# Tables with people's data are changed only by an upgrade, which makes a copy of them first.
migrations() {
    echo '-- the release has a migration that the tables do not'
    local last text
    last="$(mariadb -NBe 'SELECT migration FROM emailsquire.migrations ORDER BY id DESC LIMIT 1')"
    mariadb -e "INSERT INTO emailsquire.migrations (migration, batch) VALUES ('2099_01_01_000000_of_a_module', 9)"
    mariadb -e "DELETE FROM emailsquire.migrations WHERE migration = '$last'"
    text="$RELEASE_DIR/scripts/emailsquire-setup --upgrade"
    refused "$text" "$last"
    assert_not_contains "$OUT" of_a_module
    rm "${CURRENT:?}"
    refused "$text" "$last"
    # The same for a takeover that was stopped.
    cp -p "$STATE_FILE" "$STATE_DIR/state"
    printf 'schema_created=0\nstate=setup-started\n' > "$STATE_FILE"
    refused "$text" "$last"
    cp -p "$STATE_DIR/state" "$STATE_FILE"
    ln -s "$RELEASE_DIR" "$CURRENT"
    mariadb -e "INSERT INTO emailsquire.migrations (migration, batch) VALUES ('$last', 1)"
    # What the module has noted is no reason to stop.
    finishes
    mariadb -e "DELETE FROM emailsquire.migrations WHERE migration LIKE '%of_a_module'"

    echo '-- a module has changes for the tables'
    # shellcheck disable=SC2016 # the inner shell expands it
    library 'open_log; TAKES_OVER=yes; step_caches; look_for_migrations() { MIGRATIONS_PENDING=yes; }
        artisan_root() { echo "MIGRATED"; }; step_database'
    assert_eq 1 "$RC"
    assert_not_contains "$OUT" 'Creating the tables'
    assert_not_contains "$(< /var/log/emailsquire-setup.log)" MIGRATED
    says 'A module has changes' 'run setup again'
    bash -euc "$(sed -nE 's/^[ |]*((mariadb-dump|\/opt\/emailsquire\/current\/scripts\/root-artisan) .*)/\1/p' <<< "$OUT")"
    grep -q 'CREATE TABLE' /root/emailsquire.sql || fail 'the copy has no tables'
    rm /root/emailsquire.sql
    finishes
}

other_places() {
    echo '-- current is a directory'
    rm "${CURRENT:?}"
    mv -T "$RELEASE_DIR" "$CURRENT"
    cp -a "$CURRENT" "$RELEASE_DIR"
    refused "$CURRENT" 'is not a link' --upgrade
    rm -r "${RELEASE_DIR:?}"
    bash -euc "$(grep -o 'mv -T /opt/emailsquire/current .*' <<< "$OUT" | sed "s#releases/installed#releases/by-hand#g")"
    finishes

    echo '-- the new release is somewhere else'
    (
        RELEASE_DIR=/root/x
        cp -a /opt/emailsquire/releases/by-hand "$RELEASE_DIR"
        refused /opt/emailsquire/releases/by-hand 'a new directory in /opt/emailsquire/releases/' 'emailsquire-setup --upgrade'
        assert_not_contains "$OUT" '/root/x/scripts'
    )
    rm -r /root/x
}

# The owner's PHP-FPM for the console has another name. Ours could not start beside it and would take its socket away.
another_php_fpm() {
    echo '-- the unit of PHP-FPM has another name'
    local commands
    systemctl disable --now emailsquire-fpm.service
    mv "$UNITS/emailsquire-fpm.service" "$UNITS/console-fpm.service"
    if [[ -e "$UNITS/emailsquire-fpm.service.d" ]]; then rm -r /etc/systemd/system/emailsquire-fpm.service.d; fi
    install -d "$UNITS/console-fpm.service.d"
    printf '[Service]\nNice=3\n' > "$UNITS/console-fpm.service.d/owner.conf"
    sed -i 's/^Description=.*/Description=FPM of the owner/' "$UNITS/console-fpm.service"
    systemctl daemon-reload
    systemctl enable --now console-fpm.service
    within_seconds 10 answers
    refused console-fpm.service /run/php/emailsquire/fpm.sock
    assert_console_works

    echo '-- with the commands that it gives'
    commands="$(sed -nE 's/^ *((cp|systemctl) .*)/\1/p' <<< "$OUT")"
    indent <<< "$commands"
    bash -euc "$commands"
    within_seconds 10 answers
    finishes
    assert_eq 'disabled inactive' "$(states_of console-fpm.service)"
    assert_eq 'enabled active' "$(states_of emailsquire-fpm.service)"
    assert_eq 3 "$(systemctl show --property=Nice --value emailsquire-fpm)"
    grep -q 'FPM of the owner' "$UNITS/emailsquire-fpm.service" || fail 'the unit is not the one of the owner'
}
answers() { [[ "$(console /api/v1/me -o /dev/null -w '%{http_code}')" == 401 ]]; }

# If our services do not start, the message says what visitors really get.
says_what_visitors_get() {
    echo '-- PHP-FPM does not start'
    install -d "$UNITS/emailsquire-fpm.service.d"
    printf '[Service]\nExecStartPre=/bin/false\n' > "$UNITS/emailsquire-fpm.service.d/broken.conf"
    systemctl daemon-reload
    sed -i 's/^running=.*/running=x/' "$STATE_FILE"
    stops 1 run
    says 'emailsquire-fpm.service' 'the console does not answer'
    assert_not_contains "$OUT" 'goes on serving'
    rm /etc/systemd/system/emailsquire-fpm.service.d/broken.conf
    systemctl daemon-reload
    systemctl reset-failed emailsquire-fpm.service
    finishes
}

# The helper can do nothing until the next run, so the message has to say it.
grant_fails() {
    echo '-- the new privilege is refused after the old one was taken back'
    mariadb -e "GRANT UPDATE ON emailsquire.helper_tasks TO 'vmail'@'localhost'"
    # shellcheck disable=SC2016 # the inner shell expands it
    library 'open_log; REVOKE_UPDATE_FROM=("'"'vmail'@'localhost'"'"); db() { "${DB_CLIENT[@]}" -e "${2%%;*}"; return 1; }; take_back_update'
    assert_eq 1 "$RC"
    says "'vmail'@'localhost'" 'cannot work until' 'run setup again'
    finishes
    assert_contains "$(mariadb -NBe "SHOW GRANTS FOR 'vmail'@'localhost'")" 'UPDATE ('
}

# The site names the release itself and not the link that leads to it.
site_with_the_real_path() {
    echo '-- the DocumentRoot is the real path'
    a2dissite -q emailsquire
    mv "$SITE_CONF" /etc/apache2/sites-available/console.conf
    sed -i '/sites-available\/emailsquire.conf$/d' /var/lib/emailsquire/generated
    sed -i -E "s#^( *DocumentRoot) .*#\1 $RELEASE_DIR/public#; s#<Directory $CURRENT/public>#<Directory $RELEASE_DIR/public>#" \
        /etc/apache2/sites-available/console.conf
    a2ensite -q console
    systemctl reload apache2
    finishes
    says /etc/apache2/sites-enabled/console.conf
    [[ ! -e "$SITE_LINK" ]] || fail 'setup has added a second site'
}

# Proves that the archive was in danger all the time.
the_timer_deletes() {
    echo '-- the owner turns the timer on'
    purge_is_due
    systemctl enable --now "$PURGE"
    within_seconds 20 test ! -e "$ARCHIVE"
}

owner() {
    installed_by_hand
    units_that_are_off
    killed_before_they_are_on
    migrations
    other_places
    another_php_fpm
    says_what_visitors_get
    grant_fails
    site_with_the_real_path
    assert_mail_works
    the_timer_deletes
}
run_parts owner
