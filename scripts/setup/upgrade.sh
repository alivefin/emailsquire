# shellcheck shell=bash
# shellcheck disable=SC2034,SC2153 # some of these variables are used in the other files, and others are set there
# emailsquire-setup --upgrade: changes an installed EmailSquire to the release that this script belongs to.
#
# The order is what makes it safe. While the old version runs, the new one is linked and checked; whatever is wrong then is
# a refusal. After that a marker keeps all units off, also when the server restarts, so from the first change of the
# database until the new version is complete nothing of EmailSquire runs: neither the old code with new tables nor the
# new code with old ones. Mail does not need EmailSquire.
#
# A run can end after any command. The state file says how far it came. These lines belong to one upgrade and are removed
# at its end. The first one is state=upgrading, and all of them are written in one step:
#
#   upgrade_was        what state was before: nothing after an installation by hand
#   upgrade_migration  what migration was before
#   upgrade_from       the release that current led to, or nothing if it led nowhere
#   upgrade_version    the version of that one, if it has one
#   upgrade_to         the release that is being installed
#   upgrade_dump       the directory of the copy of the database
#   upgrade_ran        the units that ran before: these are started afterwards, and no others but new ones
#
# migration is "none" until this upgrade changes the tables, "running" while they may be incomplete, and "done" when they
# fit the new version. And these two are added on the way:
#
#   upgrade_files=yes  files in /etc may be those of the new version
#   upgrade_open=yes   the marker may be gone, so the new version may have written to the database. From here on the copy
#                      must never be put back.
#
# While the marker is there and state is upgrading, the copy in upgrade_dump was made by this upgrade and has everything
# that the old version ever wrote.

# The timers start these. They move mail and keys, so they are waited for and never stopped.
JOBS=(emailsquire-schedule.service emailsquire-maildir.service emailsquire-maildir-purge.service emailsquire-dkim.service)
JOBS_LIMIT=300
DUMP_LIMIT=900
KEPT_DUMPS=5
# What doctor has to accept before the new version may run. The rest is shown at the end.
BLOCKING_CHECKS=(
    database.connection guide.schema app.migrated dovecot.doveadm_api dovecot.auth_socket fs.dkim_selector_map
    modules.loaded auth.require_two_factor runtime.caches runtime.debug runtime.fpm_ini runtime.test_environment
)
SETUP=scripts/emailsquire-setup

# checking until something may be changed that the old version uses, off while EmailSquire may be stopped, then done.
UPGRADE_PHASE=''
WAY=on # back if this is the release that the upgrade came from
WAS='' OLD_MIGRATION='' FROM='' FROM_VERSION='' TO='' DUMP='' RAN=()
MIGRATION=none FILES='' OPEN=''
# Whether this run may start the old version again if it fails before it changes the database.
CAN_RETURN=no

# ---------------------------------------------------------------------------------------------------
# Versions and the state

# version_of DIRECTORY: prints the version of a release. Those before emailsquire-setup have no file with it, but
# the guide names the directory after it.
version_of() {
    local version=''
    if [[ -f "$1/VERSION" ]]; then
        read -r version < "$1/VERSION" || true
    elif [[ -d "$1" ]]; then
        version="${1##*/}"
    fi
    plain "$version"
}
# Prints a version in the way that dpkg compares it, or fails if it has no numbers to compare.
comparable() {
    [[ "$1" =~ ^v?([0-9]+\.[0-9][A-Za-z0-9.-]*)$ ]] || return 1
    sed -E 's/-(alpha|beta|rc)/~\1/' <<< "${BASH_REMATCH[1]}"
}
# is_older_than DIRECTORY: this release is older than that one. Without versions that can be compared, the migrations
# tell: an older release does not have them all.
is_older_than() {
    local ours theirs file
    if ours="$(comparable "$(version_of "$RELEASE_DIR")")" && theirs="$(comparable "$(version_of "$1")")"; then
        dpkg --compare-versions "$ours" lt "$theirs"
        return
    fi
    for file in "$1"/database/migrations/*.php; do
        if [[ -e "$file" && ! -e "$RELEASE_DIR/database/migrations/${file##*/}" ]]; then return 0; fi
    done
    return 1
}
from_name() { printf '%s' "${FROM_VERSION:-the old version}"; }

# Reads what the state file says about an upgrade. What it names ends up in commands, also of root, so anything that setup
# would not have written is left out.
read_upgrade() {
    local unit path='^/[A-Za-z0-9._/-]+$'
    WAS="$(state_get upgrade_was)" OLD_MIGRATION="$(state_get upgrade_migration)"
    FROM="$(state_get upgrade_from)" TO="$(state_get upgrade_to)" DUMP="$(state_get upgrade_dump)"
    FROM_VERSION="$(plain "$(state_get upgrade_version)")"
    [[ "$WAS" =~ ^[a-z-]*$ ]] || WAS=''
    [[ "$OLD_MIGRATION" =~ ^[a-z]*$ ]] || OLD_MIGRATION=''
    [[ "$FROM" =~ $path ]] || FROM=''
    [[ "$TO" =~ $path ]] || TO=''
    [[ "$DUMP" =~ ^"$BACKUP_ROOT"/upgrade-[A-Za-z0-9._-]+$ ]] || DUMP=''
    RAN=()
    for unit in $(state_get upgrade_ran); do
        if [[ " ${SERVICES[*]} " == *" $unit "* ]]; then RAN+=("$unit"); fi
    done
    MIGRATION="$(state_get migration)" FILES="$(state_get upgrade_files)" OPEN="$(state_get upgrade_open)"
}

