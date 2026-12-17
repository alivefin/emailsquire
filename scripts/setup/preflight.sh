# shellcheck shell=bash
# shellcheck disable=SC2034 # some of these variables are used only by emailsquire-setup and its steps
# What emailsquire-setup does before anything is changed: finds out what is installed, collects the
# settings, checks the server and shows the plan. Nothing here may write to the server, apart from a private
# copy of Apache's configuration in /run that is removed at once. The checks put what they find in PROBLEMS, so
# that one run shows everything that has to be fixed. A check that gets no answer is a problem too: "could not
# be checked" must never look like "ok".

GUIDE_SCHEMA=mailserver
APP_SCHEMA=emailsquire
DB_ACCOUNTS=(emailsquire_app vmail _rspamd)
DOVECOT_CONF=/etc/dovecot/conf.d/99-emailsquire.conf
SITE_CONF=/etc/apache2/sites-available/emailsquire.conf
SITE_LINK=/etc/apache2/sites-enabled/emailsquire.conf
PHP_INI=/etc/emailsquire/php.ini
FPM_CONF=/etc/emailsquire/php-fpm.conf
LARAVEL_LOG=/var/lib/emailsquire/storage/logs/laravel.log
# The units that setup enables and starts. The timers start the other ones.
TIMERS=(emailsquire-dkim.timer emailsquire-maildir.timer emailsquire-maildir-purge.timer emailsquire-schedule.timer)
SERVICES=(emailsquire-fpm.service emailsquire-queue.service "${TIMERS[@]}")
# Makes the app's log before fail2ban starts. It is not stopped for maintenance: fail2ban has to be able to start then.
LOG_UNIT=emailsquire-log.service
PACKAGES=(
    php8.4-fpm php8.4-cli php8.4-mysql php8.4-intl php8.4-mbstring php8.4-xml php8.4-curl
    apache2 certbot python3-certbot-apache fail2ban ca-certificates
)

# Results that the steps use.
INSTALL_KIND=''       # new, resume or existing
TAKES_OVER=no         # yes if there was an installation before setup began, whatever is missing of it: see detect_install
MISSING_PACKAGES=()
REVOKE_UPDATE_FROM=() # accounts with the old table-wide UPDATE on helper_tasks
DNS_DOUBT=no          # yes if the console's name leads somewhere else

PROBLEMS=()
NOTES=()
problem() { PROBLEMS+=("$1"); }
note() { NOTES+=("$1"); }
passed() { say "  ok: $1"; }
# unchecked WHAT PROGRAM
unchecked() {
    problem "$1 could not be checked, because $2 failed or gave no answer. Run setup again; if this stays, run $2 yourself to see why."
}

# The start of a program's message, indented, for use in a problem.
excerpt() { head -n 6 <<< "$1" | cut -c 1-300 | plain_lines | sed 's/^/    /'; }

# ---------------------------------------------------------------------------------------------------
# What root relies on

# The directories that setup writes in as root, or runs code or reads its records from. If another account can
# change what is in one of them, or in one above it, it can make root write through a link where it wants, or run
# what it wants. The app's storage and cache, the trash and rspamd's directories are not among them: setup works in
# those as their owners.
ROOTS_DIRECTORIES=(
    /var/lib/emailsquire /etc/emailsquire /opt/emailsquire/releases /var/backups/emailsquire /var/log /run
    /etc/systemd/system /etc/fail2ban/filter.d /etc/fail2ban/jail.d /etc/dovecot/conf.d /etc/rspamd/local.d
    /etc/apache2/sites-available /etc/apache2/sites-enabled /etc/apache2/mods-enabled
)

# Refuses the run, before anything is read or undone, while one of them or a record of setup's is not root's alone.
check_roots_directories() {
    local directory path wrong=() release
    for directory in "${ROOTS_DIRECTORIES[@]}" /etc/systemd/system/emailsquire-*.d "$RELEASE_DIR"; do
        # One that is not there yet is made in the nearest one that is. Each directory on the way counts, also the
        # one a link is in, and so does each on the way that the link leads to.
        path="$directory"
        while [[ ! -e "$path" && "$path" == /?* ]]; do path="${path%/*}"; done
        roots_directory_chain "${path:-/}"
        roots_directory_chain "$(realpath -e -- "${path:-/}")"
    done
    # A release must be root's in all its files. The installed one counts as well: root runs its commands.
    for release in "$RELEASE_DIR" "$(realpath -e "$CURRENT_LINK" 2> /dev/null || true)"; do
        if [[ -d "$release" ]] && path="$(find "$release" -xdev ! -type l \( ! -user root -o -perm -0002 -o \( -perm -0020 ! -group root \) \) -print -quit)" \
            && [[ -n "$path" ]]; then
            WRONG_PLACES+=("$(plain "$path") belongs to another account than root, or others can write it. Extract the release again, as root, into a new directory under /opt/emailsquire/releases, and run setup from there.")
        fi
    done
    for path in "$STATE_FILE" "$GENERATED_FILE" "$PENDING_FILE" "$MAINTENANCE" "$CONF_FILE"; do
        if [[ -e "$path" || -L "$path" ]] && ! own_file "$path"; then
            WRONG_PLACES+=("$path is not a file of root's, so setup does not trust what is in it. Look at it, then remove it: rm $path")
        fi
    done
    ((${#WRONG_PLACES[@]} == 0)) && return 0
    refuse "Setup runs as root and writes in these places, or runs code from them, but other accounts can change them:
$(printf '  - %s\n' "${WRONG_PLACES[@]}")"
}
WRONG_PLACES=()
CHECKED_DIRECTORIES=' '
# roots_directory_chain PATH: PATH and each directory above it. Links on the way are not followed here.
roots_directory_chain() {
    local path="$1" owner group mode shown repairs=()
    while [[ -n "$path" ]]; do
        if [[ "$CHECKED_DIRECTORIES" != *" $path "* && ! -L "$path" ]]; then
            CHECKED_DIRECTORIES+="$path "
            read -r owner group mode < <(stat -c '%u %g %a' -- "$path")
            shown="$(plain "$path")"
            repairs=()
            if [[ "$owner" != 0 ]]; then repairs+=("chown root $shown"); fi
            if (((8#$mode & 0002) || ((8#$mode & 0020) && group != 0))); then repairs+=("chmod go-w $shown"); fi
            if ((${#repairs[@]} > 0)); then
                WRONG_PLACES+=("$shown (owner $(plain "$(stat -c %U -- "$path")"), group $(plain "$(stat -c %G -- "$path")"), mode $mode). Repair it with: $(joined_with ' && ' "${repairs[@]}")")
            fi
        fi
        [[ "$path" != / ]] || break
        path="${path%/*}"
        path="${path:-/}"
    done
}

# ---------------------------------------------------------------------------------------------------
# What is installed

os_release() { sed -n "s/^$1=//p" /etc/os-release | tr -d '"'; }

# On another system the other checks would only give misleading answers, so this one stops at once.
require_debian() {
    if [[ "$(os_release ID)" != debian || "$(os_release VERSION_CODENAME)" != trixie ]]; then
        refuse "This server runs $(plain "$(os_release PRETTY_NAME)"). emailsquire-setup supports only Debian 13 (trixie). What EmailSquire itself needs is in the install guide: $INSTALL_GUIDE"
    fi
    if [[ "$(getconf LONG_BIT)" != 64 ]]; then
        refuse 'This is a 32-bit Debian. EmailSquire needs a 64-bit one.'
    fi
}

# Sets INSTALL_KIND, and stops if another program or an upgrade has to continue first.
detect_install() {
    local state
    state="$(state_get state)"
    case "$state" in
        '' | setup-started | tarball) ;;
        upgrading) [[ "$UPGRADE" == yes ]] || refuse_unfinished ;;
        package | adopting)
            refuse "EmailSquire on this server belongs to its Debian package ($STATE_FILE says so). Use apt to change or upgrade it."
            ;;
        removed)
            refuse "EmailSquire's Debian package was removed from this server, but its data was kept ($STATE_FILE says so). Install the package again with apt to use that data."
            ;;
        *)
            refuse "$STATE_FILE has the unknown state '$(plain "$state")'. It may come from a newer release: use that release's emailsquire-setup."
            ;;
    esac
    if [[ "$state" == setup-started ]]; then
        INSTALL_KIND=resume
    elif has_env; then
        INSTALL_KIND=existing
    else
        INSTALL_KIND=new
    fi
    # The first run decides this before it changes anything, and writes it down: afterwards nobody could tell what was there
    # before. Without a decision, take it for an installation, because in one setup turns on and changes less.
    if [[ "$state" == setup-started && "$(state_get takes_over)" == no ]]; then
        TAKES_OVER=no
    elif [[ "$(state_get takes_over)" == yes ]] || has_env || has_units; then
        TAKES_OVER=yes
    fi
    # So is this, and for the same reason: mail that is there already is not from this installation.
    look_at_purge
    if [[ "$TAKES_OVER" == no ]]; then
        if [[ "$state" == setup-started && "$(state_get old_trash)" =~ ^(yes|no)$ ]]; then
            OLD_TRASH="${BASH_REMATCH[1]}"
        elif ! trash_is_empty; then
            OLD_TRASH=yes
        fi
    fi
    refuse_another_release
}
has_units() {
    local unit
    for unit in "$RELEASE_DIR"/deploy/systemd/*; do
        unit="/etc/systemd/system/${unit##*/}"
        if [[ -e "$unit" || -L "$unit" ]]; then return 0; fi
    done
    return 1
}

# Sets PURGE_TRASHES to the directories in which the purge timer's service deletes old archives, and PURGE_DAYS to how old
# they are then. A file of the operator's can name others than the helper does by itself. Both are empty if that cannot be
# told, and PURGE_DAYS is also empty if it is not the same everywhere.
PURGE_SERVICE=emailsquire-maildir-purge.service
PURGE_TRASHES=()
PURGE_DAYS=''
OLD_TRASH=no # yes if there was something in PURGE_TRASHES before a new installation began
look_at_purge() {
    local file="/etc/systemd/system/$PURGE_SERVICE" line name command word words root trash days
    local key='^[[:space:]]*(Exec(Condition|StartPre|Start|StartPost|Stop|StopPost))[[:space:]]*=[[:space:]]*(.*)$'
    # With a quote, a variable or a second command in the line, something else could be deleted than it seems.
    local odd='[^A-Za-z0-9=/._@:+! -]'
    local -A programs=()
    PURGE_TRASHES=() PURGE_DAYS=''
    # Setup puts this one there if there is none, or only a mask that somebody takes away.
    [[ -s "$file" ]] || file="$RELEASE_DIR/deploy/systemd/$PURGE_SERVICE"
    # systemd runs them all. An empty one takes back those before it, and a line that ends with a backslash goes on in the
    # next one.
    while IFS= read -r line; do
        [[ "$line" =~ $key ]] || continue
        name="${BASH_REMATCH[1]}" command="${BASH_REMATCH[3]//$'\t'/ }"
        if [[ -z "$command" ]]; then programs[$name]=''; else programs[$name]+="$command"$'\n'; fi
    done < <(awk '/^[ \t]*[#;]/ { next } sub(/\\$/, " ") { printf "%s", $0; next } { print }' \
        "$file" "/etc/systemd/system/$PURGE_SERVICE.d"/*.conf 2> /dev/null || true)
    [[ -n "${programs[ExecStart]:-}" ]] || return 0
    while IFS= read -r command; do
        [[ -n "$command" ]] || continue
        root=/var/vmail trash='' days=30
        if [[ "$command" =~ $odd || "$command " != */helpers/maildir.php\ purge\ * ]]; then root=''; fi
        read -ra words <<< "$command"
        for word in "${words[@]}"; do
            case "$word" in
                *..*) root='' ;;
                --trash-dir=/*) trash="${word#*=}" ;;
                --mail-root=/*) if [[ -n "$root" ]]; then root="${word#*=}"; fi ;;
                --retention-days=*) days="${word#*=}" ;;
                --trash-dir* | --mail-root* | --retention-days*) root='' ;;
            esac
        done
        if [[ -z "$root" ]]; then
            PURGE_TRASHES=() PURGE_DAYS=''
            return 0
        fi
        if ((${#PURGE_TRASHES[@]} == 0)); then PURGE_DAYS="$days"; elif [[ "$PURGE_DAYS" != "$days" ]]; then PURGE_DAYS=''; fi
        PURGE_TRASHES+=("$(realpath -ms -- "${trash:-$root/.emailsquire-trash}")")
    done < <(printf '%s' "${programs[@]}")
}

# Exits with 0 only if it has seen that nothing is in the directory, or that there is no such directory, and with 1 if
# there is something. "Not there" can also mean that this user may not look, so it has to be missing in the list of the
# nearest directory above it that can be read.
# shellcheck disable=SC2016 # another shell expands it
SEE_THAT_IT_IS_EMPTY='
    directory="$1"
    if [[ -d "$directory" ]]; then
        found="$(find -H "$directory" -mindepth 1 -print -quit)" || exit 2
        [[ -z "$found" ]]
        exit
    fi
    if [[ -e "$directory" || -L "$directory" ]]; then exit 1; fi
    while [[ -n "$directory" ]]; do
        above="${directory%/*}"
        if [[ -e "${above:-/}" || -L "$above" ]]; then
            found="$(find -H "${above:-/}" -mindepth 1 -maxdepth 1 -name "${directory##*/}")" || exit 2
            [[ -z "$found" ]] || exit 2
            exit 0
        fi
        directory="$above"
    done
    exit 2'
# Only a clear answer counts: whatever is in there could be deleted. On a network file system vmail may see more than root.
trash_is_empty() {
    local trash code
    ((${#PURGE_TRASHES[@]} > 0)) || return 1
    for trash in "${PURGE_TRASHES[@]}"; do
        code=0
        limited bash -c "$SEE_THAT_IT_IS_EMPTY" - "$trash" 2> /dev/null || code=$?
        case "$code" in
            0) ;;
            1) return 1 ;;
            *) as_user vmail timeout --kill-after=5 30 bash -c "$SEE_THAT_IT_IS_EMPTY" - "$trash" 2> /dev/null || return 1 ;;
        esac
    done
}

# To change to another release is an upgrade, which first makes a copy of the app's tables. Not for a new installation
# that never got to its end: there is nothing in its tables, and it may need a newer release to get there.
refuse_another_release() {
    local installed advice='' place=/opt/emailsquire/releases/installed
    if [[ -e "$CURRENT_LINK" && ! -L "$CURRENT_LINK" ]]; then
        if [[ -e "$place" || -L "$place" ]]; then place+="-$(date +%Y%m%d%H%M%S)"; fi
        refuse "$CURRENT_LINK is not a link to a release, so setup cannot tell which one is installed. If it is the release itself, give it a place of its own:
    mv -T $CURRENT_LINK $place && ln -sT $place $CURRENT_LINK
Then run the setup of that release, or upgrade to this one. $(how_to_upgrade)"
    fi
    if [[ ! -L "$CURRENT_LINK" || "$TAKES_OVER" == no || "$UPGRADE" == yes ]]; then return 0; fi
    installed="$(realpath -m "$CURRENT_LINK")"
    if [[ "$installed" == "$RELEASE_DIR" ]]; then return 0; fi
    if [[ -x "$installed/scripts/emailsquire-setup" ]]; then
        advice="
To check or repair the installed release instead, run its own setup: $(plain "$installed")/scripts/emailsquire-setup"
    fi
    refuse "EmailSquire on this server runs from $(plain "$installed"), and this setup belongs to another release. $(how_to_upgrade)$advice"
}
# check_release refuses every other place.
how_to_upgrade() {
    if [[ "$RELEASE_DIR" =~ ^/opt/emailsquire/releases/[A-Za-z0-9._-]+$ ]]; then
        echo "To upgrade to this one, run: $RELEASE_DIR/scripts/emailsquire-setup --upgrade"
    else
        echo "To upgrade to this one, extract its archive as root into a new directory in /opt/emailsquire/releases/, such as /opt/emailsquire/releases/v1.2.3, and run there: scripts/emailsquire-setup --upgrade"
    fi
}

# ---------------------------------------------------------------------------------------------------
# Settings

has_env() { [[ -e "$ENV_FILE" || -L "$ENV_FILE" ]]; }

declare -A ENV=()
ENV_READABLE=no

# Reads what the checks need from .env, except the password.
read_env() {
    local key value code
    for key in APP_ENV APP_URL DB_CONNECTION DB_SOCKET DB_HOST DB_PORT DB_DATABASE DB_USERNAME DB_URL DB_MIGRATOR_SOCKET DB_MIGRATOR_USERNAME \
        DB_MIGRATOR_PASSWORD DOVEADM_URL EMAILSQUIRE_MAIL_HOST EMAILSQUIRE_WEBMAIL_URL EMAILSQUIRE_GUIDE_SCHEMA \
        EMAILSQUIRE_MAIL_ROOT EMAILSQUIRE_TRASH_DIR EMAILSQUIRE_DKIM_DIR EMAILSQUIRE_DKIM_SELECTOR_MAP; do
        code=0
        value="$(env_get "$key")" || code=$?
        case "$code" in
            0) ENV[$key]="$value" ;;
            1) ;;
            *) return 0 ;;
        esac
    done
    ENV_READABLE=yes
}

