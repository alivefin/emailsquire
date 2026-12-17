# shellcheck shell=bash
# shellcheck disable=SC2034 # some of these variables are used only by the files that source this one
# Functions shared by the parts of emailsquire-setup, which sets RELEASE_DIR and sources this file.

ENV_FILE=/etc/emailsquire/.env
CONF_FILE=/etc/emailsquire/setup.conf
STATE_FILE=/var/lib/emailsquire/state
LOCK_FILE=/run/lock/emailsquire-setup.lock
# A release does not contain docs/.
INSTALL_GUIDE=https://github.com/alivefin/emailsquire/blob/main/docs/install.md

# ---------------------------------------------------------------------------------------------------
# Output
#
# A dry run and a refused run write nothing, so there is no log until open_log. What `say` printed before
# is kept in EARLIER and goes into the log then.

LOG_FILE=''
EARLIER=''

# plain TEXT: for text from a file, the database, the network or the caller. Anything but printable ASCII
# becomes "?", because control characters could change what the terminal shows.
plain() { printf '%s' "${1//[^ -~]/?}"; }
# The same for several lines on stdin.
plain_lines() { tr -c '\n\t -~' '?'; }

to_log() {
    if [[ -n "$LOG_FILE" ]]; then
        printf '%s\n' "$@" >> "$LOG_FILE"
    else
        EARLIER+="$(printf '%s\n' "$@"; printf x)"
        EARLIER="${EARLIER%x}"
    fi
}

# say TEXT...: to the terminal and the log, one line for each TEXT. Never give it a secret.
say() {
    printf '%s\n' "$@"
    to_log "$@"
}

complain() {
    printf '%s\n' "$@" >&2
    to_log "$@"
}

# A step failed.
die() {
    complain "error: $1"
    exit 1
}

# Another text once recover_pending has undone something.
NOTHING_CHANGED='Nothing was changed.'

# Refused before anything was changed.
refuse() {
    complain "$1" "$NOTHING_CHANGED"
    exit 3
}

usage_error() {
    complain "error: $1" "Run emailsquire-setup --help to see the options. $NOTHING_CHANGED"
    exit 2
}

unexpected_failure() {
    if ((BASH_SUBSHELL > 0)); then exit "$1"; fi
    trap - ERR
    if [[ -n "$LOG_FILE" ]]; then
        die "setup stopped unexpectedly at $2 (exit code $1). See $LOG_FILE, then run setup again."
    fi
    die "setup stopped unexpectedly at $2 (exit code $1). $NOTHING_CHANGED"
}

# The last thing that setup does, also when a signal ends it.
WORK_DIR_MADE=no
CHANGING=''
leave() {
    trap - ERR
    set +e
    # First, because the terminal may be gone, and with it everything that writes to it.
    if [[ "$WORK_DIR_MADE" == yes ]]; then rm -rf "$WORK_DIR"; fi
    # Without the record nothing was replaced yet, or everything is done.
    if [[ -n "$CHANGING" && -e "$PENDING_FILE" ]]; then
        to_log "Setup was stopped while it changed $CHANGING. The next run undoes that change first."
        printf '%s\n' "Setup was stopped while it changed $CHANGING. Run it again: it undoes that change first." >&2
    fi
}

# Starts the log. Called once the run is confirmed, or before that when an interrupted change is undone.
open_log() {
    local file=/var/log/emailsquire-setup.log
    [[ -z "$LOG_FILE" ]] || return 0
    (umask 077 && touch "$file")
    chmod 0600 "$file"
    LOG_FILE="$file"
    to_log '' "=== $(date '+%F %T %z'), $RELEASE_DIR"
    printf '%s' "$EARLIER" >> "$file"
    EARLIER=''
}

# run LABEL CMD...: the output goes to the log. If CMD fails, prints LABEL and the end of its output and
# exits 1. CMD cannot ask anything: a question would go to the log unseen. A function given as CMD runs
# without errexit, so it has to handle its own failures.
run() {
    local label="$1" start code=0
    shift
    [[ -n "$LOG_FILE" ]] || die "'$label' was started before the run was confirmed. This is a bug in setup."
    say "$label"
    start="$(stat -c %s "$LOG_FILE")"
    if [[ -t 0 ]]; then
        "$@" < /dev/null >> "$LOG_FILE" 2>&1 || code=$?
    else
        "$@" >> "$LOG_FILE" 2>&1 || code=$?
    fi
    if ((code != 0)); then
        tail -c "+$((start + 1))" "$LOG_FILE" | tail -n 20 | plain_lines | sed 's/^/    /' >&2
        die "'$label' failed with exit code $code. The end of its output is above, all of it is in $LOG_FILE.
When the cause is fixed, run setup again: it continues where it stopped."
    fi
}

# ---------------------------------------------------------------------------------------------------
# Running things

