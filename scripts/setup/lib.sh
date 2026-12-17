# shellcheck shell=bash
# shellcheck disable=SC2034 # some of these variables are used only by the files that source this one
# Functions shared by the parts of emailsquire-setup, which sets RELEASE_DIR and sources this file.

ENV_FILE=/etc/emailsquire/.env
CONF_FILE=/etc/emailsquire/setup.conf
STATE_FILE=/var/lib/emailsquire/state
# In /run, where only root can make it: in /run/lock any account could hold it and keep setup from running.
LOCK_FILE=/run/emailsquire-setup.lock
# A release does not contain docs/.
INSTALL_GUIDE=https://github.com/alivefin/emailsquire/blob/main/docs/install.md
UPGRADE=no # yes with --upgrade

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

# For what may be shown but not kept: not in the log, and not where the output of setup goes.
has_terminal() { { : > /dev/tty; } 2> /dev/null; }
to_terminal() { plain_lines > /dev/tty; }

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
    # An upgrade uses many steps of an installation, and after one that failed an installation is the wrong advice.
    if [[ "$UPGRADE" == yes ]]; then
        set -- "${@//run setup again/run the upgrade again}"
        set -- "${@//Run setup again/Run the upgrade again}"
        set -- "${@//run emailsquire-setup again/run the upgrade again}"
        # leave_upgrade says more exactly how to go on.
        if [[ "$UPGRADE_PHASE" == off ]]; then set -- "${@//$'\n'When the cause is fixed, run the upgrade again: it continues where it stopped./}"; fi
    fi
    printf '%s\n' "$@" >&2
    to_log "$@"
}

# A step failed. While an upgrade has not stopped anything yet, that is a refusal.
die() {
    if [[ "$UPGRADE" == yes && "$UPGRADE_PHASE" == checking ]]; then refuse "error: $1"; fi
    complain "error: $1"
    exit 1
}

# Another text once recover_pending has undone something.
NOTHING_CHANGED='Nothing was changed.'

# Refused before anything was changed.
refuse() {
    rescue_advice
    complain "$1" "$NOTHING_CHANGED"
    exit 3
}