# end_state KEY VALUE...: ends the upgrade in the state file, in one step, because what is left of it would count for the
# next one. After an installation by hand there was no such file, and if the old version goes on there is none again.
end_state() {
    local content
    content="$(changed_state "$@")" || return 1
    content="$(grep -vE '^(upgrade_.*|state=|migration=)$' <<< "$content")" || content=''
    if [[ -n "$content" ]]; then
        save_own "$STATE_FILE" "$content"
    else
        rm -f "$STATE_FILE"
        sync "${STATE_FILE%/*}"
    fi
}
set_migration() {
    state_set migration "$1"
    MIGRATION="$1"
}

# ---------------------------------------------------------------------------------------------------
# What has to be done, and what is refused

# The same as detect_install for --upgrade.
detect_upgrade() {
    local name state
    state="$(state_get state)"
    for name in cert key; do
        if [[ -v "GIVEN[$name]" ]]; then
            note "--$name is not used, because an upgrade does not touch the console's certificate."
            unset -v "GIVEN[$name]"
        fi
    done
    detect_install
    if [[ "$TAKES_OVER" == no && "$state" == setup-started ]]; then
        refuse "The installation of EmailSquire on this server was never finished, so there is nothing to upgrade. To finish it, run emailsquire-setup without --upgrade: $RELEASE_DIR/$SETUP"
    elif [[ "$TAKES_OVER" == no ]]; then
        refuse "There is no EmailSquire on this server to upgrade. To install it, run emailsquire-setup without --upgrade: $RELEASE_DIR/$SETUP"
    elif ! has_env; then
        refuse "$ENV_FILE is missing, and without its APP_KEY and password this installation cannot be upgraded. Put it back from a backup; there may be one in $BACKUP_ROOT."
    fi
    if [[ "$state" == upgrading ]]; then look_at_unfinished; else look_at_installed; fi
}