# as_user USER CMD...: as another user, in / and without the caller's environment. What CMD creates is
# closed to everyone else. CMD gets nothing of root's that it could use, because the app could be under
# somebody else's control: a session of its own without the terminal, no input, not the lock (descriptor 9),
# and pipes for its output, which COPY_OUTPUT writes to where it belongs. With the log itself as its output
# it could empty the log. The exit code is CMD's.
as_user() {
    (
        umask 077
        cd / && exec perl -e "$COPY_OUTPUT" -- setsid runuser -u "$1" -- \
            env -i PATH="$PATH" HOME=/ LANG=C.UTF-8 TERM="${TERM:-dumb}" "${@:2}"
    ) < /dev/null 9>&-
}
# Runs a command with pipes as its stdout and stderr and copies what comes out of them. A pipe through cat
# would not do: it ends only when every process that CMD left behind has closed its end. Here it is over
# when CMD itself has ended and what was in the pipes then is copied. That is all that CMD wrote, because a
# pipe holds 1 MiB at most (fs.pipe-max-size); what such a process goes on writing is not waited for.
# In Perl, which every Debian has (perl-base), because Bash cannot read from a pipe without waiting or
# without losing NUL bytes.
# shellcheck disable=SC2016 # Perl's variables, not Bash's
COPY_OUTPUT='
    use strict;
    use POSIX ":sys_wait_h";
    pipe(my $out, my $out_end) && pipe(my $err, my $err_end) or die "pipe: $!\n";
    my $pid = fork() // die "fork: $!\n";
    if (!$pid) {
        open(STDOUT, ">&", $out_end) && open(STDERR, ">&", $err_end) && exec { $ARGV[0] } @ARGV;
        print STDERR "$ARGV[0]: $!\n";
        POSIX::_exit(127);
    }
    close $out_end;
    close $err_end;

    # Copies once from each pipe that has something, and returns the number of bytes, or 0 if there was
    # nothing for this many seconds.
    my %to = (fileno($out) => [$out, \*STDOUT], fileno($err) => [$err, \*STDERR]);
    sub copy {
        my ($seconds) = @_;
        my ($ready, $total) = ("", 0);
        vec($ready, $_, 1) = 1 for keys %to;
        return 0 if select($ready, undef, undef, $seconds) < 1;
        for my $fd (keys %to) {
            next if !vec($ready, $fd, 1);
            my ($from, $to) = @{$to{$fd}};
            my $size = sysread($from, my $data, 65536);
            if (!$size) { delete $to{$fd}; next; }
            for (my $done = 0; $done < $size;) {
                $done += syswrite($to, $data, $size - $done, $done) // die "cannot write the output: $!\n";
            }
            $total += $size;
        }
        return $total;
    }

    copy(0.1) until waitpid($pid, WNOHANG);
    my $status = $?;
    # Both pipes together.
    my $left = 2 * 1024 * 1024;
    while ($left > 0 && %to) {
        my ($open, $size) = (scalar(%to), copy(0));
        last if !$size && $open == %to;
        $left -= $size;
    }
    exit($status & 127 ? 128 + ($status & 127) : $status >> 8);
'
# Everything inside the service user's own directories is done with this. That user could put a link there,
# and root would follow it.
as_app() { as_user emailsquire "$@"; }
# Artisan puts the secrets of .env in its environment, and every program that it starts gets them. Without a
# size of the terminal it would start stty to ask for one.
artisan_app() { as_app env COLUMNS=120 LINES=40 /usr/bin/php "$RELEASE_DIR/artisan" "$@"; }
# Without the caller's environment, because root-artisan takes the database to change from it if it is there.
# A run that is killed leaves root-artisan's directory in /tmp. It stays until the next restart or until
# systemd-tmpfiles removes it: it holds no secret, and deleting by name in a directory that everyone can
# write to is a greater risk than a few kilobytes.
artisan_root() { env -i PATH="$PATH" TERM="${TERM:-dumb}" "$RELEASE_DIR/scripts/root-artisan" "$@"; }

# limited CMD...: for a program that only has to answer a question but could hang. After 30 seconds it is
# stopped, which counts as a failure (exit code 124 or 137). CMD cannot be a function.
limited() { timeout --kill-after=5 30 "$@"; }

# MariaDB as root over the socket, whatever /root/.my.cnf says. Prints rows without headers.
DB_CLIENT=(
    mariadb --no-defaults --protocol=socket --socket=/run/mysqld/mysqld.sock --user=root
    --default-character-set=utf8mb4 --connect-timeout=10 --skip-column-names --batch
)
db() { "${DB_CLIENT[@]}" "$@"; }

# Keeps two runs apart until this one ends. /run/lock is open to everyone, hence the look at the file first.
take_lock() {
    if [[ -L "$LOCK_FILE" ]] || { [[ -e "$LOCK_FILE" ]] && [[ ! -f "$LOCK_FILE" || ! -O "$LOCK_FILE" ]]; }; then
        refuse "$LOCK_FILE was not made by setup. Look at who made it, then remove it."
    fi
    exec 9>> "$LOCK_FILE"
    flock -n 9 || refuse 'emailsquire-setup is already running. Wait until that run has ended.'
}

# ---------------------------------------------------------------------------------------------------
# Files of KEY=value lines

# value_in FILE KEY: prints the value, or nothing if there is none.
value_in() {
    [[ -f "$1" ]] || return 0
    sed -n "s/^$2=//p" "$1" | tail -n 1
}

# Keys: state, version, packages, schema_created, migration.
state_get() { value_in "$STATE_FILE" "$1"; }

# save_own FILE CONTENT: replaces a file of setup's own in one step, so that a power cut leaves the old or
# the new one.
save_own() {
    local dir="${1%/*}"
    install -d -o root -g root -m 0755 "$dir"
    printf '%s\n' "$2" > "$1.new"
    chmod 0644 "$1.new"
    sync "$1.new"
    mv -fT "$1.new" "$1"
    sync "$dir"
}

