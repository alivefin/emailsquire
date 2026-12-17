#!/usr/bin/env bash
# The changes to Dovecot and rspamd: each is checked first, proven afterwards, and undone if it fails or if
# setup is stopped in the middle. Mail has to work after every case. What setup does later is tested in other
# scenarios; here a run that gets through both changes only has to get to its end.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

DOVECOT_CONF=/etc/dovecot/conf.d/99-emailsquire.conf
DKIM_CONF=/etc/rspamd/local.d/dkim_signing.conf
OVERRIDE=/etc/rspamd/override.d/dkim_signing.conf
GUIDE_MAP=/etc/rspamd/dkim_selectors.map
OUR_MAP=/etc/rspamd/emailsquire/dkim_selectors.map
PENDING=/var/lib/emailsquire/pending
BACKUPS=/var/backups/emailsquire
LOG_CONF=/etc/dovecot/conf.d/98-log.conf
WORK_DIR=/run/emailsquire-setup
LOG_FILE=/var/log/emailsquire-setup.log
PRINTED=$STATE_DIR/printed
DONE='EmailSquire is installed and answers at https://'

# ---------------------------------------------------------------------------------------------------
# Helpers

# run_setup [ARG...]: setup, with the output kept for the check for secrets. No run leaves its private copies.
run_setup() {
    setup "$@"
    printf '%s\n' "$OUT" >> "$PRINTED"
    assert_not_contains "$OUT" 'stopped unexpectedly'
    [[ ! -e "$WORK_DIR" ]] || fail "$WORK_DIR was left behind"
}
says() {
    local text
    for text in "$@"; do assert_contains "$OUT" "$text"; done
}
completes() {
    run_setup
    assert_eq 0 "$RC"
    says "$DONE"
    [[ ! -e "$PENDING" ]] || fail 'there still is a pending change'
}
# stops CODE TEXT...
stops() {
    run_setup
    assert_eq "$1" "$RC"
    assert_not_contains "$OUT" "$DONE"
    says "${@:2}"
}

# state_of FILE...: content, mode and owner, or that it is missing.
state_of() {
    local file
    for file in "$@"; do
        if [[ -e "$file" || -L "$file" ]]; then
            stat -c '%n %F %a %U:%G' "$file"
            sha256sum "$file"
        else
            echo "$file is missing"
        fi
    done
}
live_file() { if [[ "$1" == dovecot ]]; then echo "$DOVECOT_CONF"; else echo "$DKIM_CONF"; fi; }

# reload_with SERVICE COMMAND: what `systemctl reload` does from now on, also after a restart.
reload_with() {
    install -d "/etc/systemd/system/$1.service.d"
    printf '[Service]\nExecReload=\nExecReload=%s\n' "$2" > "/etc/systemd/system/$1.service.d/test.conf"
    systemctl daemon-reload
}
# Reloads for real, but with a mistake that is there only while the service reads its files. So the check of
# setup cannot see it, systemctl succeeds, and the service goes on with its old configuration.
reload_refused() {
    local broken=/etc/dovecot/conf.d/98-test.conf process="\$MAINPID"
    if [[ "$1" == rspamd ]]; then broken=/etc/rspamd/local.d/actions.conf; fi
    reload_with "$1" "+/bin/sh -c 'echo \"broken {\" > $broken; kill -HUP $process; sleep 2; rm $broken'"
}
reload_normally() {
    rm -r "/etc/systemd/system/$1.service.d"
    systemctl daemon-reload
}

# Where the journal ends now. Reloads since then are counted with reloads_since.
journal_end() { journalctl -q -n 0 --show-cursor | sed -n 's/^-- cursor: //p'; }
reloads_since() {
    journalctl --sync
    journalctl -q -o cat --after-cursor="$1" | grep -cE '^(Reloaded|Started|Stopped) (dovecot|rspamd)\.service' || true
}