usage_error() {
    rescue_advice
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
RELOADING_SITE=no
leave() {
    trap - ERR
    set +e
    if { : >&7 >&8; } 2> /dev/null; then exec >&7 2>&8; fi
    # First, because the terminal may be gone, and with it everything that writes to it.
    if [[ "$WORK_DIR_MADE" == yes ]]; then rm -rf "$WORK_DIR"; fi
    # Without the record nothing was replaced yet, or everything is done.
    if [[ -n "$CHANGING" && -e "$PENDING_FILE" ]]; then
        to_log "Setup was stopped while it changed $CHANGING. The next run undoes that change first."
        printf '%s\n' "Setup was stopped while it changed $CHANGING. Run it again: it undoes that change first." >&2
    fi
    if [[ "$RELOADING_SITE" == yes ]]; then
        complain "Setup was stopped while Apache read the console's new certificate. Run setup again. If Apache does not run by then (systemctl status apache2), that says how to get it running again."
    fi
    if [[ "$UPGRADE" == yes ]]; then leave_upgrade; fi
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
# somebody else's control: a session of its own without the terminal, no input, not the lock (descriptor 9) nor
# setup's own output (7 and 8), and pipes for its output, which COPY_OUTPUT writes to where it belongs. With the log itself as its output
# it could empty the log. The exit code is CMD's.
as_user() {
    (
        umask 077
        cd / && exec perl -e "$COPY_OUTPUT" -- setsid runuser -u "$1" -- \
            env -i PATH="$PATH" HOME=/ LANG=C.UTF-8 TERM="${TERM:-dumb}" "${@:2}"
    ) < /dev/null 7>&- 8>&- 9>&-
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
artisan_app() { as_app env COLUMNS=120 LINES=40 "${APP_CACHES[@]}" /usr/bin/php "$RELEASE_DIR/artisan" "$@"; }
# Other places for the app's caches, as NAME=FILE.
APP_CACHES=()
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

LOCKED=no
# Keeps two runs apart until this one ends.
take_lock() {
    if [[ -L "$LOCK_FILE" ]] || { [[ -e "$LOCK_FILE" ]] && [[ ! -f "$LOCK_FILE" || ! -O "$LOCK_FILE" ]]; }; then
        refuse "$LOCK_FILE was not made by setup. Look at who made it, then remove it."
    fi
    # Private: any account that can open the file can also hold the lock.
    umask 077
    exec 9>> "$LOCK_FILE"
    umask 022
    flock -n 9 || refuse 'emailsquire-setup is already running. Wait until that run has ended.'
    LOCKED=yes
}

# ---------------------------------------------------------------------------------------------------
# Files of KEY=value lines

# own_file FILE: FILE is a regular file of root's, not a link. Only such a record of setup's is read;
# check_roots_directories refuses a run while there is another one.
own_file() { [[ -f "$1" && ! -L "$1" && -O "$1" ]]; }

# value_in FILE KEY: prints the value, or nothing if there is none.
value_in() {
    own_file "$1" || return 0
    sed -n "s/^$2=//p" "$1" | tail -n 1
}

# Keys: state, version, packages, schema_created, migration, fail2ban, running, units, takes_over,
# old_trash, and those of an upgrade, see upgrade.sh.
state_get() { value_in "$STATE_FILE" "$1"; }

# save_own FILE CONTENT: replaces a file of setup's own in one step, so that a power cut leaves the old or
# the new one. It fails by itself where no file can be written, because leave runs without errexit: half a file must not
# take the place of the old one.
save_own() {
    local dir="${1%/*}"
    [[ -d "$dir" ]] || install -d -o root -g root -m 0755 "$dir" || return 1
    # noclobber: a link that is there by now is not followed.
    if ! { rm -f "$1.new" && (set -o noclobber && printf '%s\n' "$2" > "$1.new") && chmod 0644 "$1.new" && sync "$1.new" \
        && mv -fT "$1.new" "$1"; }; then
        rm -f "$1.new"
        return 1
    fi
    sync "$dir"
}

# state_set KEY VALUE [KEY VALUE...]: all of them in one step. The other lines stay as and where they are, so a run
# that changes no value leaves the same file.
state_set() {
    local content
    content="$(changed_state "$@")" || return 1
    save_own "$STATE_FILE" "$content"
}
# The same, but only prints what would be in the file.
changed_state() {
    local file="$STATE_FILE"
    own_file "$file" || file=/dev/null
    changes="$(printf '%s=%s\n' "$@")" awk '
        BEGIN {
            count = split(ENVIRON["changes"], lines, "\n")
            for (i = 1; i <= count; i++) { key[i] = substr(lines[i], 1, index(lines[i], "=") - 1); line[key[i]] = lines[i] }
        }
        {
            name = substr($0, 1, index($0, "=") - 1)
            if (name in line) { if (!(name in done)) print line[name]; done[name] = 1; next }
            print
        }
        END { for (i = 1; i <= count; i++) if (!(key[i] in done)) { print line[key[i]]; done[key[i]] = 1 } }
    ' "$file"
}

# env_get KEY: prints a value of .env, read as the app reads it: Laravel takes away one more pair of quotes after
# Dotenv has read the value. Returns 1 if the key is not there and 2 or more if the file cannot be read. The parser's
# own message is not shown: it quotes the file, which holds secrets. Assign the value to a variable that is not
# exported.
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
        echo preg_replace("/\A([\x27\"])(.*)\\1\z/", "\$2", $values[$argv[3]]);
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
    own_file "$GENERATED_FILE" || return 0
    wanted="$1" awk 'substr($0, 67) == ENVIRON["wanted"] { print substr($0, 1, 64) }' "$GENERATED_FILE"
}

# record_generated PATH HASH...: these are now the only hashes of PATH.
record_generated() {
    local path="$1" content='' hash
    shift
    if [[ "$(generated_hashes "$path")" == "$(printf '%s\n' "$@")" ]]; then return 0; fi
    if own_file "$GENERATED_FILE"; then
        content="$(unwanted="$path" awk 'substr($0, 67) != ENVIRON["unwanted"]' "$GENERATED_FILE")"
    fi
    for hash in "$@"; do content+="${content:+$'\n'}$hash  $path"; done
    save_own "$GENERATED_FILE" "$content"
}

CURRENT_LINK=/opt/emailsquire/current

# shipped_as FILE: prints where the release in use has the file that was installed as FILE. Only for those that are
# installed as they are.
shipped_as() {
    case "$1" in
        /etc/systemd/system/*/*) return 1 ;;
        /etc/systemd/system/*) printf '%s/deploy/systemd/%s' "$CURRENT_LINK" "${1##*/}" ;;
        /etc/fail2ban/*) printf '%s/deploy/fail2ban/%s' "$CURRENT_LINK" "${1#/etc/fail2ban/}" ;;
        /etc/emailsquire/php-fpm.conf) printf '%s/deploy/php/php-fpm.conf' "$CURRENT_LINK" ;;
        *) return 1 ;;
    esac
}

# is_unmodified FILE HASH: nobody has changed FILE, which has this hash. Setup wrote it, or somebody has installed it by
# hand from the release in use.
is_unmodified() {
    local shipped
    if grep -qxF "$2" <<< "$(generated_hashes "$1")"; then return 0; fi
    shipped="$(shipped_as "$1")" && [[ -f "$shipped" && "$(hash_of "$shipped")" == "$2" ]]
}

# stage DEST MODE OWNER:GROUP: writes stdin to DEST.emailsquire-new, with its mode and owner from the first byte
# on, and looks at what DEST is now. Sets OLD_HASH and NEW_HASH (see file_state) and STAGED: "same" if DEST has
# this content, "link" if it is a link or not a file, "changed" if it is the operator's, or else "replace".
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
    elif [[ "$OLD_HASH" == - ]] || is_unmodified "$dest" "$OLD_HASH"; then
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
    if [[ "$OLD_HASH" == - || "$OLD_HASH" == "$NEW_HASH" ]]; then
        record_generated "$1" "$NEW_HASH"
    else
        record_generated "$1" "$OLD_HASH" "$NEW_HASH"
    fi
}

# The files that were kept although this release has others. The last message names them.
KEPT=()

# is_harmless LINE: nothing in LINE can be a secret. The operator can have written one anywhere: as env[...] for PHP-FPM,
# as Environment= in a unit, in the path of a <Location>, in a comment. So both the directive and its value have to be on
# this list. Values are numbers, on and off, addresses, a few fixed words, and paths where a directive names a file.
HARMLESS=()
list_harmless() {
    local number='-?[0-9]+(\.[0-9]+)?(%|[kmgt]b?|b|us|ms|s|sec|min|m|h|d|w)?' switch='(on|off|yes|no|true|false|0|1)'
    local path='(/[a-z0-9_.@*-]+)+/?' is=' ?= ?' name='(emailsquire|www-data|vmail|_rspamd|dovecot|postfix|root|nobody)'
    local net='([0-9]{1,3}(\.[0-9]{1,3}){0,3}(/[0-9.]{1,15})?|[0-9a-f]{0,4}(:[0-9a-f]{0,4}){2,7}(/[0-9]{1,3})?)'
    local address='([0-9]{1,3}(\.[0-9]{1,3}){3}|\[[0-9a-f]{0,4}(:[0-9a-f]{0,4}){2,7}\]|\*|_default_)'
    local unit='(mariadb|mysql|postfix|dovecot|rspamd|apache2|network|network-online|multi-user|timers|emailsquire-[a-z-]+)\.(service|target|timer)'
    local file="(\"(\\$\\{apache_log_dir\\})?$path\"|(\\$\\{apache_log_dir\\})?$path)"
    HARMLESS=(
        '\[(global|www|emailsquire|unit|service|timer|install)\]'
        # PHP-FPM and PHP
        "pm$is(static|dynamic|ondemand)"
        "pm\.(max_children|start_servers|min_spare_servers|max_spare_servers|max_spawn_rate|max_requests|process_idle_timeout)$is$number"
        "(listen|pm\.status_listen)$is($path|($address:)?[0-9]{1,5})"
        "listen\.allowed_clients$is$net(, ?$net)*"
        "(mode|listen\.mode)${is}[0-7]{3,4}"
        "(user|group|listen\.owner|listen\.group)$is$name"
        "(daemonize|clear_env|catch_workers_output|decorate_workers_output|expose_php|zend\.exception_ignore_args|allow_url_(include|fopen)|display_errors|log_errors|session\.use_strict_mode|opcache\.(enable|enable_cli|validate_timestamps|save_comments))$is$switch"
        "(listen\.backlog|request_(terminate_timeout|slowlog_timeout|slowlog_trace_depth)|rlimit_files|post_max_size|memory_limit|max_(execution_time|input_time|input_vars|file_uploads)|upload_max_filesize|opcache\.(memory_consumption|max_accelerated_files|revalidate_freq|interned_strings_buffer|jit_buffer_size)|port)$is$number"
        "log_level$is(alert|error|warning|notice|debug)"
        "(error_log|slowlog)$is$path"
        "security\.limit_extensions$is\.(php|phar|phtml)( \.(php|phar|phtml))*"
        # Dovecot
        '(service (auth|doveadm|stats)|inet_listener http|unix_listener (emailsquire-auth|auth-userdb|auth-client)) ?\{' '\}'
        "listen$is$net(, ?$net)*"
        "doveadm_allowed_commands$is(\"quota get\"|kick|user|who|reload|fetch)( (\"quota get\"|kick|user|who|reload|fetch))*"
        # Units
        "type$is(simple|exec|oneshot|notify|forking)"
        "restart$is(no|always|on-(success|failure|abnormal|abort|watchdog))"
        "(after|before|wants|requires|bindsto|partof|wantedby)$is$unit( $unit)*"
        "(nice|umask|restartsec|timeout(start|stop)?sec|on(boot|startup|active|unitactive|unitinactive)sec|randomizeddelaysec|accuracysec|memory(max|high|low|min|swapmax)|tasksmax|cpu(quota|weight)|ioweight|limit(nofile|nproc|core|as|memlock))$is($number( $number)*|infinity)"
        "oncalendar$is(minutely|hourly|daily|weekly|monthly|[0-9*:/., -]+)"
        "(persistent|remainafterexit|nonewprivileges|lockpersonality|memorydenywriteexecute|private[a-z]+|restrict(realtime|suidsgid|namespaces)|protect(clock|hostname|control[a-z]+|kernel[a-z]+))$is$switch"
        "protect(system|home)$is($switch|strict|full|read-only|tmpfs)"
        "restrictaddressfamilies$is(none|af_(unix|inet|inet6|netlink)( af_(unix|inet|inet6|netlink))*)"
        "(readwritepaths|readonlypaths|inaccessiblepaths)$is$path( $path)*"
        "conditionpathexists$is!?$path"
        # Apache
        "<virtualhost( $address(:([0-9]{1,5}|\*))?)+>"
        '<location ("/(api/v1(/auth|/portal)?/?)?"|/(api/v1(/auth|/portal)?/?)?)>'
        "<directory (\"/(opt/emailsquire$path)?\"|/(opt/emailsquire$path)?)>"
        '</(virtualhost|location|locationmatch|directory|directorymatch|files|filesmatch|requireany|requireall|requirenone|if|ifmodule|limit)>'
        '<require(any|all|none)>'
        "require (not )?(all (granted|denied)|local|ip $net( $net)*)"
        'order ?(allow, ?deny|deny, ?allow)' "(allow|deny) from (all|$net( $net)*)"
        'authmerging (off|and|or)'
        "(sslengine|proxyrequests|rewriteengine|sslhonorcipherorder|sslsessiontickets|sslcompression) $switch"
        "(sslcertificatefile|sslcertificatekeyfile|sslcertificatechainfile|include|includeoptional|documentroot|errorlog) $file"
        "customlog $file( \"?(combined|common|vhost_combined|combinedio)\"?)?"
        'loglevel (emerg|alert|crit|error|warn|notice|info|debug)'
        'options( [+-]?(none|all|followsymlinks|symlinksifownermatch|indexes|multiviews|execcgi|includes))+'
        'allowoverride (none|all)' 'limitrequestbody [0-9]+'
    )
}
is_harmless() {
    local line pattern
    if ((${#1} > LONGEST_LINE)); then return 1; fi
    line="${1,,}"
    if ((${#HARMLESS[@]} == 0)); then list_harmless; fi
    line="${line//$'\t'/ }"
    while [[ "$line" == *'  '* ]]; do line="${line//  / }"; done
    line="${line# }" line="${line% }"
    if [[ -z "$line" ]]; then return 0; fi
    for pattern in "${HARMLESS[@]}"; do
        if [[ "$line" =~ ^($pattern)$ ]]; then return 0; fi
    done
    return 1
}

# quote_after QUOTE LINE ESCAPES SINGLE COMMENTS: sets QUOTE_OPEN to the quote that is open at the end of LINE, if QUOTE is
# open before it. The programs do not agree on the rest: whether a backslash takes away the meaning of a quote (ESCAPES),
# whether ' is one (SINGLE), and whether ; or # begins a comment after a value (COMMENTS).
QUOTE_OPEN=''
quote_after() {
    local line="$2" i character before=' '
    QUOTE_OPEN="$1"
    for ((i = 0; i < ${#line}; i++)); do
        character="${line:i:1}"
        if [[ "$character" == \\ && "$3" == yes ]]; then
            i=$((i + 1))
        elif [[ -n "$QUOTE_OPEN" ]]; then
            if [[ "$character" == "$QUOTE_OPEN" ]]; then QUOTE_OPEN=''; fi
        elif [[ "$character" == '"' || ( "$character" == "'" && "$4" == yes ) ]]; then
            QUOTE_OPEN="$character"
        elif [[ "$5" == yes && "$character" == [\;#] && "$before" == [[:space:]] ]]; then
            break
        fi
        before="$character"
    done
}

# A file can be of any size, and Bash is slow with long texts. Beyond these limits nothing is read, and so nothing shown:
# the characters of a line, all the characters in lines with a quote, the lines of a file, and the lines of a difference.
LONGEST_LINE=500
MOST_QUOTED=40000
MOST_LINES=10000
MOST_DIFFERENCES=400

# continued_lines FILE: prints the number of each line that can belong to the value before it, because that one ends with a
# backslash or a quote is open. Comments and empty lines do not end a value that goes on after a backslash. Where
# programs read quotes in different ways, one that would see an open quote is enough. Prints "from N" if this is not known
# for line N and those after it.
continued_lines() {
    local line end number=0 quoted=0 more=no comment inside ways=() open=() way i
    for i in yes\ {yes,no}\ {yes,no} no\ {yes,no}\ {yes,no}; do ways+=("$i") open+=(''); done
    while IFS= read -r line || [[ -n "$line" ]]; do
        number=$((number + 1))
        inside=no
        for i in "${!open[@]}"; do if [[ -n "${open[i]}" ]]; then inside=yes; fi; done
        if [[ "$more" == yes || "$inside" == yes ]]; then echo "$number"; fi
        if ((number > MOST_LINES)); then
            echo "from $number"
            return 0
        fi
        # Its last part is enough to see whether it goes on. Nothing but spaces there leaves that open.
        end="$line"
        if ((${#line} > LONGEST_LINE)); then end="${line: -LONGEST_LINE}"; fi
        comment=no
        if [[ "${line:0:LONGEST_LINE}" =~ ^[[:space:]]*[\;#] ]]; then comment=yes; fi
        if [[ "$end" =~ \\[[:space:]]*$ || ( "${#line}" -gt "$LONGEST_LINE" && "$end" =~ ^[[:space:]]*$ ) ]]; then
            more=yes
        elif [[ "$comment" == no && ! "$end" =~ ^[[:space:]]*$ ]]; then
            more=no
        fi
        if [[ "$line" != *[\"\']* ]]; then continue; fi
        if [[ "$comment" == yes && "$inside" == no ]]; then continue; fi
        quoted=$((quoted + ${#line}))
        if ((${#line} > LONGEST_LINE || quoted > MOST_QUOTED)); then
            echo "from $((number + 1))"
            return 0
        fi
        for i in "${!ways[@]}"; do
            if [[ -z "${open[i]}" && "$comment" == yes ]]; then continue; fi
            read -ra way <<< "${ways[i]}"
            quote_after "${open[i]}" "$line" "${way[@]}"
            open[i]="$QUOTE_OPEN"
        done
    done < "$1"
}

# whole_difference FILE: prints a command that shows all of what say_kept has cut. It shows secrets as well.
whole_difference() {
    local deploy="$RELEASE_DIR/deploy" source=''
    case "$1" in
        /etc/emailsquire/php.ini)
            echo "cat /etc/php/8.4/fpm/php.ini $deploy/php/php.ini.append | diff -u $1 -"
            return 0
            ;;
        /etc/emailsquire/php-fpm.conf) source=php/php-fpm.conf ;;
        /etc/systemd/system/*.d/*) ;;
        /etc/systemd/system/*) source="systemd/${1##*/}" ;;
        /etc/fail2ban/*) source="fail2ban/${1#/etc/fail2ban/}" ;;
        /etc/apache2/sites-available/emailsquire.conf) source=apache/emailsquire.conf.in ;;
        /etc/dovecot/conf.d/99-emailsquire.conf) source=dovecot/99-emailsquire.conf.in ;;
    esac
    if [[ -n "$source" && -f "$deploy/$source" ]]; then echo "diff -u $1 $deploy/$source"; else echo "less $1"; fi
}

# say_kept FILE NEW: FILE is the operator's and stays. Shows the difference to NEW, which setup would have put there,
# without any secret. A line that only their file has is shown only if it is harmless in itself and does not belong to
# a value that began before it. Those of the release have no secret but the key for Dovecot's API.
say_kept() {
    local difference line='' shown='' number=0 count=0 unknown=0 rest hidden='(a line that is not shown here, because it could have a secret)'
    local -A continued=()
    while IFS= read -r line; do
        if [[ "$line" == 'from '* ]]; then unknown="${line#from }"; else continued[$line]=1; fi
    done < <(continued_lines "$1")
    # diff exits 1 when there is a difference.
    difference="$(diff -u --label "$1 (kept)" --label "$1 (of this release)" "$1" "$2")" || true
    rest="$(($(wc -l <<< "$difference") - MOST_DIFFERENCES))"
    while IFS= read -r line; do
        count=$((count + 1))
        if ((count > 2)); then
            case "$line" in
                '@@ -'*) if [[ "$line" =~ ^@@\ -([0-9]+) ]]; then number="${BASH_REMATCH[1]}"; fi ;;
                -*)
                    if [[ -v "continued[$number]" ]] || ((unknown > 0 && number >= unknown)) || ! is_harmless "${line:1}"; then
                        line="-$hidden"
                    fi
                    number=$((number + 1))
                    ;;
                ' '* | +*)
                    if [[ "$line" == ' '* ]]; then number=$((number + 1)); fi
                    if [[ "${line,,}" == *doveadm_api_key* ]]; then line="${line:0:1}$hidden"; fi
                    ;;
                \\*) ;;
                # Such as "Binary files differ".
                *) line="$hidden" ;;
            esac
        fi
        shown+="$line"$'\n'
    done < <(head -n "$MOST_DIFFERENCES" <<< "$difference")
    if ((rest > 0)); then shown+="($rest more lines of the difference are not shown. This shows all of it, with any secrets: $(whole_difference "$1"))"$'\n'; fi
    say "$1 was changed on this server and is kept. The difference to the one of this release:" "$(plain_lines <<< "${shown%$'\n'}")"
    KEPT+=("$1")
}

# install_generated DEST MODE OWNER:GROUP: writes stdin to DEST, for a file that no running service reads
# yet. A DEST that the operator has changed is kept and the difference is shown. Do not pipe render into it: half a
# file would be installed before render's failure counts.
install_generated() {
    local dest="$1" new="$1.emailsquire-new"
    stage "$@"
    case "$STAGED" in
        link)
            rm -f "$new"
            say "$dest is a link or not a file, so it is left as it is."
            KEPT+=("$dest")
            return 0
            ;;
        same)
            keep_same "$@"
            return 0
            ;;
        changed)
            say_kept "$dest" "$new"
            rm -f "$new"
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
# Maintenance

# While this file is there, none of EmailSquire's units starts.
MAINTENANCE=/var/lib/emailsquire/maintenance

# drop_in UNIT: the file that gives UNIT the condition if the operator's own copy of it has none.
drop_in() { printf '/etc/systemd/system/%s.d/emailsquire-maintenance.conf' "$1"; }

# stops_for_maintenance UNIT: the unit has the condition, as systemd has read it and its drop-ins. An empty condition
# takes back all those before it.
stops_for_maintenance() {
    limited systemctl cat -- "$1" 2> /dev/null | condition="!$MAINTENANCE" awk '
        /^[ \t]*Condition[A-Za-z]*[ \t]*=[ \t]*$/ { found = 0 }
        /^[ \t]*ConditionPathExists[ \t]*=/ { sub(/^[^=]*=[ \t]*/, ""); sub(/[ \t]+$/, ""); if ($0 == ENVIRON["condition"]) found = 1 }
        END { exit !found }'
}