# state_set KEY VALUE: the other lines stay as and where they are, so a run that changes no value leaves
# the same file.
state_set() {
    local content file="$STATE_FILE"
    [[ -f "$file" ]] || file=/dev/null
    content="$(awk -v key="$1" -v value="$2" '
        index($0, key "=") == 1 { if (!done) print key "=" value; done = 1; next }
        { print }
        END { if (!done) print key "=" value }
    ' "$file")"
    save_own "$STATE_FILE" "$content"
}

# env_get KEY: prints a value of .env, read as the app reads it. Returns 1 if the key is not there and 2 or
# more if the file cannot be read. The parser's own message is not shown: it quotes the file, which holds
# secrets. Assign the value to a variable that is not exported.
env_get() {
    # shellcheck disable=SC2016 # PHP's variables, not Bash's
    limited env -i PATH="$PATH" /usr/bin/php -d display_errors=0 -d log_errors=0 -r '
        require $argv[1]."/vendor/autoload.php";
        try {
            $text = file_get_contents($argv[2]);
            $values = $text === false ? null : Dotenv\Dotenv::parse($text);
        } catch (Throwable) {
            $values = null;
        }
        if ($values === null) { exit(2); }
        if (! isset($values[$argv[3]])) { exit(1); }
        echo $values[$argv[3]];
    ' -- "$RELEASE_DIR" "$ENV_FILE" "$1" 2> /dev/null
}

# ---------------------------------------------------------------------------------------------------
# Files made from the templates in deploy/

# What render puts in place of @NAME@. An array, because Bash never hands one to the programs it starts.
declare -A VALUES=()

# render TEMPLATE: prints TEMPLATE with every @NAME@ replaced by VALUES[NAME] as it is. Fails if VALUES has
# no such name, or if a value has a newline or another control character, which could add a line to the file.
# It may have printed a part by then, so use the result only if it succeeds. Bash does all of it itself: an
# argument of sed or another program would be in the process list.
render() {
    local line name done_part
    while IFS= read -r line || [[ -n "$line" ]]; do
        done_part=''
        while [[ "$line" =~ @([A-Z][A-Z0-9_]*)@ ]]; do
            name="${BASH_REMATCH[1]}"
            if [[ ! -v "VALUES[$name]" ]]; then
                complain "error: $1 needs a value for @$name@, and setup has none."
                return 1
            fi
            if [[ "${VALUES[$name]}" == *[[:cntrl:]]* ]]; then
                complain "error: the value for @$name@ in $1 has a control character."
                return 1
            fi
            # What was filled in is not looked at again: it may contain @ itself.
            done_part+="${line%%"@$name@"*}${VALUES[$name]}"
            line="${line#*"@$name@"}"
        done
        printf '%s%s\n' "$done_part" "$line" || return 1
    done < "$1"
}

# The files that install_generated wrote, as lines of sha256sum. A path can have two lines for a moment.
GENERATED_FILE=/var/lib/emailsquire/generated

hash_of() { sha256sum < "$1" | cut -d ' ' -f 1; }

# generated_hashes PATH
generated_hashes() {
    [[ -f "$GENERATED_FILE" ]] || return 0
    wanted="$1" awk 'substr($0, 67) == ENVIRON["wanted"] { print substr($0, 1, 64) }' "$GENERATED_FILE"
}

# record_generated PATH HASH...: these are now the only hashes of PATH.
record_generated() {
    local path="$1" content='' hash
    shift
    if [[ "$(generated_hashes "$path")" == "$(printf '%s\n' "$@")" ]]; then return 0; fi
    if [[ -f "$GENERATED_FILE" ]]; then
        content="$(unwanted="$path" awk 'substr($0, 67) != ENVIRON["unwanted"]' "$GENERATED_FILE")"
    fi
    for hash in "$@"; do content+="${content:+$'\n'}$hash  $path"; done
    save_own "$GENERATED_FILE" "$content"
}

# stage DEST MODE OWNER:GROUP: writes stdin to DEST.emailsquire-new, with its mode and owner from the first byte
# on, and looks at what DEST is now. Sets OLD_HASH and NEW_HASH (see file_state) and STAGED: "same" if DEST has
# this content, "link" if it is a link or not a file, "changed" if setup did not write what is in it, or else
# "replace".
STAGED='' OLD_HASH='' NEW_HASH=''
stage() {
    local dest="$1" new="$1.emailsquire-new"
    install -o "${3%:*}" -g "${3#*:}" -m "$2" /dev/null "$new"
    cat > "$new"
    [[ -s "$new" ]] || die "there is no content for $dest. This is a bug in setup."
    NEW_HASH="$(hash_of "$new")"
    OLD_HASH="$(file_state "$dest")"
    if [[ "$OLD_HASH" == other ]]; then
        STAGED='link'
    elif [[ "$OLD_HASH" == "$NEW_HASH" ]]; then
        STAGED=same
    elif [[ "$OLD_HASH" == - ]] || grep -qxF "$OLD_HASH" <<< "$(generated_hashes "$dest")"; then
        STAGED=replace
    else
        STAGED=changed
    fi
}