# stopped_in_reload SERVICE SIGNAL CODE: setup gets the signal while the reload of its change hangs, or that of
# its undo if there is a pending change already.
stopped_in_reload() {
    local pid deadline=$((SECONDS + 120)) code=0
    ! pgrep -f '^/bin/sleep 600' > /dev/null || fail 'a reload hangs already'
    reload_with "$1" '/bin/sleep 600'
    setsid "$RELEASE_DIR/scripts/emailsquire-setup" "${SETUP_OPTIONS[@]}" < /dev/null &> "$STATE_DIR/stopped-run" &
    pid=$!
    until [[ -e "$PENDING" ]] && pgrep -f '^/bin/sleep 600' > /dev/null; do
        if ((SECONDS >= deadline)) || ! kill -0 "$pid"; then
            fail "setup did not get as far as the reload:"$'\n'"$(indent < "$STATE_DIR/stopped-run")"
        fi
        sleep 0.05
    done
    kill "-$2" -- "-$pid"
    wait "$pid" 2> /dev/null || code=$?
    assert_eq "$3" "$code"
    cat "$STATE_DIR/stopped-run" >> "$PRINTED"
    [[ -s "$PENDING" ]] || fail 'the pending change is not recorded'
    assert_eq 'root:root 644' "$(stat -c '%U:%G %a' "$PENDING")"
}

# The last message of a stopped run, on the terminal and in the log.
announces_undo() {
    local text="Setup was stopped while it changed $1."
    assert_contains "$(tail -n 1 "$STATE_DIR/stopped-run")" "$text"
    assert_contains "$(tail -n 1 "$LOG_FILE")" "$text"
}
end_hanging_reload() {
    pkill -f '^/bin/sleep 600'
    while pgrep -f '^/bin/sleep 600' > /dev/null; do sleep 0.05; done
}
# library COMMANDS: runs them in a shell that has the functions of setup. Sets OUT.
library() {
    OUT="$(bash -c "set -Eeuo pipefail; RELEASE_DIR=$RELEASE_DIR; DRY_RUN=no
        for part in lib preflight steps; do . $RELEASE_DIR/scripts/setup/\$part.sh; done; $1" 2>&1)"
    indent <<< "$OUT"
}

# The directories are closed to everyone but root, and nothing in them is more open than the original.
assert_private_backups() {
    assert_eq '' "$(find "$BACKUPS" -type d ! -perm 0700)"
    assert_eq '' "$(find "$BACKUPS" ! -path "*$DKIM_CONF" -type f ! -perm 0600)"
}

# ---------------------------------------------------------------------------------------------------
# The same cases for both services

# failing_changes SERVICE: the change fails in every way, and the file is as before.
failing_changes() {
    local service="$1" file before
    file="$(live_file "$service")"
    before="$(state_of "$file")"
    undone() {
        assert_eq "$before" "$(state_of "$file")"
        [[ ! -e "$PENDING" && ! -e "$file.emailsquire-new" ]] || fail 'something was left behind'
        assert_mail_works
    }

    echo "-- $service: the reload fails"
    reload_with "$service" /bin/false
    stops 1 "systemctl reload $service" "$file is as it was before" "systemctl status $service" "systemctl restart $service"
    undone

    echo "-- $service: the reload does nothing"
    reload_limit 15
    reload_with "$service" /bin/true
    stops 1 "$service did not" "$file is as it was before" "systemctl status $service"
    undone

    echo "-- $service: the service refuses its configuration"
    reload_refused "$service"
    stops 1 "$service did not" "$file is as it was before"
    undone
    reload_normally "$service"
    reload_limit 60
}

# ---------------------------------------------------------------------------------------------------
# Dovecot

