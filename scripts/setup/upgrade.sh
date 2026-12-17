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
#   upgrade_ran        the units that ran before, each as UNIT:HOW, where HOW is what systemctl is-enabled said: these are
#                      started afterwards, and no others but new ones. See turned_off_since.
#   upgrade_run        a new number for each run, so that commands that an earlier one has printed can tell that they are old
#   upgrade_id         the number of this stop, which the marker has as well, see below
#   upgrade_off        when everything was off in this stop, in seconds. Nothing may have started since, see started_since.
#
# migration is "none" until this upgrade changes the tables, "running" while they may be incomplete, and "done" when they
# fit the new version. And these two are added on the way:
#
#   upgrade_files      "yes" if files in /etc may be those of the new version, "back" if the old version has put its own
#                      back and was in use after that
#   upgrade_open=yes   the marker may be gone, so the new version may have written to the database. From here on the copy
#                      must never be put back.
#
# A stop begins with the marker and ends when anything may run again. The copy in upgrade_dump has everything that the old
# version ever wrote only as long as that stop goes on. So it is used only while upgrade_id has a number and the marker has
# the same one. Whatever removes the marker takes the number out of the state first, and a later run then begins a new stop
# with a new copy, also if somebody else has made a marker meanwhile.
#
# Somebody may still start EmailSquire while it has to be off, and that is not always seen. So the database is saved to a
# file of its own each time before the copy replaces it: saved-<time>.sql, beside the copy.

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
MIGRATION=none FILES='' OPEN='' ID='' OFF='' RUN=''
declare -A RAN_AS=()
# The release whose --upgrade is to be tried again, if it is not the one in upgrade_to.
AGAIN=''
# What can be in the commands that setup prints, without quotes.
SAFE_PATH='^/[A-Za-z0-9._/-]+$'
# Whether this run may start the old version again if it fails before it changes the database.
CAN_RETURN=no
# yes if this upgrade begins where an open one ended, see upgrade_from_open.
STARTS_OVER=no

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
    local entry entries unit
    WAS="$(state_get upgrade_was)" OLD_MIGRATION="$(state_get upgrade_migration)"
    FROM="$(state_get upgrade_from)" TO="$(state_get upgrade_to)" DUMP="$(state_get upgrade_dump)"
    FROM_VERSION="$(plain "$(state_get upgrade_version)")"
    [[ "$WAS" =~ ^[a-z-]*$ ]] || WAS=''
    [[ "$OLD_MIGRATION" =~ ^[a-z]*$ ]] || OLD_MIGRATION=''
    [[ "$FROM" =~ $SAFE_PATH ]] || FROM=''
    [[ "$TO" =~ $SAFE_PATH ]] || TO=''
    [[ "$DUMP" =~ ^"$BACKUP_ROOT"/upgrade-[A-Za-z0-9._-]+$ ]] || DUMP=''
    RAN=() RAN_AS=()
    read -ra entries <<< "$(state_get upgrade_ran)"
    for entry in "${entries[@]}"; do
        unit="${entry%%:*}"
        if [[ "$entry" =~ ^emailsquire-[A-Za-z0-9@_.-]+\.(service|timer):[a-z-]*$ ]]; then RAN+=("$unit") RAN_AS[$unit]="${entry#*:}"; fi
    done
    MIGRATION="$(state_get migration)" FILES="$(state_get upgrade_files)" OPEN="$(state_get upgrade_open)"
    ID="$(state_get upgrade_id)" OFF="$(state_get upgrade_off)" RUN="$(state_get upgrade_run)"
    [[ "$ID" =~ ^[0-9a-f-]*$ ]] || ID=''
    [[ "$OFF" =~ ^[0-9]*$ ]] || OFF=''
    [[ "$RUN" =~ ^[0-9a-f-]*$ ]] || RUN=''
}
new_number() { printf '%s-%08x' "$(date +%s)" "$SRANDOM"; }
# The number in the marker, or nothing if setup has not made it.
marker_id() { if [[ ! -L "$MAINTENANCE" ]]; then value_in "$MAINTENANCE" upgrade_id; fi; }
# The stop that the state tells of still goes on, and with it the copy is good.
marker_is_ours() { [[ -n "$ID" && "$(marker_id)" == "$ID" ]]; }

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
    if [[ -n "$FROM" && ! "$FROM" =~ $SAFE_PATH ]]; then
        refuse "The installed release is in '$(plain "$FROM")'. Setup prints commands with that name when an upgrade fails, so it must not have other characters than letters, digits and . _ - /. Give the directory another name, let $CURRENT_LINK lead there, and run the upgrade again."
    fi
    if [[ -n "$FROM" ]]; then FROM_VERSION="$(version_of "$FROM")"; else FROM_VERSION="$(plain "$(state_get version)")"; fi
    TO="$RELEASE_DIR" DUMP="$BACKUP_ROOT/upgrade-$(version_of "$RELEASE_DIR")" CAN_RETURN=yes
    if [[ -n "$FROM" && "$FROM" != "$TO" ]] && is_older_than "$FROM"; then
        refuse "This release, $(version_of "$TO"), is older than the installed one, $FROM_VERSION in $(plain "$FROM"). An older version cannot use the database of a newer one."
    fi
    if [[ "$FROM" == "$TO" && ! -e "$MAINTENANCE" ]] && is_up_to_date; then
        say "EmailSquire on this server has this release already, $FROM_VERSION, and its database is up to date. There is nothing to upgrade.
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
    local since=''
    read_upgrade
    if [[ -z "$TO" || -z "$DUMP" || ! "$MIGRATION" =~ ^(none|running|done)$ || ( "$MIGRATION" != none && "$OPEN" != yes && ( -z "$ID" || -z "$OFF" ) ) ]]; then
        refuse "$STATE_FILE says that an upgrade has not finished, but not which one, so setup cannot continue it. Copies of the database are in $BACKUP_ROOT."
    fi
    NOTHING_CHANGED+=" $(what_runs)"
    if [[ -L "$MAINTENANCE" || ( -e "$MAINTENANCE" && ! -f "$MAINTENANCE" ) ]]; then
        refuse "$MAINTENANCE is not a file that setup has made. Look at what it is, and remove it when nobody needs it."
    elif [[ "$OPEN" == yes && "$RELEASE_DIR" != "$TO" ]]; then
        # The way back of the new upgrade leads there, so it has to be there.
        if [[ ! -d "$TO" ]] || is_older_than "$TO" || [[ "$(version_of "$RELEASE_DIR")" == "$(version_of "$TO")" ]]; then
            refuse "$(unfinished_upgrade)"
        fi
        upgrade_from_open
    elif [[ "$OPEN" == yes ]]; then
        :
    elif [[ "$RELEASE_DIR" == "$FROM" && "$FROM" != "$TO" ]]; then
        WAY=back
    elif [[ "$RELEASE_DIR" != "$TO" && -n "$FROM" ]] && is_older_than "$FROM"; then
        refuse "This release, $(version_of "$RELEASE_DIR"), is older than $(from_name), which the upgrade came from.
