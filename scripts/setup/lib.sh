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

# Refused before anything was changed.
refuse() {
    complain "$1" 'Nothing was changed.'
    exit 3
}

usage_error() {
    complain "error: $1" 'Run emailsquire-setup --help to see the options. Nothing was changed.'
    exit 2
}

unexpected_failure() {
    if ((BASH_SUBSHELL > 0)); then exit "$1"; fi
    trap - ERR
    if [[ -n "$LOG_FILE" ]]; then
        die "setup stopped unexpectedly at $2 (exit code $1). See $LOG_FILE, then run setup again."
    fi
    die "setup stopped unexpectedly at $2 (exit code $1). Nothing was changed."
}

# Starts the log. Called once the run is confirmed.
open_log() {
    local file=/var/log/emailsquire-setup.log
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
artisan_app() { as_app /usr/bin/php "$RELEASE_DIR/artisan" "$@"; }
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

# install_generated DEST MODE OWNER:GROUP: writes stdin to DEST, for a file that no running service reads
# yet. A DEST that the operator has changed is kept and the difference is shown, so never use it for a file
# with a secret. Do not pipe render into it: half a file would be installed before render's failure counts.
install_generated() {
    local dest="$1" mode="$2" owner="$3" new="$1.emailsquire-new" hash old difference
    install -o "${owner%:*}" -g "${owner#*:}" -m "$mode" /dev/null "$new"
    cat > "$new"
    [[ -s "$new" ]] || die "there is no content for $dest. This is a bug in setup."
    if [[ -L "$dest" ]] || [[ -e "$dest" && ! -f "$dest" ]]; then
        rm -f "$new"
        say "$dest is a link or not a file, so it is left as it is."
        return 0
    fi
    hash="$(hash_of "$new")" old=''
    if [[ -f "$dest" ]]; then
        old="$(hash_of "$dest")"
        if [[ "$old" == "$hash" ]]; then
            rm -f "$new"
            chown "$owner" "$dest"
            chmod "$mode" "$dest"
            record_generated "$dest" "$hash"
            return 0
        fi
        if ! grep -qxF "$old" <<< "$(generated_hashes "$dest")"; then
            # diff exits 1 when there is a difference.
            difference="$(diff -u --label "$dest (kept)" --label "$dest (of this release)" "$dest" "$new" | plain_lines)" || true
            rm -f "$new"
            say "$dest was changed on this server and is kept. The difference to the one of this release:" "$difference"
            return 0
        fi
    fi
    # Before the file is there, and with the old one until it is replaced: if this run is stopped here, a
    # later one must not take either of them for the operator's.
    record_generated "$dest" ${old:+"$old"} "$hash"
    sync "$new"
    mv -fT "$new" "$dest"
    sync "${dest%/*}"
    record_generated "$dest" "$hash"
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
