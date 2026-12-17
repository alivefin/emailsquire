# shellcheck shell=bash
# shellcheck disable=SC2034,SC2153 # VALUES is used and the settings are set in lib.sh
# The last steps of emailsquire-setup: EmailSquire's own services, its certificate, the check with doctor, the
# Apache site and the first administrator. What steps.sh says about its steps is true of these as well. Nobody can
# reach the console before step_apache, so whatever fails until then leaves the server's own services as they are.

# What visitors get now, for a message about a failure.
console_state() {
    # What state the console is in then is said at the end, by leave_upgrade.
    if [[ "$UPGRADE" == yes ]]; then
        echo 'Nothing was changed in Apache.'
    elif [[ -e "$(console_site)" ]]; then
        ADDRESSES="${ADDRESSES:-$(own_addresses || true)}"
        if ! console_answers; then
            echo "Setup has changed nothing in Apache, but the console does not answer now. $VERIFY_PROBLEM"
        elif [[ -n "$CONSOLE_UNSEEN" ]]; then
            echo 'Setup has changed nothing in Apache. It could not see whether the console works now.'
        else
            echo 'Setup has changed nothing in Apache, which goes on serving the console.'
        fi
    elif [[ "$SITE_BROKEN" == yes ]]; then
        echo "The console's site is disabled, because Apache would not have started again with it. Apache goes on with its other sites as before."
    else
        echo 'The console is not served yet. Apache goes on with its other sites as before.'
    fi
}

# What setup could not do itself, for the last message.
TODO=()

# say_unread: repeated at the end, because it is easily missed here.
say_unread() {
    if [[ -n "$UNREAD_SERVICE" ]]; then
        say "$UNREAD_SERVICE may still use its old configuration, because the file that was kept was not read again. Reload it: systemctl reload $UNREAD_SERVICE"
    fi
}

# will_be FILE CONTENT: prints the hash of CONTENT if install_generated would put it in place of FILE, or that of
# FILE if the owner's stays.
will_be() {
    local state new
    state="$(file_state "$1")" || return 1
    new="$(printf '%s\n' "$2" | sha256sum | cut -d ' ' -f 1)" || return 1
    if [[ "$state" == - || "$state" == "$new" ]] || is_unmodified "$1" "$state"; then
        printf '%s' "$new"
    else
        printf '%s' "$state"
    fi
}
# copy_effective FILE CONTENT COPY: writes what FILE will be after install_generated to COPY.
copy_effective() {
    local state new
    state="$(will_be "$1" "$2")" || return 1
    new="$(printf '%s\n' "$2" | sha256sum | cut -d ' ' -f 1)" || return 1
    rm -f "$3"
    if [[ "$state" == "$new" ]]; then printf '%s\n' "$2" > "$3"; else cat "$1" > "$3"; fi
}

# ---------------------------------------------------------------------------------------------------
# The units, PHP-FPM and fail2ban
#
# All files are checked before the first one is put in place, so a release with a mistake leaves nothing behind.

# Sets INI and POOL to this release's settings for PHP.
INI='' POOL=''
check_files() {
    check_units
    # Debian's own settings first: the last one counts.
    INI="$(cat /etc/php/8.4/fpm/php.ini "$RELEASE_DIR/deploy/php/php.ini.append")" || die "$PHP_INI could not be written."
    POOL="$(< "$RELEASE_DIR/deploy/php/php-fpm.conf")"
    check_fpm "$INI" "$POOL"
}