# file_state FILE: prints the hash of a file, "-" if nothing is there, and "other" for a link or anything else.
file_state() {
    if [[ -L "$1" || ( -e "$1" && ! -f "$1" ) ]]; then
        printf other
    elif [[ -e "$1" ]]; then
        hash_of "$1"
    else
        printf -- -
    fi
}

# keep_same DEST MODE OWNER:GROUP: DEST has the content that was staged already.
keep_same() {
    rm -f "$1.emailsquire-new"
    chown "$3" "$1"
    chmod "$2" "$1"
    record_generated "$1" "$NEW_HASH"
}

# Notes what DEST may be until it is replaced and what it is then: if this run is stopped in between, a later
# one must not take either of them for the operator's.
record_both() {
    if [[ "$OLD_HASH" == - ]]; then
        record_generated "$1" "$NEW_HASH"
    else
        record_generated "$1" "$OLD_HASH" "$NEW_HASH"
    fi
}

# install_generated DEST MODE OWNER:GROUP: writes stdin to DEST, for a file that no running service reads
# yet. A DEST that the operator has changed is kept and the difference is shown, so never use it for a file
# with a secret. Do not pipe render into it: half a file would be installed before render's failure counts.
install_generated() {
    local dest="$1" new="$1.emailsquire-new" difference
    stage "$@"
    case "$STAGED" in
        link)
            rm -f "$new"
            say "$dest is a link or not a file, so it is left as it is."
            return 0
            ;;
        same)
            keep_same "$@"
            return 0
            ;;
        changed)
            # diff exits 1 when there is a difference.
            difference="$(diff -u --label "$dest (kept)" --label "$dest (of this release)" "$dest" "$new" | plain_lines)" || true
            rm -f "$new"
            say "$dest was changed on this server and is kept. The difference to the one of this release:" "$difference"
            return 0
            ;;
    esac
    if [[ "$OLD_HASH" != - ]]; then backup "$dest"; fi
    record_both "$dest"
    sync "$new"
    mv -fT "$new" "$dest"
    sync "${dest%/*}"
    record_generated "$dest" "$NEW_HASH"
}

# ---------------------------------------------------------------------------------------------------
# Backups

BACKUP_ROOT=/var/backups/emailsquire
# The directory of this run. There is none until something is backed up.
BACKUP_DIR=''

# backup FILE: copies the file OLD_HASH belongs to, with its mode and owner, into a directory that only root can
# open. Sets BACKUP to the copy, which no later backup overwrites.
BACKUP=''
backup() {
    local base dir number=1
    if [[ -z "$BACKUP_DIR" || -e "$BACKUP_DIR$1" ]]; then
        [[ -d "$BACKUP_ROOT" ]] || install -d -o root -g root -m 0700 "$BACKUP_ROOT"
        base="$BACKUP_ROOT/setup-$(date +%Y%m%d-%H%M%S)"
        BACKUP_DIR="$base"
        while [[ -e "$BACKUP_DIR" ]]; do
            number=$((number + 1))
            BACKUP_DIR="$base-$number"
        done
        # Fails if it exists after all.
        mkdir -m 0700 "$BACKUP_DIR"
    fi
    BACKUP="$BACKUP_DIR$1"
    dir="${BACKUP%/*}"
    (umask 077 && mkdir -p "$dir")
    cp -aT "$1" "$BACKUP"
    if [[ "$(file_state "$BACKUP")" != "$OLD_HASH" ]]; then
        die "$1 was changed by somebody else just now, or it could not be copied to $BACKUP. It was not replaced. Run setup again."
    fi
    sync "$BACKUP"
    while [[ "$dir" != / ]]; do
        sync "$dir"
        dir="${dir%/*}"
        dir="${dir:-/}"
    done
    say "The old $1 is kept as $BACKUP"
}

# ---------------------------------------------------------------------------------------------------
# Proof that a service has read its files again
#
# `systemctl reload` also succeeds if Dovecot or rspamd refuses the new configuration and goes on with the old
# one, and it can hang. So mark_reload notes how the service is before its file is replaced, and was_reloaded
# looks for what only a reload after that can have caused. Both know only the services in known_change.

# What was there before the swap: the end of the journal, rspamd's main process, the types of its workers.
JOURNAL_CURSOR='' MAIN_BEFORE='' WORKER_TYPES=''
# When the file was replaced, in the unit of /proc/PID/stat.
SWAPPED_AT=''

# Prints when a process that is started now started. Not /proc/uptime: in some containers that is not the clock
# that the processes have.
process_clock() { awk '{ sub(/.*\) /, ""); print $20 }' /proc/self/stat; }

# Prints rspamd's main process as "main PID:START", and each worker as "TYPE PID:START". With the start time,
# because a PID can be used again. Not hs_helper, which ends and starts by itself.
rspamd_processes() {
    local main dir pid stat title fields
    main="$(limited systemctl show --property=MainPID --value rspamd)" || return 1
    [[ "$main" =~ ^[1-9][0-9]*$ ]] || return 1
    for dir in /proc/[0-9]*; do
        pid="${dir#/proc/}"
        # Any of them can end meanwhile.
        { read -r stat < "$dir/stat"; } 2> /dev/null || continue
        read -ra fields <<< "${stat##*) }" # from the third field on
        if [[ "$pid" == "$main" ]]; then echo "main $pid:${fields[19]}"; fi
        [[ "${fields[1]:-}" == "$main" ]] || continue
        { IFS= read -r -d '' title < "$dir/cmdline"; } 2> /dev/null || continue
        # A worker that was forked just now still has the title of the main process.
        [[ "$title" =~ ^rspamd:\ ([A-Za-z0-9_]+)\ process ]] || continue
        case "${BASH_REMATCH[1]}" in
            main | hs_helper) ;;
            *) echo "${BASH_REMATCH[1]} $pid:${fields[19]}" ;;
        esac
    done
}

