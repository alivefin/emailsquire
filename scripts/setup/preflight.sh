# shellcheck shell=bash
# shellcheck disable=SC2034 # some of these variables are used only by emailsquire-setup and its steps
# What emailsquire-setup does before anything is changed: finds out what is installed, collects the
# settings, checks the server and shows the plan. Nothing here may write to the server. The checks put
# what they find in PROBLEMS, so that one run shows everything that has to be fixed.

GUIDE_SCHEMA=mailserver
APP_SCHEMA=emailsquire
DB_ACCOUNTS=(emailsquire_app vmail _rspamd)
DOVECOT_CONF=/etc/dovecot/conf.d/99-emailsquire.conf
SITE_CONF=/etc/apache2/sites-available/emailsquire.conf
SITE_LINK=/etc/apache2/sites-enabled/emailsquire.conf
PACKAGES=(
    php8.4-fpm php8.4-cli php8.4-mysql php8.4-intl php8.4-mbstring php8.4-xml php8.4-curl
    apache2 certbot python3-certbot-apache fail2ban ca-certificates
)

# Results that the steps use.
INSTALL_KIND=''       # new, resume or existing
MISSING_PACKAGES=()
REVOKE_UPDATE_FROM=() # accounts with the old table-wide UPDATE on helper_tasks
DNS_DOUBT=no          # yes if the console's name leads somewhere else

PROBLEMS=()
NOTES=()
problem() { PROBLEMS+=("$1"); }
note() { NOTES+=("$1"); }
passed() { say "  ok: $1"; }

# The start of a program's message, indented, for use in a problem.
excerpt() { head -n 6 <<< "$1" | cut -c 1-300 | plain_lines | sed 's/^/    /'; }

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
        upgrading)
            refuse "An upgrade of EmailSquire was started and has not finished ($STATE_FILE says so). Run emailsquire-setup --upgrade to continue it."
            ;;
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
}

# ---------------------------------------------------------------------------------------------------
# Settings

has_env() { [[ -e "$ENV_FILE" || -L "$ENV_FILE" ]]; }

declare -A ENV=()
ENV_READABLE=no