$(unfinished_upgrade)"
    fi
    if [[ "$WAY" == on && "$RELEASE_DIR" =~ $SAFE_PATH ]]; then AGAIN="$RELEASE_DIR"; fi
    find_other_units || refuse "$NO_UNITS"
    since="$(started_since)"
    if [[ "$OPEN" == yes || "$MIGRATION" == none ]]; then
        if [[ -e "$MAINTENANCE" && -z "$(marker_id)" ]]; then
            note "Somebody else has made $MAINTENANCE, which keeps EmailSquire off. The upgrade goes on nevertheless, and at its end that file is gone and EmailSquire runs."
        fi
        # The copy lacks what that has written, so stop_emailsquire begins a new stop.
        if [[ -n "$since" ]]; then ID=''; fi
        if [[ "$OPEN" != yes && "$FILES" != yes && "$(realpath -m "$CURRENT_LINK")" == "${FROM:-$(realpath -m "$CURRENT_LINK")}" ]]; then CAN_RETURN=yes; fi
    elif [[ -n "$since" ]]; then
        refuse "An upgrade has begun to change the database, but $MAINTENANCE, which keeps EmailSquire off until it is finished, was removed, and $since was started after that. Setup did not do either. The copy of the database from before the upgrade lacks what was written since: $(dump_file)
Setup does not decide whether that may be lost. If it may be lost, put the file back and run the upgrade again:
    $(put_marker_back)
Before setup puts that copy back, it saves the database as it is now, in a file beside it."
    elif [[ ! -e "$MAINTENANCE" ]]; then
        refuse "An upgrade has begun to change the database, and $MAINTENANCE, which keeps EmailSquire off until it is finished, is missing. Setup did not remove it. If EmailSquire has not run since, put it back and run the upgrade again:
    $(put_marker_back)
If it has run, the copy of the database from before the upgrade lacks what was written since: $(dump_file)"
    fi
    # If somebody else has made the marker, stop_emailsquire writes the number into it.
    if needs_copy && ! is_complete "$(dump_file)"; then
        refuse "The last run was stopped while it changed the tables of the database $APP_SCHEMA, so they may be incomplete, and $(dump_file), the copy from before the upgrade, is missing or not complete. Put it back there from your own backups, then run the upgrade again."
    fi
    NOTHING_CHANGED+=$'\n'"$(how_to_go_on)"
}
# The upgrade to TO is open: its version may have written to the database, so the copy from before it is of no use any more,
# and no way back may lead further back than TO. A newer release begins an upgrade of its own there, with a new stop and a
# new copy, as if the open one had finished. What ran before that one, and what its owner has turned off since, still counts.
upgrade_from_open() {
    FROM="$TO" FROM_VERSION="$(version_of "$TO")" TO="$RELEASE_DIR" DUMP="$BACKUP_ROOT/upgrade-$(version_of "$RELEASE_DIR")"
    WAS=tarball OLD_MIGRATION='done' MIGRATION=none FILES='' OPEN='' ID='' OFF='' STARTS_OVER=yes
}
# The second line says that what has run until now may be lost. Otherwise setup would refuse again.
put_marker_back() { echo "(echo upgrade_id=$ID; echo upgrade_accepted=$(date +%s)) > $MAINTENANCE"; }
# Prints a unit of EmailSquire that was started while everything had to be off, if systemd still knows of one.
started_since() {
    local unit started accepted=0
    if [[ -z "$OFF" ]]; then return 0; fi
    if marker_is_ours; then accepted="$(value_in "$MAINTENANCE" upgrade_accepted)"; fi
    [[ "$accepted" =~ ^[0-9]+$ ]] || accepted=0
    for unit in "${SERVICES[@]}" "${JOBS[@]}" "${OTHER_UNITS[@]}" "${OTHER_JOBS[@]}"; do
        started="$(limited systemctl show --timestamp=unix --property=InactiveExitTimestamp --value -- "$unit")" || started=''
        if [[ "$started" =~ ^@([0-9]+)$ ]] && ((BASH_REMATCH[1] > OFF && BASH_REMATCH[1] > accepted)); then
            echo "$unit"
            return 0
        fi
    done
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
    if needs_copy; then
        check_room
    elif [[ "$OPEN" != yes && "$WAY" == on && "$MIGRATION" == none ]] && ! { marker_is_ours && is_complete "$(dump_file)"; }; then
        check_room
    fi
}