logs_to_journal() { [[ "$1" == syslog || "$1" == /dev/stderr ]]; }

# What to do if Dovecot does not log to the journal.
dovecot_log_advice() {
    local user='' key="DOVEADM_API_KEY from $ENV_FILE"
    if ! getent passwd emailsquire > /dev/null; then
        user="
  Create the user that it names first, or Dovecot will not start again: useradd --system --user-group --no-create-home --shell /usr/sbin/nologin emailsquire"
    fi
    if ! has_env; then
        key="any random key for now. Setup will write $ENV_FILE with another one and stop at Dovecot. Copy DOVEADM_API_KEY from there into your file, reload Dovecot and run setup again"
    fi
    printf '%s\n' "There are two ways to go on:
- Let Dovecot log to the journal. Set log_path = syslog in the file that sets it now, which grep -rn log_path /etc/dovecot shows. Then restart Dovecot, because a reload does not change where it logs: systemctl restart dovecot
- Or keep log_path and write $DOVECOT_CONF yourself; setup does not change your file.$user
  Follow section 9 of the install guide, with port ${DOVEADM_PORT:-8080} and $key."
}

# mark_reload SERVICE: if it fails, a reload could not be proven, and MARK_PROBLEM says why and what to do.
MARK_PROBLEM=''
mark_reload() {
    local processes log
    JOURNAL_CURSOR='' MAIN_BEFORE='' WORKER_TYPES='' SWAPPED_AT=''
    case "$1" in
        dovecot)
            log="$(limited doveconf -h log_path 2> /dev/null)" || log=''
            if [[ -z "$log" ]]; then
                MARK_PROBLEM='Setup could not check whether Dovecot accepts the change, because doveconf -h log_path gave no answer. Run it yourself to see why, then run setup again.'
                return 1
            elif ! logs_to_journal "$log"; then
                MARK_PROBLEM="Setup could not check whether Dovecot accepts the change, because Dovecot does not log to the journal (log_path = $(plain "$log")). $(dovecot_log_advice)"
                return 1
            fi
            limited journalctl --sync || true
            JOURNAL_CURSOR="$(limited journalctl -q -n 0 --show-cursor | sed -n 's/^-- cursor: //p')" || JOURNAL_CURSOR=''
            if [[ -z "$JOURNAL_CURSOR" ]]; then
                MARK_PROBLEM='Setup could not check whether Dovecot accepts the change, because journalctl gave no answer. Look at systemctl status systemd-journald. When journalctl -n 1 shows a message again, run setup again.'
                return 1
            fi
            ;;
        rspamd)
            processes="$(rspamd_processes)" || processes=''
            MAIN_BEFORE="$(sed -n 's/^main //p' <<< "$processes")"
            WORKER_TYPES="$(awk 'NF && $1 != "main" { print $1 }' <<< "$processes" | sort -u)"
            if [[ -z "$MAIN_BEFORE" || -z "$WORKER_TYPES" ]]; then
                MARK_PROBLEM='Setup could not check whether rspamd accepts the change, because it found no processes of it. Look at systemctl status rspamd and restart it: systemctl restart rspamd. Then run setup again.'
                return 1
            fi
            ;;
        *) die "setup does not know how to prove a reload of $1. This is a bug in setup." ;;
    esac
}

# was_reloaded SERVICE: looks twice, because a service can fail just after it has begun.
was_reloaded() {
    case "$1" in
        dovecot) dovecot_took_over && sleep 1 && dovecot_took_over ;;
        rspamd) rspamd_took_over ;;
    esac
}

# Dovecot logs the first message before it reads the new configuration, and an error if it goes on with the old
# one. That a child process failed says nothing about the configuration.
dovecot_took_over() {
    [[ -n "$JOURNAL_CURSOR" ]] || return 1
    limited journalctl --sync || return 1
    limited journalctl -q -o cat --after-cursor="$JOURNAL_CURSOR" _SYSTEMD_UNIT=dovecot.service | awk '
        /master: .*(SIGHUP received - reloading configuration|Dovecot v.* starting up)/ { seen = 1; bad = 0; next }
        /master: (Error|Fatal|Panic): / && !/ child [0-9]+ / { bad = 1 }
        END { exit !(seen && !bad) }'
}

# rspamd logs a reload only to its own log file. But it starts new workers if it accepts the configuration, and
# keeps the old ones if it does not. There has to be a new one of every type, because a single one can also
# have crashed and been started again. They have to be there still after two seconds.
rspamd_took_over() {
    local first second type
    first="$(new_rspamd_workers)" || return 1
    for type in $WORKER_TYPES; do
        grep -q "^$type " <<< "$first" || return 1
    done
    sleep 2
    second="$(new_rspamd_workers)" || return 1
    second="$(grep -xF -e "$first" <<< "$second")" || return 1
    for type in $WORKER_TYPES; do
        grep -q "^$type " <<< "$second" || return 1
    done
}