# is_nothing VALUE: Laravel reads these words in .env as "no value".
is_nothing() {
    case "${1,,}" in
        '' | null | '(null)' | empty | '(empty)') return 0 ;;
    esac
    return 1
}
# env_value KEY: prints what the app gets for it, which may be nothing.
env_value() { is_nothing "${ENV[$1]:-}" || printf '%s' "${ENV[$1]}"; }

# confirm QUESTION: only y and yes count as a yes.
confirm() {
    local answer=''
    printf '\n%s [y/N] ' "$1"
    read -r answer || echo
    [[ "${answer,,}" == y || "${answer,,}" == yes ]]
}

# ask NAME CHECK RULE SUGGESTION QUESTION: sets the variable NAME to a valid answer.
ask() {
    local answer value
    while true; do
        printf '%s%s: ' "$5" "${4:+ [$4]}"
        if ! read -r answer; then
            echo
            refuse 'There was no answer.'
        fi
        [[ -n "$answer" ]] || answer="$4"
        [[ "$answer" != none ]] || answer=''
        if value="$("$2" "$answer")"; then
            printf -v "$1" '%s' "$value"
            return
        fi
        printf "'%s' %s. Please try again.\n" "$(plain "$answer")" "$3"
    done
}

MISSING_OPTIONS=()

# setting NAME OPTION CHECK RULE SUGGESTION QUESTION: sets NAME from the option, else by asking with the
# answer of the last run or SUGGESTION as default. If nobody can answer, only a saved answer counts.
setting() {
    local name="$1" option="$2" check="$3" saved
    if [[ -v "GIVEN[$option]" ]]; then
        printf -v "$name" '%s' "${GIVEN[$option]}"
        return
    fi
    saved="$(value_in "$CONF_FILE" "$name")"
    saved="$("$check" "$saved")" || saved=''
    if [[ "$ASSUME_YES" == no && -t 0 ]]; then
        ask "$name" "$check" "$4" "${saved:-$5}" "$6"
    elif [[ -n "$saved" || "$option" == webmail-url ]]; then
        printf -v "$name" '%s' "$saved"
    else
        MISSING_OPTIONS+=("--$option=")
    fi
}

# not_used OPTION VALUE KEY: .env wins over an option that says something else.
not_used() {
    if [[ -v "GIVEN[$1]" && "${GIVEN[$1]}" != "$2" ]]; then
        note "--$1=${GIVEN[$1]} is not used, because $3 in $ENV_FILE says '$(plain "$2")'."
    fi
}