dovecot_fails() {
    RELEASE_DIR="$(extract_release)"
    delete_john
    start_watching
    local before template="$RELEASE_DIR/deploy/dovecot/99-emailsquire.conf.in"
    before="$(state_of "$DOVECOT_CONF" "$DKIM_CONF" "$GUIDE_MAP" "$OUR_MAP"; find /etc/dovecot /etc/rspamd/local.d)"

    echo '-- dovecot: the new file has a mistake'
    local end
    end="$(journal_end)"
    cp "$template" "$STATE_DIR/template"
    echo 'broken {' >> "$template"
    # What doveconf gets to see is as private as the original, and setup does not leave it behind.
    cp /usr/bin/doveconf "$STATE_DIR/doveconf"
    stub /usr/bin/doveconf "case \"\$*\" in *$WORK_DIR*) stat -c '%a %U' $WORK_DIR; stat -c '%a %U' \$(find $WORK_DIR -name 99-emailsquire.conf);; esac >> $STATE_DIR/modes" \
        "exec $STATE_DIR/doveconf \"\$@\""
    stops 1 "$DOVECOT_CONF" 'Unknown section name: broken'
    unstub
    assert_eq '700 root 600 root' "$(head -n 2 "$STATE_DIR/modes" | paste -s -d ' ')"
    assert_eq "$before" "$(state_of "$DOVECOT_CONF" "$DKIM_CONF" "$GUIDE_MAP" "$OUR_MAP"; find /etc/dovecot /etc/rspamd/local.d)"
    assert_eq 0 "$(reloads_since "$end")"
    cp "$STATE_DIR/template" "$template"
    assert_mail_works

    failing_changes dovecot

    echo '-- dovecot: the reload hangs, and so does the one after the undo'
    reload_with dovecot '/bin/sleep 600'
    stops 1 'systemctl reload dovecot' "$DOVECOT_CONF is as it was before" 'systemctl restart dovecot'
    [[ ! -e "$PENDING" && ! -e "$DOVECOT_CONF" ]] || fail 'the change was not undone'
    reload_normally dovecot
    systemctl restart dovecot
    assert_mail_works

    echo '-- dovecot: setup is stopped politely'
    local signal
    for signal in 'TERM 143' 'HUP 129'; do
        # shellcheck disable=SC2086 # two arguments
        stopped_in_reload dovecot $signal
        [[ -e "$DOVECOT_CONF" ]] || fail 'it was not stopped after the swap'
        announces_undo "$DOVECOT_CONF"
        [[ ! -e "$WORK_DIR" ]] || fail "$WORK_DIR was left behind"
        assert_mail_works
        end_hanging_reload
        # And again while the next run undoes it.
        # shellcheck disable=SC2086
        stopped_in_reload dovecot $signal
        [[ ! -e "$DOVECOT_CONF" ]] || fail 'it was not stopped in the undo'
        announces_undo "$DOVECOT_CONF"
        reload_normally dovecot
        systemctl restart dovecot
        assert_mail_works
        library recover_pending
        [[ ! -e "$PENDING" ]] || fail 'there still is a pending change'
    done

    echo '-- dovecot: the change cannot be recorded, so it is not made'
    end="$(journal_end)"
    mkdir "$PENDING.new"
    setup
    assert_eq 1 "$RC"
    assert_not_contains "$OUT" 'undoes that change'
    assert_not_contains "$OUT" 'Setup was stopped while'
    [[ ! -e "$DOVECOT_CONF" && ! -e "$PENDING" ]] || fail 'the change was made'
    assert_eq 0 "$(reloads_since "$end")"
    rmdir "$PENDING.new"

    echo '-- dovecot: setup is killed'
    stopped_in_reload dovecot KILL 137
    [[ -e "$DOVECOT_CONF" ]] || fail 'it was not killed after the swap'
    reload_normally dovecot
    systemctl restart dovecot
    assert_mail_works

    echo '-- a dry run only reports it'
    before="$(snapshot)"
    run_setup --dry-run
    assert_eq 0 "$RC"
    says "$DOVECOT_CONF" 'will be undone' 'nothing was changed'
    assert_same_snapshot "$before" "$(snapshot)"

    echo '-- a run that is refused after the undo does not say that nothing was changed'
    mv /etc/rspamd/local.d/dkim_signing.conf "$STATE_DIR/dkim_signing.conf"
    echo 'broken {' > /etc/rspamd/local.d/dkim_signing.conf
    stops 3 "Undoing that change" "$DOVECOT_CONF is as it was before"
    assert_not_contains "$OUT" 'Nothing was changed.'
    mv "$STATE_DIR/dkim_signing.conf" /etc/rspamd/local.d/dkim_signing.conf
    [[ ! -e "$PENDING" && ! -e "$DOVECOT_CONF" ]] || fail 'the change was not undone'

    echo '-- dovecot: the server restarts in the middle'
    stopped_in_reload dovecot KILL 137
    stop_watching
    mv "$STATE_DIR/processes" "$STATE_DIR/processes-1"
    on_host restart
}

# ---------------------------------------------------------------------------------------------------
# rspamd