# Prints the workers that were started after the swap, by the same main process or by one that is younger
# than the swap itself. Fails if there are none.
new_rspamd_workers() {
    local processes
    [[ -n "$SWAPPED_AT" ]] || return 1
    processes="$(rspamd_processes)" || return 1
    awk -v main="$MAIN_BEFORE" -v swapped="$SWAPPED_AT" '
        { split($2, id, ":"); young = id[2] + 0 > swapped + 0 }
        $1 == "main" { good = ($2 == main || young); next }
        young { list = list $0 "\n"; n++ }
        END { if (!good || !n) exit 1; printf "%s", list }' <<< "$processes"
}

# within SECONDS COMMAND...: tries until it succeeds.
within() {
    local deadline=$((SECONDS + $1))
    shift
    until "$@"; do
        ((SECONDS < deadline)) || return 1
        sleep 0.5
    done
}

# ---------------------------------------------------------------------------------------------------
# Changing a file that a running service reads

# What replace_live is doing: the file, its service, its backup or "-", and the old and the new file_state.
# It is there from just before the swap until the change is proven or undone.
PENDING_FILE=/var/lib/emailsquire/pending
declare -A PENDING=()

# For private copies of a service's configuration, which has secrets. In /run, which is not on a disk and where
# only root can make anything. Only the run that has the lock uses it.
WORK_DIR=/run/emailsquire-setup
make_work_dir() {
    WORK_DIR_MADE=yes
    rm -rf "$WORK_DIR"
    mkdir -m 0700 "$WORK_DIR"
}
remove_work_dir() { rm -rf "$WORK_DIR"; }

# known_change FILE SERVICE: replace_live changes these and no others, so recover_pending accepts no others.
known_change() {
    case "$2 $1" in
        "dovecot $DOVECOT_CONF" | "rspamd $DKIM_CONF") return 0 ;;
    esac
    return 1
}

# where_to_look SERVICE
where_to_look() {
    case "$1" in
        rspamd) echo 'Look at systemctl status rspamd and at the end of /var/log/rspamd/rspamd.log.' ;;
        *) echo "Look at systemctl status $1 and journalctl -u $1." ;;
    esac
}

drop_pending() {
    rm -f "$PENDING_FILE"
    sync "${PENDING_FILE%/*}"
}

# replace_live FILE MODE OWNER:GROUP SERVICE CHECK VERIFY: writes stdin to FILE, which the running SERVICE reads,
# and reloads it. FILE is checked first, backed up, and put back if the service does not take the new one.
# CHECK gets the path of the new file and checks a copy of the service's configuration with it, in WORK_DIR.
# If it fails, what it prints is the reason. VERIFY returns 0 once the running service uses the file; it is
# asked for up to 15 seconds and has to include was_reloaded.
# Nothing is done if FILE has this content already, or if it is ours and the operator has changed it. Like
# install_generated it must not be at the end of a pipe. No message shows the content, which may be secret.
replace_live() {
    local file="$1" service="$4" check="$5" verify="$6" new="$1.emailsquire-new" own=yes reason code=0
    known_change "$file" "$service" || die "setup may not change $file. This is a bug in setup."
    # The only file that setup edits although it belongs to the operator.
    if [[ "$file" == "$DKIM_CONF" ]]; then own=no; fi
    stage "$file" "$2" "$3"
    if [[ "$STAGED" == link ]]; then
        rm -f "$new"
        if [[ "$own" == yes ]]; then
            say "$file is a link or not a file, so it is left as it is."
            return 0
        fi
        die "$file is a link or not a file, so setup does not change it. Make the change that the plan shows yourself and reload $service, then run setup again."
    elif [[ "$STAGED" == same ]]; then
        if [[ "$own" == yes ]]; then keep_same "$1" "$2" "$3"; else rm -f "$new"; fi
        return 0
    elif [[ "$STAGED" == changed && "$own" == yes ]]; then
        rm -f "$new"
        say "$file was changed on this server and is kept."
        return 0
    fi

    say "Changing $file and reloading $service"
    sync "$new"
    make_work_dir
    reason="$("$check" "$new")" || code=$?
    remove_work_dir
    if ((code != 0)); then
        rm -f "$new"
        die "The new $file was not put in place, and $service was not reloaded. ${reason:-It could not be checked.}
When the cause is fixed, run setup again."
    fi
    if ! mark_reload "$service"; then
        rm -f "$new"
        die "$file was not changed, and $service was not reloaded. $MARK_PROBLEM"
    fi
    BACKUP=-
    if [[ "$OLD_HASH" != - ]]; then backup "$file"; fi
    if [[ "$own" == yes ]]; then record_both "$file"; fi

    # From here until drop_pending nothing is printed: if the terminal is gone, that would end the script.
    PENDING=([file]="$file" [service]="$service" [backup]="$BACKUP" [old]="$OLD_HASH" [new]="$NEW_HASH")
    # `leave` speaks of it only while the record is there, so it is right at every moment.
    CHANGING="$file"
    save_own "$PENDING_FILE" "file=$file
service=$service
backup=$BACKUP
old=$OLD_HASH
new=$NEW_HASH"
    mv -fT "$new" "$file"
    sync "${file%/*}"
    SWAPPED_AT="$(process_clock)" || SWAPPED_AT=''
    # In a subshell, here and in undo_change: otherwise the output of this shell would go to the log meanwhile, and
    # with it what `leave` says on the terminal if a signal arrives.
    (limited systemctl reload "$service") >> "$LOG_FILE" 2>&1 || code=$?
    if ((code != 0)); then
        reason="systemctl reload $service failed with exit code $code."
        if ((code == 124 || code == 137)); then reason="systemctl reload $service did not end within 30 seconds."; fi
    elif within 15 "$verify"; then
        drop_pending
        CHANGING=''
        if [[ "$own" == yes ]]; then record_generated "$file" "$NEW_HASH"; fi
        if [[ "$UNREAD_SERVICE" == "$service" ]]; then UNREAD_SERVICE=''; fi
        return 0
    else
        reason="$service did not show within 15 seconds that it uses the new file."
        if [[ "$service" == dovecot ]]; then
            reason+=" If log_path was changed since Dovecot was started, it still logs to the old place. Then restart it: systemctl restart dovecot"
        fi
    fi
    undo_change || true
    complain "error: The change of $file failed: $reason
$UNDO_TEXT
$(where_to_look "$service") When the cause is fixed, run setup again."
    CHANGING=''
    exit 1
}