# Reads what the checks need from .env, except the password.
read_env() {
    local key value code
    for key in APP_ENV APP_URL DB_DATABASE DB_USERNAME DB_URL DB_MIGRATOR_SOCKET DB_MIGRATOR_USERNAME \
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

# Whether .env gives KEY a value. Laravel reads these words as "nothing".
env_has() {
    case "${ENV[$1]:-}" in
        '' | null | '(null)' | empty | '(empty)') return 1 ;;
    esac
}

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
    if [[ "${ENV[DOVEADM_URL]:-http://127.0.0.1:8080/}" =~ ^http://(127\.0\.0\.1|localhost):([0-9]+)(/|$) ]]; then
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
    suggestion="$(postconf -h myhostname 2> /dev/null)" || suggestion=''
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
    if [[ -v "GIVEN[cert]" ]]; then
        CERT_FILE="${GIVEN[cert]}" KEY_FILE="${GIVEN[key]}"
    else
        CERT_FILE="$(value_in "$CONF_FILE" CERT_FILE)" KEY_FILE="$(value_in "$CONF_FILE" KEY_FILE)"
    fi
    if [[ -n "$CERT_FILE$KEY_FILE" || -v "GIVEN[cert]" ]]; then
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

check_packages() {
    local package
    for package in "${PACKAGES[@]}"; do
        # shellcheck disable=SC2016 # dpkg-query's own placeholder
        if [[ "$(dpkg-query -W -f '${Status}' "$package" 2> /dev/null || true)" != 'install ok installed' ]]; then
            MISSING_PACKAGES+=("$package")
        fi
    done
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
    local user good=yes
    for user in vmail _rspamd; do
        if ! getent passwd "$user" > /dev/null; then
            problem "The system user $user does not exist. The ISPmail guide's mail server has it; EmailSquire needs it."
            good=no
        fi
    done
    [[ "$good" == yes ]] || return 0
    owned_by vmail /var/vmail || good=no
    # A server without any DKIM key may not have this one yet; setup makes it then.
    if [[ -e /var/lib/rspamd/dkim || -L /var/lib/rspamd/dkim ]]; then
        owned_by _rspamd /var/lib/rspamd/dkim || good=no
    fi
    if [[ "$good" == yes ]]; then passed 'mail directories and their owners'; fi
}

DOVECOT_RUNS=no

# works NAME UNIT COMMAND...: the service runs and COMMAND accepts its current configuration.
works() {
    local name="$1" unit="$2" out good=yes
    shift 2
    if ! command -v "$1" > /dev/null; then
        problem "$name is not installed. emailsquire-setup needs the mail server that the ISPmail guide's installer sets up."
        return 1
    fi
    if ! is_running "$unit"; then
        problem "$name is not running. Look at systemctl status $unit, then start it: systemctl start $unit"
        good=no
    fi
    if ! out="$("$@" 2>&1 > /dev/null)"; then
        problem "$name's configuration has an error. Nothing may be added to it until this is fixed:
$(excerpt "$out")"
        good=no
    fi
    [[ "$good" == yes ]]
}

is_running() {
    # systemd calls Postfix active even when none of it runs.
    if [[ "$1" == postfix ]]; then
        postfix status &> /dev/null
    else
        systemctl is-active --quiet "$1"
    fi
}

check_services() {
    local good=() version
    if works Postfix postfix postfix check; then good+=(Postfix); fi
    if works Dovecot dovecot doveconf -n; then good+=(Dovecot); fi
    if works rspamd rspamd rspamd_configtest; then good+=(rspamd); fi
    if works Apache apache2 apache2ctl -t; then good+=(Apache); fi
    if ((${#good[@]} > 0)); then passed "running, with a valid configuration: ${good[*]}"; fi

    if is_running dovecot; then DOVECOT_RUNS=yes; fi
    if command -v dovecot > /dev/null; then
        version="$(dovecot --version)"
        version="${version%%[- ]*}"
        if dpkg --compare-versions "$version" ge 2.4.6; then
            problem "Dovecot $(plain "$version") is installed. This EmailSquire release works only with Dovecot versions before 2.4.6; look for a newer release."
        fi
    fi
}

# rspamadm writes what is wrong to stdout.
rspamd_configtest() { rspamadm configtest >&2; }

check_doveadm() {
    local port="$DOVEADM_PORT" line address process advice key='' files
    if [[ -z "$port" ]]; then
        problem "DOVEADM_URL in $ENV_FILE is not an address on this server such as http://127.0.0.1:8080/doveadm/v1. emailsquire-setup supports only that; see section 9 of the install guide."
    elif line="$(port_user "$port")" && [[ -n "$line" ]]; then
        process="$(sed -n 's/.*users:(("\([^"]*\)".*/\1/p' <<< "$line")"
        if [[ "$process" != dovecot ]] || ! grep -qsE "^[[:space:]]*port[[:space:]]*=[[:space:]]*${port}[[:space:]]*$" "$DOVECOT_CONF"; then
            address="$(awk '{ print $4 }' <<< "$line")"
            if has_env; then
                advice="DOVEADM_URL in $ENV_FILE names that port. Stop the other program, or change the port there to a free one."
            else
                advice="Pick a free port with --doveadm-port, for example --doveadm-port=$((port < 65535 ? port + 1 : 8080))."
            fi
            problem "Dovecot's API needs port $port on 127.0.0.1, but $(plain "${process:-another program}") already listens on $(plain "$address").
$advice"
        fi
    fi

    key="$(doveconf -h doveadm_api_key 2> /dev/null)" || key=''
    # With our file in place the key is normally ours, so only Dovecot's other files can tell.
    files="$(grep -rlE --include='*.conf' '^[[:space:]]*doveadm_api_key[[:space:]]*=' /etc/dovecot 2> /dev/null | grep -vxF "$DOVECOT_CONF")" || files=''
    if [[ -n "$key" && ( -n "$files" || ! -e "$DOVECOT_CONF" ) ]]; then
        problem "Dovecot already has an API key (doveadm_api_key), set in: $(plain "${files//$'\n'/, }")${files:+.}
EmailSquire sets its own in $DOVECOT_CONF, and there can be only one. If nothing uses the old key, remove that line. Otherwise follow section 9 of the install guide."
    fi
}

# Prints the first listener that keeps Dovecot from using the port on 127.0.0.1, with its process. ss shows
# "*" for a socket that takes IPv4 as well, and "[::]" for one that does not.
port_user() {
    ss -H -ltnp "sport = :$1" | awk -v port=":$1" '
        { address = substr($4, 1, length($4) - length(port)) }
        !found && (address == "127.0.0.1" || address == "0.0.0.0" || address == "*" || address == "[::ffff:127.0.0.1]") { print; found = 1 }'
}

# Sets MAP_IN_USE to the selector map that rspamd reads: a path, or nothing if it reads none.
MAP_IN_USE=''
check_selector_map() {
    local dump lines
    # Without a valid configuration there is no answer; check_services reports that.
    dump="$(rspamadm configdump dkim_signing 2> /dev/null)" || return 0
    lines="$(grep -E '^[[:space:]]*selector_map[^A-Za-z0-9_]' <<< "$dump")" || return 0
    if [[ "$lines" =~ ^selector_map\ =\ \"([^\"]*)\"\;$ ]]; then MAP_IN_USE="${BASH_REMATCH[1]}"; fi
    if [[ "$MAP_IN_USE" != "$GUIDE_MAP" && "$MAP_IN_USE" != "$OUR_MAP" ]]; then
        problem "rspamd reads its DKIM selectors from a place that setup does not know:
$(excerpt "$lines")
It can take over only the guide's file, $GUIDE_MAP. Look for selector_map in /etc/rspamd/local.d/dkim_signing.conf and /etc/rspamd/override.d/dkim_signing.conf, and see section 10 of the install guide."
    elif [[ "$MAP_IN_USE" == "$GUIDE_MAP" && -e "$GUIDE_MAP" && -e "$OUR_MAP" ]] && ! cmp -s "$GUIDE_MAP" "$OUR_MAP"; then
        problem "There are two lists of DKIM selectors and they differ: $GUIDE_MAP, which rspamd reads, and $OUR_MAP, which it would read after setup. Mail could then be signed with a wrong key.
Compare them with diff. Make the second one like the first, or remove it: setup then copies the first."
    else
        passed 'DKIM selector map'
    fi
}

# Looks for another site that answers for the console's name. Apache takes the first site that matches, so
# a wildcard counts if its site is read before ours.
check_site_name() {
    local dump name file kind port extra=() found=()
    [[ -n "$ADMIN_HOST" ]] || return 0
    # Apache lists the aliases of a site only if another one shares its address and port, as ours will. So
    # an empty site on both ports is added to the configuration that this command reads.
    for port in 80 443; do
        extra+=(-c "<VirtualHost *:$port>" -c 'ServerName emailsquire-setup.invalid' -c '</VirtualHost>')
    done
    dump="$(apache2ctl -t -D DUMP_VHOSTS "${extra[@]}" 2> /dev/null)" || return 0
    while read -r kind name file; do
        [[ "$file" != "$SITE_LINK" && "$file" != "$SITE_CONF" ]] || continue
        if [[ "$kind" == exact && "$name" == "$ADMIN_HOST" ]]; then
            found+=("$file")
        elif [[ "$kind" == wild && ! ( "$file" == /etc/apache2/sites-enabled/* && "$file" > "$SITE_LINK" ) ]]; then
            # The pattern's * and ? mean the same to Apache and Bash; a name has no other special characters.
            # shellcheck disable=SC2053
            if [[ "$name" =~ ^[a-z0-9.*?_-]+$ && "$ADMIN_HOST" == $name ]]; then found+=("$file (as $name)"); fi
        fi
    done < <(awk '
        match($0, /\([^()]*:[0-9]+\)$/) {
            file = substr($0, RSTART + 1, RLENGTH - 2)
            sub(/:[0-9]+$/, "", file)
            print "exact", tolower($(NF - 1)), file
        }
        $1 == "alias" { print "exact", tolower($2), file }
        $1 == "wild" && $2 == "alias" { print "wild", tolower($3), file }
    ' <<< "$dump")
    if ((${#found[@]} > 0)); then
        found=("$(printf '%s\n' "${found[@]}" | sort -u | paste -sd ' ' -)")
        problem "$ADMIN_HOST is already used by another Apache site, in: $(plain "${found[0]}")
The console needs a host name of its own. Choose another name, or remove this one from that site."
    else
        passed "no other Apache site uses $ADMIN_HOST"
    fi
}

# A server behind NAT does not have its public address, so this never stops setup.
check_dns() {
    local addresses own address elsewhere=() here=no
    [[ -n "$ADMIN_HOST" ]] || return 0
    addresses="$(timeout 30 getent ahosts "$ADMIN_HOST" | awk '{ print $1 }' | sort -u)" || addresses=''
    own="$(ip -o address | awk '{ sub(/\/.*/, "", $4); print $4 }')"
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
    if [[ "${ENV[DB_DATABASE]:-}" != "$APP_SCHEMA" ]]; then
        problem "DB_DATABASE in $ENV_FILE is '$(plain "${ENV[DB_DATABASE]:-}")'. It must be $APP_SCHEMA: setup creates tables in that database, and they must never end up in the mail server's own."
    fi
    # Their values can hold a password, so they are not shown.
    for key in DB_URL DB_MIGRATOR_SOCKET DB_MIGRATOR_USERNAME DB_MIGRATOR_PASSWORD; do
        if env_has "$key"; then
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
        if [[ "${ENV[$key]:-$expected}" != "$expected" ]]; then
            problem "$key in $ENV_FILE is '$(plain "${ENV[$key]}")'. emailsquire-setup supports only $expected. Keep this installation up to date by hand, with the install guide."
        fi
    done <<'TEXT'
DB_USERNAME emailsquire_app
EMAILSQUIRE_GUIDE_SCHEMA mailserver
EMAILSQUIRE_MAIL_ROOT /var/vmail
EMAILSQUIRE_TRASH_DIR /var/vmail/.emailsquire-trash
EMAILSQUIRE_DKIM_DIR /var/lib/rspamd/dkim
EMAILSQUIRE_DKIM_SELECTOR_MAP /etc/rspamd/emailsquire/dkim_selectors.map
TEXT
    if ((${#PROBLEMS[@]} == before)); then passed "$ENV_FILE"; fi
}

# ---------------------------------------------------------------------------------------------------
# The database

check_database() {
    local out tables table before="${#PROBLEMS[@]}"
    if ! command -v mariadb > /dev/null || ! out="$(db -e 'SELECT 1' 2>&1)"; then
        problem "MariaDB does not let root in through its socket, so the database could not be checked. Look at systemctl status mariadb, and try the command mariadb as root.
$(excerpt "${out:-mariadb: command not found}")"
        return
    fi
    tables="$(db -e "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$GUIDE_SCHEMA' AND TABLE_TYPE = 'BASE TABLE'")"
    for table in virtual_domains virtual_users virtual_aliases; do
        if ! grep -qx "$table" <<< "$tables"; then
            problem "The table $table is missing from the database $GUIDE_SCHEMA. emailsquire-setup needs the tables of the ISPmail guide under their own names."
        fi
    done
    if grep -qx virtual_users <<< "$tables"; then check_demo_mailbox; fi
    check_app_schema
    check_accounts
    if ((${#PROBLEMS[@]} == before)); then passed 'database, its tables and accounts'; fi
}

# The guide's installer leaves this mailbox with a password that is printed in the guide.
check_demo_mailbox() {
    local code=0
    [[ "$(db -e "SELECT COUNT(*) FROM $GUIDE_SCHEMA.virtual_users WHERE email = 'john@example.org'")" != 0 ]] || return 0
    if [[ "$DOVECOT_RUNS" == yes ]]; then
        printf 'summersun\n' | timeout 30 doveadm auth test john@example.org &> /dev/null || code=$?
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
    local tables copy
    if has_env; then return 0; fi
    tables="$(db -e "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$APP_SCHEMA'")"
    [[ -n "$tables" ]] || return 0
    # Tables of an interrupted setup are no reason to stop, unless someone has an account in them.
    if [[ "$(state_get schema_created)" == 1 ]]; then
        if ! grep -qx users <<< "$tables" || [[ "$(db -e "SELECT COUNT(*) FROM $APP_SCHEMA.users")" == 0 ]]; then
            return 0
        fi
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

check_accounts() {
    local accounts account name
    if [[ "$INSTALL_KIND" == new ]]; then
        accounts="$(db -e "SELECT CONCAT(QUOTE(User), '@', QUOTE(Host)) FROM mysql.user WHERE is_role = 'N' AND User IN ('${DB_ACCOUNTS[0]}', '${DB_ACCOUNTS[1]}', '${DB_ACCOUNTS[2]}')")"
        if [[ -n "$accounts" ]]; then
            accounts="$(plain "${accounts//$'\n'/, }")"
            problem "MariaDB already has an account that EmailSquire would create: $accounts. Someone may know its password.
If nothing uses it, remove it: mariadb -e \"DROP USER $accounts\""
        fi
        return
    fi
    for name in "${DB_ACCOUNTS[@]}"; do
        account="'$name'@'localhost'"
        # An account that is not there yet is created later.
        [[ "$(db -e "SELECT COUNT(*) FROM mysql.user WHERE User = '$name' AND Host = 'localhost' AND is_role = 'N'")" != 0 ]] || continue
        if [[ "$name" == emailsquire_app ]]; then
            check_app_password
        else
            check_socket_account "$name"
        fi
        check_privileges "$name" "$account"
    done
}

check_app_password() {
    local password='' out
    if ! has_env || [[ "$ENV_READABLE" == no ]]; then return 0; fi
    password="$(env_get DB_PASSWORD)" || password=''
    password="${password//\\/\\\\}"
    password="${password//\"/\\\"}"
    password="${password//$'\n'/\\n}"
    # Through a pipe: the password must not show up in the process list or in a file.
    if ! out="$(mariadb --defaults-file=<(printf '[client]\npassword="%s"\n' "$password") --protocol=socket \
        --socket=/run/mysqld/mysqld.sock --user=emailsquire_app --connect-timeout=10 -e 'SELECT 1' 2>&1)"; then
        problem "MariaDB does not accept DB_PASSWORD from $ENV_FILE for the account 'emailsquire_app'@'localhost':
$(excerpt "$out")
Correct DB_PASSWORD, or give the account that password with ALTER USER."
    fi
}

# The helpers sign in as their system user. With a password, or the name of another system user, someone
# else could sign in as well.
check_socket_account() {
    local only_socket
    only_socket="$(db -e "SELECT COALESCE(JSON_VALUE(Priv, '\$.plugin'), '') = 'unix_socket' AND COALESCE(JSON_VALUE(Priv, '\$.authentication_string'), '') = ''
        AND NOT JSON_EXISTS(Priv, '\$.auth_or') FROM mysql.global_priv WHERE User = '$1' AND Host = 'localhost'")"
    if [[ "$only_socket" != 1 ]]; then
        problem "The MariaDB account '$1'@'localhost' can be used in another way than by the system user $1 alone (unix_socket).
Change that: mariadb -e \"ALTER USER '$1'@'localhost' IDENTIFIED VIA unix_socket\""
    fi
}

# check_privileges NAME ACCOUNT
check_privileges() {
    local rows
    rows="$(excess_privileges "$1" "$2" | awk -F '\t' '
        { place = $1 == "global" ? "all databases" : $1 }
        !(place in list) { order[++n] = place; list[place] = $2; next }
        { list[place] = list[place] ", " $2 }
        END { for (i = 1; i <= n; i++) print (order[i] ~ /^the role / ? "" : list[order[i]] " on ") order[i] }')"
    if [[ -n "$rows" ]]; then
        problem "The MariaDB account $2 may do more than EmailSquire needs:
$(excerpt "$rows")
Find out why, then take it back with REVOKE. Section 5 of the install guide lists what it needs."
    fi
    if [[ "$1" != emailsquire_app ]] && [[ "$(db -e "SELECT COUNT(*) FROM information_schema.TABLE_PRIVILEGES WHERE TABLE_SCHEMA = '$APP_SCHEMA'
        AND TABLE_NAME = 'helper_tasks' AND PRIVILEGE_TYPE = 'UPDATE' AND GRANTEE = \"$2\"")" != 0 ]]; then
        REVOKE_UPDATE_FROM+=("$2")
    fi
}

# Prints a place and a privilege for everything the account may do beyond what emailsquire:grants gives it.
# A table-wide UPDATE on helper_tasks passes: older releases granted it, and the plan takes it back.
excess_privileges() {
    db <<SQL
SET @app = "'emailsquire_app'@'localhost'", @vmail = "'vmail'@'localhost'", @rspamd = "'_rspamd'@'localhost'", @who = "$2";
SELECT 'global', PRIVILEGE_TYPE FROM information_schema.USER_PRIVILEGES WHERE GRANTEE = @who AND PRIVILEGE_TYPE <> 'USAGE'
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
-- information_schema lists neither of these under the account.
SELECT CONCAT('the role ', Role), 'everything' FROM mysql.roles_mapping WHERE User = '$1' AND Host = 'localhost';
SELECT CONCAT('the routine ', Db, '.', Routine_name), Proc_priv FROM mysql.procs_priv WHERE User = '$1' AND Host = 'localhost';
SQL
}

# ---------------------------------------------------------------------------------------------------

preflight() {
    local i text
    say '' 'Checking this server. Nothing is changed.'
    check_release
    check_packages
    check_users
    check_services
    check_env
    check_doveadm
    check_selector_map
    check_site_name
    check_dns
    check_database
    if ((${#PROBLEMS[@]} == 0)); then return 0; fi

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

# Prints every file that setup creates, one on each line.
planned_files() {
    local unit
    printf '%s\n' "$ENV_FILE" "$CONF_FILE" /etc/emailsquire/php.ini /etc/emailsquire/php-fpm.conf "$DOVECOT_CONF"
    # Without a map to copy, the first key that is activated in the console creates ours.
    if [[ -e "$GUIDE_MAP" || -e "$OUR_MAP" ]]; then echo "$OUR_MAP"; fi
    printf '%s\n' "$SITE_CONF" "$SITE_LINK"
    for unit in "$RELEASE_DIR"/deploy/systemd/*; do echo "/etc/systemd/system/${unit##*/}"; done
    printf '%s\n' /etc/fail2ban/filter.d/emailsquire.conf /etc/fail2ban/jail.d/emailsquire.conf \
        /opt/emailsquire/current "$STATE_FILE" /var/lib/emailsquire/storage /var/lib/emailsquire/cache \
        /var/vmail/.emailsquire-trash /var/backups/emailsquire /var/log/emailsquire-setup.log
}

show_plan() {
    local file account difference create=() keep=()
    while IFS= read -r file; do
        if [[ ! -e "$file" && ! -L "$file" ]]; then
            create+=("$file")
        elif [[ "$file" == /etc/* && "$file" != "$CONF_FILE" ]]; then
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
    say "  First admin:        ${ADMIN_EMAIL:-not given}"
    say "  Dovecot's API:      127.0.0.1, port $DOVEADM_PORT"
    if [[ -n "$CERT_FILE" ]]; then
        say "  Certificate:        $CERT_FILE"
    else
        say "  Certificate:        from Let's Encrypt with certbot, unless there is a valid one for $ADMIN_HOST"
    fi

    if ((${#MISSING_PACKAGES[@]} > 0)); then say '' "Install these packages: ${MISSING_PACKAGES[*]}"; fi
    say '' "Create, unless they exist: the system user emailsquire, the database $APP_SCHEMA and the MariaDB accounts ${DB_ACCOUNTS[0]}, ${DB_ACCOUNTS[1]} and ${DB_ACCOUNTS[2]}."
    if ((${#REVOKE_UPDATE_FROM[@]} > 0)); then
        say '' 'Take back a privilege that an older release needed:'
        for account in "${REVOKE_UPDATE_FROM[@]}"; do say "  REVOKE UPDATE ON $APP_SCHEMA.helper_tasks FROM $account"; done
    fi
    if ((${#create[@]} > 0)); then say '' 'Create these files and directories:' "${create[@]/#/  }"; fi
    if ((${#keep[@]} > 0)); then say '' 'These exist already. What you have changed in them is kept:' "${keep[@]/#/  }"; fi

    # diff exits 1 when there is a difference.
    difference="$(edited_dkim_conf | diff -u --label "$DKIM_CONF" --label "$DKIM_CONF (after setup)" \
        "$([[ -e "$DKIM_CONF" ]] && echo "$DKIM_CONF" || echo /dev/null)" - | plain_lines)" || true
    if [[ "$MAP_IN_USE" != "$OUR_MAP" ]]; then
        say '' 'Change one file that does not belong to EmailSquire, so that rspamd reads the DKIM selectors where the console can update them.' \
            'The file as it is now is copied to /var/backups/emailsquire first.' "$difference"
    fi
    say '' 'Reload dovecot, rspamd, apache2 and fail2ban. They keep running meanwhile.' \
        "Start EmailSquire's own services (emailsquire-*)."
    if ((${#NOTES[@]} > 0)); then say '' 'Please note:' "${NOTES[@]/#/  - }"; fi
}