rspamd_fails() {
    RELEASE_DIR="$(extract_release)"
    start_watching
    assert_mail_works
    reload_normally dovecot
    # An owner's own file, with another mode, a comment, and no newline at the end.
    printf '# mine\n\nuse_esld = true;\nsign_local = true;' >> "$DKIM_CONF"
    chown root:_rspamd "$DKIM_CONF"
    chmod 0640 "$DKIM_CONF"
    systemctl reload rspamd
    cp -p "$DKIM_CONF" "$STATE_DIR/dkim-before"

    echo '-- rspamd: another file wins over the change'
    printf 'selector_map = "%s";\n' "$GUIDE_MAP" > "$OVERRIDE"
    local before
    before="$(state_of "$DKIM_CONF")"
    stops 1 'Undoing that change' "$DKIM_CONF" override.d
    assert_eq "$before" "$(state_of "$DKIM_CONF")"
    rm "$OVERRIDE"
    # Dovecot is done now.
    assert_eq 'root:root 600' "$(stat -c '%U:%G %a' "$DOVECOT_CONF")"
    assert_mail_works

    failing_changes rspamd

    echo '-- rspamd: what proves a reload'
    proof_of_rspamd

    echo '-- rspamd: the change cannot be proven, so it is not made'
    local end
    end="$(journal_end)"
    cp /usr/bin/systemctl "$STATE_DIR/systemctl"
    stub /usr/bin/systemctl "if [[ \"\$*\" == *MainPID* ]]; then echo 0; exit; fi; exec $STATE_DIR/systemctl \"\$@\""
    stops 1 'could not' "$DKIM_CONF" 'systemctl restart rspamd'
    unstub
    assert_eq "$before" "$(state_of "$DKIM_CONF")"
    assert_eq 0 "$(reloads_since "$end")"

    echo '-- rspamd: setup is killed'
    stopped_in_reload rspamd KILL 137
    assert_contains "$(< "$DKIM_CONF")" "$OUR_MAP"
    reload_normally rspamd
    systemctl restart rspamd
    assert_mail_works
    damaged_records
    run_setup
    says 'Undoing that change' "$DKIM_CONF is as it was before" "$DONE"
    changed

    echo '-- rspamd: the owner changes the file after an interruption'
    cp -p "$STATE_DIR/dkim-before" "$DKIM_CONF"
    systemctl reload rspamd
    stopped_in_reload rspamd KILL 137
    end_hanging_reload
    reload_normally rspamd
    echo '# by the owner' >> "$DKIM_CONF"
    before="$(state_of "$DKIM_CONF")"
    completes
    # rspamd still has the old map, and nothing that setup says may hide that.
    says "$DKIM_CONF was changed" kept 'systemctl reload rspamd' 'rspamd may still use its old configuration'
    assert_not_contains "$OUT" 'work with it'
    assert_eq "$before" "$(state_of "$DKIM_CONF")"

    echo '-- rspamd: the server restarts in the middle'
    cp -p "$STATE_DIR/dkim-before" "$DKIM_CONF"
    systemctl reload rspamd
    stopped_in_reload rspamd KILL 137
    stop_watching
    mv "$STATE_DIR/processes" "$STATE_DIR/processes-2"
    on_host restart
}

# What else starts new rspamd workers is not taken for a reload.
proof_of_rspamd() {
    local library="set -Eeuo pipefail; RELEASE_DIR=$RELEASE_DIR; . $RELEASE_DIR/scripts/setup/lib.sh; mark_reload rspamd; SWAPPED_AT=\$(process_clock)"
    proven() { OUT="$(bash -c "$library; $1; if within 8 was_reloaded rspamd; then echo proven; else echo not proven; fi" 2>&1)"; }
    proven 'pkill -9 -f "^rspamd: normal process"'
    assert_eq 'not proven' "$OUT"
    # Workers that are other ones at the second look.
    # shellcheck disable=SC2016 # the inner shell expands it
    proven 'new_rspamd_workers() { for type in $WORKER_TYPES; do echo "$type $RANDOM:1"; done; }'
    assert_eq 'not proven' "$OUT"
    proven 'systemctl reload rspamd'
    assert_eq proven "$OUT"
    proven 'systemctl restart rspamd'
    assert_eq proven "$OUT"
}