# Undoes the change in PENDING and reloads the service, and says in UNDO_TEXT how that went. Returns 1 if the old
# file could not be put back; only then the record stays. Returns 2 if the file is right, but the service did not
# show that it has read it. The record is not needed any more then: whenever the service reads its files again
# it gets the old one, and the record could not do more than that. It must not print anything, see above.
UNDO_TEXT=''
# The service whose file somebody else has changed after an interrupted run. It may not have read that file.
UNREAD_SERVICE=''
undo_change() {
    local file="${PENDING[file]}" service="${PENDING[service]}" backup="${PENDING[backup]}" old="${PENDING[old]}"
    local live copy="${PENDING[file]}.emailsquire-new"
    rm -f "$copy"
    live="$(file_state "$file")" || live=''
    if [[ -z "$live" ]]; then
        UNDO_TEXT="$file could not be read, so the change could not be undone."
        return 1
    elif [[ "$live" != "${PENDING[new]}" && "$live" != "$old" ]]; then
        drop_pending
        UNDO_TEXT="$file was changed after setup had changed it, so it is kept as it is. Its backup is $backup."
        if [[ "$backup" == - ]]; then UNDO_TEXT="${UNDO_TEXT% Its*}"; fi
        UNDO_TEXT+="
Setup did not reload $service for it. When the file is right, do that yourself: systemctl reload $service"
        UNREAD_SERVICE="$service"
        return 0
    elif [[ "$live" == "${PENDING[new]}" && "$old" == - ]]; then
        if ! rm -f "$file"; then
            UNDO_TEXT="$file could not be removed, so the change could not be undone."
            return 1
        fi
    elif [[ "$live" == "${PENDING[new]}" ]]; then
        # Never from a backup that is not what it was, and never half of it.
        if ! (cp -aT "$backup" "$copy" && [[ "$(file_state "$copy")" == "$old" ]] && sync "$copy" \
            && mv -fT "$copy" "$file") 2>> "${LOG_FILE:-/dev/null}"; then
            rm -f "$copy"
            UNDO_TEXT="The old version of $file could not be put back, because its backup $backup is missing, damaged or could not be copied. The new version, which setup had checked, is still there."
            return 1
        fi
    fi
    sync "${file%/*}"
    if [[ "$old" == - ]]; then
        UNDO_TEXT="$file is as it was before: it does not exist."
    else
        UNDO_TEXT="$file is as it was before."
    fi

    # It may be down because of that file.
    mark_reload "$service" || true
    SWAPPED_AT="$(process_clock)" || SWAPPED_AT=''
    if (limited systemctl reload-or-restart "$service") >> "${LOG_FILE:-/dev/null}" 2>&1 && within 15 was_reloaded "$service"; then
        drop_pending
        return 0
    fi
    drop_pending
    UNDO_TEXT+=" But $service did not show that it has read it again, so it may go on with the new version until it does. Reload it before you run setup again: systemctl reload $service
If that fails or hangs, restart it: systemctl restart $service"
    return 2
}

# Reads PENDING_FILE into PENDING. Returns 1 if setup did not write it like that: root acts on what it says.
read_pending() {
    local key file
    PENDING=()
    [[ -f "$PENDING_FILE" && ! -L "$PENDING_FILE" && -O "$PENDING_FILE" ]] || return 1
    for key in file service backup old new; do PENDING[$key]="$(value_in "$PENDING_FILE" "$key")"; done
    file="${PENDING[file]}"
    known_change "$file" "${PENDING[service]}" || return 1
    [[ "${PENDING[new]}" =~ ^[0-9a-f]{64}$ && "${PENDING[old]}" != "${PENDING[new]}" ]] || return 1
    if [[ "${PENDING[old]}" == - ]]; then
        [[ "${PENDING[backup]}" == - ]]
    else
        [[ "${PENDING[old]}" =~ ^[0-9a-f]{64}$ && "${PENDING[backup]}" =~ ^"$BACKUP_ROOT"/setup-[0-9-]+"$file"$ ]]
    fi
}

