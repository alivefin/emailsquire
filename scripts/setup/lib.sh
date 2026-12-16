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

# as_app CMD...: as the service user, in / and without the caller's environment.
as_app() {
    (cd / && exec runuser -u emailsquire -- env -i PATH="$PATH" HOME=/ LANG=C.UTF-8 TERM="${TERM:-dumb}" "$@")
}
artisan_app() { as_app /usr/bin/php "$RELEASE_DIR/artisan" "$@"; }
artisan_root() { "$RELEASE_DIR/scripts/root-artisan" "$@"; }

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

# Keys: state, version, schema_created, migration.
state_get() { value_in "$STATE_FILE" "$1"; }

# state_set KEY VALUE: replaces the file in one step, so that a power cut leaves the old or the new one.
state_set() {
    local dir="${STATE_FILE%/*}"
    install -d -o root -g root -m 0755 "$dir"
    {
        if [[ -f "$STATE_FILE" ]]; then grep -v "^$1=" "$STATE_FILE" || true; fi
        printf '%s=%s\n' "$1" "$2"
    } > "$STATE_FILE.new"
    chmod 0644 "$STATE_FILE.new"
    sync "$STATE_FILE.new"
    mv -f "$STATE_FILE.new" "$STATE_FILE"
    sync "$dir"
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