# There is no upgrade yet.
look_at_installed() {
    WAS="$(state_get state)" OLD_MIGRATION="$(state_get migration)"
    if [[ "$OLD_MIGRATION" == running ]]; then
        refuse "A run of setup was stopped while it made the tables of the database $APP_SCHEMA, so they may be incomplete, and an upgrade would not repair them. Restore the database from a backup, or drop it if nothing in it is needed. Then delete the line migration=running from $STATE_FILE and run the upgrade again."
    fi
    FROM="$(realpath -e "$CURRENT_LINK" 2> /dev/null)" || FROM=''
    if [[ ! -d "$FROM" ]]; then FROM=''; fi
    if [[ -n "$FROM" ]]; then FROM_VERSION="$(version_of "$FROM")"; else FROM_VERSION="$(plain "$(state_get version)")"; fi
    TO="$RELEASE_DIR" DUMP="$BACKUP_ROOT/upgrade-$(version_of "$RELEASE_DIR")" CAN_RETURN=yes
    if [[ -n "$FROM" && "$FROM" != "$TO" ]] && is_older_than "$FROM"; then
        refuse "This release, $(version_of "$TO"), is older than the installed one, $FROM_VERSION in $(plain "$FROM"). An older version cannot use the database of a newer one."
    fi
    if [[ "$FROM" == "$TO" && ! -e "$MAINTENANCE" ]] && is_up_to_date; then
        say "EmailSquire on this server runs this release already, $FROM_VERSION, and its database is up to date. There is nothing to upgrade.
To check or repair the installation, run $TO/$SETUP. To upgrade, extract a newer release and run --upgrade of that one."
        exit 0
    fi
}
# Also the changes that modules have for the tables, which only Artisan knows. Anything but a clear yes counts as a no.
is_up_to_date() {
    find_missing_migrations || return 1
    ((${#MISSING_MIGRATIONS[@]} == 0)) || return 1
    artisan_root migrate:status --database=migrator --pending=9 < /dev/null > /dev/null 2>&1
}

# The last run did not finish.
look_at_unfinished() {
    read_upgrade
    if [[ -z "$TO" || -z "$DUMP" || ! "$MIGRATION" =~ ^(none|running|done)$ ]]; then
        refuse "$STATE_FILE says that an upgrade has not finished, but not which one, so setup cannot continue it. Copies of the database are in $BACKUP_ROOT."
    fi
    if [[ "$OPEN" == yes ]]; then
        if [[ "$RELEASE_DIR" != "$TO" ]]; then refuse "$(unfinished_upgrade)"; fi
        return 0
    fi
    if [[ "$RELEASE_DIR" == "$FROM" && "$FROM" != "$TO" ]]; then
        WAY=back
    elif [[ "$RELEASE_DIR" != "$TO" && -n "$FROM" ]] && is_older_than "$FROM"; then
        refuse "This release, $(version_of "$RELEASE_DIR"), is older than $(from_name), which the upgrade came from.
$(unfinished_upgrade)"
    fi
    if [[ "$MIGRATION" == none ]]; then
        if [[ -z "$FILES" && "$(realpath -m "$CURRENT_LINK")" == "${FROM:-$(realpath -m "$CURRENT_LINK")}" ]]; then CAN_RETURN=yes; fi
        return 0
    fi
    if [[ ! -f "$MAINTENANCE" || -L "$MAINTENANCE" ]]; then
        refuse "An upgrade has begun to change the database, and $MAINTENANCE, which keeps EmailSquire off until it is finished, is missing. Setup did not remove it. If EmailSquire has not run since, put it back and run the upgrade again:
    touch $MAINTENANCE
If it has run, the copy of the database from before the upgrade lacks what was written since: $(dump_file)"
    fi
    if needs_copy && ! is_complete "$(dump_file)"; then
        refuse "The last run was stopped while it changed the tables of the database $APP_SCHEMA, so they may be incomplete, and $(dump_file), the copy from before the upgrade, is missing or not complete. Put it back there from your own backups, then run the upgrade again."
    fi
}
# Whether the tables have to become again what they were before. Those of another new release count as incomplete: that
# one may have had other changes.
needs_copy() { [[ "$MIGRATION" == running || ( "$MIGRATION" == 'done' && ( "$WAY" == back || "$RELEASE_DIR" != "$TO" ) ) ]]; }

# After the preflight, with what it has found out.
check_upgrade() {
    local tables
    if [[ "$SITE_BROKEN" == yes && "$(state_get state)" != upgrading ]]; then
        refuse "Apache would not start again with the console's site, and an upgrade does not change that site. Repair it first with the setup of the installed release:${FROM:+ $(plain "$FROM")/$SETUP}"
    fi
    check_php
    query tables "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$APP_SCHEMA' AND TABLE_NAME = 'migrations'" || tables=''
    # The copy has them, if the last run was stopped while it put that back.
    if [[ "$tables" != 1 && "$MIGRATION" != running ]]; then
        refuse "The database $APP_SCHEMA does not have EmailSquire's tables, so there is nothing to upgrade. Restore it from a backup, then run the upgrade again."
    fi
    find_missing_migrations || refuse 'MariaDB did not answer a question about the database. Look at journalctl -u mariadb, then run the upgrade again.'
    if [[ "$OPEN" != yes ]] && ! needs_copy && [[ "$WAY" == on ]]; then check_room; fi
}

# The copy is text. It is hardly ever larger than the tables, but it can be if they have many quotes and line ends.
check_room() {
    local bytes free place="$BACKUP_ROOT"
    if [[ "$MIGRATION" == 'done' ]] || { [[ -e "$MAINTENANCE" ]] && is_complete "$(dump_file)"; }; then return 0; fi
    db_count bytes "SELECT CAST(COALESCE(SUM(DATA_LENGTH), 0) AS UNSIGNED) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$APP_SCHEMA'"
    while [[ ! -d "$place" ]]; do place="${place%/*}"; done
    free="$(df --output=avail -B 1 "$place" | tail -n 1 | tr -d ' ')"
    bytes=$((2 * bytes + 16 * 1024 * 1024))
    [[ "$free" =~ ^[0-9]+$ ]] || refuse "How much room there is in $BACKUP_ROOT could not be checked, because df gave no answer."
    if ((free < bytes)); then
        refuse "There may not be enough room for the copy of the database in $BACKUP_ROOT: it can need $((bytes / 1024 / 1024)) MiB, and $((free / 1024 / 1024)) MiB are free. Make room there, then run the upgrade again."
    fi
}

show_upgrade_plan() {
    local unit version name off=() from
    version="$(version_of "$RELEASE_DIR")"
    say ''
    if [[ "$OPEN" == yes ]]; then
        say "Plan: finish the upgrade to $version. Only its services have to be started."
    elif [[ "$WAY" == back ]]; then
        say "Plan: go back to $version. The upgrade to $(version_of "$TO") has not finished."
        if needs_copy; then say "  The database $APP_SCHEMA becomes again what it was before the upgrade, from $(dump_file)"; fi
        if [[ "$FILES" == yes ]]; then say '  The files that setup wrote for the new version become those of this one again.'; fi
    else
        from=''
        if [[ -n "$FROM_VERSION" && "$FROM_VERSION" != "$version" ]]; then from="from $FROM_VERSION "; fi
        say "Plan: upgrade EmailSquire ${from}to $version."
        say "  Installed release:  ${FROM:-none that could be found}" "  New release:        $RELEASE_DIR"
        if needs_copy; then
            say "  The last run was stopped while it changed the database, so that becomes again what it was before: $(dump_file)"
        elif ((${#MISSING_MIGRATIONS[@]} > 0)); then
            say '  Changes of the database:' "${MISSING_MIGRATIONS[@]/#/    }"
        fi
        say '' 'Check the new release while the installed one goes on running.' \
            'Then stop EmailSquire: its console, its queue and its timers. A background job that is at work is waited for. Mail goes on as before.' \
            "Copy the database $APP_SCHEMA to $(dump_file), then change its tables. The tables of the mail server are not changed." \
            'Update the files in /etc that setup wrote or that came with the installed release. What you have changed is kept, and the difference is shown.' \
            'Start the units that ran before, and those that are new.'
    fi
    for unit in "${SERVICES[@]}"; do
        if [[ -v "UNITS_OFF[$unit]" && " ${RAN[*]} " != *" $unit "* ]]; then off+=("$(about_unit_off "$unit")"); fi
    done
    if ((${#off[@]} > 0)); then say '' 'Leave these off:' "${off[@]/#/  - }"; fi
    if ((${#NOTES[@]} > 0)); then say '' 'Please note:' "${NOTES[@]/#/  - }"; fi
}

# ---------------------------------------------------------------------------------------------------
# What to do after a run that did not finish

# For a run of another kind that finds it.
unfinished_upgrade() {
    read_upgrade
    if [[ -z "$TO" ]]; then
        echo "An upgrade of EmailSquire was started and has not finished ($STATE_FILE says so). Run $RELEASE_DIR/$SETUP --upgrade to continue it."
        return 0
    fi
    printf '%s\n' "An upgrade of EmailSquire${FROM_VERSION:+ from $FROM_VERSION} to $(version_of "$TO") was started and has not finished ($STATE_FILE says so)." "$(how_to_go_on)"
}

# The commands that can follow, each on a line of its own with four spaces before it.
how_to_go_on() {
    if [[ -x "$TO/$SETUP" ]]; then
        printf 'When the cause is fixed, try again:\n    %s\n' "$TO/$SETUP --upgrade"
    else
        echo "$TO, the new release, is not there any more. Extract its archive there again, then run $TO/$SETUP --upgrade"
    fi
    if [[ "$OPEN" == yes ]]; then
        echo "There is no way back to $(from_name) any more: the new version may have written to the database."
    elif [[ -z "$FROM" || "$FROM" == "$TO" ]]; then
        echo 'There is no older release to go back to.'
        if is_complete "$(dump_file)"; then echo "The database as it was before is in $(dump_file)"; fi
    elif [[ "$FROM" =~ ^/opt/emailsquire/releases/[A-Za-z0-9._-]+$ && -x "$FROM/$SETUP" ]]; then
        printf 'Or go back to %s%s:\n    %s\n' "$(from_name)" "$(with_database)" "$FROM/$SETUP --upgrade"
    else
        printf 'Or go back to %s%s. Run these commands as root, as they are. Each one runs only if those before it have worked:\n' "$(from_name)" "$(with_database)"
        go_back_by_hand
    fi
}
with_database() { if [[ "$MIGRATION" != none ]]; then printf ', with the database as it was before the upgrade'; fi; }

# The old release has no emailsquire-setup that could do it. The line for the state file comes before the marker goes: without
# it a later run would take what the old version writes from then on for the rest of this upgrade.
go_back_by_hand() {
    local commands=() command reload=no directory
    if [[ "$MIGRATION" != none ]]; then
        commands+=("mariadb -e 'DROP DATABASE IF EXISTS $APP_SCHEMA'" "mariadb < $(dump_file)")
    fi
    if [[ "$(realpath -m "$CURRENT_LINK")" != "$FROM" ]]; then commands+=("ln -sfnT $FROM $CURRENT_LINK"); fi
    if [[ "$FILES" == yes ]]; then
        for directory in php:/etc/emailsquire systemd:/etc/systemd/system fail2ban/filter.d:/etc/fail2ban/filter.d fail2ban/jail.d:/etc/fail2ban/jail.d; do
            command="$(copy_back "$FROM/deploy/${directory%%:*}" "${directory#*:}")"
            [[ -n "$command" ]] || continue
            commands+=("$command")
            if [[ "$directory" == fail2ban/* ]] && is_running fail2ban; then reload=yes; fi
        done
    fi
    commands+=('systemctl daemon-reload')
    if [[ "$reload" == yes ]]; then commands+=('systemctl reload fail2ban'); fi
    if [[ -z "$WAS" ]]; then
        commands+=("rm $STATE_FILE")
    else
        commands+=("sed -i -e '/^upgrade_/d' -e 's/^state=.*/state=$WAS/' -e 's/^migration=.*/migration=$OLD_MIGRATION/' $STATE_FILE")
    fi
    commands+=("rm -f $MAINTENANCE")
    if ((${#RAN[@]} > 0)); then commands+=("systemctl start ${RAN[*]}"); fi
    printf '    %s &&\n' "${commands[@]:0:${#commands[@]}-1}"
    printf '    %s\n' "${commands[-1]}"
}
# copy_back SOURCE TARGET: prints a command that copies those files of a release that setup has replaced.
copy_back() {
    local file name names=()
    for file in "$1"/*; do
        name="${file##*/}"
        if [[ -f "$file" && -f "$2/$name" && ! -L "$2/$name" ]] && ! cmp -s "$file" "$2/$name" \
            && grep -qxF "$(hash_of "$2/$name")" <<< "$(generated_hashes "$2/$name")"; then names+=("$name"); fi
    done
    if ((${#names[@]} > 0)); then echo "(cd $1 && cp ${names[*]} $2/)"; fi
}

# The last thing that a run does that has ended early, for whatever reason but a kill. First what has to be done, because
# the terminal may be gone.
leave_upgrade() {
    local text
    [[ "$UPGRADE_PHASE" == off ]] || return 0
    UPGRADE_PHASE='done'
    trap '' INT TERM HUP
    if [[ -n "$DUMP" ]]; then rm -f -- "$(dump_file).new"; fi
    if [[ "$OPEN" == yes ]]; then
        text="The upgrade to $(version_of "$TO") is complete, but not all of EmailSquire runs. Mail is not affected."
    elif [[ "$CAN_RETURN" == yes && "$MIGRATION" == none ]]; then
        start_old_version
        return 0
    else
        text='EmailSquire is off: its console, its queue and its background jobs. It stays off when the server restarts as well, until one of the following is done. Mail is not affected: Postfix, Dovecot, rspamd and the webmail go on as before.'
    fi
    complain '' "$text" "$(how_to_go_on)"
}
# Nothing that it uses was changed.
start_old_version() {
    local failing
    rmdir -- "$DUMP" 2> /dev/null
    rm -f "$MAINTENANCE"
    sync "${MAINTENANCE%/*}"
    failing="$(start_units "${RAN[@]}")"
    end_state state "$WAS" migration "$OLD_MIGRATION"
    if [[ -z "$failing" ]]; then
        complain '' "The upgrade was stopped before it changed the database, and $(from_name) is running again as before."
    else
        complain '' "The upgrade was stopped before it changed the database. $(from_name) is in use again, but these did not start: ${failing//$'\n'/ }
Look at journalctl -u $(head -n 1 <<< "$failing")"
    fi
}

# ---------------------------------------------------------------------------------------------------
# Before anything is stopped

# The new release gets its links and is checked. The installed one does not notice.
prepare_release() {
    link_release
    NOTHING_CHANGED="Nothing else was changed than in $RELEASE_DIR itself and in its caches."
    if [[ "$MIGRATION" == none && "$CAN_RETURN" == yes ]]; then NOTHING_CHANGED+=" $(from_name) goes on running."; fi
    check_files
    if changes_fail2ban; then check_fail2ban; fi
    if [[ "$WAY" == back ]]; then return 0; fi
    # With .env as it is now, and not as it was when an earlier run built the caches.
    APP_CACHES=(APP_CONFIG_CACHE="$(cache_dir)/none.php" APP_ROUTES_CACHE="$(cache_dir)/none.php" APP_EVENTS_CACHE="$(cache_dir)/none.php")
    run 'Checking the modules' artisan_app emailsquire:modules:check
    run 'Linking the modules' artisan_root emailsquire:modules:link
    if [[ "$MIGRATION" == none ]]; then
        say 'Checking with doctor what the new version needs'
        blocking_checks before
    fi
    APP_CACHES=()
}

# blocking_checks [before | back]: stops if doctor does not accept one of them. Before the upgrade the tables and caches are
# not there yet. On the way back only what the upgrade itself has changed counts: the old version ran with the rest.
blocking_checks() {
    local id ids=() out code=0 found
    for id in "${BLOCKING_CHECKS[@]}"; do
        case "${1:-}:$id" in
            before:app.migrated | before:runtime.caches) ;;
            back:database.connection | back:app.migrated | back:runtime.caches) ids+=("$id") ;;
            back:*) ;;
            *) ids+=("$id") ;;
        esac
    done
    out="$(doctor_app 2>> "$LOG_FILE")" || code=$?
    to_log "doctor as app, exit code $code:" "$(plain_lines <<< "$out")"
    if ! found="$(printf '%s' "$out" | judge_blocking "${ids[@]}")"; then
        die "doctor gave no complete answer (exit code $code). Its output is at the end of $LOG_FILE."
    fi
    if [[ -n "$found" ]]; then
        die "doctor found something that EmailSquire must not run with:
$(plain_lines <<< "$found" | sed 's/^/    /')
The install guide explains each check: $INSTALL_GUIDE"
    fi
}
# judge_blocking ID...: reads doctor's JSON from stdin and prints those of these checks that are neither ok nor skipped. Of
# two with the same id the first one counts: the checks of modules come last.
judge_blocking() {
    # shellcheck disable=SC2016 # PHP's variables, not Bash's
    limited env -i PATH="$PATH" /usr/bin/php -d display_errors=0 -d log_errors=0 -r '
        $rows = json_decode(stream_get_contents(STDIN), true);
        if (! is_array($rows) || ! array_is_list($rows)) { exit(2); }
        $seen = [];
        foreach ($rows as $row) {
            if (! is_string($row["id"] ?? null) || ! is_string($row["status"] ?? null)) { exit(2); }
            $seen[$row["id"]] ??= $row;
        }
        foreach (array_slice($argv, 1) as $id) {
            $row = $seen[$id] ?? null;
            if ($row === null) { echo $id, ": doctor did not get to the end of this check\n"; continue; }
            if (in_array($row["status"], ["ok", "skip"], true)) { continue; }
            echo $id, " (", $row["status"], "): ", is_string($row["detail"] ?? null) ? $row["detail"] : "no details", "\n";
            foreach ((array) ($row["items"] ?? []) as $item) { echo "  - ", is_string($item) ? $item : "?", "\n"; }
        }
    ' -- "$@" 2> /dev/null
}

# From here on a later run knows about this upgrade.
begin_upgrade() {
    local unit state
    if [[ "$(state_get state)" != upgrading ]]; then
        RAN=()
        for unit in "${SERVICES[@]}"; do
            # See keeps_purge_off: without its files it could delete nothing.
            if [[ "$unit" == "$PURGE_TIMER" ]] && keeps_purge_off; then continue; fi
            state="$(show_unit ActiveState "$unit")" || state=''
            case "$state" in active | activating | reloading | deactivating) RAN+=("$unit") ;; esac
        done
        state_set state upgrading migration none upgrade_was "$WAS" upgrade_migration "$OLD_MIGRATION" upgrade_from "$FROM" \
            upgrade_version "$FROM_VERSION" upgrade_to "$TO" upgrade_dump "$DUMP" upgrade_ran "${RAN[*]}" \
            upgrade_files '' upgrade_open ''
    elif [[ "$WAY" == on && "$RELEASE_DIR" != "$TO" ]]; then
        if [[ "$MIGRATION" == none ]]; then
            state_set upgrade_to "$RELEASE_DIR"
        else
            state_set upgrade_to "$RELEASE_DIR" migration running
            MIGRATION=running
        fi
        TO="$RELEASE_DIR"
    fi
}

# ---------------------------------------------------------------------------------------------------
# While EmailSquire is off

# The marker keeps units from starting, and does nothing to those that run.
stop_emailsquire() {
    local unit timers=() state
    say 'Stopping EmailSquire. Mail goes on as before.'
    # Those of older releases and those that the owner has written do not know the marker yet.
    add_conditions
    for unit in "$RELEASE_DIR"/deploy/systemd/*; do
        unit="${unit##*/}"
        [[ -e "/etc/systemd/system/$unit" && "$(show_unit LoadState "$unit")" != masked ]] || continue
        if ! stops_for_maintenance "$unit"; then
            die "The unit $unit would also start during the upgrade, because something takes back ConditionPathExists=!$MAINTENANCE. Look at: systemctl cat $unit"
        fi
    done
    if [[ ! -e "$MAINTENANCE" ]]; then
        # A copy that is there now is older than what the old version has written since.
        set_aside "$DUMP"
        echo 'EmailSquire is being upgraded. Only emailsquire-setup --upgrade may remove this file.' > "$MAINTENANCE"
        sync "$MAINTENANCE" "${MAINTENANCE%/*}"
    fi
    for unit in "${TIMERS[@]}"; do if is_running "$unit"; then timers+=("$unit"); fi; done
    if ((${#timers[@]} > 0)); then run 'Stopping the timers' limited systemctl stop "${timers[@]}"; fi
    wait_for_jobs
    for unit in emailsquire-fpm.service emailsquire-queue.service; do
        state="$(show_unit ActiveState "$unit")" || state=''
        if [[ "$state" == inactive || "$state" == failed ]]; then continue; fi
        # The worker finishes the mail that it is sending, for which systemd gives it 90 seconds.
        run "Stopping $unit" timeout --kill-after=5 120 systemctl stop "$unit"
    done
}

# They move mail or keys, so none is ever stopped in the middle. With the marker and without the timers no other one begins.
wait_for_jobs() {
    local deadline=$((SECONDS + JOBS_LIMIT)) unit state busy said=''
    while true; do
        busy=()
        for unit in "${JOBS[@]}"; do
            state="$(show_unit ActiveState "$unit")" || state=unknown
            if [[ "$state" != inactive && "$state" != failed ]]; then busy+=("$unit"); fi
        done
        if ((${#busy[@]} == 0)); then return 0; fi
        if ((SECONDS >= deadline)); then
            die "This background job did not end within $JOBS_LIMIT seconds: $(joined "${busy[@]}"). Setup does not stop it, because it may be moving mail. See what it does: journalctl -u ${busy[0]}"
        fi
        if [[ "$said" != "${busy[*]}" ]]; then say "Waiting until this background job has ended, at most $JOBS_LIMIT seconds: $(joined "${busy[@]}")"; fi
        said="${busy[*]}"
        sleep 1
    done
}

dump_file() { printf '%s/emailsquire.sql' "$DUMP"; }
# is_complete FILE: mariadb-dump has written its last line.
is_complete() { [[ -f "$1" && ! -L "$1" && "$(tail -n 1 -- "$1")" == '-- Dump completed'* ]]; }

# set_aside DIRECTORY: the copy of an earlier upgrade to the same version gets the time at which it was made as part of
# its name.
set_aside() {
    local made="$1" name number=1
    if [[ ! -e "$1" && ! -L "$1" ]]; then return 0; fi
    if [[ -f "$1/emailsquire.sql" ]]; then made="$1/emailsquire.sql"; fi
    made="$1-$(date -r "$made" +%Y%m%d-%H%M%S)"
    name="$made"
    while [[ -e "$name" || -L "$name" ]]; do
        number=$((number + 1))
        name="$made-$number"
    done
    mv -T -- "$1" "$name"
    say "The copy of the database from an earlier upgrade is now in $name"
}

# dump_schema DIRECTORY: copies the app's database there, unless this upgrade has done so already. The file has its
# name only when it is complete.
dump_schema() {
    local file="$1/emailsquire.sql"
    if is_complete "$file"; then
        say "Keeping the copy of the database in $file"
        return 0
    fi
    [[ -d "$BACKUP_ROOT" ]] || install -d -o root -g root -m 0700 "$BACKUP_ROOT"
    # It can only be something that was cut off afterwards.
    if [[ -e "$file" ]]; then set_aside "$1"; fi
    install -d -o root -g root -m 0700 "$1"
    rm -f "$file.new"
    run "Copying the database $APP_SCHEMA to $file" write_dump "$file.new"
    is_complete "$file.new" || die "The copy of the database is not complete, although mariadb-dump said nothing. Is there room in $BACKUP_ROOT?"
    sync "$file.new"
    mv -T "$file.new" "$file"
    sync "$1" "$BACKUP_ROOT"
}
# With --databases the copy also makes the database itself, with its character set and collation.
write_dump() {
    umask 077
    timeout --kill-after=10 "$DUMP_LIMIT" mariadb-dump --no-defaults --protocol=socket --socket=/run/mysqld/mysqld.sock --user=root \
        --default-character-set=utf8mb4 --single-transaction --routines --triggers --events --databases "$APP_SCHEMA" > "$1"
}

# restore_schema DIRECTORY: the app's database becomes what it was. What the accounts may do in its tables stays:
# MariaDB keeps that by name. No other database is touched. No time limit, because half of it would be of no use.
restore_schema() {
    is_complete "$1/emailsquire.sql" || die "$1/emailsquire.sql is missing or not complete, so the database was not touched."
    set_migration running
    run "Putting the database $APP_SCHEMA back from $1/emailsquire.sql" load_dump "$1/emailsquire.sql"
    set_migration none
}
load_dump() { db -e "DROP DATABASE IF EXISTS $APP_SCHEMA" && db < "$1"; }

# Those of modules as well. MariaDB keeps what a migration has done until it is stopped, so after that only the copy helps.
upgrade_tables() {
    if [[ "$MIGRATION" == 'done' ]]; then return 0; fi
    set_migration running
    run "Changing the tables in $APP_SCHEMA" artisan_root migrate --database=migrator --force
    run 'Giving the MariaDB accounts what the new tables need' artisan_root emailsquire:grants --database=migrator --apply
    take_back_update
    set_migration 'done'
}

# ---------------------------------------------------------------------------------------------------
# The end

# start_units UNIT...: prints those that do not run then.
start_units() {
    local code=0
    WANTED=("$@") ONLY_RUNNING=()
    if (($# == 0)); then return 0; fi
    (timeout --kill-after=5 120 systemctl start "$@") >> "$LOG_FILE" 2>&1 || code=$?
    failing_units
}

start_new_version() {
    local unit units=("${RAN[@]}") new=() own failing
    if [[ "$WAY" == on ]]; then
        # Before the marker goes, see the top of this file.
        state_set upgrade_open yes
        OPEN=yes
        # step_units has written them down. One that a stopped run has enabled already is not missing any more.
        own=" $(state_get units) "
        for unit in "${SERVICES[@]}"; do
            if [[ "$own" != *" $unit "* || " ${RAN[*]} " == *" $unit "* || -v "UNITS_OFF[$unit]" ]]; then continue; fi
            if [[ "$unit" != "$PURGE_TIMER" ]] || ! keeps_purge_off; then new+=("$unit"); fi
        done
    fi
    if [[ -e "$MAINTENANCE" ]]; then
        rm -f "$MAINTENANCE"
        sync "${MAINTENANCE%/*}"
    fi
    units+=("${new[@]}")
    say "Starting EmailSquire's services: ${units[*]:-none ran before}"
    if ((${#new[@]} > 0)); then enable_units "${new[@]}" >> "$LOG_FILE" 2>&1 || die "systemd could not enable ${new[*]}. See the end of $LOG_FILE."; fi
    failing="$(start_units "${units[@]}")"
    if [[ -n "$failing" ]]; then
        die "These services did not start, or did not go on running: ${failing//$'\n'/ }
Look at journalctl -u $(head -n 1 <<< "$failing")."
    fi
    for unit in "${SERVICES[@]}"; do
        if [[ -v "UNITS_OFF[$unit]" && " ${units[*]} " != *" $unit "* ]]; then
            TODO+=("$(about_unit_off "$unit")")
        elif [[ " ${units[*]} " != *" $unit "* ]]; then
            TODO+=("$unit did not run before the upgrade, so it was not started. To start it: systemctl start $unit")
        fi
    done
}

record_upgrade() {
    units_are_on
    if [[ "$WAY" == back ]]; then
        end_state state "$WAS" migration "$OLD_MIGRATION"
        return 0
    fi
    # What its owner turns off from here on stays off.
    end_state schema_created 0 takes_over yes running "$(running_version)" version "$(version_of "$RELEASE_DIR")" state tarball
}

# The newest ones stay, and always that of this upgrade.
prune_dumps() {
    local file number=0
    while IFS= read -r file; do
        number=$((number + 1))
        if ((number <= KEPT_DUMPS)) || [[ "$file" == "$(dump_file)" ]]; then continue; fi
        rm -f -- "$file"
        # Unless there is something else in it.
        rmdir -- "${file%/*}" 2> /dev/null || true
        say "Removed an old copy of the database: $file"
    done < <(find "$BACKUP_ROOT" -mindepth 2 -maxdepth 2 -type f -path "$BACKUP_ROOT/upgrade-*/emailsquire.sql" -printf '%T@ %p\n' 2> /dev/null | sort -rn | sed 's/^[^ ]* //')
}

say_upgraded() {
    local version
    version="$(version_of "$RELEASE_DIR")"
    say 'Checking EmailSquire with doctor, as the user emailsquire and as root'
    if ! ask_doctor; then
        TODO+=("$DOCTOR_PROBLEM")
    else
        if [[ -n "$FAILURES" ]]; then TODO+=("doctor found something that should be fixed:"$'\n'"$FAILURES"); fi
        if [[ -n "$WARNINGS" ]]; then TODO+=("doctor warns of this:"$'\n'"$WARNINGS"); fi
    fi
    ADDRESSES="$(own_addresses)" || ADDRESSES=''
    if ! console_answers; then
        TODO+=("The console does not answer as it should. $VERIFY_PROBLEM Look at journalctl -u emailsquire-fpm and the end of /var/log/apache2/error.log.")
    fi
    todo_kept
    if [[ "$WAY" == back ]]; then
        say '' "EmailSquire runs the release $version again, as before the upgrade."
    else
        say '' "EmailSquire now runs the release $version: https://$ADMIN_HOST"
        if is_complete "$(dump_file)"; then say "The database as it was before the upgrade is in $(dump_file)"; fi
        if [[ -n "$FROM" && "$FROM" != "$RELEASE_DIR" ]]; then say "The old release is still in $(plain "$FROM"). Nothing uses it any more."; fi
    fi
    if ((${#TODO[@]} > 0)); then say '' 'Please note:' "${TODO[@]/#/  - }"; fi
}

upgrade() {
    open_log
    remove_work_dir
    say ''
    if [[ "$OPEN" != yes ]]; then
        UPGRADE_PHASE=checking
        prepare_release
        # Before the state is written: a signal may end setup right after that.
        UPGRADE_PHASE=off
        begin_upgrade
        stop_emailsquire
        if needs_copy; then
            restore_schema "$DUMP"
        elif [[ "$WAY" == on && "$MIGRATION" == none ]]; then
            dump_schema "$DUMP"
        fi
        if [[ "$WAY" == on ]]; then upgrade_tables; fi
        step_caches
        say 'Checking with doctor whether this version can run'
        if [[ "$WAY" == back ]]; then blocking_checks back; else blocking_checks; fi
        # They are compared with the release that current leads to, so that comes last.
        state_set upgrade_files yes
        FILES=yes
        step_dovecot
        step_units
    fi
    UPGRADE_PHASE=off
    switch_release
    reload_systemd
    start_new_version
    record_upgrade
    UPGRADE_PHASE='done'
    prune_dumps
    say_upgraded
}