# Undoes what a run had begun that was stopped in the middle of replace_live. Before the preflight, because the
# service may not even run with the file as it is. A dry run only says so.
recover_pending() {
    local code=0 file
    if [[ ! -e "$PENDING_FILE" && ! -L "$PENDING_FILE" ]]; then return 0; fi
    if ! read_pending; then
        if [[ "$DRY_RUN" == yes ]]; then
            say "A run of setup was stopped while it changed a file of Dovecot or rspamd, but $PENDING_FILE, which says how to undo that, is damaged. Setup will not continue before you have looked at it."
            return 0
        fi
        refuse "A run of setup was stopped while it changed a file of Dovecot or rspamd, but $PENDING_FILE, which says how to undo that, is damaged. Setup does not guess.
Look at $DOVECOT_CONF and $DKIM_CONF; older versions are in $BACKUP_ROOT. When both are right and both services are reloaded, delete $PENDING_FILE and run setup again."
    fi
    file="${PENDING[file]}"
    if [[ "$DRY_RUN" == yes ]]; then
        say "The last run was stopped while it changed $file. That change will be undone when setup runs without --dry-run. What follows is how the server is until then."
        return 0
    fi
    open_log
    say "The last run was stopped while it changed $file. Undoing that change first."
    CHANGING="$file"
    undo_change || code=$?
    if ((code == 1)); then
        complain "$UNDO_TEXT
If you want to keep the file as it is now, reload ${PENDING[service]}, delete $PENDING_FILE and run setup again." "$NOTHING_CHANGED"
        CHANGING=''
        exit 3
    fi
    CHANGING=''
    NOTHING_CHANGED='Apart from what is described above, nothing was changed.'
    if ((code != 0)); then
        die "$UNDO_TEXT
$(where_to_look "${PENDING[service]}")"
    fi
    say "$UNDO_TEXT"
}

# ---------------------------------------------------------------------------------------------------
# Settings: valid_* print the value as it will be used, or fail.

HOST_RULE='is not a complete host name such as admin.example.org (a name with letters outside a-z needs its xn-- form)'
EMAIL_RULE='is not a complete email address such as you@example.org'
WEBMAIL_RULE='is not an address that starts with https://, such as https://webmail.example.org/'

valid_host() {
    local host="${1,,}" label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
    host="${host%.}"
    # The last part has a letter, or it would be an IP address.
    [[ ${#host} -le 253 && "$host" =~ ^($label\.)+$label$ && "${host##*.}" == *[a-z]* ]] || return 1
    printf '%s' "$host"
}

valid_email() {
    local email="${1,,}"
    [[ ${#email} -le 255 && "$email" =~ ^[a-z0-9]([a-z0-9._%+-]{0,62}[a-z0-9_%+-])?@[a-z0-9.-]+$ && "$email" != *..* ]] || return 1
    valid_host "${email#*@}" > /dev/null || return 1
    printf '%s' "${email%.}"
}

# Empty means that there is no webmail. The characters are ones that need no quotes in .env.
valid_webmail_url() {
    local url="$1"
    if [[ -n "$url" ]]; then
        [[ ${#url} -le 255 && "$url" =~ ^https://([A-Za-z0-9.-]+)(:[0-9]{1,5})?(/[A-Za-z0-9._~/%?=\&+-]*)?$ ]] || return 1
        valid_host "${BASH_REMATCH[1]}" > /dev/null || return 1
    fi
    printf '%s' "$url"
}

valid_port() {
    [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (($1 <= 65535)) || return 1
    printf '%s' "$1"
}

# The path ends up in Apache's configuration, so only characters without a meaning there. What is in the
# file is not checked here.
valid_file() {
    [[ "$1" =~ ^/[A-Za-z0-9._/+=,:~-]+$ && -f "$1" && -r "$1" ]] || return 1
    printf '%s' "$1"
}

# The settings of this run. If .env exists, the first four come from there and may be empty; ADMIN_EMAIL
# may be empty then as well.
ADMIN_HOST='' MAIL_HOST='' WEBMAIL_URL='' DOVEADM_PORT=8080
ADMIN_EMAIL='' CERT_FILE='' KEY_FILE=''

# Keeps the answers for the next run. No secrets: KEY_FILE is only the path.
save_settings() {
    local name
    # setup may run before the group of /etc/emailsquire exists; an existing directory is left alone.
    [[ -d "${CONF_FILE%/*}" ]] || install -d -o root -g root -m 0750 "${CONF_FILE%/*}"
    (
        umask 077
        for name in ADMIN_HOST MAIL_HOST ADMIN_EMAIL WEBMAIL_URL CERT_FILE KEY_FILE DOVEADM_PORT; do
            printf '%s=%s\n' "$name" "${!name}"
        done > "$CONF_FILE.new"
    )
    mv -f "$CONF_FILE.new" "$CONF_FILE"
}

# ---------------------------------------------------------------------------------------------------
# rspamd

GUIDE_MAP=/etc/rspamd/dkim_selectors.map
OUR_MAP=/etc/rspamd/emailsquire/dkim_selectors.map
DKIM_CONF=/etc/rspamd/local.d/dkim_signing.conf

# Prints DKIM_CONF with selector_map pointing at our map and every other line as it is.
edited_dkim_conf() {
    local file="$DKIM_CONF"
    [[ -e "$file" ]] || file=/dev/null
    awk -v line="selector_map = \"$OUR_MAP\";" '
        /^[ \t]*selector_map[ \t]*[=:]/ { if (!done) print line; done = 1; next }
        { print }
        END { if (!done) print line }
    ' "$file"
}