# ensure_maintenance_condition UNIT: adds the drop-in where it is needed. systemd has to be told afterwards.
ensure_maintenance_condition() {
    local file
    file="$(drop_in "$1")"
    if stops_for_maintenance "$1"; then return 0; fi
    # The operator may have closed an existing one, because of a secret in there.
    [[ -d "${file%/*}" ]] || install -d -o root -g root -m 0755 "${file%/*}"
    install_generated "$file" 0644 root:root < <(printf '%s\n' \
        "# Keeps $1 from starting during an upgrade or other maintenance of EmailSquire." \
        '[Unit]' "ConditionPathExists=!$MAINTENANCE")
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

# What was there before the swap: the end of the journal, the main process of rspamd or Apache, the types of
# rspamd's workers, and Apache's pid file.
JOURNAL_CURSOR='' MAIN_BEFORE='' WORKER_TYPES='' PID_FILE='' PID_FILE_BEFORE=''
# When the file was replaced, in the unit of /proc/PID/stat.
SWAPPED_AT=''
# What was_reloaded returns if the service has ended, so that nobody waits for it.
GONE=75

# Prints when a process that is started now started. Not /proc/uptime: in some containers that is not the clock
# that the processes have.
process_clock() { start_of self; }
# start_of PID
start_of() { awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$1/stat" 2> /dev/null; }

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

# Prints Apache's main process as PID:START.
apache_main() {
    local main start
    main="$(limited systemctl show --property=MainPID --value apache2)" || return 1
    [[ "$main" =~ ^[1-9][0-9]*$ ]] || return 1
    start="$(start_of "$main")" || return 1
    printf '%s:%s' "$main" "$start"
}
# systemd does not start it again by itself.
apache_has_ended() {
    local state
    state="$(limited systemctl show --property=ActiveState --value apache2)" || return 1
    [[ "$state" == failed || "$state" == inactive ]]
}
# Prints something else each time that Apache has written its pid file.
pid_file_state() { stat -c '%i %.Y' "$PID_FILE" 2> /dev/null || echo none; }
# The process that the pid file names is this one.
pid_file_names() {
    local pid=''
    { read -r pid < "$PID_FILE"; } 2> /dev/null || return 1
    [[ "$pid" == "${1%%:*}" ]]
}

# Sets PID_FILE to the name that Apache's configuration has.
find_pid_file() {
    PID_FILE="$(limited apache2ctl -t -D DUMP_RUN_CFG 2> /dev/null | sed -n 's/^PidFile: "\(.*\)"$/\1/p')" || PID_FILE=''
}

# Starts Apache, which has ended, and fails unless it runs then and a second later.
start_apache() {
    # systemd refuses to start what has failed several times within a few seconds.
    (limited systemctl reset-failed apache2) >> "$LOG_FILE" 2>&1 || true
    (limited systemctl start apache2) >> "$LOG_FILE" 2>&1 || return 1
    find_pid_file
    within 15 apache_stays_up
}
apache_stays_up() { apache_is_up && sleep 1 && apache_is_up; }
apache_is_up() {
    local main
    if apache_has_ended; then return "$GONE"; fi
    main="$(apache_main)" && pid_file_names "$main"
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
  Follow steps 1 to 4 of section 9 of the install guide, with the release in $RELEASE_DIR, port ${DOVEADM_PORT:-8080} and $key."
}

# mark_reload SERVICE: if it fails, a reload could not be proven, and MARK_PROBLEM says why and what to do.
MARK_PROBLEM=''
mark_reload() {
    local processes log
    JOURNAL_CURSOR='' MAIN_BEFORE='' WORKER_TYPES='' PID_FILE='' PID_FILE_BEFORE='' SWAPPED_AT=''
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
        apache2)
            find_pid_file
            MAIN_BEFORE="$(apache_main)" || MAIN_BEFORE=''
            PID_FILE_BEFORE="$(pid_file_state)"
            if [[ -z "$MAIN_BEFORE" ]] || ! pid_file_names "$MAIN_BEFORE"; then
                MARK_PROBLEM='Setup could not check whether Apache accepts the change, because its main process and its pid file do not fit together. Look at systemctl status apache2 and restart it: systemctl restart apache2. Then run setup again.'
                return 1
            fi
            ;;
        *) die "setup does not know how to prove a reload of $1. This is a bug in setup." ;;
    esac
}