# A record or a backup that setup cannot trust stops it, and the live file stays as it is.
damaged_records() {
    local good before backup line
    good="$(< "$PENDING")"
    before="$(state_of "$DKIM_CONF" "$DOVECOT_CONF" /etc/passwd)"
    backup="$(sed -n 's/^backup=//p' "$PENDING")"
    assert_eq "$(sha256sum < "$STATE_DIR/dkim-before")" "$(sha256sum < "$backup")"
    refused() {
        echo "-- $1"
        stops 3 "$PENDING" "$DKIM_CONF"
        assert_eq "$before" "$(state_of "$DKIM_CONF" "$DOVECOT_CONF" /etc/passwd)"
        [[ -e "$PENDING" ]] || fail 'the record is gone'
    }
    mv "$backup" "$STATE_DIR/backup"
    refused 'the backup is missing'
    : > "$backup"
    refused 'the backup is empty'
    rm "$backup"
    ln -s "$STATE_DIR/backup" "$backup"
    refused 'the backup is a link'
    rm "$backup"
    mv "$STATE_DIR/backup" "$backup"
    refused() {
        echo "-- $1"
        stops 3 "$PENDING"
        assert_eq "$before" "$(state_of "$DKIM_CONF" "$DOVECOT_CONF" /etc/passwd)"
        [[ -e "$PENDING" ]] || fail 'the record is gone'
    }
    : > "$PENDING"
    refused 'the record is empty'
    for line in 'file=/etc/passwd' 'service=ssh' "file=$DOVECOT_CONF" 'backup=/etc/passwd' 'backup=-' \
        "backup=$BACKUPS/setup-1/../..$DKIM_CONF" 'old=' 'old=-' 'new=x'; do
        printf '%s\n%s\n' "$good" "$line" > "$PENDING"
        refused "the record says $line"
    done
    run_setup --dry-run
    assert_eq 0 "$RC"
    says "$PENDING"
    printf '%s\n' "$good" > "$PENDING"
}

# Everything is in place and in use.
changed() {
    local port key
    assert_eq 'emailsquire 600 socket' "$(stat -c '%U %a %F' /run/dovecot/emailsquire-auth)"
    assert_eq 'root:root 600' "$(stat -c '%U:%G %a' "$DOVECOT_CONF")"
    key="$(sed -n 's/^DOVEADM_API_KEY=//p' /etc/emailsquire/.env)"
    for port in 143 993; do port_answers "$port" || fail "port $port does not answer"; done
    assert_eq 200 "$(api_answer "$key")"
    assert_eq 401 "$(api_answer wrong)"

    assert_contains "$(rspamadm configdump dkim_signing)" "selector_map = \"$OUR_MAP\";"
    assert_eq '' "$(grep -vxFf "$OUR_MAP" "$GUIDE_MAP" || true)"
    assert_eq '_rspamd:_rspamd 644' "$(stat -c '%U:%G %a' "$OUR_MAP")"
    # Only that one line is another one.
    assert_eq "$(sed "s|$GUIDE_MAP|$OUR_MAP|" "$STATE_DIR/dkim-before")" "$(< "$DKIM_CONF")"
    assert_eq 'root:_rspamd 640' "$(stat -c '%U:%G %a' "$DKIM_CONF")"
    assert_private_backups
    assert_mail_works

    # rspamd really reads our map: with the line for this domain only in there, the mail is still signed.
    mv "$GUIDE_MAP" "$STATE_DIR/guide-map"
    assert_mail_works
    mv "$STATE_DIR/guide-map" "$GUIDE_MAP"
}
# Through a pipe, because the watcher looks at the processes of this scenario as well.
api_answer() {
    printf 'header = "Authorization: X-Dovecot-API %s"\n' "$(printf '%s' "$1" | base64 -w 0)" \
        | curl -q -s -o /dev/null -w '%{http_code}' -K - http://127.0.0.1:8080/doveadm/v1
}

# ---------------------------------------------------------------------------------------------------
# After both

