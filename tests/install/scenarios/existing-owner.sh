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
UNITS=/etc/systemd/system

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
# commands PATTERN: the commands in OUT that begin with PATTERN, without what surrounds them.
commands() { sed -nE "s/^[ |]*(($1) .*)/\\1/p" <<< "$OUT"; }
# turns_on UNIT: prints what setup says about turning it on.
turns_on() { grep -F -- "$1" <<< "${OUT##*"$DONE"}" | sed -n 's/.*To turn it on: //p' | head -n 1; }
break_unit() {
    install -d "$UNITS/$1.d"
    printf '[Service]\nExecStartPre=/bin/false\n' > "$UNITS/$1.d/broken.conf"
    systemctl daemon-reload
}
repair_unit() {
    rm "${UNITS:?}/$1.d/broken.conf"
    systemctl daemon-reload
    systemctl reset-failed "$1" || true
}

installed_by_hand() {
    delete_john
    hand_install
    make_archive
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
    local unit
    systemctl disable --now emailsquire-schedule.timer emailsquire-maildir.timer
    rm "${UNITS:?}/emailsquire-schedule.timer" "${UNITS:?}/emailsquire-maildir.timer"
    systemctl daemon-reload
    killed_when_it_says 'Checking the installation with doctor' --yes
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

# Whoever removes only the file leaves the link that turns the timer on. With the file back it would start with the server.
links_are_left() {
    echo '-- the file of the purge timer is gone, but not the links to it'
    systemctl enable "$PURGE"
    install -d "$UNITS/multi-user.target.requires"
    ln -s "$UNITS/$PURGE" "$UNITS/multi-user.target.requires/$PURGE"
    rm "${UNITS:?}/${PURGE:?}"
    systemctl daemon-reload
    assert_eq 'not-found inactive' "$(states_of "$PURGE")"
    purge_is_due
    run --dry-run
    says "$UNITS/timers.target.wants/$PURGE" "$UNITS/multi-user.target.requires/$PURGE"
    killed_when_it_says "Installing EmailSquire's units" --yes
    finishes
    assert_eq 'disabled inactive' "$(states_of "$PURGE")"
    [[ -z "$(find "$UNITS" -mindepth 2 -name "$PURGE")" ]] || fail 'a link is left'

    echo '-- a file that was removed while the timer ran'
    purge_runs
    rm "${UNITS:?}/${PURGE:?}"
    finishes
    purge_stays_off

    echo '-- the same, and systemd has noticed it'
    purge_runs
    rm "${UNITS:?}/${PURGE:?}"
    systemctl daemon-reload
    assert_eq 'not-found failed' "$(states_of "$PURGE")"
    finishes
    purge_stays_off
    finishes
    purge_stays_off
}

# The timer is on and has nothing to do before tomorrow.
purge_runs() {
    purge_is_not_due
    systemctl enable --now "$PURGE"
    assert_eq 'enabled active' "$(states_of "$PURGE")"
}
# Both files are there, and the timer does not start with the server either.
purge_stays_off() {
    assert_eq 'disabled inactive' "$(states_of "$PURGE")"
    [[ -f "$UNITS/$PURGE" && -f "$UNITS/$PURGE_SERVICE" ]] || fail 'a file is missing'
    starts_again
}
# Starts whatever timers.target wants, as a restart of the server does.
starts_again() {
    purge_is_due
    systemctl restart timers.target
    archive_is_there
}
# said_about_purge TEXT...: in the plan and in the last message.
said_about_purge() {
    local text
    for text in "$@" "systemctl enable --now $PURGE"; do
        assert_contains "${OUT%%Creating the user*}" "$text"
        assert_contains "${OUT##*"$DONE"}" "$text"
    done
}

# Without its service the timer deletes nothing. With the service back it would, so it counts as a missing timer.
purge_service_is_missing() {
    local unit text="$PURGE_SERVICE was missing"
    echo '-- the service of the purge timer is gone, and the timer runs'
    purge_runs
    rm "${UNITS:?}/${PURGE_SERVICE:?}"
    finishes
    said_about_purge "$text"
    purge_stays_off

    echo '-- the same, systemd has noticed it, and the timer is stopped'
    purge_runs
    rm "${UNITS:?}/${PURGE_SERVICE:?}"
    systemctl daemon-reload
    systemctl stop "$PURGE"
    finishes
    said_about_purge "$text"
    purge_stays_off

    echo '-- setup is killed before and after it has put the service back'
    purge_runs
    rm "${UNITS:?}/${PURGE_SERVICE:?}"
    systemctl daemon-reload
    killed_when_it_says "Installing EmailSquire's units" --yes
    starts_again
    killed_when_it_says 'Checking the installation with doctor' --yes
    starts_again
    finishes
    said_about_purge "$text"
    purge_stays_off

    echo '-- both files are gone, and both units have failed'
    purge_runs
    break_unit "$PURGE_SERVICE"
    if systemctl start "$PURGE_SERVICE"; then fail 'the service has not failed'; fi
    rm "${UNITS:?}/${PURGE:?}" "${UNITS:?}/${PURGE_SERVICE:?}" "${UNITS:?}/$PURGE_SERVICE.d/broken.conf"
    systemctl daemon-reload
    assert_eq 'failed failed' "$(for unit in "$PURGE" "$PURGE_SERVICE"; do systemctl show --property=ActiveState --value "$unit"; done | paste -s -d ' ')"
    finishes
    said_about_purge "$PURGE and $PURGE_SERVICE were missing"
    assert_eq inactive "$(systemctl is-active "$PURGE_SERVICE" || true)"
    purge_stays_off

    echo '-- one of them is masked until the next restart, which a file in /etc would undo'
    for unit in "$PURGE_SERVICE" "$PURGE"; do
        purge_runs
        rm "${UNITS:?}/$unit"
        systemctl mask --runtime "$unit"
        finishes
        said_about_purge "$unit was missing"
        purge_stays_off
        systemctl unmask --runtime "$unit"
        starts_again
    done
}

# Setup leaves a mask and a link as they are. What it prints has to lead to a timer that is on.
purge_is_blocked() {
    local unit how undo
    for unit in "$PURGE_SERVICE" "$PURGE"; do
        for how in masked 'a link to a file that is not there'; do
            echo "-- $unit is $how"
            purge_runs
            rm "${UNITS:?}/$unit"
            if [[ "$how" == masked ]]; then
                systemctl mask "$unit"
                undo="systemctl unmask $unit"
            else
                ln -s "/srv/gone/$unit" "$UNITS/$unit"
                undo="rm $UNITS/$unit"
            fi
            systemctl daemon-reload
            finishes
            said_about_purge "$unit is $how" "$undo, then run setup again" 'older than 30 days'
            [[ -L "$UNITS/$unit" ]] || fail 'the link was replaced'
            starts_again
            changes_nothing finishes
            bash -euc "$undo"
            finishes
            said_about_purge "$unit was missing"
            purge_stays_off
        done
    done
    purge_is_not_due
    bash -euc "$(turns_on "$PURGE")"
    assert_eq 'enabled active' "$(states_of "$PURGE")"
    finishes
    assert_not_contains "$OUT" "To turn it on: systemctl enable --now $PURGE"

    echo '-- the service is masked, and the timer is disabled'
    systemctl disable --now "$PURGE"
    rm "${UNITS:?}/${PURGE_SERVICE:?}"
    systemctl mask "$PURGE_SERVICE"
    finishes
    said_about_purge "systemctl unmask $PURGE_SERVICE, then run setup again"
    systemctl unmask "$PURGE_SERVICE"
    finishes
    purge_stays_off
}

# Something else than the usual link starts the purge. Setup must not call it off then.
purge_is_pulled_in() {
    echo '-- a drop-in of timers.target wants the timer'
    local twice drop_in="$UNITS/timers.target.d/owner.conf"
    rm "${UNITS:?}/${PURGE:?}"
    install -d "${drop_in%/*}"
    printf '[Unit]\nWants=%s\n' "$PURGE" > "$drop_in"
    systemctl daemon-reload
    for twice in 1 2; do
        echo "-- run $twice"
        stops 1 run
        says timers.target "$drop_in"
        assert_not_contains "${OUT##*Take that out}" emailsquire-maintenance.conf
        [[ ! -e "$UNITS/$PURGE" ]] || fail 'the timer is there'
        starts_again
    done
    rm -r "${drop_in%/*}"
    systemctl daemon-reload
    finishes
    purge_stays_off

    echo '-- another timer starts the service'
    printf '[Timer]\nOnCalendar=yearly\nUnit=%s\n[Install]\nWantedBy=timers.target\n' "$PURGE_SERVICE" > "$UNITS/owner.timer"
    systemctl daemon-reload
    systemctl enable --now owner.timer
    rm "${UNITS:?}/${PURGE_SERVICE:?}"
    systemctl daemon-reload
    stops 1 run
    says "$UNITS/owner.timer"
    [[ ! -e "$UNITS/$PURGE_SERVICE" ]] || fail 'the service is there'
    systemctl disable --now owner.timer
    rm "${UNITS:?}/owner.timer"
    systemctl daemon-reload
    finishes
    purge_stays_off

    echo '-- the owner has deleted only the timer, and starts the service with one of their own'
    printf '[Timer]\nOnCalendar=yearly\nUnit=%s\n[Install]\nWantedBy=timers.target\n' "$PURGE_SERVICE" > "$UNITS/owner.timer"
    rm "${UNITS:?}/${PURGE:?}"
    systemctl daemon-reload
    systemctl enable --now owner.timer
    finishes
    purge_stays_off
    assert_eq 'enabled active' "$(states_of owner.timer)"
    systemctl disable --now owner.timer
    rm "${UNITS:?}/owner.timer"
    systemctl daemon-reload

    echo '-- the owner puts the timer back after a run that had to stop'
    rm "${UNITS:?}/${PURGE:?}"
    install -d "${drop_in%/*}"
    printf '[Unit]\nWants=%s\n' "$PURGE" > "$drop_in"
    systemctl daemon-reload
    stops 1 run
    printf '[Timer]\nOnCalendar=yearly\n# mine\n[Install]\nWantedBy=timers.target\n' > "$UNITS/$PURGE"
    systemctl daemon-reload
    stops 1 run
    says timers.target "$drop_in"
    grep -qx '# mine' "$UNITS/$PURGE" || fail "the owner's timer is gone"
    assert_not_contains "${OUT##*error: }" 'removed again'
    rm -r "${drop_in%/*}" "${UNITS:?}/${PURGE:?}"
    systemctl daemon-reload
    finishes
    purge_stays_off
}

# The last state before the server really restarts.
restart_without_service() {
    echo '-- the service of the purge timer is gone, and the server restarts after the run'
    purge_runs
    rm "${UNITS:?}/${PURGE_SERVICE:?}"
    systemctl daemon-reload
    finishes
    purge_is_due
    on_host restart
}

# ---------------------------------------------------------------------------------------------------

# Whether this is an installation that was there before is decided once. The database that setup makes does not change it.
tables_are_gone() {
    echo '-- the tables are gone, and the worker does not start'
    local modes
    chmod 0711 /var/lib/emailsquire /opt/emailsquire/releases
    modes="$(stat -c '%n %a' /var/lib/emailsquire /opt/emailsquire/releases "$TRASH_DIR")"
    systemctl disable --now emailsquire-dkim.timer
    as_it_was() {
        assert_eq 'disabled inactive' "$(states_of "$PURGE")"
        assert_eq 'disabled inactive' "$(states_of emailsquire-dkim.timer)"
        assert_eq "$modes" "$(stat -c '%n %a' /var/lib/emailsquire /opt/emailsquire/releases "$TRASH_DIR")"
        archive_is_there
    }
    mariadb -e 'DROP DATABASE emailsquire'
    systemctl enable emailsquire-queue.service
    systemctl stop emailsquire-queue.service
    break_unit emailsquire-queue.service
    stops 1 run
    as_it_was
    cp -a "$RELEASE_DIR" /opt/emailsquire/releases/other
    (
        RELEASE_DIR=/opt/emailsquire/releases/other
        refused /opt/emailsquire/releases/by-hand --upgrade
    )
    repair_unit emailsquire-queue.service
    finishes
    as_it_was

    echo '-- the tables are gone, and setup is killed after it has made the database'
    mariadb -e 'DROP DATABASE emailsquire'
    killed_when_it_says 'Creating the tables in emailsquire' --yes
    finishes
    as_it_was

    echo '-- other signs of an installation'
    # shellcheck disable=SC2016 # the inner shell expands it
    counts_as() { library 'detect_install; echo "$TAKES_OVER"'; assert_eq "$1" "$OUT"; }
    cp -p "$STATE_FILE" "$STATE_DIR/state"
    mv "$ENV_FILE" "$STATE_DIR/env"
    counts_as yes
    rm "$STATE_FILE"
    counts_as yes
    printf 'state=setup-started\ntakes_over=no\n' > "$STATE_FILE"
    mv "$STATE_DIR/env" "$ENV_FILE"
    counts_as no
    printf 'state=setup-started\nschema_created=1\n' > "$STATE_FILE"
    counts_as yes
    printf 'takes_over=no\n' > "$STATE_FILE"
    counts_as yes
    cp -p "$STATE_DIR/state" "$STATE_FILE"
    rm -r /opt/emailsquire/releases/other
    systemctl enable --now emailsquire-dkim.timer
}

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
    commands="$(commands 'cp|systemctl')"
    indent <<< "$commands"
    # Pasted into a terminal, they go on after a failure unless they say otherwise.
    bash -c "cp() { return 1; }; $commands" || true
    assert_console_works
    bash -c "$commands"
    within_seconds 10 answers
    finishes
    assert_eq 'disabled inactive' "$(states_of console-fpm.service)"
    assert_eq 'enabled active' "$(states_of emailsquire-fpm.service)"
    assert_eq 3 "$(systemctl show --property=Nice --value emailsquire-fpm)"
    grep -q 'FPM of the owner' "$UNITS/emailsquire-fpm.service" || fail 'the unit is not the one of the owner'

    echo '-- and the name that setup knows is masked'
    systemctl disable --now emailsquire-fpm.service
    mv "$UNITS/emailsquire-fpm.service" "$UNITS/console-fpm.service"
    systemctl mask emailsquire-fpm.service
    systemctl daemon-reload
    systemctl enable --now console-fpm.service
    within_seconds 10 answers
    refused console-fpm.service 'systemctl unmask emailsquire-fpm.service'
    bash -c "$(commands 'cp|systemctl')"
    within_seconds 10 answers
    finishes
    assert_eq 'disabled inactive' "$(states_of console-fpm.service)"
    assert_eq 'enabled active' "$(states_of emailsquire-fpm.service)"
}