# note_swap SERVICE: the new file is in place from now on.
note_swap() {
    SWAPPED_AT="$(process_clock)" || SWAPPED_AT=''
    if [[ "$1" == apache2 ]]; then PID_FILE_BEFORE="$(pid_file_state)"; fi
}

# was_reloaded SERVICE: looks twice, because a service can fail just after it has begun.
was_reloaded() {
    case "$1" in
        dovecot) dovecot_took_over && sleep 1 && dovecot_took_over ;;
        rspamd) rspamd_took_over ;;
        apache2) apache_took_over && sleep 1 && apache_took_over ;;
    esac
}

# Apache writes its pid file each time that it begins to work with a configuration, and not if it refuses one or if
# only its children are new. It can also end at a reload, because of something that `apache2ctl -t` does not see.
# Then the file stays as it is, with the number of a process that is gone.
apache_took_over() {
    local main state
    if apache_has_ended; then return "$GONE"; fi
    [[ -n "$SWAPPED_AT" && -n "$PID_FILE" ]] || return 1
    state="$(pid_file_state)"
    [[ "$state" != none && "$state" != "$PID_FILE_BEFORE" ]] || return 1
    main="$(apache_main)" || return 1
    pid_file_names "$main" || return 1
    # The same process as before, or one that was started after the swap.
    [[ "$main" == "$MAIN_BEFORE" ]] || ((${main#*:} > SWAPPED_AT))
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

# within SECONDS COMMAND...: tries until it succeeds, or until it returns GONE because it never will. Returns
# what COMMAND returned last.
within() {
    local deadline=$((SECONDS + $1)) code
    shift
    while true; do
        code=0
        "$@" || code=$?
        if ((code == 0)); then return 0; fi
        if ((code == GONE || SECONDS >= deadline)); then return "$code"; fi
        sleep 0.5
    done
}

# ---------------------------------------------------------------------------------------------------
# Changing a file that a running service reads

# What replace_live is doing: the file, its service, its backup or "-", and the old and the new file_state. For
# Apache also whether our site was "on" or "off" before, and the modules that setup enables for it.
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

# copy_config DIRECTORY COPY NAME...: copies a service's configuration to COPY. Setup writes and removes files only in
# COPY itself and in its directories NAME, so those are never links there: through one, the real files would change.
# Files can still be links. So whoever writes one in COPY removes the old one first.
copy_config() {
    local from="$1" copy="$2" name link target
    shift 2
    # With the dot it is the directory, even if its path is a link.
    cp -a "$from/." "$copy" || return 1
    for name in "$@"; do
        [[ -L "$copy/$name" ]] || continue
        rm "$copy/$name" && cp -a "$from/$name/." "$copy/$name" || return 1
    done
    # A relative link to something outside of DIRECTORY, such as ../../phpmyadmin/apache.conf, leads nowhere from here.
    while IFS= read -r -d '' link; do
        target="$from/${link#"$copy/"}"
        [[ -e "$target" ]] || continue
        target="$(realpath "$target")" && ln -sfn "$target" "$link" || return 1
    done < <(find "$copy" -xtype l -print0)
}

# known_change FILE SERVICE: replace_live changes these and no others, so recover_pending accepts no others.
known_change() {
    case "$2 $1" in
        "dovecot $DOVECOT_CONF" | "rspamd $DKIM_CONF" | "apache2 $SITE_CONF") return 0 ;;
    esac
    return 1
}

# where_to_look SERVICE
where_to_look() {
    case "$1" in
        rspamd) echo 'Look at systemctl status rspamd and at the end of /var/log/rspamd/rspamd.log.' ;;
        apache2) echo 'Look at systemctl status apache2 and at the end of /var/log/apache2/error.log.' ;;
        *) echo "Look at systemctl status $1 and journalctl -u $1." ;;
    esac
}