step_units() {
    local file missing
    check_files
    say "Installing EmailSquire's units and its settings for PHP"
    install_generated "$PHP_INI" 0640 root:emailsquire < <(printf '%s\n' "$INI")
    install_generated "$FPM_CONF" 0640 root:emailsquire < <(printf '%s\n' "$POOL")
    # Before the first one is there.
    missing=("${UNITS_MISSING[@]}")
    if [[ "$ENABLE_LOG_UNIT" == yes ]]; then missing+=("$LOG_UNIT"); fi
    if keeps_purge_off; then missing+=("${PURGE_MISSING[@]}"); fi
    if ((${#missing[@]} > 0)); then state_set units "${missing[*]}"; fi
    if keeps_purge_off; then forget_purge_timer; fi
    for file in "$RELEASE_DIR"/deploy/systemd/*; do
        install_generated "/etc/systemd/system/${file##*/}" 0644 root:root < "$file"
    done
    if keeps_purge_off; then
        run 'Telling systemd about the units' limited systemctl daemon-reload
        prove_purge_is_off
    else
        reload_systemd
    fi
    add_conditions
    # fail2ban starts it from now on, and does not start at all without the log.
    if [[ "$ENABLE_LOG_UNIT" == yes ]]; then run "Enabling $LOG_UNIT" limited systemctl enable --quiet "$LOG_UNIT"; fi
    if ! as_app test -e "$LARAVEL_LOG"; then run "Creating $LARAVEL_LOG" as_app touch "$LARAVEL_LOG"; fi
    step_fail2ban
}

# If the timer's file is gone, systemd may still run the timer, and links may be left that turn it on when the files are
# back. The links have to be off the disk before that, also if the power fails in between.
forget_purge_timer() {
    local link active
    active="$(show_unit ActiveState "$PURGE_TIMER")" || active=''
    if [[ "$active" != inactive && "$active" != failed ]]; then run "Stopping $PURGE_TIMER" limited systemctl stop "$PURGE_TIMER"; fi
    forget_purge_failure
    for link in "${PURGE_LINKS[@]}"; do
        say "Removing the link $(plain "$link")"
        rm -f -- "$link"
        sync "${link%/*}"
    done
}
# A timer whose file is removed while it runs is "failed" for systemd, and stays so when the file is back. It is an error to
# reset a unit that systemd does not know, and the other one is reset nevertheless.
forget_purge_failure() { limited systemctl reset-failed "$PURGE_TIMER" "$PURGE_SERVICE" > /dev/null 2>&1 || true; }

# starters_of UNIT: prints the units that start it, as systemd has read them, also those that name it in a file of their
# own. Not the purge timer itself.
starters_of() {
    local property
    if [[ "$(show_unit LoadState "$1")" != loaded ]]; then return 0; fi
    for property in WantedBy RequiredBy UpheldBy BoundBy TriggeredBy OnSuccessOf OnFailureOf; do show_unit "$property" "$1"; done \
        | tr ' ' '\n' | { grep -vxF -e "$PURGE_TIMER" -e '' || true; } | sort -u
}
# named_in UNIT: prints the links to it and the files of other units that name it.
named_in() {
    find /etc/systemd/system /run/systemd /usr/local/lib/systemd/system /usr/lib/systemd/system \
        ! -path "/etc/systemd/system/$PURGE_TIMER" ! -path "/etc/systemd/system/$PURGE_SERVICE" \
        ! -path "/etc/systemd/system/$PURGE_TIMER.d/*" ! -path "/etc/systemd/system/$PURGE_SERVICE.d/*" \
        '(' -type l '(' -name "$1" -o -lname "$1" -o -lname "*/$1" ')' -o -type f -exec grep -qF -e "$1" '{}' ';' ')' -print 2> /dev/null || true
}
prove_purge_is_off() {
    local state active unit file found starters='' files='' removed=() undone='' what advice
    state="$(limited systemctl is-enabled "$PURGE_TIMER" 2> /dev/null)" || true
    active="$(show_unit ActiveState "$PURGE_TIMER")" || active=''
    what="systemd calls it '$(plain "${state:-unknown}")' and '$(plain "${active:-unknown}")'"
    for unit in "$PURGE_TIMER" "$PURGE_SERVICE"; do
        # While the service was there, its starters were the owner's business, and they still are.
        if [[ "$unit" == "$PURGE_SERVICE" && " ${PURGE_MISSING[*]} " != *" $unit "* ]]; then continue; fi
        found="$(starters_of "$unit")" || found='something that systemctl show does not name'
        if [[ -n "$found" ]]; then what+=", and $(plain "${found//$'\n'/, }") would start $unit"; fi
        starters+="$found"
        if [[ -n "$found" || ( "$state" == enabled* && "$unit" == "$PURGE_TIMER" ) ]]; then files+="$(named_in "$unit")"$'\n'; fi
    done
    if [[ -n "$state" && "$state" != enabled* && "$active" == inactive && -z "$starters" ]]; then return 0; fi

    # Without them nothing can be deleted, as before.
    (limited systemctl stop "$PURGE_TIMER") >> "$LOG_FILE" 2>&1 || true
    for unit in "${PURGE_MISSING[@]:-$PURGE_TIMER}"; do
        # Not one that the owner has put there since.
        file="/etc/systemd/system/$unit"
        if [[ -f "$file" && ! -L "$file" ]] && is_unmodified "$file" "$(file_state "$file")"; then
            rm -f "$file"
            removed+=("$unit")
        fi
    done
    if ((${#removed[@]} > 0)); then undone=", so setup has removed again what it had installed for it: $(joined "${removed[@]}")"; fi
    run 'Telling systemd about the units' limited systemctl daemon-reload
    forget_purge_failure
    files="$(grep . <<< "$files" | sort -u)" || files=''
    if [[ -n "$files" ]]; then
        advice="Take that out of these files, then run systemctl daemon-reload and setup again:"$'\n'"$(plain_lines <<< "$files" | sed 's/^/    /')"
    else
        advice="Run setup again. If this stays, find out what starts it: systemctl status $PURGE_TIMER; journalctl -u $PURGE_TIMER"
    fi
    die "Setup wanted to leave $PURGE_TIMER off, but $what. It deletes old mail of deleted mailboxes$undone.
$advice
$(console_state)"
}

# Each unit has to stay off during maintenance, also one that the owner has written. systemd has read them all by now.
add_conditions() {
    local unit units=()
    mapfile -t units < <(stopping_units)
    for unit in "${units[@]}"; do ensure_maintenance_condition "$unit"; done
    reload_systemd
    for unit in "${units[@]}"; do
        if ! stops_for_maintenance "$unit"; then
            TODO+=("The unit $unit would also start during an upgrade, because something takes back ConditionPathExists=!$MAINTENANCE. Look at: systemctl cat $unit")
        fi
    done
}

# stopping_units: prints this release's units that are installed and not masked, apart from LOG_UNIT.
stopping_units() {
    local unit
    for unit in "$RELEASE_DIR"/deploy/systemd/*; do
        unit="${unit##*/}"
        if [[ "$unit" != "$LOG_UNIT" && -e "/etc/systemd/system/$unit" && "$(show_unit LoadState "$unit")" != masked ]]; then
            printf '%s\n' "$unit"
        fi
    done
}

# systemd-analyze finds a wrong key as well, but says so only in its output.
check_units() {
    local out code=0
    out="$(limited systemd-analyze verify --man=no --recursive-errors=no "$RELEASE_DIR"/deploy/systemd/* 2>&1)" || code=$?
    to_log "$out"
    # It also speaks of other units that it reads on the way.
    out="$(grep -F emailsquire <<< "$out")" || out=''
    if ((code != 0)) || [[ -n "$out" ]]; then
        die "systemd would not accept the units of this release, so they were not installed:
$(excerpt "${out:-systemd-analyze verify failed with exit code $code.}")
$(console_state) When the cause is fixed, run setup again."
    fi
}

# check_fpm INI POOL: php-fpm reads what the two files will be, as the user that it runs as later.
check_fpm() {
    local out code=0
    make_work_dir
    chgrp emailsquire "$WORK_DIR"
    chmod 0750 "$WORK_DIR"
    if ! (umask 027 && copy_effective "$PHP_INI" "$1" "$WORK_DIR/php.ini" && copy_effective "$FPM_CONF" "$2" "$WORK_DIR/php-fpm.conf" \
        && chgrp emailsquire "$WORK_DIR"/php*); then
        die "The settings for PHP could not be copied for a check. $(console_state) Run setup again."
    fi
    out="$(as_app env PHP_INI_SCAN_DIR=/etc/php/8.4/fpm/conf.d timeout --kill-after=5 30 \
        /usr/sbin/php-fpm8.4 -t --fpm-config "$WORK_DIR/php-fpm.conf" -c "$WORK_DIR/php.ini" 2>&1)" || code=$?
    remove_work_dir
    out="${out//"$WORK_DIR"//etc/emailsquire}"
    to_log "$(plain_lines <<< "$out")"
    # A mistake in php.ini is not a failure for php-fpm: it ignores the rest of the file.
    if ((code != 0)) || grep -qE '^PHP:|syntax error' <<< "$out"; then
        die "PHP-FPM would not accept $FPM_CONF or $PHP_INI, so nothing was changed there:
$(excerpt "$out")
$(console_state) When the cause is fixed, run setup again."
    fi
}

# Only where it has not read the units as they are now. It never finds one whose link leads nowhere.
reload_systemd() {
    local state unit units=()
    for unit in "$RELEASE_DIR"/deploy/systemd/*; do
        if [[ -e "/etc/systemd/system/${unit##*/}" ]]; then units+=("${unit##*/}"); fi
    done
    state="$(limited systemctl show --property=LoadState,NeedDaemonReload -- "${units[@]}")" || state=not-found
    if grep -qE 'not-found|NeedDaemonReload=yes' <<< "$state"; then run 'Telling systemd about the units' limited systemctl daemon-reload; fi
}

FAIL2BAN_FILES=(filter.d/emailsquire.conf jail.d/emailsquire.conf)

# Whether setup will write one of its files for fail2ban.
changes_fail2ban() {
    local name content
    for name in "${FAIL2BAN_FILES[@]}"; do
        content="$(< "$RELEASE_DIR/deploy/fail2ban/$name")"
        if [[ "$(will_be "/etc/fail2ban/$name" "$content")" != "$(file_state "/etc/fail2ban/$name")" ]]; then return 0; fi
    done
    return 1
}

# fail2ban reads a copy of its configuration with EmailSquire's files. Sets JAILS to the number of our jails in it.
JAILS=0
check_fail2ban() {
    local name out code=0
    make_work_dir
    copy_config /etc/fail2ban "$WORK_DIR/fail2ban" filter.d jail.d 2>> "$LOG_FILE" \
        || die "The settings of fail2ban could not be copied for a check, so nothing was changed there. See the end of $LOG_FILE. $(console_state) When the cause is fixed, run setup again."
    for name in "${FAIL2BAN_FILES[@]}"; do
        copy_effective "/etc/fail2ban/$name" "$(< "$RELEASE_DIR/deploy/fail2ban/$name")" "$WORK_DIR/fail2ban/$name"
    done
    out="$(limited fail2ban-client -c "$WORK_DIR/fail2ban" -t 2>&1)" || code=$?
    JAILS="$(planned_jails "$WORK_DIR/fail2ban")"
    remove_work_dir
    if ((code != 0)); then
        die "fail2ban would not accept its configuration with EmailSquire's jail, so nothing was changed there:
$(excerpt "${out//"$WORK_DIR/fail2ban"//etc/fail2ban}")
$(console_state) When the cause is fixed, run setup again."
    fi
}

# The state "fail2ban=changed" stays until a reload is proven, so that a run that was stopped is made up for.
step_fail2ban() {
    local name code=0 changed=no before='' jails=''
    if changes_fail2ban; then changed=yes; fi
    if [[ "$changed" == no && "$(state_get fail2ban)" != changed ]]; then
        # Says which ones are kept.
        install_fail2ban_files
        if limited fail2ban-client status emailsquire > /dev/null 2>&1; then return 0; fi
        # The files can be there and the jail not: it does not start before the app's log exists, which an installation
        # by hand may not have had.
        if ! is_running fail2ban || [[ "$(planned_jails /etc/fail2ban)" == 0 ]]; then
            todo_fail2ban
            return 0
        fi
    fi

    check_fail2ban
    if is_running fail2ban; then jails="$(fail2ban_jails)"; fi
    state_set fail2ban changed
    make_work_dir
    for name in "${FAIL2BAN_FILES[@]}"; do
        if [[ -e "/etc/fail2ban/$name" || -L "/etc/fail2ban/$name" ]]; then (cd /etc/fail2ban && cp -a --parents "$name" "$WORK_DIR/"); fi
    done
    install_fail2ban_files
    if [[ -z "$jails" ]] && ! is_running fail2ban; then
        remove_work_dir
        TODO+=('fail2ban does not run, so nobody is kept from guessing passwords. Start it: systemctl enable --now fail2ban')
        state_set fail2ban 'done'
        return 0
    fi
    say 'Reloading fail2ban'
    (limited systemctl reload fail2ban) >> "$LOG_FILE" 2>&1 || code=$?
    if ((code == 0)) && within "$RELOAD_LIMIT" has_jails "$jails" "$JAILS"; then
        remove_work_dir
        state_set fail2ban 'done'
        if [[ "$JAILS" == 0 ]]; then todo_fail2ban; fi
        return 0
    fi
    # With them fail2ban might not even start again.
    undo_fail2ban_files
    remove_work_dir
    (limited systemctl reload-or-restart fail2ban) >> "$LOG_FILE" 2>&1 || true
    if ! within "$RELOAD_LIMIT" has_jails "$jails" 0; then
        before=' It does not have all the jails now that it had before: look at fail2ban-client status and systemctl status fail2ban.'
    fi
    die "fail2ban did not start EmailSquire's jail.$UNDO_TEXT$before
Look at the end of /var/log/fail2ban.log. $(console_state) When the cause is fixed, run setup again."
}

# planned_jails DIRECTORY: prints how many jails for EmailSquire this configuration of fail2ban has: 0 if the owner has
# disabled it.
planned_jails() { limited fail2ban-client -c "$1" -d 2> /dev/null | grep -cF "['add', 'emailsquire'" || true; }

install_fail2ban_files() {
    local name
    # The filter first: the jail needs it.
    for name in "${FAIL2BAN_FILES[@]}"; do
        install_generated "/etc/fail2ban/$name" 0644 root:root < "$RELEASE_DIR/deploy/fail2ban/$name"
    done
}

# Makes the files what they were before install_fail2ban_files, from the copies in WORK_DIR, and says in UNDO_TEXT
# what it did.
undo_fail2ban_files() {
    local name file old new restored=() removed=()
    for name in "${FAIL2BAN_FILES[@]}"; do
        file="/etc/fail2ban/$name"
        old="$(file_state "$WORK_DIR/$name")" new="$(file_state "$file")"
        if [[ "$old" == "$new" ]]; then continue; fi
        if [[ "$old" == - ]]; then
            rm -f "$file"
            removed+=("$file")
        else
            # It is still one of setup's own, or it would not have been replaced.
            record_generated "$file" "$old" "$new"
            cp -aT "$WORK_DIR/$name" "$file.emailsquire-new"
            mv -fT "$file.emailsquire-new" "$file"
            record_generated "$file" "$old"
            restored+=("$file")
        fi
        sync "${file%/*}"
    done
    UNDO_TEXT=''
    if ((${#restored[@]} > 0)); then UNDO_TEXT+=" The versions that were there before are put back: ${restored[*]}."; fi
    if ((${#removed[@]} > 0)); then UNDO_TEXT+=" The files that setup had added are removed again: ${removed[*]}."; fi
}

todo_fail2ban() {
    TODO+=("fail2ban does not watch EmailSquire's log, because the jail emailsquire is disabled or fail2ban does not run. Look at fail2ban-client status and /etc/fail2ban/jail.d/emailsquire.conf.")
}

# Prints the names of the jails that run, one on each line.
fail2ban_jails() { limited fail2ban-client status 2> /dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr -d ' ' | tr , '\n'; }

# has_jails JAILS OURS: all of these run, and ours as well if OURS is not 0.
has_jails() {
    local now jail
    now="$(fail2ban_jails)" || return 1
    for jail in $1; do grep -qxF "$jail" <<< "$now" || return 1; done
    if [[ "$2" != 0 ]]; then limited fail2ban-client status emailsquire > /dev/null 2>&1 || return 1; fi
}

# ---------------------------------------------------------------------------------------------------
# The certificate

# Before all other steps: Apache cannot be started with that site, and installing packages or certbot may try it.
# No record is needed for this. Without the site Apache's configuration is valid, and step_apache enables it again.
# The webmail may be down, so nothing else comes before it either.
disable_broken_site() {
    if [[ "$SITE_BROKEN" == no ]]; then return 0; fi
    say "Disabling the site $SITE_LINK, because Apache cannot start with it"
    disable_site || die "$SITE_LINK could not be disabled. See the end of $LOG_FILE, then run setup again."
    if is_running apache2; then return 0; fi
    say 'Starting Apache'
    if ! start_apache; then
        die "Apache does not start without EmailSquire's site either, so the webmail is still down. That site stays disabled. $(where_to_look apache2)
When the cause is fixed, start Apache, then run setup again: systemctl start apache2"
    fi
    say "Apache runs again with its other sites. The console is not served until setup has finished."
}

step_certificate() {
    local reason existing command="certbot certonly --apache --cert-name $ADMIN_HOST -d $ADMIN_HOST" code=0
    local -a arguments=(certonly --apache --cert-name "$ADMIN_HOST" -d "$ADMIN_HOST")
    find_certificate
    if site_is_kept; then return 0; fi
    # The preflight has looked at that one.
    if [[ -n "$CERT_FILE" ]]; then return 0; fi
    reason="$(wrong_certificate "$LIVE_CERT" "$LIVE_KEY")"
    if [[ -z "$reason" ]]; then
        say "Using the certificate in ${LIVE_CERT%/*}"
        check_renewal
        return 0
    fi

    if [[ "$ASSUME_YES" == yes ]]; then
        # Only their owner can agree to Let's Encrypt's terms.
        if ! has_certbot_account; then
            die "certbot has no account on this server yet, and with --yes setup does not agree to Let's Encrypt's terms for you. $(console_state)
Run this command once in a terminal, where certbot asks for your agreement, then run setup again:
    $command
Or use a certificate that you have: --cert=FILE --key=FILE"
        fi
        # Not `run`: what certbot says is in its own log, and the advice below is more useful than the label.
        say "Getting a certificate for $ADMIN_HOST with certbot"
        (certbot "${arguments[@]}" --non-interactive < /dev/null 9>&-) 2>&1 | plain_lines | tee -a "$LOG_FILE" || code=$?
    else
        say "Getting a certificate for $ADMIN_HOST with certbot. It may ask you for an email address and your agreement."
        # It has the terminal, and as much time as its questions take.
        (certbot "${arguments[@]}" 9>&-) || code=$?
    fi
    reason="$(wrong_certificate "$LIVE_CERT" "$LIVE_KEY")"
    if ((code != 0)) || [[ -n "$reason" ]]; then
        die "certbot got no certificate for $ADMIN_HOST (exit code $code). $(console_state)
What to look at:
  - The DNS records of $ADMIN_HOST, A and AAAA, have to lead to this server.
  - Let's Encrypt has to reach this server on port 80: look at the firewall and the router.
  - certbot's own log says what Let's Encrypt answered: /var/log/letsencrypt/letsencrypt.log
When the cause is fixed, run setup again. Let's Encrypt allows only a few failed attempts in an hour.
Or use a certificate that you have: --cert=FILE --key=FILE"
    fi
    check_renewal
}

# Apache reads a certificate only when it is started or reloaded. certbot does that after a renewal if it has Apache as
# the installer, which `certbot certonly --apache` also notes.
check_renewal() {
    local dir=/etc/letsencrypt end
    if grep -qsE '^[[:space:]]*installer[[:space:]]*=[[:space:]]*apache[[:space:]]*$' "$dir/renewal/$ADMIN_HOST.conf"; then return 0; fi
    if grep -qsE '^[^#]*hook.*apache' "$dir/cli.ini" "$dir/renewal/$ADMIN_HOST.conf" \
        || grep -rqsE '^[^#]*apache' "$dir/renewal-hooks/deploy" "$dir/renewal-hooks/post"; then return 0; fi
    end="$(limited openssl x509 -in "$LIVE_CERT" -noout -enddate)" && end="$(date -u -d "${end#notAfter=}" +%F)" || end='its last day'
    TODO+=("certbot renews the console's certificate by itself, but Apache goes on with the old one until it is reloaded, and setup found no hook of certbot that does that. If nobody does it, browsers refuse the console from $end on. This command makes certbot reload Apache after every renewal:
    printf '#!/bin/sh\nsystemctl reload apache2\n' | install -D -m 0755 /dev/stdin $dir/renewal-hooks/deploy/reload-apache")
}

# One of Let's Encrypt's staging server does not count: no browser trusts its certificates.
has_certbot_account() {
    [[ -n "$(find /etc/letsencrypt/accounts -name regr.json -not -path '*staging*' 2> /dev/null)" ]]
}

# ---------------------------------------------------------------------------------------------------
# Doctor

# Both print doctor's JSON. Its exit code is 1 if a check failed. The app user's is the one that counts, because
# the console runs as that user. But it cannot read everything that is checked, so root looks as well.
doctor_app() {
    as_app env COLUMNS=120 LINES=40 "${APP_CACHES[@]}" timeout --kill-after=5 120 \
        /usr/bin/php "$RELEASE_DIR/artisan" emailsquire:doctor --require-server --json
}
doctor_root() {
    env -i PATH="$PATH" TERM="${TERM:-dumb}" timeout --kill-after=5 120 \
        "$RELEASE_DIR/scripts/root-artisan" emailsquire:doctor --require-server --json < /dev/null
}

# judge_doctor USER CODE: reads the JSON from stdin and prints what is wrong and what doctor warns of, with "fail: "
# or "warn: " before each line. Fails if this is not the complete answer of doctor. Not Artisan: it only uses the
# list of the checks in the release.
judge_doctor() {
    # shellcheck disable=SC2016 # PHP's variables, not Bash's
    limited env -i PATH="$PATH" /usr/bin/php -d display_errors=0 -d log_errors=0 -r '
        require $argv[1]."/vendor/autoload.php";
        [, , $user, $code] = $argv;
        // The app user may not read what Postfix asks the database, so there only that check may fail.
        $accepted = $user === "app" ? ["postfix.sender_login_maps"] : [];
        $required = $user === "root" ? ["postfix.sender_login_maps", "fs.dkim_dir", "fs.dkim_selector_map"] : [];
        $rows = json_decode(stream_get_contents(STDIN), true);
        if (! is_array($rows) || ! array_is_list($rows)) { exit(2); }
        // The checks of the core come first and in this order, and after them those of modules, which can call
        // themselves anything. A check that crashed before it could say its id has the name of its class.
        foreach (App\Doctor\Doctor::CHECKS as $i => $class) {
            $class = new ReflectionClass($class);
            $id = $rows[$i]["id"] ?? null;
            if ($id !== $class->newInstanceWithoutConstructor()->id()
                && ! ($id === $class->getShortName() && ($rows[$i]["status"] ?? null) === "fail")) { exit(2); }
        }
        $seen = [];
        $failed = false;
        foreach ($rows as $row) {
            $id = $row["id"] ?? null;
            $status = $row["status"] ?? null;
            if (! is_string($id) || isset($seen[$id]) || ! in_array($status, ["ok", "warn", "fail", "skip"], true)
                || ! is_string($row["title"] ?? null) || ! (is_string($row["detail"] ?? "")) || ! is_array($row["items"] ?? [])) { exit(2); }
            $seen[$id] = $row;
            $failed = $failed || $status === "fail";
        }
        // doctor itself says with its exit code whether a check failed.
        if ((int) $code !== ($failed ? 1 : 0)) { exit(2); }
        foreach ($seen as $id => $row) {
            $kind = "warn";
            if (in_array($id, $required, true)) {
                if ($row["status"] === "ok") { continue; }
                $kind = "fail";
            } elseif ($user === "root" || in_array($id, $accepted, true)) {
                continue;
            } elseif ($row["status"] === "fail") {
                $kind = "fail";
            } elseif ($row["status"] !== "warn") {
                continue;
            }
            $text = $row["title"].($kind === $row["status"] ? "" : " (".$row["status"].", but it has to be ok)").": ".($row["detail"] ?? "no details");
            foreach ($row["items"] ?? [] as $item) { $text .= "\n  - ".(is_string($item) ? $item : "?"); }
            foreach (explode("\n", $text) as $line) { echo $kind, ": ", $line, "\n"; }
        }
    ' -- "$RELEASE_DIR" "$1" "$2" 2> /dev/null
}

# Sets FAILURES and WARNINGS to what doctor finds, as the user emailsquire and as root. Only a complete answer counts as
# one: without it, DOCTOR_PROBLEM says so and this returns 1.
FAILURES='' WARNINGS='' DOCTOR_PROBLEM=''
ask_doctor() {
    local who out code verdict
    FAILURES='' WARNINGS='' DOCTOR_PROBLEM=''
    for who in app root; do
        code=0
        out="$("doctor_$who" 2>> "$LOG_FILE")" || code=$?
        to_log "doctor as $who, exit code $code:" "$(plain_lines <<< "$out")"
        if ! verdict="$(printf '%s' "$out" | judge_doctor "$who" "$code")"; then
            DOCTOR_PROBLEM="doctor gave no complete answer (exit code $code), so setup does not know whether the installation works. Its output is at the end of $LOG_FILE."
            return 1
        fi
        verdict="$(plain_lines <<< "$verdict")"
        FAILURES+="$(sed -n 's/^fail: /    /p' <<< "$verdict")"
        if [[ "$who" == app ]]; then WARNINGS="$(sed -n 's/^warn: /    /p' <<< "$verdict")"; else continue; fi
        FAILURES+="${FAILURES:+$'\n'}"
    done
    FAILURES="${FAILURES%$'\n'}"
}

# Stops setup unless doctor finds the server as it has to be.
doctor_gate() {
    local unit
    say 'Checking the installation with doctor, as the user emailsquire and as root'
    if ! ask_doctor; then
        die "$DOCTOR_PROBLEM $(console_state)
When the cause is fixed, run setup again."
    fi
    if [[ -n "$WARNINGS" ]]; then say 'doctor warns of this, which does not stop setup:' "$WARNINGS"; fi
    if [[ -n "$FAILURES" ]]; then
        for unit in "${!UNITS_OFF[@]}"; do FAILURES+=$'\n'"    Perhaps because of this: $(about_unit_off "$unit")"; done
        die "doctor found something that has to be fixed first:
$FAILURES
$(console_state) The install guide explains each check: $INSTALL_GUIDE
When the cause is fixed, run setup again: it continues here."
    fi
}

# ---------------------------------------------------------------------------------------------------
# The services

# Prints a hash of what the services read only when they start. PHP-FPM keeps the configuration cache in memory.
running_version() {
    {
        printf '%s\n' "$RELEASE_DIR"
        cat "$PHP_INI" "$FPM_CONF" "${SERVICES[@]/#//etc/systemd/system/}" 2> /dev/null || true
        as_app cat "$(cache_dir)/config.php"
    } | sha256sum | cut -d ' ' -f 1
}

# Sets WANTED to our units without those in UNITS_OFF. ONLY_RUNNING are services that run
# although they are not enabled. They get a restart when the others do, and are not enabled. Not the timers: they could
# catch up on what they missed.
WANTED=()
ONLY_RUNNING=()
find_units() {
    local unit
    WANTED=() ONLY_RUNNING=()
    for unit in "${SERVICES[@]}"; do
        if [[ ! -v "UNITS_OFF[$unit]" ]]; then
            WANTED+=("$unit")
            continue
        fi
        TODO+=("$(about_unit_off "$unit")")
        if [[ "$unit" == *.service && "$(show_unit ActiveState "$unit")" == active ]]; then ONLY_RUNNING+=("$unit"); fi
    done
}

# Prints the units in WANTED and ONLY_RUNNING that are not active, or that started again within two seconds.
failing_units() {
    local unit state
    local -A before=()
    for unit in "${WANTED[@]}" "${ONLY_RUNNING[@]}"; do before[$unit]="$(show_unit ActiveState,MainPID "$unit")"; done
    sleep 2
    for unit in "${WANTED[@]}" "${ONLY_RUNNING[@]}"; do
        state="$(show_unit ActiveState,MainPID "$unit")"
        if [[ "$state" != "${before[$unit]}" ]] || ! grep -qx active <<< "$state"; then echo "$unit"; fi
    done
}

# From now on a unit that is off was turned off by somebody.
units_are_on() { if [[ -n "$(state_get units)" ]]; then state_set units ''; fi; }

# enable_units UNIT...: they start with the server from now on. systemctl enable does nothing for a unit without an
# [Install] section, and does not fail.
enable_units() {
    local unit state
    limited systemctl enable "$@" || return 1
    for unit in "$@"; do
        state="$(limited systemctl is-enabled "$unit" 2> /dev/null)" || true
        if [[ "$state" == static || "$state" == indirect ]]; then
            limited systemctl add-wants "$(target_of "$unit")" "$unit" || return 1
            state="$(limited systemctl is-enabled "$unit")" || true
        fi
        if [[ "$state" != enabled ]]; then
            echo "systemctl is-enabled $unit: $state"
            return 1
        fi
    done
}
# The links that enable units. systemctl disable would not be the way back: it also removes a link to a unit's own file.
enabling_links() { find /etc/systemd/system -type l '(' -name 'emailsquire-*' -o -lname '*emailsquire-*' ')' | sort; }

# Timers that were skipped during a maintenance do not start again by themselves, so each unit is started here.
step_start() {
    local unit version failing start=() idle=() links code=0 state active undone=''
    find_units
    for unit in "${WANTED[@]}"; do
        state="$(limited systemctl is-enabled "$unit" 2> /dev/null)" || true
        active="$(show_unit ActiveState "$unit")"
        if [[ "$active" == inactive || "$active" == failed ]]; then idle+=("$unit"); fi
        if [[ "$state" != enabled || "$active" != active ]]; then start+=("$unit"); fi
    done
    links="$(enabling_links)"
    version="$(running_version)"
    if ((${#start[@]} == 0)) && [[ "$(state_get running)" == "$version" ]]; then
        units_are_on
        return 0
    fi

    if [[ "$(state_get running)" != "$version" ]]; then
        say "Starting EmailSquire's services: ${WANTED[*]}"
        enable_units "${WANTED[@]}" >> "$LOG_FILE" 2>&1 || code=$?
        # The worker finishes the mail that it is sending, for which systemd gives it 90 seconds.
        if ((code == 0)); then (timeout --kill-after=5 120 systemctl restart "${WANTED[@]}" "${ONLY_RUNNING[@]}") >> "$LOG_FILE" 2>&1 || code=$?; fi
    else
        say "Starting EmailSquire's services: ${start[*]}"
        enable_units "${start[@]}" >> "$LOG_FILE" 2>&1 || code=$?
        if ((code == 0)); then (limited systemctl start "${start[@]}") >> "$LOG_FILE" 2>&1 || code=$?; fi
    fi
    failing="$(failing_units)"
    if ((code == 0)) && [[ -z "$failing" && -S "$FPM_SOCKET" ]]; then
        state_set running "$version"
        units_are_on
        return 0
    fi
    failing="${failing:-emailsquire-fpm.service}"
    # What ran before this run goes on, and what was enabled stays so.
    if ((${#idle[@]} > 0)); then
        (timeout --kill-after=5 120 systemctl stop "${idle[@]}") >> "$LOG_FILE" 2>&1 || true
        undone="Setup has stopped again what did not run before: ${idle[*]}. "
    fi
    links="$(comm -13 <(printf '%s\n' "$links") <(enabling_links))"
    if [[ -n "$links" ]]; then
        while IFS= read -r unit; do rm -f -- "$unit"; done <<< "$links"
        limited systemctl daemon-reload >> "$LOG_FILE" 2>&1 || true
        undone+='What it had enabled is not enabled any more. '
    fi
    die "These services did not start, or did not go on running: ${failing//$'\n'/ }
$undone$(console_state)
Look at journalctl -u $(head -n 1 <<< "$failing"). When the cause is fixed, run setup again."
}

# ---------------------------------------------------------------------------------------------------
# Apache

# Prints this server's own addresses as visitors use them, without loopback and link-local ones: first those that the
# console's name leads to, and IPv4 before IPv6. Another site may be bound to a loopback address.
own_addresses() {
    local own named
    own="$(limited ip -o address 2> /dev/null | awk '{ sub(/\/.*/, "", $4); print $4 }' | grep -vE '^(127\.|::1$|fe[89ab])' \
        | awk '/:/ { six = six $0 "\n"; next } { print } END { printf "%s", six }')" || return 1
    [[ -n "$own" ]] || return 1
    named="$(limited getent ahosts "$ADMIN_HOST" | awk '{ print $1 }' | sort -u)" || named=''
    { grep -xF -e "${named:-none}" <<< "$own" || true; printf '%s\n' "$own"; } | awk '!seen[$0]++'
}

# ask_console ADDRESS PATH [CURL-OPTION...]: prints what the console answers there to somebody who has not signed in.
ask_console() {
    local address="$1" path="$2"
    if [[ "$address" == *:* ]]; then address="[$address]"; fi
    curl -q --silent --noproxy '*' --connect-timeout 3 --max-time 10 --resolve "$ADMIN_HOST:443:$address" "${@:3}" \
        --header 'Accept: application/json' --write-out '\n%{http_code}' "https://$ADMIN_HOST$path" | head -c 10000
}

# EmailSquire's own 401 on one of the addresses. Every site has to be on all of them: the preflight refuses others.
#
# The owner may let only some addresses in, and this server's own may not be one of them. With the list of the install
# guide only the administrators' part is closed, so the part for mailbox owners is asked as well. If that is closed too,
# setup cannot see whether the console works: then CONSOLE_UNSEEN is the status that Apache answers with. That counts as
# an answer only if it is so on every address and everything else is as it has to be.
ADDRESSES=''
CONSOLE_ADDRESS=''
CONSOLE_UNSEEN=''
console_answers() {
    local address path answer status='' closed='' closed_address='' broken=''
    CONSOLE_UNSEEN=''
    for address in $ADDRESSES; do
        for path in /api/v1/me /api/v1/portal/me; do
            # Whether the certificate is trusted is another question: see say_finished.
            answer="$(ask_console "$address" "$path" --insecure 2> /dev/null)" || true
            status="${answer##*$'\n'}"
            if [[ "$status" == 401 && "$answer" == *'"code":"unauthenticated"'* ]]; then
                CONSOLE_ADDRESS="$address"
                return 0
            fi
            [[ "$status" == 401 || "$status" == 403 ]] || break
        done
        if [[ "$status" == 401 || "$status" == 403 ]]; then
            closed="$status" closed_address="$address"
        elif [[ "$status" =~ ^[1-9][0-9][0-9]$ ]]; then
            broken="https://$ADMIN_HOST on $address answered with the status $status, and not as EmailSquire does."
        else
            broken="There was no answer from https://$ADMIN_HOST on $address."
        fi
    done
    if [[ -n "$broken" || -z "$closed" ]]; then
        VERIFY_PROBLEM="${broken:-There is no address on which the console could be asked.}"
        return 1
    fi
    VERIFY_PROBLEM="https://$ADMIN_HOST on $closed_address answered with the status $closed, and not as EmailSquire does."
    if ! has_access_rules; then
        VERIFY_PROBLEM+=" If Apache has a rule somewhere else that keeps $closed_address out, the console may be all right: let that address in, at least to /api/v1/portal/me, so that setup can see the console."
        return 1
    fi
    if ! as_user www-data test -r "$CURRENT_LINK/public/index.php" -a -w "$FPM_SOCKET"; then
        VERIFY_PROBLEM+=" Apache's user www-data cannot read $CURRENT_LINK/public or use PHP-FPM's socket."
        return 1
    fi
    CONSOLE_UNSEEN="$closed" CONSOLE_ADDRESS="$closed_address"
}
# The owner's site says who may visit it. Setup's own does not. Which part of the site a rule is for is not looked at, so
# the last message must not say that anybody gets in.
has_access_rules() {
    site_is_kept || return 1
    grep -sE '^[[:space:]]*([Rr]equire|[Aa]llow|[Dd]eny)[[:space:]]' "$(console_site)" | grep -qviE 'require[[:space:]]+all[[:space:]]+granted'
}

apache_is_ready() {
    # With its exit code, which can say that Apache has ended.
    was_reloaded apache2 || return "$?"
    console_answers
}

# check_site NEW: Apache reads a copy of /etc/apache2 with the new file, its link and the modules that it needs.
check_site() {
    local copy="$WORK_DIR/apache2" out
    if ! { copy_apache && rm -f "$copy/sites-available/${SITE_CONF##*/}" && cp "$1" "$copy/sites-available/${SITE_CONF##*/}" \
        && ln -sfn "../sites-available/${SITE_CONF##*/}" "$copy/sites-enabled/${SITE_LINK##*/}" \
        && enable_modules "$copy" "${NEW_MODULES[@]}"; } 2>> "$LOG_FILE"; then
        echo "Apache's configuration could not be copied for a check. See the end of $LOG_FILE."
        return 1
    fi
    if ! out="$(test_apache_copy)"; then
        printf 'Apache would not accept it:\n%s\n' "$(excerpt "${out//"$copy"//etc/apache2}")"
        return 1
    fi
}

step_apache() {
    local content site
    site="$(console_site)"
    ADDRESSES="$(own_addresses)" || ADDRESSES=''
    if [[ -z "$ADDRESSES" ]]; then
        die "This server has no network address of its own besides loopback and link-local ones (ip address shows them), so setup could not check whether visitors reach the console. $(console_state) Run setup again when the network is up."
    fi
    if has_foreign_link; then
        if [[ -n "$OWNERS_SITE" ]]; then
            say "The console's site is $(plain "$site"), which is yours, so it is left as it is."
        else
            say "$SITE_LINK is not a link to $SITE_CONF, so it is left as it is."
        fi
        KEPT+=("$(plain "$site")")
    else
        content="$(site_conf)" || die "$SITE_CONF could not be written."
        replace_live "$SITE_CONF" 0644 root:root apache2 check_site apache_is_ready < <(printf '%s\n' "$content")
    fi
    # Not always what was just proven: the owner may have changed the file, or PHP-FPM was restarted.
    if ! within 10 console_answers; then
        die "Apache does not serve the console. $VERIFY_PROBLEM
Compare $(plain "$site") with $RELEASE_DIR/deploy/apache/emailsquire.conf.in. If it is right, reload Apache: systemctl reload apache2. $(where_to_look apache2)
When the cause is fixed, run setup again."
    fi
    serve_new_certificate
}

# Prints the certificates in stdin, each one on a line, however the file breaks its lines.
certificates() {
    awk '/-----BEGIN [A-Z0-9 ]*CERTIFICATE-----/ { on = 1; text = ""; next }
        /-----END [A-Z0-9 ]*CERTIFICATE-----/ { if (on) print text; on = 0 }
        on { gsub(/[ \t\r]/, ""); text = text $0 }'
}
# serves_certificate FILE: visitors of the console get what is in FILE, with its chain. They may get more: if FILE has no
# chain, Apache adds the issuers that it knows from SSLCACertificateFile.
serves_certificate() {
    local address="$CONSOLE_ADDRESS" served wanted
    if [[ "$address" == *:* ]]; then address="[$address]"; fi
    served="$(limited openssl s_client -connect "$address:443" -servername "$ADMIN_HOST" -showcerts < /dev/null 2> /dev/null | certificates)" || true
    wanted="$(certificates < "$1")"
    [[ -n "$wanted" && "$served"$'\n' == "$wanted"$'\n'* ]]
}
certificate_was_reloaded() {
    # With its exit code, which can say that Apache has ended.
    was_reloaded apache2 || return "$?"
    serves_certificate "$LIVE_CERT"
}

# A renewed certificate has the same path, so our site stays the same and nobody else may have reloaded Apache.
serve_new_certificate() {
    local out code=0
    # Setup does not know what the owner wants there, and could not repair it if Apache ended.
    if site_is_kept; then
        compare_owners_certificate
        return 0
    fi
    if serves_certificate "$LIVE_CERT"; then return 0; fi
    say "Apache does not serve the certificate that is in $LIVE_CERT now. Reloading apache2"
    if ! out="$(test_config apache2 2>&1 > /dev/null)"; then
        die "Apache goes on serving the console with an old certificate. It was not reloaded, because its configuration has an error:
$(excerpt "$out")
When that is fixed, run setup again."
    fi
    mark_reload apache2 || die "Apache goes on serving the console with an old certificate, and was not reloaded. $MARK_PROBLEM"
    # There is no old file to go back to: the certificate itself was replaced before this run.
    RELOADING_SITE=yes
    note_swap apache2
    (limited systemctl reload apache2) >> "$LOG_FILE" 2>&1 || code=$?
    if ((code == 0)); then
        within "$RELOAD_LIMIT" certificate_was_reloaded || code=$?
        out="Apache did not show within $RELOAD_LIMIT seconds that it serves the certificate in $LIVE_CERT"
    else
        out="Apache could not be reloaded for the new certificate in $LIVE_CERT (exit code $code of systemctl reload apache2)"
    fi
    if ((code == 0)); then
        RELOADING_SITE=no
        return 0
    fi
    if ! apache_has_ended; then
        RELOADING_SITE=no
        die "$out, so visitors of the console may still get the old certificate. Reload Apache yourself: systemctl reload apache2
$(where_to_look apache2) When the cause is fixed, run setup again."
    fi
    if disable_site && start_apache; then
        out="Setup has disabled the console's site and started Apache, which runs again with its other sites. The console is not served."
    else
        out="Setup could not start it again, so the webmail is down as well. Try it yourself:
    a2dissite ${SITE_CONF##*/}
    systemctl start apache2"
    fi
    RELOADING_SITE=no
    die "Apache ended when it read the new certificate in $LIVE_CERT.
$out
$(where_to_look apache2) The reason is probably at the end of /var/log/apache2/emailsquire-error.log. When it is fixed, run setup again."
}

# The same for a site that setup does not touch: it only says what it sees.
compare_owners_certificate() {
    local file site files=()
    site="$(console_site)"
    while IFS= read -r file; do
        valid_file "$file" > /dev/null || continue
        if serves_certificate "$file"; then return 0; fi
        files+=("$file")
    done < <(sed -nE 's/^[[:space:]]*SSLCertificateFile[[:space:]]+"?([^"]*[^"[:space:]])"?[[:space:]]*$/\1/Ip' "$site" | sort -u)
    if ((${#files[@]} > 0)); then
        TODO+=("Apache serves the console with another certificate than $(joined "${files[@]}"), which your $(plain "$site") names. Setup does not reload Apache for a site that is yours. If the one in the file is right, do it yourself: systemctl reload apache2")
    else
        TODO+=("Setup could not see which certificate your $(plain "$site") names, so it did not check whether Apache serves the newest one. After a renewal Apache has to be reloaded: systemctl reload apache2")
    fi
}

# ---------------------------------------------------------------------------------------------------
# The end

# Only now is this an installation. A run that was stopped before the last line continues as such.
record_installation() {
    state_set schema_created 0
    state_set version "$(< "$RELEASE_DIR/VERSION")"
    # What its owner turns off from here on stays off.
    state_set takes_over yes
    state_set state tarball
}

# Who has the link can become the administrator, so it goes to the terminal and nowhere else: without one none is
# made. The app's program has no terminal itself, see as_user.
LINK_SHOWN=no
step_first_admin() {
    local admins out code=0 command=/opt/emailsquire/current/scripts/root-artisan
    db_count admins "$ADMIN_QUERY"
    if [[ "$admins" != 0 ]]; then return 0; fi
    command+=' emailsquire:create-admin'
    if [[ -z "$ADMIN_EMAIL" ]]; then
        TODO+=("There is no administrator yet, and nobody has said who the first one is. Run setup again in a terminal with --admin-email=ADDRESS, or run this command with the address at its end. It prints a secret link to set the password:
    $command")
        return 0
    elif ! has_terminal; then
        TODO+=("There is no administrator yet: setup had no terminal to show the secret link on. Run this command, which prints it:
    $command $ADMIN_EMAIL")
        return 0
    fi
    # Not exported, and only Bash itself ever gets it.
    out="$(artisan_app emailsquire:create-admin "$ADMIN_EMAIL" 2>&1)" || code=$?
    if ((code != 0)); then
        printf '%s\n' "$out" | to_terminal || true
        die "The first administrator $ADMIN_EMAIL could not be created. The reason is on the terminal. The console itself is installed: https://$ADMIN_HOST
When the cause is fixed, run setup again, or run: $command $ADMIN_EMAIL"
    fi
    say '' "The first administrator is $ADMIN_EMAIL. The secret link to set the password is shown only on the terminal."
    printf '%s\n' "$out" | to_terminal
    LINK_SHOWN=yes
}

todo_kept() {
    local text
    if ((${#KEPT[@]} == 0)); then return 0; fi
    text="$(printf '%s\n' "${KEPT[@]}" | sort -u)"
    TODO+=("These files are yours or were changed, so setup kept them. Compare them with those in $RELEASE_DIR/deploy:
    ${text//$'\n'/$'\n    '}")
}

say_finished() {
    local code=0
    if [[ -n "$CONSOLE_ADDRESS" ]]; then ask_console "$CONSOLE_ADDRESS" /api/v1/me > /dev/null 2>&1 || code=$?; fi
    # curl's code for a certificate that it does not trust.
    if ((code == 60)); then
        TODO+=("This server does not trust the certificate of https://$ADMIN_HOST, so browsers may warn of it as well. A self-signed one is always like that.")
    fi
    if [[ "$DNS_DOUBT" == yes ]]; then
        TODO+=("From this server $ADMIN_HOST does not seem to lead here. Open https://$ADMIN_HOST from another computer to see whether it does.")
    fi
    todo_kept
    if [[ -n "$WARNINGS" ]]; then TODO+=("doctor warns of this:"$'\n'"$WARNINGS"); fi

    if [[ -z "$CONSOLE_UNSEEN" ]]; then
        say '' "EmailSquire is installed and answers at https://$ADMIN_HOST"
    else
        say '' "EmailSquire is installed, but setup could not see the console. Apache refuses this server's own address at https://$ADMIN_HOST (status $CONSOLE_UNSEEN), and $(plain "$(console_site)") has rules about who may visit it. Open the console from an address that they allow, to see whether it works. If that is refused as well, Apache may refuse everybody: look at the lines with Require, Allow and Deny in that file and in $APACHE_DIR, and at the end of /var/log/apache2/error.log."
    fi
    if [[ "$LINK_SHOWN" == yes ]]; then
        say '' 'What to do next:' \
            '  1. Open the link above in a browser and set your password. It works once; a new run of setup shows another one.' \
            '  2. Set up the second factor that the console then asks for: an authenticator app or a passkey.' \
            "  3. Copy $ENV_FILE to a safe place outside this server. Without its APP_KEY nobody can read the second factors in a backup of the database."
    fi
    if ((${#TODO[@]} > 0)); then say '' 'Please note:' "${TODO[@]/#/  - }"; fi
    say_unread
}