# What ran before a run that fails goes on, and is enabled only if it was.
failed_start() {
    echo '-- the worker does not start, and PHP-FPM ran without being enabled'
    systemctl disable emailsquire-fpm.service
    systemctl stop emailsquire-schedule.timer
    break_unit emailsquire-queue.service
    sed -i 's/^running=.*/running=x/' "$STATE_FILE"
    systemctl enable emailsquire-queue.service
    stops 1 run
    says emailsquire-queue.service 'goes on serving the console'
    assert_console_works
    assert_eq 'disabled active' "$(states_of emailsquire-fpm.service)"
    assert_eq 'enabled inactive' "$(states_of emailsquire-schedule.timer)"
    archive_is_there
    repair_unit emailsquire-queue.service

    echo '-- the same with a link to a file elsewhere, which systemctl disable would remove'
    install -d /srv/units
    systemctl disable --now emailsquire-fpm.service
    mv "$UNITS/emailsquire-fpm.service" /srv/units/
    systemctl link /srv/units/emailsquire-fpm.service
    systemctl start emailsquire-fpm.service
    break_unit emailsquire-queue.service
    stops 1 run
    assert_eq 'linked active' "$(states_of emailsquire-fpm.service)"
    within_seconds 10 answers
    repair_unit emailsquire-queue.service
    rm /etc/systemd/system/emailsquire-fpm.service
    mv /srv/units/emailsquire-fpm.service "$UNITS/"
    systemctl daemon-reload
    finishes
    for unit in emailsquire-fpm.service emailsquire-schedule.timer emailsquire-queue.service; do
        assert_eq "$unit enabled active" "$unit $(states_of "$unit")"
    done
}