drop_pending() {
    rm -f "$PENDING_FILE"
    sync "${PENDING_FILE%/*}"
}

# The modules that our site needs, each one after those that it needs itself. Setup switches no others.
APACHE_DIR=/etc/apache2
APACHE_MODULES=(mime socache_shmcb ssl proxy proxy_fcgi headers rewrite)
# Sets SITE_BEFORE to on or off, and NEW_MODULES to those that are not enabled.
SITE_BEFORE='' NEW_MODULES=()
look_at_apache() {
    local name
    SITE_BEFORE=off NEW_MODULES=()
    if [[ -e "$SITE_LINK" || -L "$SITE_LINK" ]]; then SITE_BEFORE=on; fi
    for name in "${APACHE_MODULES[@]}"; do
        if [[ ! -e "$APACHE_DIR/mods-enabled/$name.load" ]]; then NEW_MODULES+=("$name"); fi
    done
}

# enable_modules DIRECTORY NAME...: Apache must be able to start after each single command here, because the server
# can stop at any of them. So this is not a2enmod, which links ssl.conf before ssl.load: with only the first of them
# Apache does not know the directives in it.
enable_modules() {
    local dir="$1" name
    shift
    for name in "$@"; do
        ln -sfn "../mods-available/$name.load" "$dir/mods-enabled/$name.load" || return 1
        if [[ -e "$dir/mods-available/$name.conf" && ! -e "$dir/mods-enabled/$name.conf" ]]; then
            ln -sfn "../mods-available/$name.conf" "$dir/mods-enabled/$name.conf" || return 1
        fi
    done
    sync "$dir/mods-enabled"
}
# disable_modules DIRECTORY NAME...: in the opposite order, for the same reason. Removes only links.
disable_modules() {
    local dir="$1" i file
    for ((i = $#; i > 1; i--)); do
        for file in "$dir/mods-enabled/${!i}.conf" "$dir/mods-enabled/${!i}.load"; do
            if [[ -L "$file" ]]; then rm -f "$file" || return 1; fi
        done
    done
    sync "$dir/mods-enabled"
}

copy_apache() {
    copy_config "$APACHE_DIR" "$WORK_DIR/apache2" sites-available sites-enabled mods-enabled 2>> "${LOG_FILE:-/dev/null}"
}
# Whether Apache accepts the copy in WORK_DIR. Prints what it says.
test_apache_copy() { limited env -i PATH="$PATH" APACHE_CONFDIR="$WORK_DIR/apache2" apache2ctl -t 2>&1; }

# a2ensite makes one link to the file.
enable_site() {
    (limited a2ensite -q "${SITE_LINK##*/}") >> "$LOG_FILE" 2>&1 && [[ -e "$SITE_LINK" ]] && sync "${SITE_LINK%/*}"
}
disable_site() {
    if [[ -e "$SITE_LINK" || -L "$SITE_LINK" ]]; then
        (limited a2dissite -q "${SITE_LINK##*/}") >> "$LOG_FILE" 2>&1 || return 1
    fi
    [[ ! -e "$SITE_LINK" && ! -L "$SITE_LINK" ]] || return 1
    sync "${SITE_LINK%/*}"
}

# undo_modules: disables those in PENDING again, unless Apache would not start without them: the owner may use
# them by now. Says in MODULES_TEXT what it did.
MODULES_TEXT=''
undo_modules() {
    local name list=() works=no
    MODULES_TEXT=''
    for name in ${PENDING[modules]}; do
        if [[ -L "$APACHE_DIR/mods-enabled/$name.load" || -L "$APACHE_DIR/mods-enabled/$name.conf" ]]; then list+=("$name"); fi
    done
    if ((${#list[@]} == 0)); then return 0; fi
    make_work_dir
    if copy_apache && disable_modules "$WORK_DIR/apache2" "${list[@]}" && test_apache_copy >> "$LOG_FILE"; then works=yes; fi
    remove_work_dir
    if [[ "$works" == yes ]] && disable_modules "$APACHE_DIR" "${list[@]}" 2>> "$LOG_FILE"; then
        MODULES_TEXT="The Apache modules that setup had enabled are disabled again: ${list[*]}."
    else
        MODULES_TEXT="These Apache modules, which setup had enabled, stay enabled, because Apache would not accept its configuration without them: ${list[*]}. If nothing else needs them, a2dismod disables them."
    fi
}

# replace_live FILE MODE OWNER:GROUP SERVICE CHECK VERIFY: writes stdin to FILE, which the running SERVICE reads,
# and reloads it. FILE is checked first, backed up, and put back if the service does not take the new one.
# CHECK gets the path of the new file and checks a copy of the service's configuration with it, in WORK_DIR.
# If it fails, what it prints is the reason. VERIFY returns 0 once the running service uses the file; it is
# asked for up to RELOAD_LIMIT seconds and has to include was_reloaded.
# With Apache the change is also to enable the site and the modules that it needs, where they are not.
# Nothing is done if FILE has this content already, or if it is ours and the operator has changed it. Like
# install_generated it must not be at the end of a pipe. No message shows the content, which may be secret.
RELOAD_LIMIT=60 # on a server that is busy, rspamd alone can need more than 15
VERIFY_PROBLEM='' # what VERIFY has seen instead, if it knows
replace_live() {
    local file="$1" service="$4" check="$5" verify="$6" new="$1.emailsquire-new" own=yes reason code=0 links=''
    known_change "$file" "$service" || die "setup may not change $file. This is a bug in setup."
    # The only file that setup edits although it belongs to the operator.
    if [[ "$file" == "$DKIM_CONF" ]]; then own=no; fi
    stage "$file" "$2" "$3"
    if [[ "$service" == apache2 ]]; then
        look_at_apache
        if [[ "$SITE_BEFORE" == off ]] || ((${#NEW_MODULES[@]} > 0)); then links=missing; fi
    fi
    if [[ "$STAGED" == link ]]; then
        rm -f "$new"
        if [[ "$own" == yes ]]; then
            say "$file is a link or not a file, so it is left as it is."
            KEPT+=("$file")
            return 0
        fi
        die "$file is a link or not a file, so setup does not change it. Make the change that the plan shows yourself and reload $service, then run setup again."
    elif [[ "$STAGED" == same && -z "$links" ]]; then
        if [[ "$own" == yes ]]; then keep_same "$1" "$2" "$3"; else rm -f "$new"; fi
        return 0
    elif [[ "$STAGED" == changed && "$own" == yes ]]; then
        say_kept "$file" "$new"
        if [[ -z "$links" ]]; then
            rm -f "$new"
            return 0
        fi
        # The owner's file is only switched on: what replaces it is the same file.
        own=no
        cp -aT "$file" "$new"
        NEW_HASH="$(hash_of "$new")"
        [[ "$NEW_HASH" == "$OLD_HASH" ]] || die "$file was changed by somebody else just now. Run setup again."
    fi

    if [[ "$NEW_HASH" == "$OLD_HASH" ]]; then
        say "Enabling the site $file and reloading $service"
    else
        say "Changing $file and reloading $service"
    fi
    if ((${#NEW_MODULES[@]} > 0)) && [[ "$service" == apache2 ]]; then
        say "Enabling the Apache modules that it needs: ${NEW_MODULES[*]}"
    fi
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
    if [[ "$OLD_HASH" != - && "$OLD_HASH" != "$NEW_HASH" ]]; then backup "$file"; fi
    if [[ "$own" == yes ]]; then record_both "$file"; fi

    # From here until drop_pending nothing is printed: if the terminal is gone, that would end the script.
    PENDING=([file]="$file" [service]="$service" [backup]="$BACKUP" [old]="$OLD_HASH" [new]="$NEW_HASH" [site]='' [modules]='')
    if [[ "$service" == apache2 ]]; then PENDING[site]="$SITE_BEFORE" PENDING[modules]="${NEW_MODULES[*]}"; fi
    # `leave` speaks of it only while the record is there, so it is right at every moment.
    CHANGING="$file"
    save_own "$PENDING_FILE" "file=$file
service=$service
backup=$BACKUP
old=$OLD_HASH
new=$NEW_HASH
site=${PENDING[site]}
modules=${PENDING[modules]}"
    # The modules are recorded before the first one is enabled, and everything on the disk is valid at any moment:
    # certbot or the owner can reload Apache meanwhile.
    if [[ "$service" == apache2 ]]; then enable_modules "$APACHE_DIR" "${NEW_MODULES[@]}"; fi
    mv -fT "$new" "$file"
    sync "${file%/*}"
    VERIFY_PROBLEM='' reason=''
    if [[ "${PENDING[site]}" == off ]] && ! enable_site; then reason='a2ensite could not enable the site.'; fi
    note_swap "$service"
    # In a subshell, here and in undo_change: otherwise the output of this shell would go to the log meanwhile, and
    # with it what `leave` says on the terminal if a signal arrives.
    if [[ -z "$reason" ]]; then (limited systemctl reload "$service") >> "$LOG_FILE" 2>&1 || code=$?; fi
    if [[ -n "$reason" ]]; then
        :
    elif ((code != 0)); then
        reason="systemctl reload $service failed with exit code $code."
        if ((code == 124 || code == 137)); then reason="systemctl reload $service did not end within 30 seconds."; fi
    else
        within "$RELOAD_LIMIT" "$verify" || code=$?
        if ((code == 0)); then
            drop_pending
            CHANGING=''
            if [[ "$own" == yes ]]; then record_generated "$file" "$NEW_HASH"; fi
            if [[ "$UNREAD_SERVICE" == "$service" ]]; then UNREAD_SERVICE=''; fi
            return 0
        fi
        reason="$service did not show within $RELOAD_LIMIT seconds that it uses the new file.${VERIFY_PROBLEM:+ $VERIFY_PROBLEM}"
        if ((code == GONE)); then reason="$service ended when it read the new file."; fi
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
        if [[ "$service" == apache2 ]]; then
            UNDO_TEXT+="${PENDING[modules]:+ These Apache modules, which setup had enabled for it, stay enabled: ${PENDING[modules]}.}"
        fi
        UNDO_TEXT+="
Setup did not reload $service for it. When the file is right, do that yourself: systemctl reload $service"
        UNREAD_SERVICE="$service"
        return 0
    elif [[ "${PENDING[site]}" == off ]] && ! site_is_the_file && ! disable_site; then
        UNDO_TEXT="The Apache site $SITE_LINK could not be disabled, so the change could not be undone. Apache accepts its configuration as it is now."
        return 1
    elif [[ "$live" == "$old" ]]; then
        :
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
    if [[ "$service" == apache2 ]]; then
        if [[ "${PENDING[site]}" == off ]]; then UNDO_TEXT+=' The site is disabled again.'; fi
        undo_modules
        UNDO_TEXT+="${MODULES_TEXT:+ $MODULES_TEXT}"
    fi

    # It may be down because of that file.
    mark_reload "$service" || true
    note_swap "$service"
    if (limited systemctl reload-or-restart "$service") >> "${LOG_FILE:-/dev/null}" 2>&1 && within "$RELOAD_LIMIT" was_reloaded "$service"; then
        drop_pending
        return 0
    fi
    drop_pending
    if ! limited systemctl is-active --quiet "$service"; then
        UNDO_TEXT+=" But $service is not running now, and starting it failed. Try it again when the cause is fixed: systemctl start $service"
        return 2
    fi
    UNDO_TEXT+=" But $service did not show that it has read it again, so it may go on with the new version until it does. Reload it before you run setup again: systemctl reload $service
If that fails or hangs, restart it: systemctl restart $service"
    return 2
}

# Where sites-enabled is sites-available, the site is the file itself, and goes with it. The preflight refuses such a
# server, but the record of a run that was stopped is undone before the preflight, also after such a change.
site_is_the_file() { [[ "$SITE_LINK" -ef "$SITE_CONF" && ! -L "$SITE_LINK" ]]; }

# Reads PENDING_FILE into PENDING. Returns 1 if setup did not write it like that: root acts on what it says.
read_pending() {
    local key file
    PENDING=()
    [[ -f "$PENDING_FILE" && ! -L "$PENDING_FILE" && -O "$PENDING_FILE" ]] || return 1
    for key in file service backup old new site modules; do PENDING[$key]="$(value_in "$PENDING_FILE" "$key")"; done
    file="${PENDING[file]}"
    known_change "$file" "${PENDING[service]}" || return 1
    [[ "${PENDING[new]}" =~ ^[0-9a-f]{64}$ ]] || return 1
    if [[ "${PENDING[service]}" == apache2 ]]; then
        [[ "${PENDING[site]}" == on || "${PENDING[site]}" == off ]] || return 1
        for key in ${PENDING[modules]}; do [[ " ${APACHE_MODULES[*]} " == *" $key "* ]] || return 1; done
    else
        [[ -z "${PENDING[site]}${PENDING[modules]}" && "${PENDING[old]}" != "${PENDING[new]}" ]] || return 1
    fi
    if [[ "${PENDING[old]}" == - || "${PENDING[old]}" == "${PENDING[new]}" ]]; then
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
            say "A run of setup was stopped while it changed a file of Dovecot, rspamd or Apache, but $PENDING_FILE, which says how to undo that, is damaged. Setup will not continue before you have looked at it."
            return 0
        fi
        refuse "A run of setup was stopped while it changed a file of Dovecot, rspamd or Apache, but $PENDING_FILE, which says how to undo that, is damaged. Setup does not guess.
Look at $DOVECOT_CONF, $DKIM_CONF and $SITE_CONF; older versions are in $BACKUP_ROOT. When they are right and their services are reloaded, delete $PENDING_FILE and run setup again."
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
        rescue_advice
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
    rm -f "$CONF_FILE.new"
    (
        umask 077
        set -o noclobber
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