finished() {
    RELEASE_DIR="$(extract_release)"
    start_watching
    assert_mail_works
    reload_normally rspamd
    run_setup
    says 'Undoing that change' "$DONE"
    changed

    echo '-- another run changes nothing'
    local before end backups
    before="$(snapshot)"
    backups="$(find "$BACKUPS")"
    end="$(journal_end)"
    completes
    assert_same_snapshot "$before" "$(snapshot)"
    assert_eq "$backups" "$(find "$BACKUPS")"
    assert_eq 0 "$(reloads_since "$end")"
    # Reloads would have been counted.
    systemctl reload dovecot
    assert_eq 1 "$(reloads_since "$end")"
    systemctl reload rspamd
    assert_eq 2 "$(reloads_since "$end")"

    echo '-- a new version of our own file replaces the old one, which is backed up'
    local old template="$RELEASE_DIR/deploy/dovecot/99-emailsquire.conf.in"
    old="$(sha256sum < "$DOVECOT_CONF")"
    echo '# A newer release.' >> "$template"
    reload_limit 15
    reload_with dovecot /bin/true
    stops 1 'dovecot did not' "$DOVECOT_CONF is as it was before"
    assert_eq "$old" "$(sha256sum < "$DOVECOT_CONF")"
    assert_eq 'root:root 600' "$(stat -c '%U:%G %a' "$DOVECOT_CONF")"
    # Socket and API work with the old file too. Only Dovecot's own message shows that it has refused the new one.
    reload_refused dovecot
    stops 1 'dovecot did not' "$DOVECOT_CONF is as it was before"
    assert_eq "$old" "$(sha256sum < "$DOVECOT_CONF")"
    reload_normally dovecot
    reload_limit 60
    completes
    assert_contains "$(< "$DOVECOT_CONF")" '# A newer release.'
    assert_eq 3 "$(find "$BACKUPS" -name 99-emailsquire.conf | wc -l)"
    assert_eq "$old" "$(find "$BACKUPS" -name 99-emailsquire.conf -exec sha256sum {} + | sed 's/ .*/  -/' | sort -u)"
    changed

    log_to_a_file

    echo '-- the owner changes the file after an interruption'
    echo '# An even newer release.' >> "$template"
    stopped_in_reload dovecot KILL 137
    reload_normally dovecot
    systemctl restart dovecot
    echo '# by the owner' >> "$DOVECOT_CONF"
    old="$(state_of "$DOVECOT_CONF")"
    end="$(journal_end)"
    completes
    says "$DOVECOT_CONF was changed" kept 'systemctl reload dovecot' 'dovecot may still use its old configuration'
    assert_eq "$old" "$(state_of "$DOVECOT_CONF")"
    assert_eq 0 "$(reloads_since "$end")"
    changed

    echo '-- the kept file does not give EmailSquire what it needs'
    sed -i 's/port = 8080/port = 8081/' "$DOVECOT_CONF"
    sed -i 's/127.0.0.1:8080/127.0.0.1:8081/' /etc/emailsquire/.env
    stops 1 "$DOVECOT_CONF" 'is kept' 8081
    assert_mail_works

    stop_watching
    grep -q "$DKIM_CONF" "$LOG_FILE" || fail "$LOG_FILE has nothing about the change"
    assert_contains "$(tr -d '\0' < "$STATE_DIR/processes")" 'systemctl reload'
    assert_no_secrets "$PRINTED" "$LOG_FILE" "$STATE_DIR"/processes*
}

# Setup proves a change of Dovecot with the journal. Without that it changes nothing, and it goes on only if it
# does not have to change Dovecot's file.
log_to_a_file() {
    local before template="$RELEASE_DIR/deploy/dovecot/99-emailsquire.conf.in"
    echo '-- dovecot logs to a file, and our file is up to date'
    echo 'log_path = /var/log/dovecot.log' > "$LOG_CONF"
    systemctl restart dovecot
    before="$(state_of "$DOVECOT_CONF")"
    completes
    assert_eq "$before" "$(state_of "$DOVECOT_CONF")"

    echo '-- dovecot logs to a file, and our file is of an older release'
    cp -p "$DOVECOT_CONF" "$STATE_DIR/our-file"
    echo '# A release for the log.' >> "$template"
    before="$(snapshot)"
    stops 3 'log_path = syslog' 'systemctl restart dovecot' "$DOVECOT_CONF" 'Nothing was changed.'
    # The user is there already.
    assert_not_contains "$OUT" useradd
    assert_same_snapshot "$before" "$(snapshot)"

    echo '-- dovecot logs to a file, and the owner has changed our file'
    echo '# by the owner' >> "$DOVECOT_CONF"
    completes
    says "$DOVECOT_CONF was changed on this server and is kept"
    cp -p "$STATE_DIR/our-file" "$DOVECOT_CONF"

    echo '-- dovecot logs to a file: the step itself stops too'
    # shellcheck disable=SC2016 # the inner shell expands it
    library 'mark_reload dovecot || echo "$MARK_PROBLEM"'
    says 'log_path = syslog' 'systemctl restart dovecot' "$DOVECOT_CONF"

    echo '-- dovecot logs to a file until it is restarted'
    rm "$LOG_CONF"
    systemctl reload dovecot
    stops 1 'dovecot did not' log_path 'systemctl restart dovecot' "$DOVECOT_CONF is as it was before"
    systemctl restart dovecot
    completes
    assert_contains "$(< "$DOVECOT_CONF")" '# A release for the log.'
    changed
}

run_parts dovecot_fails rspamd_fails finished