# systemd knows more than enabled and disabled. Each command that setup prints has to work, also after a restart.
other_states() {
    echo '-- units that are neither enabled nor disabled'
    local unit command
    systemctl disable --now "${OUR_UNITS[@]}"
    sed -i '/^\[Install\]/,$d' "$UNITS/emailsquire-dkim.timer" "$UNITS/emailsquire-fpm.service"
    install -d /srv/units
    mv "$UNITS/emailsquire-maildir.timer" /srv/units/
    rm "${UNITS:?}/emailsquire-schedule.timer"
    systemctl link /srv/units/emailsquire-maildir.timer
    systemctl mask emailsquire-schedule.timer
    systemctl enable --runtime "$PURGE"
    mv "$UNITS/emailsquire-queue.service" /srv/units/
    systemctl daemon-reload
    systemd-run --quiet --unit=emailsquire-queue.service --uid=emailsquire /usr/bin/sleep 9999
    systemctl start emailsquire-fpm.service
    assert_eq 'static linked masked enabled-runtime transient static' "$(for unit in emailsquire-dkim.timer emailsquire-maildir.timer \
        emailsquire-schedule.timer "$PURGE" emailsquire-queue.service emailsquire-fpm.service; do state_of "$unit"; done | paste -s -d ' ')"
    purge_is_due

    finishes
    assert_eq 'static inactive' "$(states_of emailsquire-dkim.timer)"
    assert_eq 'linked inactive' "$(states_of emailsquire-maildir.timer)"
    assert_eq 'masked inactive' "$(states_of emailsquire-schedule.timer)"
    assert_eq 'enabled-runtime inactive' "$(states_of "$PURGE")"
    assert_eq 'transient active' "$(states_of emailsquire-queue.service)"
    assert_eq 'enabled active' "$(states_of emailsquire-fpm.service)"
    [[ -L "$UNITS/multi-user.target.wants/emailsquire-fpm.service" ]] || fail 'PHP-FPM would not start with the server'
    assert_not_contains "$OUT" 'emailsquire-dkim.timer is disabled'
    assert_not_contains "${OUT%%Leave these off*}" $'\n    |   emailsquire-schedule.timer\n'
    says 'The unit emailsquire-schedule.timer is masked' 'systemctl unmask emailsquire-schedule.timer'
    changes_nothing finishes

    for unit in emailsquire-dkim.timer emailsquire-maildir.timer emailsquire-queue.service; do
        command="$(turns_on "$unit")"
        echo "$unit: $command"
        bash -euc "$command"
        assert_eq "$unit enabled active" "$unit $(states_of "$unit")"
    done
    systemctl unmask emailsquire-schedule.timer
    systemctl disable --runtime "$PURGE"
    finishes
    assert_eq 'enabled active' "$(states_of emailsquire-schedule.timer)"
    assert_eq 'disabled inactive' "$(states_of "$PURGE")"

    echo '-- PHP-FPM is masked'
    systemctl disable --now emailsquire-fpm.service
    mv "$UNITS/emailsquire-fpm.service" "$STATE_DIR/"
    systemctl mask emailsquire-fpm.service
    refused 'emailsquire-fpm.service is masked' 'systemctl unmask emailsquire-fpm.service'
    bash -euc "$(commands systemctl)"
    finishes
    assert_eq 'enabled active' "$(states_of emailsquire-fpm.service)"

    echo '-- PHP-FPM has no file of its own'
    # shellcheck disable=SC2016 # the inner shell expands it
    problems() { library 'detect_install; look_at_units; printf "%s\n" "${PROBLEMS[@]}"'; }
    systemctl disable --now emailsquire-fpm.service
    mv "$UNITS/emailsquire-fpm.service" "$UNITS/real-fpm.service"
    systemctl daemon-reload
    systemd-run --quiet --unit=emailsquire-fpm.service /usr/bin/sleep 9999
    problems
    says 'systemctl stop emailsquire-fpm.service' 'systemd cannot enable it'
    systemctl stop emailsquire-fpm.service
    ln -s "$UNITS/real-fpm.service" "$UNITS/emailsquire-fpm.service"
    systemctl daemon-reload
    problems
    says 'only another name for real-fpm.service'
    rm /etc/systemd/system/emailsquire-fpm.service
    mv "$UNITS/real-fpm.service" "$UNITS/emailsquire-fpm.service"
    systemctl daemon-reload
    finishes
}