# For the copy, or for the file in which the database is saved before the copy is put back. Both are text. That is hardly
# ever larger than the tables, but it can be if they have many quotes and line ends.
check_room() {
    local bytes free place="$BACKUP_ROOT"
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
    if [[ "$(state_get state)" == upgrading ]]; then say "$(what_runs)" ''; fi
    if [[ "$OPEN" == yes ]]; then
        say "Plan: finish the upgrade to $version. Only its services have to be started."
    elif [[ "$WAY" == back ]]; then
        say "Plan: go back to $version. The upgrade to $(version_of "$TO") has not finished."
        if needs_copy; then say "  The database $APP_SCHEMA is saved as it is now, and becomes again what it was before the upgrade, from $(dump_file)"; fi
        if [[ "$FILES" == yes ]]; then say '  The files that setup wrote for the new version become those of this one again.'; fi
    else
        from=''
        if [[ -n "$FROM_VERSION" && "$FROM_VERSION" != "$version" ]]; then from="from $FROM_VERSION "; fi
        say "Plan: upgrade EmailSquire ${from}to $version."
        say "  Installed release:  ${FROM:-none that could be found}" "  New release:        $RELEASE_DIR"
        if [[ "$STARTS_OVER" == yes ]]; then
            say "  The upgrade to $FROM_VERSION has not finished, but that version may have written to the database. This upgrade begins there, with a new copy, and a way back leads to $FROM_VERSION."
        fi
        if needs_copy; then
            say "  The last run was stopped while it changed the database, so that is saved as it is now, and becomes again what it was before: $(dump_file)"
        elif ((${#MISSING_MIGRATIONS[@]} > 0)); then
            say '  Changes of the database:' "${MISSING_MIGRATIONS[@]/#/    }"
        fi
        say ''
        if anything_runs; then
            say 'Check the new release while the installed one goes on running.' \
                'Then stop EmailSquire: its console, its queue and its timers. A background job that is at work is waited for. Mail goes on as before.'
        else
            say 'Check the new release. EmailSquire does not run now, and stays off until the upgrade is done. Mail goes on as before.'
        fi
        say "Copy the database $APP_SCHEMA to $(dump_file), then change its tables. The tables of the mail server are not changed." \
            'Update the files in /etc that setup wrote or that came with the installed release. What you have changed is kept, and the difference is shown.' \
            'Start the units that ran before, and those that are new.'
    fi
    for unit in "${SERVICES[@]}"; do
        if [[ -v "UNITS_OFF[$unit]" && ! -v "RAN_AS[$unit]" ]]; then off+=("$(about_unit_off "$unit")"); fi
    done
    choose_units
    for unit in "${LEFT[@]}"; do off+=("$(about_left_off "$unit")"); done
    if turns_on_fpm; then NOTES+=("$FPM_UNIT is not enabled. Setup enables it, because the console does not work without it."); fi
    if ((${#off[@]} > 0)); then say '' 'Leave these off:' "${off[@]/#/  - }"; fi
    if ((${#NOTES[@]} > 0)); then say '' 'Please note:' "${NOTES[@]/#/  - }"; fi
}

# ---------------------------------------------------------------------------------------------------
# Which units run, and which of them are started again

FPM_UNIT=emailsquire-fpm.service
anything_runs() { limited systemctl is-active --quiet "${SERVICES[@]}"; }
# enablement UNIT: what systemctl is-enabled says, which exits with 1 for most of it.
enablement() { limited systemctl is-enabled -- "$1" 2> /dev/null || true; }

# turned_off_since UNIT: it ran before the upgrade, and its owner has disabled or masked it since. The timer that deletes mail
# counts as turned off if anything about that has changed. PHP-FPM never does, as everywhere in setup: the console needs it.
turned_off_since() {
    local state
    if [[ "$1" == "$FPM_UNIT" ]]; then return 1; fi
    state="$(enablement "$1")"
    if [[ "$1" == "$PURGE_TIMER" ]]; then
        if keeps_purge_off || [[ -z "$state" || "$state" != "${RAN_AS[$1]}" ]]; then return 0; fi
        # With its number: in an EXIT trap, a return without one gives what the command before the trap did.
        return 1
    fi
    # One whose file was missing is disabled until setup enables it.
    if [[ "$state" == "${RAN_AS[$1]}" || " $(state_get units) " == *" $1 "* ]]; then return 1; fi
    [[ "$state" == disabled || "$state" == masked* ]]
}
# Sets START to the units that ran before and are to run again, and LEFT to those that have been turned off since.
START=() LEFT=()
choose_units() {
    local unit
    START=() LEFT=()
    for unit in "${RAN[@]}"; do
        if turned_off_since "$unit"; then LEFT+=("$unit"); else START+=("$unit"); fi
    done
}
# about_left_off UNIT: for one in LEFT.
about_left_off() {
    local state
    state="$(enablement "$1")"
    if [[ " ${SERVICES[*]} " == *" $1 "* && "$state" != enabled ]]; then
        if [[ "${UNITS_OFF[$1]:-stopped}" == stopped ]]; then UNITS_OFF[$1]="${state:-disabled}"; fi
        about_unit_off "$1"
    else
        echo "$1 is ${state:-in a state that systemd does not tell}, and was ${RAN_AS[$1]:-something else} when the upgrade began, so setup leaves it off. To turn it on: systemctl enable --now $1"
    fi
}
# Whether the new version enables PHP-FPM, as an installation does. The way back does it only if it was enabled before.
turns_on_fpm() {
    local state
    state="$(enablement "$FPM_UNIT")"
    if [[ "$state" == enabled ]]; then return 1; fi
    if [[ -v "RAN_AS[$FPM_UNIT]" ]]; then
        [[ "$WAY" == on || "${RAN_AS[$FPM_UNIT]}" == enabled ]]
    else
        [[ "$(state_get state)" != upgrading ]] && is_running "$FPM_UNIT"
    fi
}

# Says whether EmailSquire runs now. It asks for the marker and the units, because how far a run came does not tell: somebody
# may have removed the one or started the others.
what_runs() {
    local unit on=() off=() what='until the upgrade is finished or undone. Mail is not affected: Postfix, Dovecot, rspamd and the webmail go on as before.'
    choose_units
    for unit in "${SERVICES[@]}"; do
        if is_running "$unit"; then
            on+=("$unit")
        elif [[ " ${START[*]} " == *" $unit "* ]]; then
            off+=("$unit")
        fi
    done
    if [[ -e "$MAINTENANCE" ]]; then
        if ((${#on[@]} == 0)); then
            echo "EmailSquire is off: its console, its queue and its background jobs. It stays off when the server restarts as well, $what"
        else
            echo "EmailSquire is off in part. These still run: $(joined "${on[@]}"). Nothing of it starts again, also when the server restarts, $what"
        fi
    elif ((${#on[@]} == 0)); then
        echo 'EmailSquire does not run now, but nothing keeps it from starting, for example when the server restarts. Mail is not affected.'
    elif ((${#off[@]} > 0)); then
        echo "Not all of EmailSquire runs. These are off: $(joined "${off[@]}"). Mail is not affected."
    else
        echo 'EmailSquire is running.'
    fi
}

# ---------------------------------------------------------------------------------------------------
# What to do after a run that did not finish

# For a run of another kind that finds it.
refuse_unfinished() {
    read_upgrade
    NOTHING_CHANGED+=" $(what_runs)"
    refuse "$(unfinished_upgrade)"
}
unfinished_upgrade() {
    read_upgrade
    if [[ -z "$TO" ]]; then
        echo "An upgrade of EmailSquire was started and has not finished ($STATE_FILE says so). Run $RELEASE_DIR/$SETUP --upgrade to continue it."
        return 0
    fi
    printf '%s\n' "An upgrade of EmailSquire${FROM_VERSION:+ from $FROM_VERSION} to $(version_of "$TO") was started and has not finished ($STATE_FILE says so)." "$(how_to_go_on)"
}

# The old version is in use again, and only its services were not all started. Nothing of the upgrade is left but the state.
went_back() {
    [[ "$MIGRATION" == none && "$FILES" == back && -z "$ID" ]]
}

# The commands that can follow, each on a line of its own with four spaces before it.
how_to_go_on() {
    local again="${AGAIN:-$TO}" copy
    copy="$(dump_file)"
    if went_back && [[ -x "$FROM/$SETUP" ]]; then
        printf 'When the cause is fixed, finish the way back to %s:\n    %s\n' "$(from_name)" "$FROM/$SETUP --upgrade"
        if [[ -x "$again/$SETUP" ]]; then printf 'Or try the upgrade again:\n    %s\n' "$again/$SETUP --upgrade"; fi
        return 0
    fi
    if [[ "$OPEN" != yes && "$MIGRATION" != none ]] && ! is_complete "$copy"; then
        echo "The copy of the database from before the upgrade, $copy, is missing or not complete. Without it there is no way back$(if needs_copy; then echo ', and the upgrade cannot go on either'; fi)."
        echo "Put it back there from your own backups: its last line has to begin with '-- Dump completed'. Then run $again/$SETUP without --upgrade, which says how to go on."
        printf 'If you do not have it any more, keep the database as it is now before you try anything else:\n    %s\n' \
            "(umask 077 && mariadb-dump --databases $APP_SCHEMA > $BACKUP_ROOT/emailsquire-now.sql)"
        if needs_copy; then return 0; fi
    fi
    if [[ -x "$again/$SETUP" ]]; then
        printf 'When the cause is fixed, try again:\n    %s\n' "$again/$SETUP --upgrade"
    else
        echo "$again, the new release, is not there any more. Extract its archive there again, then run $again/$SETUP --upgrade"
    fi
    if [[ "$OPEN" == yes ]]; then
        echo "There is no way back to $(from_name) any more: the new version may have written to the database. A newer release can take over: extract it beside this one and run its --upgrade."
    elif [[ -z "$FROM" || "$FROM" == "$TO" ]]; then
        echo 'There is no older release to go back to.'
        if [[ -n "$ID" ]] && is_complete "$copy"; then echo "The database as it was before is in $copy"; fi
    elif [[ "$MIGRATION" != none ]] && ! is_complete "$copy"; then
        :
    elif [[ "$FROM" =~ ^/opt/emailsquire/releases/[A-Za-z0-9._-]+$ && -x "$FROM/$SETUP" ]]; then
        printf 'Or go back to %s%s:\n    %s\n' "$(from_name)" "$(with_database)" "$FROM/$SETUP --upgrade"
    else
        printf 'Or go back to %s%s. Run these commands as root, all of them together and as they are. Each one runs only if those before it have worked, and the first one stops if they do not fit any more:\n' "$(from_name)" "$(with_database)"
        go_back_by_hand
    fi
}
with_database() { if [[ "$MIGRATION" != none ]]; then printf ', with the database as it was before the upgrade'; fi; }

# The old release has no emailsquire-setup that could do it. Somebody may use these commands again after they have stopped in
# the middle, or much later, when they would replace a database that is in use. So the first one is a check, and the state is
# taken away before the marker: without that line EmailSquire may have run, and the check refuses.
go_back_by_hand() {
    local commands=() command reload=no directory start
    start="$(start_command)"
    if [[ "$MIGRATION" != none ]]; then
        # A run of setup that finds a half-restored database must not take it for one that is done.
        if [[ "$MIGRATION" != running ]]; then commands+=("sed -i 's/^migration=.*/migration=running/' $STATE_FILE"); fi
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
    if [[ -n "$start" ]]; then commands+=("$start"); fi
    check_before_going_back "$start"
    printf '    %s &&\n' "${commands[@]:0:${#commands[@]}-1}"
    printf '    %s\n' "${commands[-1]}"
}
# start_command: prints the command that starts what ran before. It asks systemd again when it is used, so it starts nothing
# that has been disabled or masked by then. See turned_off_since.
start_command() {
    local unit state states=() text='systemctl start'
    local -A with_state=()
    choose_units
    if ((${#START[@]} == 0)); then return 0; fi
    for unit in "${START[@]}"; do
        state="$(enablement "$unit")"
        if [[ "$unit" != "$FPM_UNIT" && "$state" =~ ^(enabled|enabled-runtime|linked|linked-runtime|disabled|static|indirect)$ ]]; then
            if [[ ! -v "with_state[$state]" ]]; then states+=("$state"); fi
            with_state[$state]+=" $unit"
        else
            text+=" $unit"
        fi
    done
    for state in "${states[@]}"; do
        # No quotes, because the check has this command in some.
        text+=" \$(systemctl list-unit-files --state=$state --no-legend${with_state[$state]} | sed s/\\ .\\*//)"
    done
    echo "$text"
}
# check_before_going_back START: prints the first of the commands. It lets the others run only if this upgrade is unfinished,
# no run of setup has gone on with it since, and what is needed is there. Otherwise it says what to do.
check_before_going_back() {
    local start="$1" own again="${AGAIN:-$TO}/$SETUP" lines=()
    own="$(marker_id)"
    own="${own:-$ID}"
    lines=("(no() { printf '%s\\n' \"\$@\" >&2; exit 1; }"
        " if grep -qsx state=upgrading $STATE_FILE; then"
        "   grep -qsx upgrade_run=$RUN $STATE_FILE || no 'Nothing was changed: the upgrade has gone on since these commands were printed, or it is another one. This prints those that fit now:' '    $again --dry-run'")
    if [[ "$MIGRATION" != none ]]; then
        lines+=("   grep -qsx upgrade_id=$ID $MAINTENANCE || no 'Nothing was changed: $MAINTENANCE, which keeps EmailSquire off, is missing or was made by somebody else. The copy of the database lacks what EmailSquire has written since. If it has not run, or if that may be lost, put the file back and begin again:' '    $(put_marker_back)'"
            "   systemctl is-active ${SERVICES[*]} ${JOBS[*]} | grep -qvxE 'inactive|failed' && no 'Nothing was changed: some of EmailSquire runs, or one of its background jobs is at work. Stop EmailSquire, wait until systemctl list-units --state=active,activating emailsquire-\\* shows nothing, and begin again:' '    systemctl stop ${SERVICES[*]}'"
            "   tail -n 1 $(dump_file) 2> /dev/null | grep -q '^-- Dump completed' || no 'Nothing was changed: the copy of the database, $(dump_file), is missing or not complete. Put it back from your own backups and begin again.'"
            "   there=\$(mariadb -NBe \"SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '$APP_SCHEMA'\") || no 'Nothing was changed: MariaDB did not answer. Look at journalctl -u mariadb, then begin again.'"
            "   if [ \"\$there\" != 0 ]; then"
            "     saved=$DUMP/saved-\$(date +%Y%m%d-%H%M%S-%N).sql"
            "     [ \$(df --output=avail -B 1 $DUMP | tail -n 1) -gt \$((2 * \$(stat -c %s $(dump_file)) + 16777216)) ] || no 'Nothing was changed: there may not be enough room in $BACKUP_ROOT to save the database as it is now. Make room there and begin again.'"
            "     (umask 077 && ${DUMP_COMMAND[*]} $APP_SCHEMA > \$saved.new) && tail -n 1 \$saved.new | grep -q '^-- Dump completed' && sync \$saved.new && mv -T \$saved.new \$saved && sync $DUMP || { rm -f \$saved.new; no 'Nothing was changed: the database as it is now could not be saved, and without that it is not replaced. See what is said above, and begin again.'; }"
            "   fi"
            "   kept=\$(ls -1 $DUMP/saved-*.sql 2> /dev/null | sed 's/^/    /')"
            "   [ -z \"\$kept\" ] || printf '%s\\n' 'The database was saved as it was each time before the copy was put back. If anything was written since that copy was made, it is in here:' \"\$kept\"")
    fi
    if [[ -n "$own" ]]; then
        lines+=(" elif grep -qsx upgrade_id=$own $MAINTENANCE; then"
            "   no 'An earlier run of these commands was stopped before its last commands. They finish it:' '    rm -f $MAINTENANCE${start:+ && $start}'")
    fi
    lines+=(" else"
        "   no 'Nothing was changed: this upgrade is over. If something of EmailSquire should run and did not start:' '    ${start:-systemctl list-units --all emailsquire-\\*}'"
        " fi; true) &&")
    printf '    %s\n' "${lines[@]}"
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
    local text=''
    [[ "$UPGRADE_PHASE" == off ]] || return 0
    UPGRADE_PHASE='done'
    trap '' INT TERM HUP
    if [[ -n "$DUMP" ]]; then rm -f -- "$(dump_file).new" "$DUMP"/saved-*.new; fi
    if [[ "$(state_get state)" != upgrading ]]; then
        # A signal has come just before the first change or just after the last one.
        if [[ "$OPEN" == yes ]]; then
            text="The upgrade to $(version_of "$TO") is complete. "
        elif [[ "$WAY" == back ]]; then
            text="$(from_name) is in use again. "
        else
            text='The upgrade was stopped before it changed anything. '
        fi
        complain '' "$text$(what_runs)"
        say_saved "$DUMP" >&2
        return 0
    fi
    # The signal may have come between a line of the state and the variable for it.
    read_upgrade
    if [[ "$OPEN" == yes ]]; then
        text="The upgrade to $(version_of "$TO") is complete. "
    elif [[ "$CAN_RETURN" == yes && "$MIGRATION" == none && "$FILES" != yes ]]; then
        start_old_version
        return 0
    elif went_back; then
        text="$(from_name) is in use again, with what it had before the upgrade. "
    fi
    complain '' "$text$(what_runs)" "$(how_to_go_on)"
    say_saved "$DUMP" >&2
}
# Nothing that it uses was changed.
start_old_version() {
    local failing left=''
    if ! let_it_run; then
        complain '' "The upgrade was stopped before it changed the database, but $STATE_FILE could not be written, so $(from_name) was not started again. $(what_runs)" "$(how_to_go_on)"
        return 0
    fi
    rmdir -- "$DUMP" 2> /dev/null
    choose_units
    failing="$(start_units "${START[@]}")"
    end_state state "$WAS" migration "$OLD_MIGRATION"
    if ((${#LEFT[@]} > 0)); then left=" These stay off, because they have been turned off since the upgrade began: $(joined "${LEFT[@]}")."; fi
    if ((${#START[@]} == 0)); then
        complain '' "The upgrade was stopped before it changed the database. $(from_name) is in use again. None of its services was started.$left"
    elif [[ -z "$failing" ]]; then
        complain '' "The upgrade was stopped before it changed the database, and $(from_name) is running again as before.$left"
    else
        complain '' "The upgrade was stopped before it changed the database. $(from_name) is in use again, but these did not start: ${failing//$'\n'/ }$left
Look at journalctl -u $(head -n 1 <<< "$failing")"
    fi
    # An earlier run may have saved the database before it put the copy back.
    say_saved "$DUMP" >&2
}

# let_it_run [KEY VALUE...]: takes the marker away, so that EmailSquire can run. First the state says that the copy of the
# database is out of date from here on, see the top of this file, and these KEYs as well.
let_it_run() {
    state_set upgrade_id '' "$@" || return 1
    ID=''
    rm -f "$MAINTENANCE" && sync "${MAINTENANCE%/*}"
}

# ---------------------------------------------------------------------------------------------------
# Before anything is stopped

# The new release gets its links and is checked. The installed one does not notice.
prepare_release() {
    link_release
    # What recover_pending and look_at_unfinished have added stays true.
    NOTHING_CHANGED="${NOTHING_CHANGED/"othing was changed."/"othing else was changed than in $RELEASE_DIR itself and in its caches."}"
    if [[ "$(state_get state)" != upgrading ]] && anything_runs; then NOTHING_CHANGED+=" $(from_name) goes on running."; fi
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
    local opened=()
    RUN="$(new_number)"
    if [[ "$(state_get state)" != upgrading || "$STARTS_OVER" == yes ]]; then
        # Until these lines are written, a run that is stopped leaves the open upgrade as it was. The version that it has
        # opened is the installed one from then on.
        if [[ "$STARTS_OVER" == yes ]]; then opened=(version "$FROM_VERSION"); else RAN=() RAN_AS=(); fi
        note_running
        state_set state upgrading migration none upgrade_was "$WAS" upgrade_migration "$OLD_MIGRATION" upgrade_from "$FROM" \
            upgrade_version "$FROM_VERSION" upgrade_to "$TO" upgrade_dump "$DUMP" upgrade_ran "$(units_that_ran)" \
            upgrade_files '' upgrade_open '' upgrade_id '' upgrade_off '' upgrade_run "$RUN" "${opened[@]}"
        STARTS_OVER=no
    elif [[ "$WAY" == on && "$RELEASE_DIR" != "$TO" ]]; then
        # The tables of that one are not those of this one.
        if [[ "$MIGRATION" != none ]]; then MIGRATION=running; fi
        state_set upgrade_to "$RELEASE_DIR" migration "$MIGRATION" upgrade_run "$RUN"
        TO="$RELEASE_DIR"
    else
        state_set upgrade_run "$RUN"
    fi
}
# Adds to RAN what runs now, with how it is enabled. A unit that is there already keeps what was noted.
note_running() {
    local unit state
    for unit in "${SERVICES[@]}" "${OTHER_UNITS[@]}"; do
        # See keeps_purge_off: without its files it could delete nothing.
        if [[ -v "RAN_AS[$unit]" ]] || { [[ "$unit" == "$PURGE_TIMER" ]] && keeps_purge_off; }; then continue; fi
        state="$(show_unit ActiveState "$unit")" || state=''
        case "$state" in active | activating | reloading | deactivating) RAN+=("$unit") RAN_AS[$unit]="$(enablement "$unit")" ;; esac
    done
}
units_that_ran() {
    local unit text=''
    for unit in "${RAN[@]}"; do text+="${text:+ }$unit:${RAN_AS[$unit]}"; done
    printf '%s' "$text"
}

# Sets OTHER_UNITS and OTHER_JOBS to the services and timers of EmailSquire that this release does not have: another release
# had them, or they belong to a module or to the owner. They could use the database as well. Those that have one job and end
# are in OTHER_JOBS.
OTHER_UNITS=() OTHER_JOBS=()
NO_UNITS='systemd did not say which units of EmailSquire there are. Try: systemctl list-unit-files'
find_other_units() {
    local listed unit names=('emailsquire-*.service' 'emailsquire-*.timer')
    OTHER_UNITS=() OTHER_JOBS=()
    # The second one also has those that are made from a template.
    listed="$(limited systemctl list-unit-files --plain --no-legend "${names[@]}" \
        && limited systemctl list-units --plain --no-legend "${names[@]}")" || return 1
    while read -r unit; do
        if [[ -z "$unit" ]]; then continue; fi
        if [[ -e "$RELEASE_DIR/deploy/systemd/$unit" || " ${SERVICES[*]} ${JOBS[*]} " == *" $unit "* ]]; then continue; fi
        if [[ "$unit" == *.service && "$(show_unit Type "$unit" 2> /dev/null || true)" == oneshot ]]; then OTHER_JOBS+=("$unit"); else OTHER_UNITS+=("$unit"); fi
    done < <(awk '$2 !~ /^(masked|alias|not-found)/ && $1 ~ /^emailsquire-[A-Za-z0-9@_.-]+$/ && !seen[$1]++ { print $1 }' <<< "$listed")
}

# ---------------------------------------------------------------------------------------------------
# While EmailSquire is off

# The marker keeps units from starting, and does nothing to those that run.
stop_emailsquire() {
    local unit units=() timers=() services=() state
    if anything_runs; then say 'Stopping EmailSquire. Mail goes on as before.'; else say 'Keeping EmailSquire off. Mail goes on as before.'; fi
    # Those of older releases and those that the owner has written do not know the marker yet.
    add_conditions
    for unit in "${OTHER_UNITS[@]}" "${OTHER_JOBS[@]}"; do
        units+=("$unit")
        ensure_maintenance_condition "$unit"
    done
    if ((${#units[@]} > 0)); then run 'Telling systemd about the units' limited systemctl daemon-reload; fi
    mapfile -t -O "${#units[@]}" units < <(stopping_units)
    for unit in "${units[@]}"; do
        if ! stops_for_maintenance "$unit"; then
            die "The unit $unit would also start during the upgrade, because something takes back ConditionPathExists=!$MAINTENANCE. Look at: systemctl cat $unit"
        fi
    done
    if marker_is_ours; then
        :
    elif [[ "$MIGRATION" == none ]]; then
        begin_stop
    else
        # See look_at_unfinished.
        write_marker
    fi
    for unit in "${TIMERS[@]}" "${OTHER_UNITS[@]}"; do
        if [[ "$unit" == *.timer ]] && is_running "$unit"; then timers+=("$unit"); fi
    done
    if ((${#timers[@]} > 0)); then run 'Stopping the timers' limited systemctl stop "${timers[@]}"; fi
    wait_for_jobs
    for unit in "${SERVICES[@]}" "${OTHER_UNITS[@]}"; do if [[ "$unit" == *.service && "$unit" != *@.service ]]; then services+=("$unit"); fi; done
    for unit in "${services[@]}"; do
        state="$(show_unit ActiveState "$unit")" || state=''
        if [[ "$state" == inactive || "$state" == failed ]]; then continue; fi
        # The worker finishes the mail that it is sending, for which systemd gives it 90 seconds.
        run "Stopping $unit" timeout --kill-after=5 120 systemctl stop "$unit"
    done
    if [[ -z "$OFF" ]]; then
        OFF="$(date +%s)"
        state_set upgrade_off "$OFF"
    fi
}
# A new stop, see the top of this file. A copy that is there now is older than what the old version has written since. And
# what its owner has started since the last stop runs again afterwards as well.
begin_stop() {
    set_aside "$DUMP"
    note_running
    ID="$(new_number)"
    OFF=''
    state_set upgrade_id "$ID" upgrade_off '' upgrade_ran "$(units_that_ran)"
    write_marker
}
write_marker() {
    save_own "$MAINTENANCE" "EmailSquire is being upgraded. Only emailsquire-setup --upgrade may remove this file.
upgrade_id=$ID"
}

# They move mail or keys, so none is ever stopped in the middle. With the marker and without the timers no other one begins.
wait_for_jobs() {
    local deadline=$((SECONDS + JOBS_LIMIT)) unit state busy said=''
    while true; do
        busy=()
        for unit in "${JOBS[@]}" "${OTHER_JOBS[@]}"; do
            state="$(show_unit ActiveState "$unit")" || state=unknown
            # With RemainAfterExit=yes one that has ended is still called active.
            if [[ "$state" == active && "$(show_unit SubState "$unit")" == exited ]]; then continue; fi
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
    say "The copy of the database that was made earlier is now in $name"
    say_saved "$name"
}

# dump_schema DIRECTORY: copies the app's database there, unless that was done since this stop began: begin_stop has set aside
# any other copy. The file has its name only when it is complete.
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
DUMP_COMMAND=(mariadb-dump --no-defaults --protocol=socket --socket=/run/mysqld/mysqld.sock --user=root
    --default-character-set=utf8mb4 --single-transaction --routines --triggers --events --databases)
write_dump() { (umask 077 && timeout --kill-after=10 "$DUMP_LIMIT" "${DUMP_COMMAND[@]}" "$APP_SCHEMA" > "$1"); }

# save_schema DIRECTORY: saves the database as it is now in a new file there. If a stopped run has dropped it already, there
# is nothing to save.
save_schema() {
    local file exists
    db_count exists "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '$APP_SCHEMA'"
    if [[ "$exists" == 0 ]]; then return 0; fi
    rm -f -- "$1"/saved-*.new
    file="$1/saved-$(date +%Y%m%d-%H%M%S-%N).sql"
    run "Saving the database $APP_SCHEMA as it is now to $file, before it is replaced" write_dump "$file.new"
    is_complete "$file.new" || die "The database could not be saved completely to $file, although mariadb-dump said nothing, so it was not touched. Is there room in $BACKUP_ROOT?"
    sync "$file.new"
    mv -T "$file.new" "$file"
    sync "$1"
}
# say_saved DIRECTORY: names what save_schema or the printed commands have saved there.
say_saved() {
    local files=()
    mapfile -t files < <(find "$1" -maxdepth 1 -type f -name 'saved-*.sql' 2> /dev/null | sort)
    if ((${#files[@]} > 0)); then
        say 'The database was saved as it was each time before the copy was put back. If anything was written since that copy was made, it is in here:' "${files[@]/#/    }"
    fi
}

# restore_schema DIRECTORY: the app's database becomes what it was. What the accounts may do in its tables stays:
# MariaDB keeps that by name. No other database is touched. No time limit, because half of it would be of no use.
restore_schema() {
    if ! marker_is_ours || ! is_complete "$1/emailsquire.sql"; then die "$1/emailsquire.sql is missing, not complete or out of date, so the database was not touched."; fi
    save_schema "$1"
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
    local unit units=() new=() other=() enable=() own failing='' problem='' text
    if [[ "$WAY" == on ]]; then
        # step_units has written them down. One that a stopped run has enabled already is not missing any more.
        own=" $(state_get units) "
        for unit in "${SERVICES[@]}"; do
            if [[ "$own" != *" $unit "* || -v "UNITS_OFF[$unit]" ]]; then continue; fi
            if [[ "$unit" != "$PURGE_TIMER" ]] || ! keeps_purge_off; then new+=("$unit"); fi
        done
    fi
    choose_units
    for unit in "${START[@]}"; do
        if [[ " ${SERVICES[*]} " == *" $unit "* ]]; then units+=("$unit"); else other+=("$unit"); fi
    done
    enable=("${new[@]}")
    if turns_on_fpm; then enable+=("$FPM_UNIT"); fi
    # The new ones belong to what has to run from now on.
    for unit in "${new[@]}"; do
        if [[ ! -v "RAN_AS[$unit]" ]]; then RAN+=("$unit"); fi
        RAN_AS[$unit]=enabled
    done
    if [[ "$WAY" == on ]]; then let_it_run upgrade_open yes upgrade_ran "$(units_that_ran)"; OPEN=yes; else let_it_run upgrade_files back; fi
    text="$(printf '%s\n' "${START[@]}" "${new[@]}" | awk '!seen[$0]++' | paste -s -d ' ' | sed 's/^ *//; s/ *$//')"
    say "Starting EmailSquire's services: ${text:-none ran before}"
    if ((${#enable[@]} > 0)) && ! enable_units "${enable[@]}" >> "$LOG_FILE" 2>&1; then
        # What ran before does not wait for that.
        problem="systemd could not enable ${enable[*]}. See the end of $LOG_FILE."
    else
        for unit in "${new[@]}"; do if [[ " ${units[*]} " != *" $unit "* ]]; then units+=("$unit"); fi; done
        # If their owner disables one before the next run, it is not missing any more.
        units_are_on
    fi
    failing="$(start_units "${units[@]}")"
    if [[ -n "$failing" ]]; then
        problem+="${problem:+$'\n'}These services did not start, or did not go on running: ${failing//$'\n'/ }
Look at journalctl -u $(head -n 1 <<< "$failing")."
    fi
    # Those are not EmailSquire's own, and the new version may have no use for them.
    failing="$(start_units "${other[@]}")"
    if [[ -n "$failing" ]]; then TODO+=("These units ran before the upgrade and did not start again. They do not belong to this release: ${failing//$'\n'/ }"); fi
    if [[ -n "$problem" ]]; then die "$problem"; fi
    for unit in "${SERVICES[@]}"; do
        if [[ " ${units[*]} ${LEFT[*]} " == *" $unit "* ]]; then
            :
        elif [[ -v "UNITS_OFF[$unit]" ]]; then
            TODO+=("$(about_unit_off "$unit")")
        else
            TODO+=("$unit did not run before the upgrade, so it was not started. To start it: systemctl start $unit")
        fi
    done
    for unit in "${LEFT[@]}"; do TODO+=("$(about_left_off "$unit")"); done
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
        rm -f -- "$file" "${file%/*}"/saved-*.sql "${file%/*}"/saved-*.new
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
        if is_running "$FPM_UNIT"; then
            say '' "EmailSquire runs the release $version again, as before the upgrade."
        else
            say '' "EmailSquire is at the release $version again, as before the upgrade. Its console is off, as it was then."
        fi
    else
        if is_running "$FPM_UNIT"; then
            say '' "EmailSquire now runs the release $version: https://$ADMIN_HOST"
        else
            say '' "EmailSquire is now at the release $version. Its console is off, as it was before the upgrade."
        fi
        if is_complete "$(dump_file)"; then say "The database as it was before the upgrade is in $(dump_file)"; fi
        if [[ -n "$FROM" && "$FROM" != "$RELEASE_DIR" ]]; then say "The old release is still in $(plain "$FROM"). Nothing uses it any more."; fi
    fi
    if [[ "$WAY" == on ]] && site_would_change; then
        TODO+=("This release would change $SITE_CONF, which an upgrade leaves alone. To put the new one in place, run setup of this release without --upgrade: $RELEASE_DIR/$SETUP")
    fi
    say_saved "$DUMP"
    if ((${#TODO[@]} > 0)); then say '' 'Please note:' "${TODO[@]/#/  - }"; fi
}
# Whether a run without --upgrade would replace the console's site: setup has written it, and nobody has changed it since.
site_would_change() {
    local state content
    if has_foreign_link; then return 1; fi
    state="$(file_state "$SITE_CONF")" || return 1
    grep -qxF "$state" <<< "$(generated_hashes "$SITE_CONF")" || return 1
    content="$(site_conf)" || return 1
    [[ "$(printf '%s\n' "$content" | sha256sum | cut -d ' ' -f 1)" != "$state" ]]
}

upgrade() {
    open_log
    remove_work_dir
    say ''
    if [[ "$OPEN" != yes ]]; then
        UPGRADE_PHASE=checking
        prepare_release
        find_other_units || die "$NO_UNITS"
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