# An installed EmailSquire keeps what .env says, so nothing is asked.
settings_from_env() {
    local url="${ENV[APP_URL]:-}"
    if [[ "$url" =~ ^https://([^/]+)/?$ ]]; then
        ADMIN_HOST="$(valid_host "${BASH_REMATCH[1]}")" || ADMIN_HOST=''
    fi
    MAIL_HOST="${ENV[EMAILSQUIRE_MAIL_HOST]:-}"
    WEBMAIL_URL="${ENV[EMAILSQUIRE_WEBMAIL_URL]:-}"
    if [[ "${ENV[DOVEADM_URL]-http://127.0.0.1:8080/}" =~ ^http://(127\.0\.0\.1|localhost):([0-9]+)(/|$) ]]; then
        DOVEADM_PORT="$(valid_port "${BASH_REMATCH[2]}")" || DOVEADM_PORT=''
    else
        DOVEADM_PORT=''
    fi
    not_used mail-host "$MAIL_HOST" EMAILSQUIRE_MAIL_HOST
    not_used webmail-url "$WEBMAIL_URL" EMAILSQUIRE_WEBMAIL_URL
    if [[ -n "$DOVEADM_PORT" ]]; then not_used doveadm-port "$DOVEADM_PORT" DOVEADM_URL; fi

    ADMIN_EMAIL="${GIVEN[admin-email]:-$(value_in "$CONF_FILE" ADMIN_EMAIL)}"
    ADMIN_EMAIL="$(valid_email "$ADMIN_EMAIL")" || ADMIN_EMAIL=''
}

settings_from_answers() {
    local suggestion
    suggestion="$(limited postconf -h myhostname 2> /dev/null)" || suggestion=''
    suggestion="$(valid_host "$suggestion")" || suggestion=''
    setting ADMIN_HOST admin-host valid_host "$HOST_RULE" '' \
        'Host name for the console, such as admin.example.org'
    setting MAIL_HOST mail-host valid_host "$HOST_RULE" "$suggestion" \
        'Host name that mail programs use for this server'
    setting ADMIN_EMAIL admin-email valid_email "$EMAIL_RULE" '' \
        'Email address of the first administrator'
    setting WEBMAIL_URL webmail-url valid_webmail_url "$WEBMAIL_RULE" '' \
        'Address of your webmail, starting with https:// (optional: press Enter or type none to leave it out)'
    if ((${#MISSING_OPTIONS[@]} > 0)); then
        usage_error "these options are needed when nothing can be asked: ${MISSING_OPTIONS[*]}"
    fi
    DOVEADM_PORT="${GIVEN[doveadm-port]:-$(value_in "$CONF_FILE" DOVEADM_PORT)}"
    DOVEADM_PORT="$(valid_port "$DOVEADM_PORT")" || DOVEADM_PORT=8080
}

read_settings() {
    if has_env; then
        read_env
        settings_from_env
    else
        settings_from_answers
    fi
    if [[ ! -v "GIVEN[cert]" ]]; then
        # check_certificate looks at them.
        CERT_FILE="$(value_in "$CONF_FILE" CERT_FILE)" KEY_FILE="$(value_in "$CONF_FILE" KEY_FILE)"
        return 0
    fi
    CERT_FILE="${GIVEN[cert]}" KEY_FILE="${GIVEN[key]}"
    # Both empty: from now on without them, so with certbot.
    if [[ -n "$CERT_FILE$KEY_FILE" ]]; then
        local rule='is not a file that can be used. Give the full path (letters, digits and . _ / + = , : ~ - only) of a file that root can read'
        valid_file "$CERT_FILE" > /dev/null || usage_error "the certificate '$(plain "$CERT_FILE")' $rule"
        valid_file "$KEY_FILE" > /dev/null || usage_error "the key '$(plain "$KEY_FILE")' $rule"
    fi
}

# ---------------------------------------------------------------------------------------------------
# Checks

check_release() {
    local version=''
    if [[ ! "$RELEASE_DIR" =~ ^/opt/emailsquire/releases/[A-Za-z0-9._-]+$ ]]; then
        problem "This release is in $(plain "$RELEASE_DIR"), but EmailSquire runs only from a directory in /opt/emailsquire/releases/.
Extract the archive as root into a new directory there, such as /opt/emailsquire/releases/v1.2.3, and run scripts/emailsquire-setup in it."
        return
    fi
    if [[ -f "$RELEASE_DIR/VERSION" ]]; then version="$(< "$RELEASE_DIR/VERSION")"; fi
    if [[ ! "$version" =~ ^[A-Za-z0-9._-]+$ || ! -f "$RELEASE_DIR/vendor/autoload.php" ]]; then
        problem "The release in $RELEASE_DIR is not complete. Extract the archive again into a new directory."
        return
    fi
    passed "release $version"
}

check_maintenance() {
    # Our own, from the last run.
    if [[ "$UPGRADE" == yes && "$(state_get state)" == upgrading ]]; then return 0; fi
    if [[ -e "$MAINTENANCE" || -L "$MAINTENANCE" ]]; then
        problem "EmailSquire is stopped for maintenance: $MAINTENANCE exists, and its services do not start while it is there. When the maintenance is over, remove that file."
    fi
}

# Sets MISSING_PACKAGES. One that is not completely installed is missing as well, one on hold is not.
find_missing_packages() {
    local package
    MISSING_PACKAGES=()
    for package in "${PACKAGES[@]}"; do
        # shellcheck disable=SC2016 # dpkg-query's own placeholder
        if [[ "$(dpkg-query -W -f '${db:Status-Status}' "$package" 2> /dev/null || true)" != installed ]]; then
            MISSING_PACKAGES+=("$package")
        fi
    done
}

# What dpkg has not finished installing or removing. DAMAGED are those of them that have to be unpacked again,
# and FOREIGN those that setup has no business repairing.
UNFINISHED=()
DAMAGED=()
FOREIGN=()
# Returns 1 if dpkg-query gives no answer. This is not `dpkg --audit`, because that also lists every package
# that comes without checksums, for ever.
find_unfinished_packages() {
    local list native own name status flag
    UNFINISHED=() DAMAGED=() FOREIGN=()
    # shellcheck disable=SC2016 # dpkg-query's own placeholders
    list="$(limited dpkg-query -W -f '${binary:Package} ${db:Status-Status} ${db:Status-Eflag}\n' 2> /dev/null)" || return 1
    [[ -n "$list" ]] || return 1
    native="$(dpkg --print-architecture)" || return 1
    # Those that setup was installing when the last run was stopped, as apt-get names them.
    own=" $(state_get packages) "
    while read -r name status flag; do
        case "$flag $status" in
            'ok installed' | 'ok config-files' | 'ok not-installed') continue ;;
        esac
        name="${name%":$native"}"
        UNFINISHED+=("$name")
        case "$flag $status" in
            # Also what an installation of other packages leaves when it is stopped while it runs the triggers
            # of this one. dpkg finishes that without changing a version.
            'ok half-configured' | 'ok triggers-'*) continue ;;
            'ok unpacked') ;;
            *) DAMAGED+=("$name") ;;
        esac
        if [[ "$own" != *" $name "* ]]; then FOREIGN+=("$name"); fi
    done <<< "$list"
    # dpkg notes here what it is doing, and apt-get refuses to work while such a note is left.
    if ((${#UNFINISHED[@]} == 0)) && [[ -n "$(find /var/lib/dpkg/updates -type f)" ]]; then
        UNFINISHED=('(the last one it worked on)')
    fi
}

# with_versions PACKAGE...: prints the names, and both versions where the package sources have another one
# than dpkg. Without apt's cache files, which apt-cache would write.
with_versions() {
    local name have offered text='' offers
    offers="$(limited apt-cache -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache= policy "$@" 2> /dev/null \
        | awk '/^[^ ].*:$/ { name = substr($0, 1, length($0) - 1) } $1 == "Candidate:" && $2 != "(none)" { print name, $2 }')" || offers=''
    for name in "$@"; do
        # shellcheck disable=SC2016 # dpkg-query's own placeholder
        have="$(dpkg-query -W -f '${Version}' "$name" 2> /dev/null)" || have=''
        offered="$(name="$name" awk '$1 == ENVIRON["name"] { print $2; exit }' <<< "$offers")"
        text+=", $name"
        if [[ -n "$have" && -n "$offered" && "$have" != "$offered" ]]; then
            text+=" (version $have here, $offered in the package sources)"
        fi
    done
    plain "${text#, }"
}

# unfinished_advice PACKAGE...: what the owner has to do about these. The order of the commands matters:
# apt-get refuses to work before dpkg has finished what it can, and --fix-broken neither repairs every
# damaged package nor always says so.
unfinished_advice() {
    local name damaged=''
    for name in "$@"; do
        if [[ " ${DAMAGED[*]} " == *" $name "* ]]; then damaged+=" $name"; fi
    done
    printf '%s\n' "dpkg has not finished installing or removing these packages: $(with_versions "$@").
If an installation is running now, such as an unattended upgrade, wait until it has ended. If not, it was interrupted. Run the first of these commands, and the next one if setup still reports this:
    dpkg --configure -a"
    if [[ -n "$damaged" ]]; then printf '    apt-get install --reinstall%s\n' "$(plain "$damaged")"; fi
    printf '    apt-get --fix-broken install\n'
}

check_packages() {
    local names
    find_missing_packages
    if [[ "$UPGRADE" == yes ]] && ((${#MISSING_PACKAGES[@]} > 0)); then
        problem "These packages are missing. An upgrade does not install any. Do it yourself:
    apt-get install ${MISSING_PACKAGES[*]}"
    fi
    if ! find_unfinished_packages; then
        unchecked 'Whether all packages are completely installed' dpkg-query
        return 0
    fi
    # Only what setup itself began is for setup to finish.
    names=("${UNFINISHED[@]}")
    if [[ "$INSTALL_KIND" == resume ]]; then names=("${FOREIGN[@]}"); fi
    if ((${#names[@]} > 0)); then problem "$(unfinished_advice "${names[@]}")"; fi
}

# owned_by USER DIRECTORY
owned_by() {
    if [[ -L "$2" || ! -d "$2" ]]; then
        problem "$2 is not a directory (or it is a symbolic link, which EmailSquire's helpers refuse). The ISPmail guide's installer makes it."
    elif [[ "$(stat -c %U "$2")" != "$1" ]]; then
        problem "$2 belongs to the user $(plain "$(stat -c %U "$2")") instead of $1. Find out why, then give it back: chown $1:$1 $2"
    else
        return 0
    fi
    return 1
}

check_users() {
    local user code good=yes
    for user in vmail _rspamd; do
        code=0
        limited getent passwd "$user" > /dev/null || code=$?
        case "$code" in
            0) ;;
            2) # getent's answer for a name that it does not know
                good=no
                problem "The system user $user does not exist. The ISPmail guide's mail server has it; EmailSquire needs it."
                ;;
            *)
                good=no
                unchecked "Whether the system user $user exists" "getent passwd $user"
                ;;
        esac
    done
    [[ "$good" == yes ]] || return 0
    owned_by vmail /var/vmail || good=no
    # A server without any DKIM key may not have this one yet; setup makes it then.
    if [[ -e /var/lib/rspamd/dkim || -L /var/lib/rspamd/dkim ]]; then
        owned_by _rspamd /var/lib/rspamd/dkim || good=no
    fi
    if [[ "$good" == yes ]]; then passed 'mail directories and their owners'; fi
}

# Setup leaves the modes of directories that were there before, see make_directories. So an account may not get into one
# that it needs, and everybody may be able to write in one.
check_directories() {
    local user accounts=() directory closed mode
    [[ "$TAKES_OVER" == yes ]] || return 0
    for user in emailsquire www-data vmail _rspamd; do
        if limited getent passwd "$user" > /dev/null; then accounts+=("$user"); fi
    done
    # The first one that is closed hides those in it.
    for directory in /opt/emailsquire /opt/emailsquire/releases "$RELEASE_DIR"; do
        closed=''
        for user in "${accounts[@]}"; do
            if [[ -d "$directory" ]] && ! may_use "$user" "$directory" -x; then closed+="${closed:+, }$user"; fi
        done
        if [[ -n "$closed" ]]; then
            closed_directory "$directory" "$closed" "chmod a+rx $directory"
            break
        fi
    done
    if [[ " ${accounts[*]} " == *' emailsquire '* ]]; then
        if [[ -d /etc/emailsquire ]] && ! may_use emailsquire /etc/emailsquire -x; then
            closed_directory /etc/emailsquire emailsquire 'chown root:emailsquire /etc/emailsquire' 'chmod 0750 /etc/emailsquire'
        fi
        if [[ -d /var/lib/emailsquire ]] && ! may_use emailsquire /var/lib/emailsquire -x; then
            closed_directory /var/lib/emailsquire emailsquire 'chmod a+x /var/lib/emailsquire'
        else
            check_apps_directory /var/lib/emailsquire/storage
            check_apps_directory /var/lib/emailsquire/cache -maxdepth 0
        fi
    fi
    if [[ " ${accounts[*]} " == *' _rspamd '* && -d /etc/rspamd/emailsquire ]] \
        && ! may_use _rspamd /etc/rspamd/emailsquire -r -w -x; then
        closed_directory /etc/rspamd/emailsquire _rspamd 'chown root:_rspamd /etc/rspamd/emailsquire' 'chmod 0770 /etc/rspamd/emailsquire'
    fi
    # Setup makes it vmail's again, so only the owner's part of the mode counts.
    if [[ -d "$TRASH_DIR" && ! -L "$TRASH_DIR" ]]; then
        mode="$(stat -c %a "$TRASH_DIR")"
        if (((8#$mode & 0700) != 0700)); then closed_directory "$TRASH_DIR" vmail "chmod u+rwx $TRASH_DIR"; fi
    fi
    # Those that root writes in are refused before, see check_roots_directories.
    for directory in /var/lib/emailsquire/storage /var/lib/emailsquire/cache /etc/rspamd/emailsquire "$TRASH_DIR"; do
        if [[ -d "$directory" ]] && mode="$(stat -c %a "$directory")" && (((8#$mode & 0002) != 0)); then
            mode="Every account on this server can write in $directory (mode $mode). Setup leaves that as it is. To close it: chmod o-w $directory"
            note "$mode"
            TODO+=("$mode")
        fi
    done
}
# may_use USER DIRECTORY TEST...: each is an option of test, such as -x.
may_use() {
    local option
    for option in "${@:3}"; do as_user "$1" test "$option" "$2" 2> /dev/null || return 1; done
}
# closed_directory DIRECTORY USERS COMMAND...
closed_directory() {
    problem "$1 is closed to accounts that need it: $2. Setup does not change the mode of a directory that was there before. Open it:
$(printf '    %s\n' "${@:3}")"
}
# check_apps_directory DIRECTORY [FIND-OPTION...]: the app has to be able to write in it and in those below it. The
# lost+found of a file system is root's and stays so.
check_apps_directory() {
    local closed repair=("chown -hR emailsquire:emailsquire $1" "chmod -R u+rwX $1")
    [[ -d "$1" ]] || return 0
    # find fails as well where it may not look, and has printed that directory then.
    closed="$(as_app find -H "$1" "${@:2}" -name lost+found -prune -o -type d ! '(' -readable -writable -executable ')' -print -quit 2> /dev/null)" || true
    [[ -n "$closed" ]] || return 0
    if [[ -n "$(find -H "$1" -name lost+found -print -quit)" ]]; then
        repair=("find $1 -name lost+found -prune -o -exec chown -h emailsquire:emailsquire {} +"
            "find $1 -name lost+found -prune -o ! -type l -exec chmod u+rwX {} +")
    fi
    problem "The app's account emailsquire cannot read and write in $(plain "$closed"). Give everything in $1 back to it:
$(printf '    %s\n' "${repair[@]}")"
}

declare -A BROKEN=() # services whose configuration was not accepted, so that other checks need not repeat it
DOVECOT_RUNS=no

is_running() {
    # systemd calls Postfix active even when none of it runs.
    if [[ "$1" == postfix ]]; then
        limited postfix status &> /dev/null
    else
        limited systemctl is-active --quiet "$1"
    fi
}

# Only reads: `postfix check` is not used, because it makes directories that are missing.
test_config() {
    case "$1" in
        postfix) limited postconf -n && limited postconf -M ;;
        dovecot) limited doveconf -n ;;
        rspamd) limited rspamadm configtest >&2 ;; # says what is wrong on stdout
        apache2) limited apache2ctl -t ;;
    esac
}

# The console's site can keep Apache from starting, and the webmail with it: most likely its certificate is gone.
# look_at_site finds that out. SITE_REASON is what Apache says about it, or empty if that site is not the only
# reason. SITE_BROKEN is yes if the site is also as setup has written it. Then setup repairs it, and it is no problem:
# setup could not go on if it were one, and neither could certbot.
SITE_LOOKED=no
SITE_REASON=''
SITE_BROKEN=no
APACHE_DOWN=no
look_at_site() {
    local code=0 reason=''
    SITE_LOOKED=yes SITE_REASON='' SITE_BROKEN=no APACHE_DOWN=no
    command -v apache2ctl > /dev/null || return 0
    is_running apache2 || code=$?
    case "$code" in
        0) ;;
        124 | 126 | 127 | 137) return 0 ;;
        *) APACHE_DOWN=yes ;;
    esac
    if [[ ! -L "$SITE_LINK" ]] || has_foreign_link; then return 0; fi
    code=0
    reason="$(test_config apache2 2>&1 > /dev/null)" || code=$?
    case "$code" in
        0)
            [[ "$APACHE_DOWN" == yes ]] || return 0
            reason="$(site_ended_apache)" || return 0
            ;;
        124 | 126 | 127 | 137) return 0 ;;
    esac
    works_without_site || return 0
    SITE_REASON="${reason:-apache2ctl -t failed.}"
    if grep -qxF "$(file_state "$SITE_CONF")" <<< "$(generated_hashes "$SITE_CONF")"; then SITE_BROKEN=yes; fi
}
# Whether Apache accepts its configuration without the console's site.
works_without_site() {
    local code=0
    make_work_dir
    { copy_apache && rm -f "$WORK_DIR/apache2/sites-enabled/${SITE_LINK##*/}" && test_apache_copy > /dev/null; } || code=1
    remove_work_dir
    return "$code"
}
# Prints why Apache is down, if its last start or reload failed because of the console's site and `apache2ctl -t` finds
# nothing wrong now. The file that was missing then may be back. Or it is about the certificate or the key: -t does not
# look into those, and Apache writes the reason to the site's own log and "Configuration Failed" to its main one.
site_ended_apache() {
    local log=/var/log/apache2 reason ended said
    # Only what came after the last thing that systemd did with it.
    reason="$(limited journalctl -q -o cat -n 50 -u apache2 2> /dev/null \
        | awk '/^(Starting|Started|Reloading|Reloaded|Stopping|Stopped) / { text = ""; next } { text = text $0 "\n" } END { printf "%s", text }')" || reason=''
    if [[ "$reason" == *"$SITE_LINK"* ]]; then
        grep -F -A 1 -e "$SITE_LINK" <<< "$reason"
        return 0
    fi
    [[ "$(tail -n 1 "$log/error.log" 2> /dev/null)" == *'Configuration Failed'* ]] || return 1
    reason="$(tail -n 2 "$log/emailsquire-error.log" 2> /dev/null)" || return 1
    [[ "$reason" == *':emerg]'* ]] || return 1
    ended="$(stat -c %Y "$log/error.log")" && said="$(stat -c %Y "$log/emailsquire-error.log")" || return 1
    ((ended - said <= 2 && said - ended <= 2)) || return 1
    sed -E 's/^(\[[^]]*\] )+//' <<< "$reason"
}

# Before every refusal: how to get the webmail back, if the console's site is the reason that it is down.
PORT_TAKEN=''
RESCUED=no
rescue_advice() {
    # Without the lock another run may be at work.
    if [[ "$LOCKED" == no || "$RESCUED" == yes ]]; then return 0; fi
    RESCUED=yes
    if [[ "$SITE_LOOKED" == no ]]; then look_at_site; fi
    [[ -n "$SITE_REASON" ]] || return 0
    if [[ "$APACHE_DOWN" == yes ]]; then
        complain '' "Apache does not run, and neither does the webmail in it, because of the console's site $SITE_LINK:
$(excerpt "$SITE_REASON")
To get the webmail back now, without the console,${PORT_TAKEN:+ first stop $PORT_TAKEN. Then} run these two commands:
    a2dissite ${SITE_CONF##*/}
    systemctl start apache2
Setup enables that site again when it can be used." ''
    else
        complain '' "Apache still runs, but it would not start again, for example when the server restarts, and neither would the webmail in it. The reason is the console's site $SITE_LINK:
$(excerpt "$SITE_REASON")
If you cannot go on with setup soon, disable that site:
    a2dissite ${SITE_CONF##*/}" ''
    fi
}

# works NAME UNIT PROGRAM: the service is installed, runs, and accepts its configuration.
works() {
    local name="$1" unit="$2" code=0 out good=yes
    if ! command -v "$3" > /dev/null; then
        BROKEN[$unit]=yes
        problem "$name is not installed ($3 is missing). emailsquire-setup needs the mail server that the ISPmail guide's installer sets up."
        return 1
    fi
    if [[ "$unit" == apache2 ]]; then
        look_at_site
        if [[ -n "$SITE_REASON" ]]; then
            # With a configuration that is not valid, other checks get no answer from apache2ctl.
            if ! test_config apache2 &> /dev/null; then BROKEN[apache2]=yes; fi
            # The plan speaks of it.
            if [[ "$SITE_BROKEN" == yes ]]; then return 1; fi
            problem "Apache $(if [[ "$APACHE_DOWN" == yes ]]; then echo 'does not start'; else echo 'would not start again'; fi) because of $SITE_LINK. That file was changed on this server, so setup does not repair it. Correct it, or what it names:
$(excerpt "$SITE_REASON")"
            return 1
        fi
    fi
    is_running "$unit" || code=$?
    case "$code" in
        0) ;;
        124 | 126 | 127 | 137)
            good=no
            problem "Whether $name is running could not be checked. Look at systemctl status $unit."
            ;;
        *)
            good=no
            problem "$name is not running. Look at systemctl status $unit, then start it: systemctl start $unit$(
                # Its log may have been rotated since.
                if [[ "$unit" == apache2 && -L "$SITE_LINK" ]]; then
                    printf '\n%s' "If it does not start, run setup again: it then looks whether the console's site is the reason."
                fi
            )"
            ;;
    esac
    code=0
    out="$(test_config "$unit" 2>&1 > /dev/null)" || code=$?
    case "$code" in
        0) ;;
        124 | 126 | 127 | 137)
            good=no
            BROKEN[$unit]=yes
            problem "$name's configuration could not be checked, because $3 gave no answer. Run setup again; if this stays, run $3 yourself to see why."
            ;;
        *)
            BROKEN[$unit]=yes
            good=no
            problem "$name's configuration has an error. Nothing may be added to it until this is fixed:
$(excerpt "$out")"
            ;;
    esac
    [[ "$good" == yes ]]
}

check_services() {
    local good=()
    if works Postfix postfix postconf; then good+=(Postfix); fi
    if works Dovecot dovecot doveconf; then good+=(Dovecot); fi
    if works rspamd rspamd rspamadm; then good+=(rspamd); fi
    if works Apache apache2 apache2ctl; then good+=(Apache); fi
    if ((${#good[@]} > 0)); then passed "running, with a valid configuration: ${good[*]}"; fi
    if is_running dovecot; then DOVECOT_RUNS=yes; fi
    check_dovecot_version
}

check_dovecot_version() {
    local version
    command -v dovecot > /dev/null || return 0 # reported above
    version="$(limited dovecot --version 2> /dev/null)" || version=''
    version="${version%%[- ]*}"
    if [[ ! "$version" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        unchecked 'The Dovecot version' 'dovecot --version'
    elif dpkg --compare-versions "$version" ge 2.4.6; then
        problem "Dovecot $version is installed. This EmailSquire release works only with Dovecot versions before 2.4.6; look for a newer release."
    fi
}

check_doveadm() {
    local port="$DOVEADM_PORT"
    if [[ -n "$port" ]]; then
        check_doveadm_port "$port"
    else
        problem "DOVEADM_URL in $ENV_FILE is not an address on this server such as http://127.0.0.1:8080/doveadm/v1. emailsquire-setup supports only that. Correct it, or keep this installation up to date by hand, with the install guide."
    fi
    if [[ ! -v "BROKEN[dovecot]" ]]; then
        check_doveadm_key
        check_dovecot_log
    fi
}

# Whether step_dovecot will write our file. Also "no" if that cannot be known here: the step looks again.
will_write_dovecot_conf() {
    local state content
    state="$(file_state "$DOVECOT_CONF")" || return 1
    if [[ "$state" == - ]]; then return 0; fi
    # Not ours, or the owner has changed it.
    grep -qxF "$state" <<< "$(generated_hashes "$DOVECOT_CONF")" || return 1
    # A new .env gets a new key, which this file does not have.
    has_env || return 0
    [[ -n "$DOVEADM_PORT" ]] && read_doveadm_key || return 1
    content="$(dovecot_conf)" || return 1
    DOVEADM_KEY=''
    [[ "$(printf '%s\n' "$content" | sha256sum | cut -d ' ' -f 1)" != "$state" ]]
}

# Setup proves with the journal that Dovecot has accepted a change. Better now than when half is installed.
check_dovecot_log() {
    local log
    will_write_dovecot_conf || return 0
    log="$(limited doveconf -h log_path 2> /dev/null)" || log=''
    if [[ -z "$log" ]]; then
        unchecked 'Where Dovecot logs (log_path)' 'doveconf -h log_path'
    elif ! logs_to_journal "$log"; then
        problem "Dovecot logs to $(plain "$log") (log_path). Setup has to write $DOVECOT_CONF, and only the journal would show whether Dovecot accepts it. $(dovecot_log_advice)"
    fi
}

# Sets LISTENERS to what ss says about the programs that listen on TCP ports, or fails.
LISTENERS=''
list_listeners() {
    LISTENERS="$(limited ss -ltnp 2> /dev/null)" || return 1
    # The heading shows that a list without listeners is an answer too. Anything else in it is not.
    awk '
        NR == 1 { if ($1 != "State" || !/Local Address:Port/) bad = 1; next }
        $1 != "LISTEN" || NF < 5 { bad = 1 }
        END { exit (NR == 0 || bad) }' <<< "$LISTENERS"
}
# The name of the program in a line of LISTENERS.
listener_name() { sed -n 's/.*users:(("\([^"]*\)".*/\1/p' <<< "$1"; }

# Apache ends if it has to listen on a port that another program has, which `apache2ctl -t` does not see. An Apache
# that does not run cannot have the ports itself, but setup may be about to start it.
check_web_ports() {
    local port lines
    if [[ "$SITE_BROKEN" == no ]] && { [[ -v "BROKEN[apache2]" ]] || ! is_running apache2; }; then return 0; fi # reported above
    if ! list_listeners; then
        unchecked 'Whether Apache can use the ports 80 and 443' 'ss -ltnp'
        return
    fi
    for port in 80 443; do
        lines="$(awk -v port="$port" 'NR > 1 && $4 ~ (":" port "$")' <<< "$LISTENERS")"
        if [[ "$lines" == *'(("apache2"'* ]]; then continue; fi
        if [[ -n "$lines" ]]; then
            PORT_TAKEN="$(plain "$(listener_name "$(head -n 1 <<< "$lines")")"), which listens on port $port"
            problem "Apache needs port $port for the console, but $(plain "$(listener_name "$(head -n 1 <<< "$lines")")") already listens on $(plain "$(awk 'NR == 1 { print $4 }' <<< "$lines")"). Stop that program or give it another port."
        elif [[ "$APACHE_DOWN" == yes ]]; then
            continue
        # Without its module for HTTPS, Debian's ports.conf does not ask for 443. Setup enables the module.
        elif [[ "$port" == 80 || -e "$APACHE_DIR/mods-enabled/ssl.load" ]]; then
            problem "Apache does not listen on port $port, which the console needs. Look at the Listen lines in $APACHE_DIR/ports.conf."
        fi
    done
}

check_doveadm_port() {
    local port="$1" line address process advice=''
    if ! list_listeners; then
        unchecked "Whether port $port is free for Dovecot's API" 'ss -ltnp'
        return
    fi
    # The first listener that keeps Dovecot from using the port on 127.0.0.1. ss shows "*" for a socket that
    # takes IPv4 as well, and "[::]" for one that does not.
    line="$(awk -v port=":$port" '
        $4 == "127.0.0.1" port || $4 == "0.0.0.0" port || $4 == "*" port || $4 == "[::ffff:127.0.0.1]" port {
            if (!found) print
            found = 1
        }' <<< "$LISTENERS")"
    [[ -n "$line" ]] || return 0
    process="$(listener_name "$line")"
    if [[ "$process" == dovecot ]] && grep -qsE "^[[:space:]]*port[[:space:]]*=[[:space:]]*${port}[[:space:]]*$" "$DOVECOT_CONF"; then
        return
    fi
    address="$(awk '{ print $4 }' <<< "$line")"
    if [[ "$process" == dovecot && ! -e "$DOVECOT_CONF" ]]; then
        advice="If that is left from a change that setup has undone, reload Dovecot: systemctl reload dovecot. If not, "
    fi
    if has_env; then
        advice+="DOVEADM_URL in $ENV_FILE names that port. Stop the other program, or change the port there to a free one."
    else
        advice+="Pick a free port with --doveadm-port, for example --doveadm-port=$((port < 65535 ? port + 1 : 8080))."
    fi
    problem "Dovecot's API needs port $port on 127.0.0.1, but $(plain "${process:-another program}") already listens on $(plain "$address").
$advice"
}

check_doveadm_key() {
    local key files code=0
    # The key itself is a secret: only whether there is one matters.
    if ! key="$(limited doveconf -h doveadm_api_key 2> /dev/null)"; then
        unchecked 'Whether Dovecot already has an API key (doveadm_api_key)' 'doveconf -h doveadm_api_key'
        return
    fi
    files="$(grep -rlE --include='*.conf' '^[[:space:]]*doveadm_api_key[[:space:]]*=' /etc/dovecot 2> /dev/null)" || code=$?
    if ((code > 1)); then
        unchecked 'Where Dovecot gets its API key (doveadm_api_key)' 'grep -r doveadm_api_key /etc/dovecot'
        return
    fi
    # With our file in place the key is normally ours, so only Dovecot's other files can tell.
    files="$(grep -vxF "$DOVECOT_CONF" <<< "$files")" || files=''
    if [[ -n "$key" && ( -n "$files" || ! -e "$DOVECOT_CONF" ) ]]; then
        problem "Dovecot already has an API key (doveadm_api_key), set in: $(plain "${files//$'\n'/, }")${files:+.}
EmailSquire sets its own in $DOVECOT_CONF, and there can be only one. If nothing uses the old key, remove that line and run setup again. Otherwise setup cannot be used on this server: install and upgrade EmailSquire by hand, with sections 1 to 12 and 16 of the install guide."
    fi
}

# Sets MAP_IN_USE to the selector map that rspamd reads: a path, or nothing if it reads none.
MAP_IN_USE=''
check_selector_map() {
    local dump lines
    # check_services has reported an invalid configuration.
    if [[ -v "BROKEN[rspamd]" ]]; then return 0; fi
    if ! dump="$(limited rspamadm configdump dkim_signing 2> /dev/null)" || [[ "$dump" != *'*** Section dkim_signing ***'* ]]; then
        unchecked 'Where rspamd reads its DKIM selectors' 'rspamadm configdump dkim_signing'
        return
    fi
    lines="$(grep -E '^[[:space:]]*selector_map[^A-Za-z0-9_]' <<< "$dump")" || {
        passed 'rspamd reads no DKIM selector map yet'
        return
    }
    if [[ "$lines" =~ ^selector_map\ =\ \"([^\"]*)\"\;$ ]]; then MAP_IN_USE="${BASH_REMATCH[1]}"; fi
    if [[ "$MAP_IN_USE" != "$GUIDE_MAP" && "$MAP_IN_USE" != "$OUR_MAP" ]]; then
        problem "rspamd reads its DKIM selectors from a place that setup does not know:
$(excerpt "$lines")
It can take over only the guide's file, $GUIDE_MAP. Look for selector_map in /etc/rspamd/local.d/dkim_signing.conf and /etc/rspamd/override.d/dkim_signing.conf, then do steps 1 to 3 of section 10 of the install guide with your own list and run setup again."
    elif [[ "$MAP_IN_USE" == "$GUIDE_MAP" && -e "$GUIDE_MAP" && -e "$OUR_MAP" ]] && ! cmp -s "$GUIDE_MAP" "$OUR_MAP"; then
        problem "There are two lists of DKIM selectors and they differ: $GUIDE_MAP, which rspamd reads, and $OUR_MAP, which it would read after setup. Mail could then be signed with a wrong key.
Compare them with diff. Make the second one like the first, or remove it: setup then copies the first."
    else
        passed 'DKIM selector map'
    fi
}

# The guide's list is copied only if rspamd uses it. Otherwise its lines would choose keys that are not in use.
has_map_to_copy() { [[ "$MAP_IN_USE" == "$GUIDE_MAP" && -e "$GUIDE_MAP" && ! -e "$OUR_MAP" && ! -L "$OUR_MAP" ]]; }

# Prints the address, the kind (name, alias or wild), the name and the file of every name in Apache's
# list of sites, with tabs between them. Reads the list from stdin:
#
#     192.0.2.7:443          is a NameVirtualHost
#              default server a.example (/etc/apache2/sites-enabled/a.conf:1)
#              port 443 namevhost a.example (/etc/apache2/sites-enabled/a.conf:1)
#                      alias b.example
#                      wild alias *.example
#     *:80                   a.example (/etc/apache2/sites-enabled/a.conf:9)
#
# A file name can have spaces and parentheses, so each line is read from its start.
site_names() {
    awk '
        function site(text) {
            name = tolower(text); sub(/ \(.*/, "", name)
            file = text; sub(/^[^ ]* \(/, "", file); sub(/:[0-9]+\)$/, "", file)
            print address "\tname\t" name "\t" file
        }
        /^[^ ]+ +is a NameVirtualHost$/ { address = $1; next }
        /^[^ ]+ +[^ ]+ \(.*:[0-9]+\)$/ { address = $1; text = $0; sub(/^[^ ]+ +/, "", text); site(text); next }
        /^ +port [^ ]+ namevhost / { text = $0; sub(/^ +port [^ ]+ namevhost /, "", text); site(text); next }
        /^ +alias / { print address "\talias\t" tolower($2) "\t" file; next }
        /^ +wild alias / { print address "\twild\t" tolower($3) "\t" file }
    '
}

# Sets SITES to site_names' list, or fails. Apache leaves out the aliases of a site that is alone on its
# address and port. So the first list gives the addresses, and for the second one an empty site is added on
# each of them, only for that command. Its name also shows that the list is complete.
SITES=''
list_sites() {
    local dump address extra=() empty=emailsquire-setup.invalid
    local -A addresses=(['*:80']=1 ['*:443']=1)
    dump="$(limited apache2ctl -t -D DUMP_VHOSTS 2> /dev/null)" || return 1
    [[ "$dump" == *'VirtualHost configuration:'* ]] || return 1
    while read -r address; do
        [[ "$address" =~ ^([0-9.]+|\*|\[[0-9a-f:.]+\]):([0-9]+|\*)$ ]] || return 1
        addresses[$address]=1
    done < <(awk '/^[^ ]+ +(is a NameVirtualHost$|[^ ]+ \()/ { print $1 }' <<< "$dump")
    for address in "${!addresses[@]}"; do
        extra+=(-c "<VirtualHost $address>" -c "ServerName $empty" -c '</VirtualHost>')
    done
    dump="$(limited apache2ctl -t -D DUMP_VHOSTS "${extra[@]}" 2> /dev/null)" || return 1
    SITES="$(site_names <<< "$dump")"
    for address in "${!addresses[@]}"; do
        [[ "$SITES" == *"$address"$'\tname\t'"$empty"$'\t'* ]] || return 1
    done
}

# is_loopback ADDRESS:PORT, as Apache prints it: only the server itself can connect to it.
is_loopback() { [[ "$1" == 127.* || "$1" == '[::1]:'* ]]; }

# a2ensite links to ../sites-available, and setup to ../mods-available. If sites-enabled or mods-enabled is a link, the
# dots mean the directory that has the real one.
check_apache_links() {
    local kind enabled available
    [[ -d "$APACHE_DIR/sites-enabled" && -d "$APACHE_DIR/mods-enabled" ]] || return 0 # reported above
    look_at_apache
    for kind in sites mods; do
        enabled="$APACHE_DIR/$kind-enabled" available="$APACHE_DIR/$kind-available"
        # Setup only makes links in mods-enabled for modules that are not enabled yet.
        if [[ "$kind" == mods ]] && ((${#NEW_MODULES[@]} == 0)); then continue; fi
        if [[ "$enabled" -ef "$available" ]]; then
            same_directory "$kind" "$enabled" "$available"
            continue
        fi
        if [[ "$enabled/../$kind-available" -ef "$available" ]]; then continue; fi
        enabled="$(realpath "$enabled")"
        problem "$APACHE_DIR/$kind-enabled is really $(plain "$enabled"). What is enabled there is a link to ../$kind-available, which does not lead to $available from there. So setup could not enable what the console needs.
Make it lead there, if there is nothing at that place yet:
$(plain_lines <<< "    ln -sT $available $(printf '%q' "${enabled%/*}/$kind-available")")"
    done
}

# same_directory KIND ENABLED AVAILABLE
same_directory() {
    local advice="Make $2 a directory of its own, with a link to each file in $3 that Apache is to load."
    # Then Apache loads what it loads now.
    if [[ "$1" == sites && -L "$2" ]]; then
        advice="Make $2 a directory of its own, with a link to each file that Apache loads now:
    rm $2 && mkdir $2 && for file in $3/*.conf; do a2ensite -q \"\${file##*/}\"; done"
    fi
    problem "$2 is the same directory as $3, so Apache loads every file in it and none can be turned off, also not the console's own, which setup has to be able to turn off. $advice"
}

# After an installation by hand the console's site can be in a file with another name. That file is the owner's: setup
# neither changes it nor adds a site of its own. OWNERS_SITE is the one for HTTPS, as Apache names it.
OWNERS_SITE=''
find_owners_site() {
    local address kind name file
    OWNERS_SITE=''
    # It can name the release itself and not the link to it.
    if ! has_env || [[ -e "$SITE_LINK" || -L "$SITE_LINK" ]]; then return 0; fi
    while IFS=$'\t' read -r address kind name file; do
        if [[ "$kind" != wild && "$name" == "$ADMIN_HOST" && "$address" != *:80 ]] && shows_console "$file"; then
            OWNERS_SITE="$file"
            return 0
        fi
    done <<< "$SITES"
}
shows_console() {
    local root
    while IFS= read -r root; do
        if [[ "$root" == "$CURRENT_LINK/public" || "$(realpath -m -- "$root")" == "$(realpath -m "$CURRENT_LINK")/public" ]]; then return 0; fi
    done < <(sed -nE 's#^[[:space:]]*DocumentRoot[[:space:]]+"?(/[^"]*[^"/[:space:]])/?"?[[:space:]]*$#\1#Ip' "$1" 2> /dev/null)
    return 1
}
# The file in which Apache finds the console's site.
console_site() { printf '%s' "${OWNERS_SITE:-$SITE_LINK}"; }
# is_console_site ADDRESS FILE: this is the console's own, or it only leads visitors from port 80 to the owner's.
is_console_site() {
    [[ "$2" == "$SITE_LINK" || "$2" == "$SITE_CONF" ]] || [[ -n "$OWNERS_SITE" && ( "$2" == "$OWNERS_SITE" || "$1" == *:80 ) ]]
}

# Looks for other sites that answer for the console's name, or that keep visitors from it.
check_site_name() {
    local address kind name file ours='' used=() bound=() before="${#PROBLEMS[@]}"
    # Both have been reported.
    if [[ -z "$ADMIN_HOST" || -v "BROKEN[apache2]" ]]; then return 0; fi
    if ! list_sites; then
        unchecked 'The names of the other Apache sites' 'apache2ctl -t -D DUMP_VHOSTS'
        return
    fi
    find_owners_site
    while IFS=$'\t' read -r address kind name file; do
        if [[ "$file" == "$SITE_LINK" || "$file" == "$SITE_CONF" || "$file" == "$OWNERS_SITE" ]]; then ours+=" $address "; fi
    done <<< "$SITES"
    while IFS=$'\t' read -r address kind name file; do
        [[ "$name" != emailsquire-setup.invalid && "$file" != "$SITE_LINK" && "$file" != "$SITE_CONF" ]] || continue
        if [[ "$kind" != wild ]]; then
            if [[ "$name" == "$ADMIN_HOST" ]] && ! is_console_site "$address" "$file"; then used+=("$(plain "$file")"); fi
        # Apache takes the first site that matches, so a wildcard counts if its site is read before ours and
        # has the same address. On a loopback address ours is not in the way, so there it always counts. In
        # the pattern * and ? mean the same to Apache and Bash, and no other character that it can have here
        # is special.
        elif [[ "$name" =~ ^[a-z0-9.*?_-]+$ ]] && { is_loopback "$address" \
            || [[ ( "$address" == '*:80' || "$address" == '*:443' || "$ours" == *" $address "* ) \
                && ! ( "$file" == /etc/apache2/sites-enabled/* && "$file" > "$SITE_LINK" ) ]]; }; then
            # shellcheck disable=SC2053
            if [[ "$ADMIN_HOST" == $name ]]; then used+=("$(plain "$file") (as $name)"); fi
        fi
        # Connections to an address that has a site of its own never reach a site on *:80 or *:443. On a
        # loopback address that is harmless, and such a site may be meant for the server alone: it must not
        # be moved to *.
        if [[ "$kind" == name && "$address" != '*:'* && "$address" =~ :(80|443|\*)$ && "$ours" != *" $address "* ]] \
            && ! is_loopback "$address"; then
            bound+=("$address in $(plain "$file")")
        fi
    done <<< "$SITES"
    if ((${#used[@]} > 0)); then
        problem "$ADMIN_HOST is already used by another Apache site, in:
$(printf '    %s\n' "${used[@]}" | sort -u)
The console needs a host name of its own. Choose another name, or remove this one from that site."
    fi
    if ((${#bound[@]} > 0)); then
        problem "An Apache site is bound to one address of this server:
$(printf '    %s\n' "${bound[@]}" | sort -u)
The console's site is for all addresses (*:80 and *:443), and Apache would never show it to visitors of that address. Change the address in that site's <VirtualHost> line to *, such as <VirtualHost *:443>, or install EmailSquire by hand."
    fi
    if ((${#PROBLEMS[@]} == before)); then passed "no other Apache site uses $ADMIN_HOST"; fi
    # Until that site is for all addresses, what Apache serves on them says nothing about the result.
    if ((${#bound[@]} == 0)); then check_default_site; fi
}

# Sets SITES_WITH_OURS to site_names' list as it would be with our site, or fails. Apache says it for a private copy of
# its configuration, where an empty site has the place of ours: the order in which it reads files is its own business.
SITES_WITH_OURS=''
list_sites_with_ours() {
    local copy="$WORK_DIR/apache2" dump='' port
    SITES_WITH_OURS=''
    make_work_dir
    if copy_apache && rm -f "$copy/sites-enabled/${SITE_LINK##*/}"; then
        for port in 80 443; do
            printf '<VirtualHost *:%s>\nServerName emailsquire-setup.invalid\n</VirtualHost>\n' "$port"
        done > "$copy/sites-enabled/${SITE_LINK##*/}"
        dump="$(limited env -i PATH="$PATH" APACHE_CONFDIR="$copy" apache2ctl -t -D DUMP_VHOSTS 2> /dev/null)" || dump=''
    fi
    remove_work_dir
    # It is not there if the configuration names /etc/apache2/sites-enabled with its whole path.
    [[ "$dump" == *emailsquire-setup.invalid* ]] || return 1
    SITES_WITH_OURS="$(site_names <<< "$dump")"
}

# read_through FILE: prints the file in sites-enabled that makes Apache read FILE: itself, or one that includes it.
# Prints nothing if there is none.
read_through() {
    local dump
    dump="$(limited apache2ctl -t -D DUMP_INCLUDES 2> /dev/null)" || return 0
    # Each file is below the one that includes it, and further to the right.
    FILE="$1" DIRECTORY="${SITE_LINK%/*}/" awk '
        !/^ *\([0-9*]+\) / { next }
        {
            match($0, /^ */); depth = RLENGTH
            path = $0; sub(/^ *\([0-9*]+\) /, "", path)
            if (through != "" && depth <= level) through = ""
            if (through == "" && index(path, ENVIRON["DIRECTORY"]) == 1) { through = path; level = depth }
            if (path == ENVIRON["FILE"] && !found) { found = 1; print through }
        }' <<< "$dump"
}

# rename_command FILE: prints the command that gives a file in sites-enabled a name that comes before ours.
rename_command() {
    local name="${1##*/}" target
    target="$(readlink "$1" || true)"
    if [[ "$target" == "../sites-available/$name" || "$target" == "$APACHE_DIR/sites-available/$name" ]]; then
        printf '    cd /etc/apache2 && a2dissite -q %q && mv -n sites-available/%q sites-available/000-%q && a2ensite -q 000-%q\n' \
            "$name" "$name" "$name" "$name"
    else
        printf '    cd /etc/apache2 && mv -n sites-enabled/%q sites-enabled/000-%q\n' "$name" "$name"
    fi
}

# Whether visitors get anything on PORT, although Apache has no site for it. With its module for HTTPS Apache listens
# on 443, but no browser gets an answer there as long as nothing has a certificate.
is_answered() {
    local address out code=0
    [[ "$1" == 443 ]] || return 0
    address="$(awk '$4 ~ /:443$/ && /\(\("apache2"/ && !found { found = 1; sub(/:443$/, "", $4); print $4 }' <<< "$LISTENERS")"
    case "$address" in
        '') return 1 ;;
        '*' | 0.0.0.0 | '[::]')
            address="$(own_addresses)" || address=127.0.0.1
            address="${address%%$'\n'*}"
            if [[ "$address" == *:* ]]; then address="[$address]"; fi
            ;;
    esac
    out="$(limited openssl s_client -connect "$address:443" < /dev/null 2> /dev/null)" || code=$?
    case "$code" in
        124 | 126 | 127 | 137) unchecked 'Whether Apache already answers on port 443' "openssl s_client -connect $address:443" ;;
    esac
    [[ "$out" == *'BEGIN CERTIFICATE'* ]]
}

# Says which sites lose visitors to ours.
#
# If Apache has a site for a port, only those who use an IP address or a name that no site has can end up elsewhere: they
# get the first site that Apache reads. DEFAULT_LOST are those that lose that role. That is for the owner to decide.
#
# If it has none for a port, ours would be the only one and get everybody, also who uses the webmail's own name. So setup
# does not go on.
DEFAULT_LOST=()
check_default_site() {
    local port file through first commands='' advice='' by_hand='' known=no alone=()
    if [[ -e "$SITE_LINK" || -L "$SITE_LINK" || -n "$OWNERS_SITE" ]]; then return 0; fi
    if list_sites_with_ours; then known=yes; fi
    for port in 80 443; do
        file="$(awk -F '\t' -v address="*:$port" \
            '$1 == address && $2 == "name" && $3 != "emailsquire-setup.invalid" { print $4; exit }' <<< "$SITES")"
        if [[ -z "$file" ]]; then
            if is_answered "$port"; then alone+=("$port"); fi
            continue
        fi
        through="$(read_through "$file")"
        if [[ "$known" == yes ]]; then
            first="$(awk -F '\t' -v address="*:$port" '$1 == address && $2 == "name" { print $3; exit }' <<< "$SITES_WITH_OURS")"
            [[ "$first" == emailsquire-setup.invalid ]] || continue
        else
            # Apache reads that directory in the order of the bytes, and so does Bash compare them here.
            [[ "$through" > "$SITE_LINK" ]] || continue
        fi
        DEFAULT_LOST+=("$(plain "${file##*/}") (port $port)")
        if [[ -z "$through" ]]; then
            by_hand=$'\n'"If you want $(plain "$file") to stay the first, move the line that makes Apache read it above the one for sites-enabled, in $APACHE_DIR/apache2.conf. Then reload Apache: systemctl reload apache2"
            continue
        fi
        # One file can have the sites for both ports.
        first="$(rename_command "$through")"
        [[ $'\n'"$commands" == *$'\n'"$first"$'\n'* ]] || commands+="$first"$'\n'
    done
    if ((${#alone[@]} > 0)); then refuse_to_be_alone "${alone[@]}"; fi
    if ((${#DEFAULT_LOST[@]} == 0)); then return 0; fi
    if [[ -n "$commands" ]]; then
        advice="
If you want to keep that as it is, give the other site a name that comes first. That works before and after the installation:
$(plain_lines <<< "$commands    systemctl reload apache2")"
    fi
    note "Visitors who open this server by its IP address, or by a name that no site has, get the first site that Apache reads. That is now: $(joined "${DEFAULT_LOST[@]}").
The console's site would come before it: Apache reads the files in sites-enabled in the order of their names, and ${SITE_CONF##*/} is earlier. So these visitors would see EmailSquire's console. Who uses a name that the other site has still gets that site.$advice$by_hand"
}

# refuse_to_be_alone PORT...: Apache answers on these ports without a site for them.
refuse_to_be_alone() {
    local port ports='' names_port='' sites='' commands='' address kind name file through
    local files=() seen=$'\n'
    for port in "$@"; do
        ports+="${ports:+ and }port $port"
        names_port+=" *:$port"
    done
    while IFS=$'\t' read -r address kind name file; do
        [[ "$address" == '*:*' && "$kind" == name && "$name" != emailsquire-setup.invalid ]] || continue
        sites+="    $(plain "$name") in $(plain "$file")"$'\n'
        if [[ "$seen" == *$'\n'"$file"$'\n'* ]]; then continue; fi
        seen+="$file"$'\n'
        files+=("$file")
        # In each <VirtualHost> line that has an address without a port.
        commands+="    sed -i --follow-symlinks -E 's/^([[:space:]]*<VirtualHost[[:space:]]+([^>]*[[:space:]])?(\\*|_default_)(:\\*)?([[:space:]][^>]*)?)>/\\1$names_port>/I' $(printf '%q' "$file")"$'\n'
    done <<< "$SITES"

    if [[ -n "$sites" ]]; then
        # With names that come first, they also keep the visitors who use no name.
        seen=$'\n'
        for file in "${files[@]}"; do
            through="$(read_through "$file")"
            if [[ "$through" > "$SITE_LINK" && "$seen" != *$'\n'"$through"$'\n'* ]]; then
                seen+="$through"$'\n'
                commands+="$(rename_command "$through")"$'\n'
            fi
        done
        problem "On $ports Apache answers only with sites for all ports:
${sites%$'\n'}
The console would take the place of these sites there, whatever name visitors use, because Apache prefers a site that names the port. Whoever opens the webmail by its own name would get EmailSquire's console.
Name the port in those sites too, and let Apache read them before the console's:
$(plain_lines <<< "$commands    systemctl reload apache2")"
        return
    fi
    for port in "$@"; do
        name="000-rest-of-port-$port"
        # Without that option a site does not take over the rules of mod_rewrite.
        commands+="    printf '%s\\n' '<VirtualHost *:$port>' 'ServerName rest-of-port-$port.invalid' '<IfModule mod_rewrite.c>' 'RewriteOptions Inherit' '</IfModule>' '</VirtualHost>' > $APACHE_DIR/sites-available/$name.conf"$'\n'
        commands+="    a2ensite -q $name"$'\n'
    done
    problem "On $ports Apache has no site: its main configuration answers there, such as the files in $APACHE_DIR/conf-enabled.
The console would take the place of that, whatever name visitors use, because Apache prefers a site. Whoever opens the webmail by its own name would get EmailSquire's console.
Give what answers there now a site of its own, which takes everything from the main configuration:
$(plain_lines <<< "$commands    systemctl reload apache2")"
}
# joined TEXT...: one line with commas.
joined() { joined_with ', ' "$@"; }
# joined_with SEPARATOR TEXT...
joined_with() { local text; printf -v text "$1%s" "${@:2}"; printf '%s' "${text#"$1"}"; }

# A server behind NAT does not have its public address, so this never stops setup.
check_dns() {
    local addresses own address code=0 elsewhere=() here=no
    [[ -n "$ADMIN_HOST" ]] || return 0
    addresses="$(limited getent ahosts "$ADMIN_HOST")" || code=$?
    own="$(limited ip -o address 2> /dev/null)" || own=''
    # 2 is getent's answer for a name without an address.
    if [[ ( "$code" != 0 && "$code" != 2 ) || -z "$own" ]]; then
        DNS_DOUBT=yes
        note "Whether $ADMIN_HOST leads to this server could not be checked. Make sure that it does, or nobody can open the console and certbot cannot get a certificate."
        return
    fi
    addresses="$(awk '{ print $1 }' <<< "$addresses" | sort -u)"
    own="$(awk '{ sub(/\/.*/, "", $4); print $4 }' <<< "$own")"
    for address in $addresses; do
        case "$address" in
            127.* | ::1) ;;
            *) if grep -qxF -e "$address" <<< "$own"; then here=yes; else elsewhere+=("$(plain "$address")"); fi ;;
        esac
    done
    if [[ -z "$addresses" ]]; then
        DNS_DOUBT=yes
        note "$ADMIN_HOST does not lead to this server: it has no address in DNS yet. Add one, or nobody can open the console and certbot cannot get a certificate."
    elif ((${#elsewhere[@]} > 0)); then
        DNS_DOUBT=yes
        note "$ADMIN_HOST does not lead to this server, but to ${elsewhere[*]}. That is right if a router or firewall forwards that address to this server. If not, correct it in DNS first."
    elif [[ "$here" == no ]]; then
        note "On this server $ADMIN_HOST means the server itself ($(plain "${addresses//$'\n'/, }")), probably because of /etc/hosts. Setup cannot see where it leads from elsewhere: check that its DNS record points here."
    else
        passed "$ADMIN_HOST leads to this server"
    fi
}

# The certificate that the site will use, and its key.
LIVE_CERT='' LIVE_KEY=''
find_certificate() {
    if [[ -n "$CERT_FILE" ]]; then
        LIVE_CERT="$CERT_FILE" LIVE_KEY="$KEY_FILE"
    else
        LIVE_CERT="/etc/letsencrypt/live/$ADMIN_HOST/fullchain.pem" LIVE_KEY="/etc/letsencrypt/live/$ADMIN_HOST/privkey.pem"
    fi
}

# wrong_certificate CERT KEY: prints why they cannot be used for the console, or nothing. Apache itself ends
# when it is reloaded with a key that does not belong to the certificate.
wrong_certificate() {
    local cert="$1" key="$2" end start public
    if ! valid_file "$cert" > /dev/null; then
        printf '%s is not a file that root can read.' "$(plain "$cert")"
    elif ! valid_file "$key" > /dev/null; then
        printf '%s is not a file that root can read.' "$(plain "$key")"
    elif ! end="$(limited openssl x509 -in "$cert" -noout -enddate 2> /dev/null)" \
        || ! start="$(limited openssl x509 -in "$cert" -noout -startdate 2> /dev/null)" \
        || ! start="$(date -d "${start#notBefore=}" +%s 2> /dev/null)"; then
        printf '%s has no certificate that openssl can read.' "$cert"
    elif ! limited openssl x509 -in "$cert" -noout -checkend 86400 > /dev/null 2>&1; then
        printf '%s has expired or will expire within a day (%s).' "$cert" "$(plain "${end#notAfter=}")"
    elif ((start > $(date +%s))); then
        printf '%s is not valid yet. Check the clock of this server as well.' "$cert"
    elif [[ "$(limited openssl x509 -in "$cert" -noout -checkhost "$ADMIN_HOST" 2> /dev/null || true)" != *' does match certificate'* ]]; then
        printf '%s is not a certificate for the name %s.' "$cert" "$ADMIN_HOST"
    # With an empty passphrase, or openssl would ask for one.
    elif ! public="$(limited openssl pkey -in "$key" -passin pass: -pubout < /dev/null 2> /dev/null)"; then
        printf '%s has no private key that can be read without a passphrase.' "$key"
    elif [[ "$public" != "$(limited openssl x509 -in "$cert" -noout -pubkey 2> /dev/null || true)" ]]; then
        printf 'The key %s does not belong to the certificate %s.' "$key" "$cert"
    fi
}

# Only those of --cert and --key, now or in an earlier run. Certbot's are for step_certificate.
check_certificate() {
    local reason
    if [[ -z "$ADMIN_HOST" || -z "$CERT_FILE$KEY_FILE" ]]; then return 0; fi
    if ! command -v openssl > /dev/null; then
        unchecked 'The certificate' openssl
        return
    fi
    find_certificate
    reason="$(wrong_certificate "$CERT_FILE" "$KEY_FILE")"
    if [[ -n "$reason" ]]; then
        if site_is_kept; then return 0; fi
        if [[ "$UPGRADE" == yes ]]; then
            # --upgrade takes neither option, and the upgrade does not need the certificate.
            reason="The console cannot use its certificate, and an upgrade does not change that. $reason
After the upgrade, pass others: $CURRENT_LINK/scripts/emailsquire-setup --cert=FILE --key=FILE. To get one with certbot from now on, pass both options empty: --cert= --key="
            note "$reason"
            TODO+=("$reason")
            return 0
        fi
        problem "The console cannot use its certificate. $reason
Pass others with --cert=FILE --key=FILE. To get one with certbot from now on, pass both options empty: --cert= --key="
    else
        passed "certificate for $ADMIN_HOST"
    fi
}

# Prints our site for Apache. find_certificate comes first.
site_conf() {
    VALUES=([ADMIN_HOST]="$ADMIN_HOST" [CERT_FILE]="$LIVE_CERT" [KEY_FILE]="$LIVE_KEY")
    render "$RELEASE_DIR/deploy/apache/emailsquire.conf.in"
}

# The console's site is not our file: it has another name, or the link in sites-enabled is not one to our file.
has_foreign_link() {
    if [[ -n "$OWNERS_SITE" ]]; then return 0; fi
    if [[ ! -e "$SITE_LINK" && ! -L "$SITE_LINK" ]]; then return 1; fi
    case "$(readlink "$SITE_LINK" || true)" in
        "$SITE_CONF" | "../sites-available/${SITE_CONF##*/}") return 1 ;;
    esac
}

# Whether the site stays as it is because the owner has written or changed it. Then its certificate is the
# owner's business as well.
site_is_kept() {
    local state content
    if has_foreign_link; then return 0; fi
    state="$(file_state "$SITE_CONF")" || return 1
    if [[ "$state" == - ]] || grep -qxF "$state" <<< "$(generated_hashes "$SITE_CONF")"; then return 1; fi
    content="$(site_conf)" || return 1
    [[ "$(printf '%s\n' "$content" | sha256sum | cut -d ' ' -f 1)" != "$state" ]]
}

check_env() {
    local key expected before="${#PROBLEMS[@]}"
    has_env || return 0
    if [[ "$ENV_READABLE" == no ]]; then
        problem "$ENV_FILE cannot be read. Check that PHP works (php -v) and that every value with a space or # in it is in double quotes."
        return
    fi
    if [[ "${ENV[APP_ENV]:-}" != production ]]; then
        problem "APP_ENV in $ENV_FILE is '$(plain "${ENV[APP_ENV]:-}")'. It must be production on a mail server."
    fi
    check_env_connection
    if [[ "${ENV[DB_DATABASE]:-}" != "$APP_SCHEMA" ]]; then
        problem "DB_DATABASE in $ENV_FILE is '$(plain "${ENV[DB_DATABASE]:-}")'. It must be $APP_SCHEMA: setup creates tables in that database, and they must never end up in the mail server's own."
    fi
    # Their values can hold a password, so they are not shown.
    for key in DB_URL DB_MIGRATOR_SOCKET DB_MIGRATOR_USERNAME DB_MIGRATOR_PASSWORD; do
        if [[ -n "$(env_value "$key")" ]]; then
            problem "$key is set in $ENV_FILE. It could lead setup to another database. Remove that line."
        fi
    done
    if [[ -z "$ADMIN_HOST" ]]; then
        problem "APP_URL in $ENV_FILE is '$(plain "${ENV[APP_URL]:-}")'. It must be https:// and the console's host name, such as https://admin.example.org"
    elif [[ -v "GIVEN[admin-host]" && "${GIVEN[admin-host]}" != "$ADMIN_HOST" ]]; then
        problem "--admin-host=${GIVEN[admin-host]} differs from APP_URL in $ENV_FILE, which is https://$ADMIN_HOST. The name of an installed console cannot be changed here: passkeys and setup links work only with the old one. Leave the option out."
    fi
    # Other values work, but only in an installation done by hand.
    while read -r key expected; do
        if [[ "${ENV[$key]-$expected}" != "$expected" ]]; then
            problem "$key in $ENV_FILE is '$(plain "${ENV[$key]}")'. emailsquire-setup supports only $expected. Keep this installation up to date by hand, with the install guide."
        fi
    done <<'TEXT'
EMAILSQUIRE_GUIDE_SCHEMA mailserver
EMAILSQUIRE_MAIL_ROOT /var/vmail
EMAILSQUIRE_TRASH_DIR /var/vmail/.emailsquire-trash
EMAILSQUIRE_DKIM_DIR /var/lib/rspamd/dkim
EMAILSQUIRE_DKIM_SELECTOR_MAP /etc/rspamd/emailsquire/dkim_selectors.map
TEXT
    if ((${#PROBLEMS[@]} == before)); then passed "$ENV_FILE"; fi
}

# The app must use the MariaDB of this server, with the account that setup looks after. What is missing in
# .env counts as well: the app then uses SQLite, or MariaDB's root.
DB_PASSWORD_USABLE=no
check_env_connection() {
    local socket host port password code=0
    if [[ "${ENV[DB_CONNECTION]:-}" != mysql ]]; then
        problem "DB_CONNECTION in $ENV_FILE is '$(plain "${ENV[DB_CONNECTION]:-}")'. It must be mysql, which is also right for MariaDB."
    fi
    socket="$(env_value DB_SOCKET)"
    if [[ -n "$socket" ]]; then
        # With a socket the app ignores the host and the port.
        if [[ "$socket" != /run/mysqld/mysqld.sock && "$socket" != /var/run/mysqld/mysqld.sock ]]; then
            problem "DB_SOCKET in $ENV_FILE is '$(plain "$socket")'. It must be /run/mysqld/mysqld.sock, the socket of this server's MariaDB."
        fi
    else
        host="${ENV[DB_HOST]-127.0.0.1}" port="${ENV[DB_PORT]-3306}"
        if [[ "$host" != localhost && "$host" != 127.0.0.1 && "$host" != ::1 ]] || [[ "$port" != 3306 ]]; then
            problem "DB_HOST and DB_PORT in $ENV_FILE lead to '$(plain "$host")', port '$(plain "$port")', not to this server's MariaDB. Set DB_SOCKET=/run/mysqld/mysqld.sock instead."
        fi
    fi
    if [[ "${ENV[DB_USERNAME]:-}" != emailsquire_app ]]; then
        problem "DB_USERNAME in $ENV_FILE is '$(plain "${ENV[DB_USERNAME]:-}")'. emailsquire-setup supports only emailsquire_app."
    fi
    password="$(env_get DB_PASSWORD)" || code=$?
    if ((code > 1)); then
        problem "DB_PASSWORD in $ENV_FILE could not be checked, because the file could not be read again. Run setup again."
    elif is_nothing "$password"; then
        problem "DB_PASSWORD in $ENV_FILE is missing or empty. Enter the password of the MariaDB account emailsquire_app."
    elif [[ "$password" == CHANGE-ME || "$password" == REPLACE_WITH_APP_DB_PASSWORD || "$password" == @DB_PASSWORD@ ]]; then
        problem "DB_PASSWORD in $ENV_FILE is still a placeholder. Enter the password of the MariaDB account emailsquire_app."
    else
        DB_PASSWORD_USABLE=yes
    fi
}

# ---------------------------------------------------------------------------------------------------
# The database

# query NAME SQL: sets the variable NAME to the answer. Without one it reports that, once, and fails.
# Texts in the SQL are in single quotes: with sql_mode=ANSI_QUOTES, double quotes are for names.
DB_FAILED=no
query() {
    local answer
    if ! answer="$(limited "${DB_CLIENT[@]}" -e "$2" 2> /dev/null)"; then
        if [[ "$DB_FAILED" == no ]]; then
            problem 'The database could not be checked completely, because MariaDB did not answer a question. Look at journalctl -u mariadb, then run setup again.'
        fi
        DB_FAILED=yes
        return 1
    fi
    printf -v "$1" '%s' "$answer"
}

check_database() {
    local out tables table before="${#PROBLEMS[@]}"
    if ! command -v mariadb > /dev/null || ! out="$(limited "${DB_CLIENT[@]}" -e 'SELECT 1' 2>&1)" || [[ "$out" != *1* ]]; then
        problem "MariaDB does not let root in through its socket, so the database could not be checked. Look at systemctl status mariadb, and try the command mariadb as root.
$(excerpt "${out:-there was no answer}")"
        return
    fi
    query tables "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$GUIDE_SCHEMA' AND TABLE_TYPE = 'BASE TABLE'" || return 0
    for table in virtual_domains virtual_users virtual_aliases; do
        if ! grep -qx "$table" <<< "$tables"; then
            problem "The table $table is missing from the database $GUIDE_SCHEMA. emailsquire-setup needs the tables of the ISPmail guide under their own names."
        fi
    done
    if grep -qx virtual_users <<< "$tables"; then check_demo_mailbox; fi
    check_app_schema
    check_migrations
    find_admin
    check_accounts
    if ((${#PROBLEMS[@]} == before)); then passed 'database, its tables and accounts'; fi
}

# Whether nobody can manage the console yet. Without the table there is nobody, and if a migration was stopped
# it may not have its columns.
ADMIN_QUERY="SELECT COUNT(*) FROM $APP_SCHEMA.users WHERE is_server_admin = 1 AND password_set_at IS NOT NULL"
ADMIN_MISSING=yes
find_admin() {
    local count
    query count "SELECT COUNT(*) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = '$APP_SCHEMA' AND TABLE_NAME = 'users'
        AND COLUMN_NAME IN ('is_server_admin', 'password_set_at')" || return 0
    [[ "$count" == 2 ]] || return 0
    query count "$ADMIN_QUERY" || return 0
    if [[ "$count" != 0 ]]; then ADMIN_MISSING=no; fi
}

# If .env exists, nobody may have said who the first administrator is.
ask_for_admin() {
    if [[ -n "$ADMIN_EMAIL" || "$ADMIN_MISSING" == no ]]; then return 0; fi
    if [[ "$ASSUME_YES" == no && "$DRY_RUN" == no && -t 0 ]]; then
        ask ADMIN_EMAIL valid_email "$EMAIL_RULE" '' 'Email address of the first administrator'
    else
        note 'There is no administrator yet. Say who the first one is with --admin-email=ADDRESS.'
    fi
}

# The guide's installer leaves this mailbox with a password that is printed in the guide.
check_demo_mailbox() {
    local code=0 count
    query count "SELECT COUNT(*) FROM $GUIDE_SCHEMA.virtual_users WHERE email = 'john@example.org'" || return 0
    [[ "$count" != 0 ]] || return 0
    if [[ "$DOVECOT_RUNS" == yes ]]; then
        printf 'summersun\n' | limited doveadm auth test john@example.org &> /dev/null || code=$?
    else
        code=75
    fi
    case "$code" in
        0)
            problem "The guide's example mailbox john@example.org still has its published password. Anyone can sign in to it, and EmailSquire's portal would be open to them too.
If you do not need it, delete it: mariadb $GUIDE_SCHEMA -e \"DELETE FROM virtual_users WHERE email = 'john@example.org'\"
Otherwise give it a new password, in the same way as your other mailboxes."
            ;;
        77) ;; # Dovecot answered that the password is wrong.
        *)
            problem "It could not be checked whether the guide's example mailbox john@example.org still has its published password, because Dovecot did not answer. Run setup again when Dovecot works."
            ;;
    esac
}

check_app_schema() {
    local tables users=0 copy
    if has_env; then return 0; fi
    query tables "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$APP_SCHEMA'" || return 0
    [[ -n "$tables" ]] || return 0
    # Tables of an interrupted setup are no reason to stop, unless someone has an account in them.
    if [[ "$(state_get schema_created)" == 1 ]]; then
        if grep -qx users <<< "$tables"; then query users "SELECT COUNT(*) FROM $APP_SCHEMA.users" || return 0; fi
        [[ "$users" != 0 ]] || return 0
    fi
    # find fails if one of the two directories does not exist.
    copy="$({ find /var/backups/emailsquire /etc/emailsquire -type f -name '*.env*' -printf '%T@ %p\n' 2> /dev/null || true; } | sort -rn | sed -n '1s/^[^ ]* //p')"
    if [[ -n "$copy" ]]; then
        copy="The newest saved copy is $(plain "$copy"). If it belongs to this database, put it back as $ENV_FILE."
    else
        copy="Put the old file back from your own backups: there is no saved copy in /var/backups/emailsquire."
    fi
    problem "The database $APP_SCHEMA already has EmailSquire's tables, but $ENV_FILE is missing. Only the APP_KEY in that file can read the two-factor secrets in those tables, and setup would make a new one.
$copy"
}

# Setup may create tables, but only an upgrade changes those that have data in them, because it makes a copy first. What
# the schema has and this release does not know can be a module's.
check_migrations() {
    # step_database says what to do about tables that a run was stopped in.
    if [[ "$TAKES_OVER" == no || "$UPGRADE" == yes || "$(state_get migration)" == running ]]; then return 0; fi
    find_missing_migrations || return 0
    if ((${#MISSING_MIGRATIONS[@]} > 0)); then
        problem "The tables in the database $APP_SCHEMA are older than this release. These changes are missing:
$(excerpt "$(printf '%s\n' "${MISSING_MIGRATIONS[@]}")")
Only an upgrade makes them, because it first makes a copy of the database. $(how_to_upgrade)"
    fi
}

# Sets MISSING_MIGRATIONS to those of this release that the tables do not have, without those of modules. Without any
# tables there are none.
MISSING_MIGRATIONS=()
find_missing_migrations() {
    local tables done_before='' file name
    MISSING_MIGRATIONS=()
    query tables "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$APP_SCHEMA'" || return 1
    [[ -n "$tables" ]] || return 0
    if grep -qx migrations <<< "$tables"; then query done_before "SELECT migration FROM $APP_SCHEMA.migrations" || return 1; fi
    for file in "$RELEASE_DIR"/database/migrations/*.php; do
        # Without a match this is the pattern itself, which the schema does not have either.
        name="${file##*/}"
        if ! grep -qxF "${name%.php}" <<< "$done_before"; then MISSING_MIGRATIONS+=("${name%.php}"); fi
    done
}

check_accounts() {
    local accounts name count where=''
    check_public
    # A new installation has none of them. Later only the ones for localhost are ours: a sign-in over the
    # network, with an unknown password, would be somebody else's.
    if [[ "$INSTALL_KIND" != new ]]; then where="AND Host <> 'localhost'"; fi
    if query accounts "SELECT CONCAT(QUOTE(User), '@', QUOTE(Host)) FROM mysql.user
        WHERE is_role = 'N' AND User IN ('${DB_ACCOUNTS[0]}', '${DB_ACCOUNTS[1]}', '${DB_ACCOUNTS[2]}') $where" && [[ -n "$accounts" ]]; then
        report_foreign_accounts "$accounts"
    fi
    [[ "$INSTALL_KIND" != new ]] || return 0
    for name in "${DB_ACCOUNTS[@]}"; do
        # An account that is not there yet is created later.
        query count "SELECT COUNT(*) FROM mysql.user WHERE User = '$name' AND Host = 'localhost' AND is_role = 'N'" || return 0
        [[ "$count" != 0 ]] || continue
        if [[ "$name" == emailsquire_app ]]; then
            check_app_password
        else
            check_socket_account "$name"
        fi
        check_privileges "$name"
    done
}

# The host of an account can be any text, so a command to paste is shown only if it is harmless.
report_foreign_accounts() {
    local account remove
    remove="If nothing uses it, remove it: mariadb -e \"DROP USER ${1//$'\n'/, }\""
    while IFS= read -r account; do
        if [[ ! "$account" =~ ^\'[a-z_]+\'@\'[A-Za-z0-9.:%_-]+\'$ ]]; then
            remove='If nothing uses it, remove it in MariaDB. Its host has unusual characters, so do not copy it into a shell command.'
        fi
    done <<< "$1"
    problem "MariaDB already has an account with a name that EmailSquire needs for itself: $(plain "${1//$'\n'/, }"). Someone may know its password.
$remove"
}

# Every account can also do what was granted to PUBLIC. information_schema does not show a global privilege
# of PUBLIC, so this reads MariaDB's own tables.
check_public() {
    local rows
    query rows "SELECT 'all databases' FROM mysql.global_priv WHERE User = 'PUBLIC' AND JSON_VALUE(Priv, '\$.access') <> 0
        UNION SELECT Db FROM mysql.db WHERE User = 'PUBLIC'
        UNION SELECT CONCAT(Db, '.', Table_name) FROM mysql.tables_priv WHERE User = 'PUBLIC'
        UNION SELECT CONCAT('the routine ', Db, '.', Routine_name) FROM mysql.procs_priv WHERE User = 'PUBLIC'
        UNION SELECT CONCAT('the role ', Role) FROM mysql.roles_mapping WHERE User = 'PUBLIC'" || return 0
    if [[ -n "$rows" ]]; then
        problem "Every MariaDB account may use these, because they were granted to PUBLIC:
$(excerpt "$rows")
EmailSquire's accounts would get that as well, and could for example read password hashes. See SHOW GRANTS FOR PUBLIC, and take it back with REVOKE ... FROM PUBLIC."
    fi
}

check_app_password() {
    local password out
    # check_env has reported a password that is missing or cannot be read.
    if [[ "$DB_PASSWORD_USABLE" == no ]]; then return 0; fi
    if ! password="$(env_get DB_PASSWORD)"; then
        problem "DB_PASSWORD in $ENV_FILE could not be checked, because the file could not be read again. Run setup again."
        return
    fi
    password="${password//\\/\\\\}"
    password="${password//\"/\\\"}"
    password="${password//$'\n'/\\n}"
    # Through a pipe: the password must not show up in the process list or in a file.
    if ! out="$(limited mariadb --defaults-file=<(printf '[client]\npassword="%s"\n' "$password") --protocol=socket \
        --socket=/run/mysqld/mysqld.sock --user=emailsquire_app --connect-timeout=10 -e 'SELECT 1' 2>&1)"; then
        problem "MariaDB does not accept DB_PASSWORD from $ENV_FILE for the account 'emailsquire_app'@'localhost':
$(excerpt "${out:-there was no answer}")
Correct DB_PASSWORD, or give the account that password with ALTER USER."
    fi
}

# The helpers sign in as their system user. With a password, or the name of another system user, someone
# else could sign in as well.
check_socket_account() {
    local only_socket
    query only_socket "SELECT COALESCE(JSON_VALUE(Priv, '\$.plugin'), '') = 'unix_socket' AND COALESCE(JSON_VALUE(Priv, '\$.authentication_string'), '') = ''
        AND NOT JSON_EXISTS(Priv, '\$.auth_or') FROM mysql.global_priv WHERE User = '$1' AND Host = 'localhost'" || return 0
    if [[ "$only_socket" != 1 ]]; then
        problem "The MariaDB account '$1'@'localhost' can be used in another way than by the system user $1 alone (unix_socket).
Change that: mariadb -e \"ALTER USER '$1'@'localhost' IDENTIFIED VIA unix_socket\""
    fi
}

check_privileges() {
    local rows count account="'$1'@'localhost'"
    query rows "$(excess_privileges "$1")" || return 0
    rows="$(awk -F '\t' '
        { place = $1 == "global" ? "all databases" : $1 }
        !(place in list) { order[++n] = place; list[place] = $2; next }
        { list[place] = list[place] ", " $2 }
        END { for (i = 1; i <= n; i++) if (order[i] != "") print (order[i] ~ /^the role / ? "" : list[order[i]] " on ") order[i] }' <<< "$rows")"
    if [[ -n "$rows" ]]; then
        problem "The MariaDB account $account may do more than EmailSquire needs:
$(excerpt "$rows")
Find out why, then take it back with REVOKE. Section 2 of the install guide lists what it needs."
    fi
    [[ "$1" != emailsquire_app ]] || return 0
    query count "SELECT COUNT(*) FROM information_schema.TABLE_PRIVILEGES WHERE TABLE_SCHEMA = '$APP_SCHEMA'
        AND TABLE_NAME = 'helper_tasks' AND PRIVILEGE_TYPE = 'UPDATE' AND GRANTEE = '''$1''@''localhost'''" || return 0
    if [[ "$count" != 0 ]]; then REVOKE_UPDATE_FROM+=("$account"); fi
}

# Prints the SQL for a place and a privilege for everything the account may do beyond what emailsquire:grants gives it.
# A table-wide UPDATE on helper_tasks passes: older releases granted it, and the plan takes it back.
excess_privileges() {
    cat <<SQL
SET @app = '''emailsquire_app''@''localhost''', @vmail = '''vmail''@''localhost''', @rspamd = '''_rspamd''@''localhost''', @who = '''$1''@''localhost''';
-- A GRANT OPTION without another privilege is listed as a USAGE that can be granted.
SELECT 'global', IF(PRIVILEGE_TYPE = 'USAGE', 'GRANT OPTION', PRIVILEGE_TYPE) FROM information_schema.USER_PRIVILEGES
 WHERE GRANTEE = @who AND (PRIVILEGE_TYPE <> 'USAGE' OR IS_GRANTABLE = 'YES')
UNION ALL SELECT TABLE_SCHEMA, PRIVILEGE_TYPE FROM information_schema.SCHEMA_PRIVILEGES WHERE GRANTEE = @who
UNION ALL SELECT CONCAT(TABLE_SCHEMA, '.', TABLE_NAME), PRIVILEGE_TYPE FROM information_schema.TABLE_PRIVILEGES
 WHERE GRANTEE = @who AND (IS_GRANTABLE = 'YES' OR NOT (
   (@who = @app AND TABLE_SCHEMA = 'mailserver' AND TABLE_NAME IN ('virtual_domains', 'virtual_users', 'virtual_aliases') AND PRIVILEGE_TYPE IN ('SELECT', 'INSERT', 'UPDATE', 'DELETE'))
   OR (@who = @app AND TABLE_SCHEMA = 'emailsquire' AND PRIVILEGE_TYPE IN ('SELECT', 'INSERT', 'UPDATE', 'DELETE')
       AND NOT (TABLE_NAME = 'audit_log' AND PRIVILEGE_TYPE IN ('UPDATE', 'DELETE'))
       AND NOT (TABLE_NAME = 'migrations' AND PRIVILEGE_TYPE <> 'SELECT'))
   OR (@who IN (@vmail, @rspamd) AND TABLE_SCHEMA = 'emailsquire' AND TABLE_NAME = 'helper_tasks' AND PRIVILEGE_TYPE IN ('SELECT', 'UPDATE'))
   OR (@who = @rspamd AND TABLE_SCHEMA = 'mailserver' AND TABLE_NAME = 'virtual_domains' AND PRIVILEGE_TYPE = 'SELECT')))
UNION ALL SELECT CONCAT(TABLE_SCHEMA, '.', TABLE_NAME, '.', COLUMN_NAME), PRIVILEGE_TYPE FROM information_schema.COLUMN_PRIVILEGES
 WHERE GRANTEE = @who AND (IS_GRANTABLE = 'YES' OR NOT (
   (@who = @vmail AND TABLE_SCHEMA = 'mailserver' AND TABLE_NAME = 'virtual_users' AND COLUMN_NAME = 'email' AND PRIVILEGE_TYPE = 'SELECT')
   OR (@who IN (@vmail, @rspamd) AND TABLE_SCHEMA = 'emailsquire' AND TABLE_NAME = 'helper_tasks' AND PRIVILEGE_TYPE = 'UPDATE'
       AND COLUMN_NAME IN ('status', 'attempts', 'last_error', 'note', 'result', 'run_after', 'updated_at'))));
-- information_schema lists none of these under the account. A proxy without a name is for everyone.
SELECT CONCAT('the role ', Role), 'everything' FROM mysql.roles_mapping WHERE User = '$1' AND Host = 'localhost';
SELECT CONCAT('the routine ', Db, '.', Routine_name), Proc_priv FROM mysql.procs_priv WHERE User = '$1' AND Host = 'localhost';
SELECT CONCAT(Proxied_user, '@', Proxied_host), 'PROXY' FROM mysql.proxies_priv WHERE User IN ('$1', '');
SQL
}

# ---------------------------------------------------------------------------------------------------
# The units of an installation that was there before

FPM_SOCKET=/run/php/emailsquire/fpm.sock

# show_unit PROPERTY UNIT
show_unit() { limited systemctl show --property="$1" --value -- "$2"; }

# If PHP-FPM for the console runs in a unit with another name, ours cannot start beside it, and the directory of the socket
# would go away with the one that fails.
FPM_ELSEWHERE=no
check_fpm_socket() {
    local sockets pids pid unit units='' file state commands=() new=/etc/systemd/system/emailsquire-fpm.service
    if ! sockets="$(limited ss -xlnpH 2> /dev/null)" || [[ -z "$sockets" ]]; then
        unchecked "Who has PHP-FPM's socket for the console" 'ss -xlnp'
        return
    fi
    sockets="$(awk -v socket="$FPM_SOCKET" '{ path = $5; sub(/^\/var\/run\//, "/run/", path) } path == socket' <<< "$sockets")"
    [[ -n "$sockets" ]] || return 0
    pids="$(grep -oE 'pid=[0-9]+' <<< "$sockets" | cut -d = -f 2 | sort -un)" || pids=''
    for pid in $pids; do
        unit="$(limited systemctl whoami "$pid" 2> /dev/null)" || unit="the process $pid"
        if [[ "$unit" == emailsquire-fpm.service ]]; then return 0; fi
        units+="${units:+$'\n'}$unit"
    done
    units="$(sort -u <<< "${units:-a process that ss does not name}")"
    unit="$units"
    file="$(show_unit FragmentPath "$unit")" || file=''
    if [[ "$units" == *$'\n'* || ! "$unit" =~ ^[A-Za-z0-9_.-]+\.service$ || "$file" != "/etc/systemd/system/$unit" ]]; then
        problem "PHP-FPM's socket for the console, $FPM_SOCKET, belongs to $(plain "${units//$'\n'/, }"). Setup starts PHP-FPM for the console as emailsquire-fpm.service, which needs that socket.
Find the setting with grep -rl $FPM_SOCKET /etc/php /etc/systemd /etc/emailsquire, take it out of that service, and run setup again soon: meanwhile the console does not work."
        return
    fi
    FPM_ELSEWHERE=yes
    # Everything that can fail comes before the service is stopped, and each command runs only if the one before it worked.
    state="$(limited systemctl is-enabled emailsquire-fpm.service 2> /dev/null)" || true
    case "$state" in
        masked) commands=('systemctl unmask emailsquire-fpm.service') ;;
        masked-runtime) commands=('systemctl unmask --runtime emailsquire-fpm.service') ;;
        # Another name for a unit cannot be enabled.
        *) if [[ -L "$new" ]]; then commands=("rm $new"); fi ;;
    esac
    if ((${#commands[@]} > 0)) || [[ ! -e "$new" ]]; then commands+=("cp -a $file $new"); fi
    if [[ -d "$file.d" && ! -e "$new.d" ]]; then commands+=("cp -a $file.d $new.d"); fi
    commands+=('systemctl daemon-reload' 'systemctl enable emailsquire-fpm.service' "systemctl disable --now $unit")
    problem "PHP-FPM for the console runs as $unit. Setup knows it only as emailsquire-fpm.service, which could not start beside it, because both use $FPM_SOCKET.
Give your unit that name. The console is away for a moment:
$(printf '    %s &&\n' "${commands[@]}")
    systemctl start emailsquire-fpm.service
If only the last one fails, go back with: systemctl disable emailsquire-fpm.service; systemctl enable --now $unit"
}

# Who runs the server may have turned a unit off, so setup only names it. UNITS_OFF has the reason for each: what
# systemctl is-enabled says, or one of these:
#   stopped   it is enabled and does not run
#   dangling  its file is a link that leads nowhere, which setup leaves as it is
#   new       the timer that deletes mail, or its service, was missing
#   trash     a new installation leaves that timer off because of OLD_TRASH
#   blocked   that timer can do nothing, because of what is in the place of its service
# UNITS_MISSING are those that setup installs and turns on. The state file names them and those in PURGE_MISSING until all
# is done, so that the next run does not take them for units that somebody turned off.
#
# The timer that deletes mail is never turned on here, and not started either: it may catch up on it at once. And if it
# could not delete anything before, because a file of these two units was missing, it must not be able to afterwards.
# PURGE_LINKS are those that would turn it on as soon as the files are back.
declare -A UNITS_OFF=()
UNITS_MISSING=()
# yes if setup enables LOG_UNIT: it is new, or setup has installed it and was stopped before it was enabled. One that the
# owner has disabled or masked stays so.
ENABLE_LOG_UNIT=no
PURGE_TIMER=emailsquire-maildir-purge.timer
PURGE_MISSING=()
PURGE_LINKS=()
look_at_units() {
    local unit state own
    UNITS_OFF=() UNITS_MISSING=() PURGE_MISSING=() PURGE_LINKS=() ENABLE_LOG_UNIT=no
    own=" $(state_get units) "
    state="$(limited systemctl is-enabled -- "$LOG_UNIT" 2> /dev/null)" || true
    if [[ "$state" == not-found || ( "$state" == disabled && ( "$TAKES_OVER" == no || "$own" == *" $LOG_UNIT "* ) ) ]]; then
        ENABLE_LOG_UNIT=yes
    fi
    if [[ "$TAKES_OVER" == no ]]; then
        # Somebody has masked it on purpose, also in a new installation.
        for unit in "${SERVICES[@]}"; do
            state="$(limited systemctl is-enabled -- "$unit" 2> /dev/null)" || true
            if [[ "$unit" == "$PURGE_TIMER" ]]; then
                look_at_purge_timer "$state"
            elif [[ "$state" == masked* ]]; then
                UNITS_OFF[$unit]="$state"
            fi
        done
        find_purge_links
        check_fpm_unit "${UNITS_OFF[emailsquire-fpm.service]:-disabled}"
        return 0
    fi
    for unit in "${SERVICES[@]}"; do
        # It exits with 1 for most of these.
        state="$(limited systemctl is-enabled -- "$unit" 2> /dev/null)" || true
        # It also says nothing for a file that it cannot read.
        if [[ -z "$state" ]]; then
            unchecked "Whether $unit is enabled" "systemctl is-enabled $unit"
        elif [[ "$unit" == "$PURGE_TIMER" ]]; then
            look_at_purge_timer "$state"
        elif [[ "$state" == enabled ]]; then
            :
        elif [[ "$state" == not-found ]]; then
            if [[ "$unit" != emailsquire-fpm.service && "$(obstacle "$unit")" == dangling ]]; then
                UNITS_OFF[$unit]=dangling
            else
                UNITS_MISSING+=("$unit")
            fi
        elif [[ "$unit" == emailsquire-fpm.service ]]; then
            check_fpm_unit "$state"
        elif [[ "$state" == disabled && "$own" == *" $unit "* ]]; then
            UNITS_MISSING+=("$unit")
        else
            UNITS_OFF[$unit]="$state"
        fi
    done
    find_purge_links
}

# obstacle UNIT: what is in the place of its file and keeps it from running, if anything is: masked or dangling. Setup
# replaces neither. systemd takes an empty file for a mask as well.
obstacle() {
    local file="/etc/systemd/system/$1"
    if [[ -e "$file" ]]; then
        if [[ ! -s "$file" ]]; then echo masked; fi
    elif [[ -L "$file" ]]; then
        echo dangling
    fi
}
# is_missing UNIT: setup will put its file in place, and without it the unit cannot start. A mask in /run does not count as a
# file: one in /etc wins over it.
is_missing() {
    local file
    if [[ -e "/etc/systemd/system/$1" || -L "/etc/systemd/system/$1" ]]; then return 1; fi
    file="$(show_unit FragmentPath "$1")" || file=''
    [[ "$(show_unit LoadState "$1")" != loaded || ! -e "$file" ]]
}

# look_at_purge_timer STATE: finds out whether the timer that deletes mail stays off, and why.
look_at_purge_timer() {
    local state="$1" own unit off='' put_back=no active
    own=" $(state_get units) "
    PURGE_MISSING=()
    for unit in "$PURGE_TIMER" "$PURGE_SERVICE"; do
        if is_missing "$unit"; then
            PURGE_MISSING+=("$unit")
        elif [[ "$state" != enabled && "$own" == *" $unit "* ]]; then
            # A run that was stopped has put it back.
            PURGE_MISSING+=("$unit")
            put_back=yes
        fi
    done
    active="$(show_unit ActiveState "$PURGE_TIMER")" || active=''
    off="$(obstacle "$PURGE_TIMER")"
    if [[ -n "$off" ]]; then
        :
    elif [[ "$TAKES_OVER" == no && "$OLD_TRASH" == yes ]] && { ((${#PURGE_MISSING[@]} > 0)) || [[ "$state" != enabled ]]; }; then
        off=trash
    elif ((${#PURGE_MISSING[@]} > 0)) && [[ "$TAKES_OVER" == yes || "$state" == masked* || "$put_back" == yes ]]; then
        off=new
    elif [[ -n "$(obstacle "$PURGE_SERVICE")" && ( "$state" == enabled || "$TAKES_OVER" == no ) ]]; then
        off=blocked
    elif [[ "$state" != enabled ]]; then
        if [[ "$TAKES_OVER" == yes ]]; then off="$state"; fi
    elif [[ "$active" != active && ( "$TAKES_OVER" == yes || "$OLD_TRASH" == yes ) ]]; then
        # In a new installation that has found an old trash, somebody else has enabled it.
        off=stopped
    fi
    if [[ -n "$off" ]]; then UNITS_OFF[$PURGE_TIMER]="$off"; fi
}
# Whether setup puts back what the timer needs to delete mail, and has to see to it that it does not.
keeps_purge_off() {
    case "${UNITS_OFF[$PURGE_TIMER]:-}" in
        '') return 1 ;;
        new | trash) return 0 ;;
        *) [[ " ${PURGE_MISSING[*]} " == *" $PURGE_SERVICE "* ]] ;;
    esac
}
find_purge_links() {
    if keeps_purge_off; then
        mapfile -t PURGE_LINKS < <(find /etc/systemd/system /run/systemd/system -mindepth 2 -maxdepth 2 -type l \
            '(' -name "$PURGE_TIMER" -o -lname "$PURGE_TIMER" -o -lname "*/$PURGE_TIMER" ')' \
            '(' -path '*.wants/*' -o -path '*.requires/*' -o -path '*.upholds/*' ')' 2> /dev/null)
    fi
}

# check_fpm_unit STATE: the one unit that setup turns on whatever its state is, because the console needs it. It refuses
# where that cannot work.
check_fpm_unit() {
    local unit=emailsquire-fpm.service id
    if [[ "$FPM_ELSEWHERE" == yes ]]; then return 0; fi
    case "$1" in
        masked | masked-runtime)
            problem "$unit is masked, and the console does not work without it. Unmask it, and setup enables it:
    $(unmask_command "$unit" "$1")"
            ;;
        transient)
            problem "$unit was started with systemd-run or in a similar way, so it is gone after a restart, and systemd cannot enable it. Setup has a unit of its own for it. Stop yours and run setup again soon: meanwhile the console does not work.
    systemctl stop $unit"
            ;;
        alias)
            id="$(show_unit Id "$unit")" || id=''
            problem "$unit is only another name for $(plain "${id:-another unit}"), which systemd cannot enable under this name. Setup has a unit of its own for it. Disable yours and remove the link /etc/systemd/system/$unit, then run setup again soon: meanwhile the console does not work."
            ;;
        disabled) if [[ "$TAKES_OVER" == yes && "$UPGRADE" == no ]]; then note "$unit is disabled. Setup enables it, because the console does not work without it."; fi ;;
        *) if [[ "$UPGRADE" == no ]]; then note "$unit does not start with the server ($(plain "$1")). Setup makes it do so, because the console does not work without it."; fi ;;
    esac
}
# unmask_command UNIT STATE
unmask_command() { if [[ "$2" == masked-runtime ]]; then echo "systemctl unmask --runtime $1"; else echo "systemctl unmask $1"; fi; }

# target_of UNIT: which target starts it with the server.
target_of() { if [[ "$1" == *.timer ]]; then echo timers.target; else echo multi-user.target; fi; }

# turn_on_purge COMMAND: how to turn on the timer that deletes mail, which is COMMAND unless something is in the place of a
# file. With that gone the file is missing, so setup puts it there and leaves the timer off.
turn_on_purge() {
    local unit first=()
    for unit in "$PURGE_TIMER" "$PURGE_SERVICE"; do
        case "$(obstacle "$unit")" in
            masked) first+=("systemctl unmask $unit") ;;
            dangling) first+=("rm /etc/systemd/system/$unit") ;;
        esac
    done
    if ((${#first[@]} == 0)); then
        echo "$1"
    else
        printf '%s, then run setup again, which puts the missing file in place and leaves the timer off, and then: systemctl enable --now %s' \
            "$(joined_with ' && ' "${first[@]}")" "$PURGE_TIMER"
    fi
}

# about_unit_off UNIT: what is not done without it, and how to turn it on.
about_unit_off() {
    local start="systemctl enable --now $1" why="$1 is disabled, so setup leaves it off." state="${UNITS_OFF[$1]}" id trashes
    if ((${#PURGE_TRASHES[@]} > 0)); then trashes="$(joined_with ' and ' "${PURGE_TRASHES[@]}")"; else trashes="the directory that $PURGE_SERVICE names"; fi
    case "$state" in
        stopped) start="systemctl start $1" why="$1 is enabled, but it was stopped, so setup does not start it. It starts with the server." ;;
        dangling)
            why="$1 is a link to a file that is not there. Setup leaves it as it is."
            start="rm /etc/systemd/system/$1, then run setup again."
            ;;
        new)
            case "${PURGE_MISSING[*]}" in
                "$1") why="$1 was missing. Setup installs it and leaves it off." ;;
                "$PURGE_SERVICE") why="$PURGE_SERVICE was missing, so $1 could delete nothing. Setup installs the service and turns the timer off." ;;
                *) why="$1 and $PURGE_SERVICE were missing. Setup installs them and leaves the timer off." ;;
            esac
            ;;
        trash)
            if ((${#PURGE_TRASHES[@]} > 0)); then
                why="$1 stays off, because $(joined_with ' or ' "${PURGE_TRASHES[@]}") was not empty when this installation began, as far as setup could see: it probably has mail of an earlier one."
            else
                why="$1 stays off, because setup cannot tell in which directory $PURGE_SERVICE deletes: there may be mail of an earlier installation in it."
            fi
            ;;
        blocked)
            if [[ "$(obstacle "$PURGE_SERVICE")" == masked ]]; then why=masked; else why='a link to a file that is not there'; fi
            why="$1 can delete nothing, because $PURGE_SERVICE is $why. Setup leaves both as they are."
            ;;
        masked | masked-runtime)
            why="The unit $1 is masked, so setup does not start it."
            start="$(unmask_command "$1" "$state"), then run setup again."
            ;;
        linked | linked-runtime) why="$1 is a link to a file in another place and is not enabled, so setup leaves it off." ;;
        enabled-runtime) why="$1 is enabled only until the next restart of the server. Setup leaves that as it is." ;;
        static | indirect)
            why="$1 has nothing in its file that says when it starts ([Install]), so systemctl enable does nothing for it. Setup leaves it as it is."
            start="systemctl add-wants $(target_of "$1") $1 && systemctl start $1"
            ;;
        transient)
            why="$1 was started with systemd-run or in a similar way, so it is gone after a restart. Setup leaves it as it is."
            start="systemctl stop $1 && systemctl enable --now $1"
            ;;
        generated) why="$1 comes from a program that makes units, and is not enabled, so setup leaves it off." ;;
        alias)
            id="$(show_unit Id "$1")" || id=''
            if [[ ! "$id" =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*$ ]]; then id='that unit'; fi
            why="$1 is only another name for $id, which setup leaves as it is."
            start="systemctl enable --now $id"
            ;;
    esac
    if [[ "$state" != stopped && "$(show_unit ActiveState "$1")" == active ]]; then why+=' It runs now.'; fi
    if [[ "$1" == "$PURGE_TIMER" ]] && ((${#PURGE_LINKS[@]} > 0)); then
        why+=" Links to it were left, which would turn it on with the next start of the server. Setup removes them: $(plain "$(joined "${PURGE_LINKS[@]}")")."
    fi
    case "$1" in
        emailsquire-queue.service) why+=' Without it, no mail of the console is sent, such as invitations and password links, and DNS is not checked.' ;;
        emailsquire-dkim.timer) why+=' Without it, no DKIM key is created, activated or retired, whatever is done in the console.' ;;
        emailsquire-maildir.timer) why+=" Without it, the mail of deleted mailboxes is not moved to $TRASH_DIR, and not brought back from there." ;;
        "$PURGE_TIMER")
            why+=" Without it, the mail of deleted mailboxes stays in $trashes. With it, what is there is deleted for good once it is older than "
            if [[ -n "$PURGE_DAYS" ]]; then why+="$PURGE_DAYS days"; else why+="$PURGE_SERVICE says"; fi
            why+=', and that can begin at once. Look at what is in there first.'
            start="$(turn_on_purge "$start")"
            ;;
        emailsquire-schedule.timer) why+=' Without it, the mailbox sizes and DNS results in the console are not refreshed, and modules do nothing on time.' ;;
    esac
    printf '%s To turn it on: %s' "$why" "$start"
}

# ---------------------------------------------------------------------------------------------------

preflight() {
    local i text
    say '' 'Checking this server. Nothing is changed.'
    check_release
    check_maintenance
    check_packages
    check_users
    check_directories
    check_services
    check_env
    check_doveadm
    check_selector_map
    check_fpm_socket
    look_at_units
    check_web_ports
    check_apache_links
    check_site_name
    check_certificate
    check_dns
    check_database
    if ((${#PROBLEMS[@]} == 0)); then return 0; fi

    rescue_advice
    if ((${#PROBLEMS[@]} == 1)); then text='1 problem has'; else text="${#PROBLEMS[@]} problems have"; fi
    complain '' "$text to be fixed before setup can continue:"
    for i in "${!PROBLEMS[@]}"; do
        complain '' "$((i + 1)). ${PROBLEMS[i]//$'\n'/$'\n'   }"
    done
    complain ''
    refuse "Then run emailsquire-setup again. The install guide: $INSTALL_GUIDE"
}

# ---------------------------------------------------------------------------------------------------
# The plan

# Whether setup will add the drop-in to a unit: it is the owner's, and it goes on during maintenance.
needs_drop_in() {
    local file="/etc/systemd/system/$1" state
    [[ "$1" != "$LOG_UNIT" ]] || return 1
    state="$(file_state "$file")" || return 1
    [[ -e "$file" && "$state" != "$(hash_of "$RELEASE_DIR/deploy/systemd/$1")" ]] || return 1
    if is_unmodified "$file" "$state" || [[ "$(show_unit LoadState "$1")" == masked ]]; then return 1; fi
    ! stops_for_maintenance "$1"
}

# Prints every file that setup creates, one on each line.
planned_files() {
    local unit file
    printf '%s\n' "$ENV_FILE" "$CONF_FILE" "$PHP_INI" "$FPM_CONF" "$DOVECOT_CONF"
    # Without a map to copy, the first key that is activated in the console creates ours.
    if [[ -e "$OUR_MAP" ]] || has_map_to_copy; then echo "$OUR_MAP"; fi
    if has_foreign_link; then console_site; echo; else printf '%s\n' "$SITE_CONF" "$SITE_LINK"; fi
    for unit in "$RELEASE_DIR"/deploy/systemd/*; do
        unit="${unit##*/}"
        echo "/etc/systemd/system/$unit"
        file="$(drop_in "$unit")"
        if [[ -e "$file" ]] || needs_drop_in "$unit"; then echo "$file"; fi
    done
    printf '%s\n' /etc/fail2ban/filter.d/emailsquire.conf /etc/fail2ban/jail.d/emailsquire.conf \
        /opt/emailsquire/current "$STATE_FILE" "$GENERATED_FILE" "$LARAVEL_LOG" /var/lib/emailsquire/storage /var/lib/emailsquire/cache \
        /var/vmail/.emailsquire-trash /var/lib/rspamd/dkim /etc/rspamd/emailsquire \
        /var/backups/emailsquire /var/log/emailsquire-setup.log
}

show_plan() {
    local file account difference links='' create=() keep=() admin="${ADMIN_EMAIL:-not given}" start unit on=() off=()
    while IFS= read -r file; do
        if [[ ! -e "$file" && ! -L "$file" ]]; then
            create+=("$file")
        elif [[ "$file" == /etc/* && "$file" != "$CONF_FILE" && ! -d "$file" ]]; then
            keep+=("$file")
        fi
    done < <(planned_files)

    say ''
    case "$INSTALL_KIND" in
        new) say 'Plan: install EmailSquire on this server.' ;;
        resume) say 'Plan: continue the installation that was interrupted. What is in place already is left alone.' ;;
        existing) say "Plan: EmailSquire is installed here already. Keep $ENV_FILE as it is, and add what is missing." ;;
    esac
    say "  Console:            https://$ADMIN_HOST"
    say "  Mail host:          $(plain "${MAIL_HOST:-not set}")"
    say "  Webmail:            $(plain "${WEBMAIL_URL:-none}")"
    if [[ "$ADMIN_MISSING" == no ]]; then admin='there is one already'; fi
    say "  First admin:        $admin"
    say "  Dovecot's API:      127.0.0.1, port $DOVEADM_PORT"
    find_certificate
    if site_is_kept; then
        say "  Certificate:        the one that your own $(plain "$(console_site)") names"
    elif [[ -n "$CERT_FILE" ]]; then
        say "  Certificate:        $CERT_FILE"
    else
        say "  Certificate:        from Let's Encrypt with certbot, unless /etc/letsencrypt/live has a valid one for $ADMIN_HOST"
    fi

    if [[ "$SITE_BROKEN" == yes && "$APACHE_DOWN" == yes ]]; then
        say '' "First of all, get Apache running again, and the webmail in it. Apache is down because of EmailSquire's own site:" \
            "$(excerpt "$SITE_REASON")" \
            '  Setup disables that site and starts Apache. At the end it enables the site again, with a certificate that can be used.'
    elif [[ "$SITE_BROKEN" == yes ]]; then
        say '' "First of all, disable EmailSquire's own site. Apache still runs, but it would not start again with it:" \
            "$(excerpt "$SITE_REASON")" '  At the end setup enables the site again, with a certificate that can be used.'
    fi
    if ((${#MISSING_PACKAGES[@]} > 0)); then say '' "Install these packages: ${MISSING_PACKAGES[*]}"; fi
    say '' "Create, unless they exist: the system user emailsquire, the database $APP_SCHEMA and the MariaDB accounts ${DB_ACCOUNTS[0]}, ${DB_ACCOUNTS[1]} and ${DB_ACCOUNTS[2]}."
    if ((${#REVOKE_UPDATE_FROM[@]} > 0)); then
        say '' 'Take back a privilege that an older release needed:'
        for account in "${REVOKE_UPDATE_FROM[@]}"; do say "  REVOKE UPDATE ON $APP_SCHEMA.helper_tasks FROM $account"; done
    fi
    if ((${#create[@]} > 0)); then say '' 'Create these files and directories:' "${create[@]/#/  }"; fi
    if ((${#keep[@]} > 0)); then say '' 'These exist already. What you have changed in them is kept:' "${keep[@]/#/  }"; fi

    # diff exits 1 when there is a difference. Without the lines around it, because they are the owner's.
    # awk ends the last line, which would count as a change if it has no end.
    difference="$(edited_dkim_conf | diff -U 0 --label "$DKIM_CONF" --label "$DKIM_CONF (after setup)" \
        <(if [[ -e "$DKIM_CONF" ]]; then awk '{ print }' "$DKIM_CONF"; fi) - | plain_lines)" || true
    if [[ "$MAP_IN_USE" != "$OUR_MAP" ]]; then
        say '' 'Change one file that does not belong to EmailSquire, so that rspamd reads the DKIM selectors where the console can update them.' \
            'The file as it is now is copied to /var/backups/emailsquire first.' "$difference"
    fi
    look_at_apache
    if ! has_foreign_link; then
        if [[ "$SITE_BEFORE" == off ]]; then links='Enable the site emailsquire in Apache.'; fi
        if ((${#NEW_MODULES[@]} > 0)); then links+="${links:+ }Enable the Apache modules that it needs: ${NEW_MODULES[*]}"; fi
    fi
    if [[ -n "$links" ]]; then say '' "$links"; fi
    for unit in "${SERVICES[@]}"; do
        if [[ -v "UNITS_OFF[$unit]" ]]; then off+=("$(about_unit_off "$unit")"); else on+=("$unit"); fi
    done
    start="Enable and start EmailSquire's own services"
    if [[ "$INSTALL_KIND" != new ]]; then
        start+='. Those that run already are restarted if something has changed that they read only then, or if setup has never started them'
    fi
    say '' 'Reload dovecot, rspamd, apache2 and fail2ban where something changes. They keep running meanwhile.' \
        "Check everything with EmailSquire's own doctor before Apache serves the console." \
        "$start:" "${on[@]/#/  }"
    if ((${#off[@]} > 0)); then say '' 'Leave these off:' "${off[@]/#/  - }"; fi
    if ((${#NOTES[@]} > 0)); then say '' 'Please note:' "${NOTES[@]/#/  - }"; fi
}