# The modes of an existing directory stay. One that is too tight would stop the run halfway, or the app.
modes_of_the_owner() {
    echo '-- directories that are closed to those who need them'
    local directory tight=(/opt/emailsquire /etc/emailsquire /var/lib/emailsquire/storage /etc/rspamd/emailsquire "$TRASH_DIR")
    chmod 0700 /opt/emailsquire /etc/emailsquire
    chown root:root /var/lib/emailsquire/storage /etc/rspamd/emailsquire
    chmod 0500 "$TRASH_DIR"
    refused "${tight[@]}"
    commands 'chown|chmod'
    bash -euc "$(commands 'chown|chmod')"
    finishes

    echo '-- the storage is a file system of its own'
    local lost=/var/lib/emailsquire/storage/lost+found
    install -d -o root -g root -m 0700 "$lost"
    finishes
    chown root:root /var/lib/emailsquire/storage/logs
    refused /var/lib/emailsquire/storage/logs
    bash -euc "$(commands 'chown|chmod|find')"
    assert_eq 'root:root 700' "$(stat -c '%U:%G %a' "$lost")"
    finishes
    rmdir "$lost"

    echo '-- directories that are open to everybody'
    chmod 0777 /etc/rspamd/emailsquire "$TRASH_DIR"
    finishes
    assert_eq '777 777' "$(stat -c %a /etc/rspamd/emailsquire "$TRASH_DIR" | paste -s -d ' ')"
    for directory in /etc/rspamd/emailsquire "$TRASH_DIR"; do
        assert_contains "${OUT%%Creating the user*}" "chmod o-w $directory"
        assert_contains "${OUT##*"$DONE"}" "chmod o-w $directory"
        chmod 0770 "$directory"
    done
}
answers() { [[ "$(console /api/v1/me -o /dev/null -w '%{http_code}')" == 401 ]]; }

# If our services do not start, the message says what visitors really get.
says_what_visitors_get() {
    echo '-- PHP-FPM does not start'
    break_unit emailsquire-fpm.service
    sed -i 's/^running=.*/running=x/' "$STATE_FILE"
    stops 1 run
    says 'emailsquire-fpm.service' 'the console does not answer'
    assert_not_contains "$OUT" 'goes on serving'
    repair_unit emailsquire-fpm.service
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

before_restart() {
    installed_by_hand
    units_that_are_off
    killed_before_they_are_on
    links_are_left
    purge_service_is_missing
    purge_is_blocked
    purge_is_pulled_in
    restart_without_service
}

after_restart() {
    RELEASE_DIR=/opt/emailsquire/releases/by-hand
    within_seconds 60 answers
    assert_eq 'disabled inactive' "$(states_of "$PURGE")"
    archive_is_there
    tables_are_gone
    migrations
    other_places
    another_php_fpm
    says_what_visitors_get
    failed_start
    other_states
    modes_of_the_owner
    grant_fails
    site_with_the_real_path
    assert_mail_works
    the_timer_deletes
}
run_parts before_restart after_restart
