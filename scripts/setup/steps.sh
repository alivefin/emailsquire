# shellcheck shell=bash
# shellcheck disable=SC2034,SC2153 # VALUES is used and the settings are set in lib.sh
# The steps of emailsquire-setup that change the server, in the order in which they run. A run can end after
# any command here, also by a power cut, and the next one starts again with the first step. So every step
# looks at what is there and does only what is missing.

# ---------------------------------------------------------------------------------------------------
# Packages

# Asks nothing, keeps configuration files that were changed, and waits up to five minutes for another
# installation, such as an unattended upgrade.
APT=(
    env DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none
    apt-get -y --no-remove -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confold
)

# The lock of the package lists is another one, and apt-get does not wait for that.
update_package_lists() {
    local out deadline=$((SECONDS + 300))
    until out="$("${APT[@]}" update 2>&1)"; do
        printf '%s\n' "$out"
        [[ "$out" == *'Could not get lock'* ]] && ((SECONDS < deadline)) || return 1
        sleep 5
    done
    printf '%s\n' "$out"
}

# Waits until no other installation runs, because a simulation does not. Whatever else this command finds is
# looked at later.
wait_for_dpkg() {
    local out
    out="$("${APT[@]}" check 2>&1)" || true
    printf '%s\n' "$out"
    [[ "$out" != *'dpkg frontend lock'* ]]
}

# tolerate CMD...: for a command whose failure is not the end, because the next one may still help.
tolerate() { "$@" || printf 'It failed with exit code %s.\n' "$?"; }

# What `apt-get install` with these arguments would do. Empty if it would fail.
SIMULATION=''
simulate_install() {
    local out code=0
    SIMULATION=''
    out="$("${APT[@]}" --simulate install "$@" 2>&1)" || code=$?
    printf '%s\n' "$out"
    if ((code == 0)); then SIMULATION="$out"; fi
    return "$code"
}

# only_touches COMMAND [PACKAGE...]: stops setup if SIMULATION removes a package or changes the version of
# another one than these. COMMAND is what the owner can run instead.
only_touches() {
    local others
    # "Inst NAME [OLD VERSION] (NEW VERSION ..." replaces an installed one. With equal versions it is only
    # installed again.
    others="$(awk -v own="${*:2}" '
        BEGIN { n = split(own, names, " "); for (i = 1; i <= n; i++) is_own[names[i]] = 1 }
        $1 == "Remv" || $1 == "Purg" { print "    remove " $2 }
        $1 == "Inst" && $3 ~ /^\[./ && $3 != "[]" && !($2 in is_own) {
            old = substr($3, 2, length($3) - 2); new = substr($4, 2)
            if (old != new) print "    upgrade " $2 " from " old " to " new
        }' <<< "$SIMULATION" | plain_lines)"
    if [[ -n "$others" ]]; then
        die "To install what EmailSquire needs, apt-get would have to change other packages of this server:
$others
Setup does not do that on a mail server. Do it yourself at a good time, then run setup again:
    $(plain "$1")"
    fi
}

# The packages that SIMULATION adds to the server, as apt-get names them.
added_packages() { awk '$1 == "Inst" && ($3 !~ /^\[/ || $3 == "[]") { print $2 }' <<< "$SIMULATION" | paste -s -d ' '; }

# The same as in the preflight, because an installation that was running then may have left something.
look_for_unfinished_packages() {
    find_unfinished_packages || die 'dpkg-query gave no answer about the installed packages. Run dpkg --audit to see why, then run setup again.'
    if ((${#FOREIGN[@]} > 0)); then die "$(unfinished_advice "${FOREIGN[@]}")"; fi
}

# Finishes what the last run of setup had begun when it was stopped, and no more than that. dpkg finishes the
# packages that are unpacked. One that it was just unpacking has to be unpacked again, which needs apt-get,
# and apt-get does not always manage without being told its name.
repair_packages() {
    local own damaged
    run 'Waiting until no other installation runs' wait_for_dpkg
    look_for_unfinished_packages
    if ((${#UNFINISHED[@]} == 0)); then return 0; fi
    run 'Finishing the installation of packages that was interrupted' tolerate \
        env DEBIAN_FRONTEND=noninteractive dpkg --force-confold --configure -a
    look_for_unfinished_packages
    if ((${#UNFINISHED[@]} == 0)); then return 0; fi

    read -ra own <<< "$(state_get packages)"
    run 'Updating the package lists' update_package_lists
    run 'Looking at what a repair would change' tolerate simulate_install --fix-broken
    if [[ -n "$SIMULATION" ]]; then
        only_touches 'apt-get --fix-broken install' "${own[@]}"
        run 'Repairing the packages' tolerate "${APT[@]}" install --fix-broken
    fi
    look_for_unfinished_packages
    if ((${#DAMAGED[@]} > 0)); then
        damaged=("${DAMAGED[@]}")
        run "Looking at what installing ${damaged[*]} again would change" simulate_install --reinstall "${damaged[@]}"
        only_touches "apt-get install --reinstall ${damaged[*]}" "${own[@]}"
        run "Installing ${damaged[*]} again" "${APT[@]}" install --reinstall "${damaged[@]}"
    fi
    require_finished_packages
}

require_finished_packages() {
    look_for_unfinished_packages
    if ((${#UNFINISHED[@]} > 0)); then
        die "$(unfinished_advice "${UNFINISHED[@]}")
What was tried is in $LOG_FILE."
    fi
}

step_packages() {
    # The preflight has refused this on a server where setup had not begun.
    if [[ "$INSTALL_KIND" == resume ]]; then
        look_for_unfinished_packages
        if ((${#UNFINISHED[@]} > 0)); then
            repair_packages
            find_missing_packages
        fi
    fi
    if ((${#MISSING_PACKAGES[@]} > 0)); then
        run 'Updating the package lists' update_package_lists
        run 'Waiting until no other installation runs' wait_for_dpkg
        run 'Looking at what the installation would change' simulate_install "${MISSING_PACKAGES[@]}"
        only_touches "apt-get install ${MISSING_PACKAGES[*]}"
        # If this run is stopped now, the next one may repair these and no others.
        state_set packages "$(added_packages)"
        # This also starts Debian's own php8.4-fpm service. EmailSquire does not use it, and Apache goes on
        # running PHP as before, because Debian does not enable php8.4-fpm in Apache and neither does setup.
        run "Installing ${MISSING_PACKAGES[*]}" "${APT[@]}" install "${MISSING_PACKAGES[@]}"
        require_finished_packages
    fi
    # From here on they are the owner's to upgrade, like all others.
    if [[ -n "$(state_get packages)" ]]; then state_set packages ''; fi
    check_php
}

check_php() {
    local answer version missing
    # shellcheck disable=SC2016 # PHP's variables, not Bash's
    answer="$(limited env -i PATH="$PATH" /usr/bin/php -d display_errors=0 -r '
        echo PHP_MAJOR_VERSION, ".", PHP_MINOR_VERSION, ":";
        foreach (["pdo_mysql", "intl", "mbstring", "dom", "curl", "openssl", "posix"] as $name) {
            if (! extension_loaded($name)) { echo " ", $name; }
        }' 2> /dev/null)" || die '/usr/bin/php does not work. Run php -v to see why, then run setup again.'
    version="${answer%%:*}" missing="${answer#*:}"
    if [[ "$version" != 8.4 ]]; then
        die "/usr/bin/php is PHP $(plain "$version"), but EmailSquire needs 8.4. Change it with: update-alternatives --set php /usr/bin/php8.4
Then run setup again."
    fi
    if [[ -n "$missing" ]]; then
        die "PHP does not load these extensions:$(plain "$missing"). Enable them with: phpenmod -v 8.4 -s cli$(plain "$missing")
Then run setup again."
    fi
}

# ---------------------------------------------------------------------------------------------------
# The service user and the directories

TRASH_DIR=/var/vmail/.emailsquire-trash
DKIM_DIR=/var/lib/rspamd/dkim

step_user() {
    say 'Creating the user emailsquire and the directories, where they are missing'
    # The group first and by itself, so that there is never a user without it.
    if ! getent group emailsquire > /dev/null; then groupadd --system emailsquire; fi
    if ! getent passwd emailsquire > /dev/null; then
        useradd --system --gid emailsquire --no-create-home --shell /usr/sbin/nologin emailsquire
    fi
    if [[ "$(id -u emailsquire)" == 0 || "$(id -gn emailsquire)" != emailsquire ]]; then
        die 'There is a user emailsquire that setup did not make: it is root, or its main group is not emailsquire. The app needs that name for itself. Look at: id emailsquire'
    fi

    make_directories root root 0755 /opt/emailsquire /opt/emailsquire/releases /var/lib/emailsquire
    make_directories root emailsquire 0750 /etc/emailsquire
    # Root makes only these two. What is in them belongs to the app.
    make_directories emailsquire emailsquire 0700 /var/lib/emailsquire/storage /var/lib/emailsquire/cache
    make_directories root _rspamd 0770 /etc/rspamd/emailsquire

    # The directories around these two belong to vmail and _rspamd, so root must not work in there either.
    if [[ -L "$TRASH_DIR" ]] || [[ -e "$TRASH_DIR" && ! -d "$TRASH_DIR" ]]; then
        die "$TRASH_DIR is not a directory, or it is a link, which EmailSquire's helper refuses. Find out who made it, then remove it."
    fi
    # chown --no-dereference would change only a link, if one took the directory's place just now.
    if [[ -d "$TRASH_DIR" ]]; then chown --no-dereference vmail:vmail "$TRASH_DIR"; fi
    if [[ ! -d "$TRASH_DIR" || "$TAKES_OVER" == no ]]; then
        run "Preparing $TRASH_DIR" as_user vmail install -d -m 0700 "$TRASH_DIR"
    fi
    # The preflight has looked at the owner of an existing one.
    if [[ ! -e "$DKIM_DIR" ]]; then
        run "Creating $DKIM_DIR" as_user _rspamd install -d -m 0750 "$DKIM_DIR"
    fi
}

# ---------------------------------------------------------------------------------------------------
# The release

# make_directories OWNER GROUP MODE DIRECTORY...: in a new installation, also repairs what a run that was stopped has left.
# In one that was finished before, an existing directory stays as its owner has it. There a new one gets its name only
# when it is complete.
make_directories() {
    local directory
    for directory in "${@:4}"; do
        if [[ "$TAKES_OVER" == no ]]; then
            install -d -o "$1" -g "$2" -m "$3" "$directory"
        elif [[ ! -d "$directory" ]]; then
            install -d -o "$1" -g "$2" -m "$3" "$directory.emailsquire-new"
            mv -T "$directory.emailsquire-new" "$directory"
        fi
    done
}

# The directory of this release's caches. They hold the secrets of .env. Who has installed the release by hand may have
# given it another name, which stays.
cache_dir() {
    local target
    target="$(readlink "$RELEASE_DIR/bootstrap/cache")" || target=''
    if [[ ! "$target" =~ ^/var/lib/emailsquire/cache/[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        target="/var/lib/emailsquire/cache/$(< "$RELEASE_DIR/VERSION")"
        # The release in use can have the same version, if it was extracted a second time.
        if [[ "$(readlink "$CURRENT_LINK/bootstrap/cache")" == "$target" ]]; then target+="-${RELEASE_DIR##*/}"; fi
    fi
    printf '%s' "$target"
}

# set_link TARGET LINK: in one step, also if LINK leads somewhere else now.
set_link() {
    if [[ -L "$2" && "$(readlink "$2")" == "$1" ]]; then return 0; fi
    if [[ -e "$2" && ! -L "$2" ]]; then
        die "$2 is in the way of a link to $1. Find out what it is, then move it away."
    fi
    rm -f "$2.new"
    ln -s "$1" "$2.new"
    mv -fT "$2.new" "$2"
}

# put_aside DIRECTORY: renames a directory of the release to DIRECTORY.dist, so that a link can take its name.
put_aside() {
    if [[ -L "$1" || ! -d "$1" ]]; then return 0; fi
    if [[ -e "$1.dist" ]]; then
        die "$RELEASE_DIR was extracted twice: it has both $1 and $1.dist. Extract the archive into a new directory, and run emailsquire-setup there."
    fi
    mv -T "$1" "$1.dist"
}

step_links() {
    link_release
    switch_release
}
# From here on it is the installed one.
switch_release() { set_link "$RELEASE_DIR" "$CURRENT_LINK"; }
# Nothing in the release that is in use changes.
link_release() {
    local skeleton="$RELEASE_DIR/storage.dist"
    say "Linking $RELEASE_DIR to its storage, caches and settings"
    put_aside "$RELEASE_DIR/storage"
    put_aside "$RELEASE_DIR/bootstrap/cache"
    [[ -d "$skeleton" ]] || die "$skeleton is missing. Extract the archive into a new directory, and run emailsquire-setup there."
    # shellcheck disable=SC2016 # the variables of the inner shell
    run 'Creating the directories of the storage and the caches' as_app bash -c '
        set -euo pipefail
        mkdir -p -- "$3"
        cd -- "$1"
        find . -type d -print0 | (cd -- "$2" && xargs -0 mkdir -p --)
    ' - "$skeleton" /var/lib/emailsquire/storage "$(cache_dir)"
    set_link /var/lib/emailsquire/storage "$RELEASE_DIR/storage"
    set_link "$(cache_dir)" "$RELEASE_DIR/bootstrap/cache"
    set_link "$ENV_FILE" "$RELEASE_DIR/.env"
}

# ---------------------------------------------------------------------------------------------------
# .env

step_env() {
    # A run that was stopped while it wrote the file. Its secrets were never used.
    rm -f "$ENV_FILE.new"
    if has_env; then
        say "Keeping $ENV_FILE with its secrets"
        if [[ -f "$ENV_FILE" && ! -L "$ENV_FILE" ]]; then
            chown root:emailsquire "$ENV_FILE"
            chmod 0640 "$ENV_FILE"
        fi
        return 0
    fi
    say "Writing $ENV_FILE with new secrets"
    VALUES=()
    VALUES[ADMIN_HOST]="$ADMIN_HOST"
    VALUES[MAIL_HOST]="$MAIL_HOST"
    VALUES[WEBMAIL_URL]="$WEBMAIL_URL"
    VALUES[DOVEADM_PORT]="$DOVEADM_PORT"
    VALUES[APP_KEY]="base64:$(openssl rand -base64 32)"
    VALUES[DB_PASSWORD]="$(openssl rand -hex 24)"
    VALUES[DOVEADM_API_KEY]="$(openssl rand -hex 32)"
    # Empty until it has its final owner and mode.
    install -o root -g emailsquire -m 0640 /dev/null "$ENV_FILE.new"
    if ! render "$RELEASE_DIR/deploy/env.production.in" > "$ENV_FILE.new"; then
        rm -f "$ENV_FILE.new"
        die "$ENV_FILE could not be written."
    fi
    VALUES=()
    sync "$ENV_FILE.new"
    mv -fT "$ENV_FILE.new" "$ENV_FILE"
    sync "${ENV_FILE%/*}"
}

# ---------------------------------------------------------------------------------------------------
# The database

# db_count NAME SQL: sets the variable NAME to the number that MariaDB answers. Without one setup stops:
# what it does next must not depend on a guess.
db_count() {
    local answer
    answer="$(limited "${DB_CLIENT[@]}" -e "$2" 2> /dev/null)" || answer=''
    [[ "$answer" =~ ^[0-9]+$ ]] || die 'MariaDB did not answer a question about the database. Look at journalctl -u mariadb, then run setup again.'
    printf -v "$1" '%s' "$answer"
}

# MariaDB keeps every table that a migration has created, so one that was stopped cannot simply run again.
# If setup made the database and nobody has an account in it, nothing is lost by starting over.
drop_unfinished_schema() {
    local tables users=0 reason=''
    if [[ "$INSTALL_KIND" == existing || "$(state_get schema_created)" != 1 ]]; then
        reason='setup did not create this database'
    else
        db_count tables "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$APP_SCHEMA' AND TABLE_NAME = 'users'"
        if [[ "$tables" != 0 ]]; then db_count users "SELECT COUNT(*) FROM $APP_SCHEMA.users"; fi
        if [[ "$users" != 0 ]]; then reason='somebody already has an account in it'; fi
    fi
    if [[ -n "$reason" ]]; then
        die "The last run was stopped while it changed the tables of the database $APP_SCHEMA, so they may be incomplete. Setup would start over with an empty database, but $reason. Nothing was removed.
Restore the database from a backup, or drop it if nothing in it is needed. Then delete the line migration=running from $STATE_FILE and run setup again."
    fi
    run "Removing the incomplete database $APP_SCHEMA of the last run" db -e "DROP DATABASE IF EXISTS $APP_SCHEMA"
}

# Sets MIGRATIONS_PENDING to yes or no.
MIGRATIONS_PENDING=yes
look_for_migrations() {
    local tables code=0
    MIGRATIONS_PENDING=yes
    db_count tables "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$APP_SCHEMA' AND TABLE_NAME = 'migrations'"
    if [[ "$tables" == 0 ]]; then return 0; fi
    # 9 is the exit code that this command is told to use if there are some.
    artisan_root migrate:status --database=migrator --pending=9 < /dev/null >> "$LOG_FILE" 2>&1 || code=$?
    case "$code" in
        0) MIGRATIONS_PENDING=no ;;
        9) ;;
        *) die "Whether the database $APP_SCHEMA is up to date could not be checked. See the end of $LOG_FILE, then run setup again." ;;
    esac
}

has_tables() {
    local tables
    db_count tables "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$APP_SCHEMA'"
    [[ "$tables" != 0 ]]
}

step_database() {
    local schemas
    if [[ "$(state_get migration)" == running ]]; then drop_unfinished_schema; fi
    db_count schemas "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '$APP_SCHEMA'"
    if [[ "$schemas" == 0 ]]; then
        # First, or a run that is stopped in between would not know whose database it is.
        state_set schema_created 1
        run "Creating the database $APP_SCHEMA" db -e "CREATE DATABASE $APP_SCHEMA CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci"
    fi
    look_for_migrations
    # Only if there is something to do: a run that is stopped here must not make the next one believe that
    # the tables of a working installation are incomplete.
    if [[ "$MIGRATIONS_PENDING" == yes && "$TAKES_OVER" == yes ]] && has_tables; then
        # The preflight has refused if one of EmailSquire's own was missing.
        die "A module has changes for the tables in $APP_SCHEMA that were not made yet. Setup does not change tables that have data in them without a copy. Make one, then make the changes:
    mariadb-dump --single-transaction $APP_SCHEMA > /root/$APP_SCHEMA.sql
    /opt/emailsquire/current/scripts/root-artisan migrate --database=migrator --force
Then run setup again."
    elif [[ "$MIGRATIONS_PENDING" == yes ]]; then
        state_set migration running
        run "Creating the tables in $APP_SCHEMA" artisan_root migrate --database=migrator --force
        state_set migration 'done'
    fi
    run "Creating the MariaDB accounts and their privileges, where they are missing" \
        artisan_root emailsquire:grants --database=migrator --apply
    take_back_update
}

# Older releases let the helpers change every column of their tasks. The plan has shown this. REVOKE also takes the
# privileges on single columns, which were just granted, so they are granted again in the same call: a helper may be
# at work. If setup is stopped between the two, the next run grants them.
take_back_update() {
    local account table="$APP_SCHEMA.helper_tasks" where columns count
    for account in "${REVOKE_UPDATE_FROM[@]}"; do
        where="TABLE_SCHEMA = '$APP_SCHEMA' AND TABLE_NAME = 'helper_tasks' AND PRIVILEGE_TYPE = 'UPDATE' AND GRANTEE = '${account//\'/\'\'}'"
        columns="$(limited "${DB_CLIENT[@]}" -e "SELECT GROUP_CONCAT(COLUMN_NAME SEPARATOR ', ') FROM information_schema.COLUMN_PRIVILEGES WHERE $where" 2> /dev/null)" || columns=''
        [[ "$columns" =~ ^[a-z_]+(, [a-z_]+)*$ ]] \
            || die "MariaDB did not say which columns of $table $account may change. Look at journalctl -u mariadb, then run setup again."
        say "Taking back UPDATE on $table from $account, except for the columns that it needs"
        if ! db -e "REVOKE UPDATE ON $table FROM $account; GRANT UPDATE ($columns) ON $table TO $account" < /dev/null >> "$LOG_FILE" 2>&1; then
            die "UPDATE on $table was to be taken back from $account, except for the columns that it needs, and that failed. If it has no UPDATE at all now, EmailSquire's helper with that account cannot work until this is finished. See SHOW GRANTS FOR $account and the end of $LOG_FILE, then run setup again: it gives the account what it needs."
        fi
        db_count count "SELECT COUNT(*) FROM information_schema.TABLE_PRIVILEGES WHERE $where"
        [[ "$count" == 0 ]] || die "$account can still change every column of $table. Look at SHOW GRANTS FOR $account, then run setup again."
    done
}

# ---------------------------------------------------------------------------------------------------
# Caches

# Uses the release's own path and not /opt/emailsquire/current, so it also works before that link leads here.
#
# The caches are built in a directory of their own and then take the place of the old ones, one file at a time. The
# console may be in use, and without these files it answers with errors. Also, every artisan command loads them first,
# so one that was only half written would keep them all from starting.
step_caches() {
    local cache new
    new="$(cache_dir).new"
    # shellcheck disable=SC2016 # the variables of the inner shell
    run 'Preparing a directory for new caches' as_app bash -c 'rm -rf -- "$1" && mkdir -p -- "$1/views"' - "$new"
    for cache in config route event view; do
        run "Building the $cache cache" build_cache "$cache" "$new"
    done
    # shellcheck disable=SC2016 # the variables of the inner shell
    run 'Putting the new caches in place' as_app bash -c '
        set -euo pipefail
        shopt -s nullglob
        replace() {
            local file
            for file in "$1"/*.php; do
                cp -T -- "$file" "$2/${file##*/}.new"
                mv -fT -- "$2/${file##*/}.new" "$2/${file##*/}"
            done
            for file in "$2"/*.php "$2"/*.php.new; do
                if [[ ! -e "$1/${file##*/}" ]]; then rm -rf -- "$file"; fi
            done
        }
        replace "$1/views" "$3"
        replace "$1" "$2"
        rm -rf -- "$1"
    ' - "$new" "$(cache_dir)" /var/lib/emailsquire/storage/framework/views
}
# build_cache NAME DIRECTORY
build_cache() {
    local config="$2/config.php" views=()
    # Where the views go is part of the configuration. With a cached one, this command would first empty the directory
    # that the console uses.
    if [[ "$1" == view ]]; then config="$2/none.php" views=(VIEW_COMPILED_PATH="$2/views"); fi
    as_app env COLUMNS=120 LINES=40 APP_CONFIG_CACHE="$config" APP_ROUTES_CACHE="$2/routes-v7.php" APP_EVENTS_CACHE="$2/events.php" \
        APP_PACKAGES_CACHE="$2/packages.php" APP_SERVICES_CACHE="$2/services.php" "${views[@]}" \
        /usr/bin/php "$RELEASE_DIR/artisan" "$1:cache"
}

# ---------------------------------------------------------------------------------------------------
# Dovecot

# Only for as long as it is needed, and never exported.
DOVEADM_KEY=''
# Sets DOVEADM_KEY. Fails if .env has none, or one with characters that could mean something in Dovecot's
# configuration.
read_doveadm_key() {
    DOVEADM_KEY="$(env_get DOVEADM_API_KEY)" || return 1
    [[ "$DOVEADM_KEY" =~ ^[A-Za-z0-9._~+/=-]+$ && "$DOVEADM_KEY" != CHANGE-ME ]]
}

# Prints our file for Dovecot, with DOVEADM_KEY in it. Only for $(...): VALUES would keep the key otherwise.
dovecot_conf() {
    VALUES=([DOVEADM_API_KEY]="$DOVEADM_KEY" [DOVEADM_PORT]="$DOVEADM_PORT")
    render "$RELEASE_DIR/deploy/dovecot/99-emailsquire.conf.in"
}

step_dovecot() {
    local content
    if ! read_doveadm_key; then
        die "DOVEADM_API_KEY in $ENV_FILE is missing, or it has characters other than letters, digits and . _ ~ + / = -. Enter a new random key, such as the output of openssl rand -hex 32, then run setup again."
    fi
    content="$(dovecot_conf)" || die "$DOVECOT_CONF could not be written."
    replace_live "$DOVECOT_CONF" 0600 root:root dovecot check_dovecot dovecot_is_ready < <(printf '%s\n' "$content")
    # Not always what was just proven: the operator may have changed the file, and then it is kept.
    if ! dovecot_answers; then
        die "Dovecot does not offer what EmailSquire needs: the socket $AUTH_SOCKET for the user emailsquire, and its API on 127.0.0.1, port $DOVEADM_PORT, with DOVEADM_API_KEY from $ENV_FILE.
Compare $DOVECOT_CONF with $RELEASE_DIR/deploy/dovecot/99-emailsquire.conf.in. If it is right, reload Dovecot: systemctl reload dovecot. Then run setup again."
    fi
    DOVEADM_KEY=''
}

# check_dovecot NEW: doveconf reads a copy of /etc/dovecot with the new file in it.
check_dovecot() {
    local copy="$WORK_DIR/dovecot" target out key
    target="$copy/${DOVECOT_CONF#/etc/dovecot/}"
    if ! { copy_config /etc/dovecot "$copy" conf.d && rm -f "$target" && cp "$1" "$target"; } 2>> "$LOG_FILE"; then
        echo "Dovecot's configuration could not be copied for a check. See the end of $LOG_FILE."
        return 1
    fi
    if ! out="$(limited doveconf -c "$copy/dovecot.conf" -n 2>&1 > /dev/null)"; then
        out="${out//"$copy"//etc/dovecot}"
        printf 'Dovecot would not accept it:\n%s\n' "$(excerpt "${out//"$DOVEADM_KEY"/(the key)}")"
        return 1
    fi
    # Another file could win over this one.
    key="$(limited doveconf -c "$copy/dovecot.conf" -h doveadm_api_key 2> /dev/null)" || key=''
    if [[ "$key" != "$DOVEADM_KEY" ]]; then
        echo "Dovecot would not use the API key in it. Look for doveadm_api_key in the other files of /etc/dovecot."
        return 1
    fi
}

AUTH_SOCKET=/run/dovecot/emailsquire-auth

# The running Dovecot has the socket for the app, and its API accepts the key.
dovecot_answers() {
    local owner code
    [[ -S "$AUTH_SOCKET" ]] || return 1
    owner="$(stat -c %U "$AUTH_SOCKET")" || return 1
    [[ "$owner" == emailsquire ]] || return 1
    # The key only goes through pipes: an argument would be in the process list.
    code="$(printf 'header = "Authorization: X-Dovecot-API %s"\n' "$(printf '%s' "$DOVEADM_KEY" | base64 -w 0)" \
        | curl -q --silent --noproxy '*' --max-time 5 --output /dev/null --write-out '%{http_code}' --config - \
            "http://127.0.0.1:$DOVEADM_PORT/doveadm/v1")" || return 1
    [[ "$code" == 200 ]]
}

dovecot_is_ready() { dovecot_answers && was_reloaded dovecot; }

# ---------------------------------------------------------------------------------------------------
# rspamd

step_rspamd() {
    local content mode=0644 owner=root:root
    if has_map_to_copy; then
        # As _rspamd, because the directory belongs to it. Never half a file.
        # shellcheck disable=SC2016 # the variables of the inner shell
        run "Copying the DKIM selectors to $OUR_MAP" as_user _rspamd bash -c '
            set -euo pipefail
            rm -f -- "$2.new"
            cp -T -- "$1" "$2.new"
            chmod 0644 -- "$2.new"
            sync -- "$2.new"
            mv -T -- "$2.new" "$2"
        ' - "$GUIDE_MAP" "$OUR_MAP"
    fi
    # What the preflight found out. It has stopped if rspamd uses any other map than the guide's, ours or none.
    if [[ "$MAP_IN_USE" == "$OUR_MAP" ]]; then return 0; fi
    if [[ -e "$DKIM_CONF" ]]; then
        mode="$(stat -c %a "$DKIM_CONF")"
        owner="$(stat -c %u:%g "$DKIM_CONF")"
    fi
    # The x keeps empty lines at the end.
    content="$(edited_dkim_conf && echo x)" || die "$DKIM_CONF could not be read."
    replace_live "$DKIM_CONF" "$mode" "$owner" rspamd check_rspamd rspamd_is_ready < <(printf '%s' "${content%x}")
}

# names_our_map [OPTION...]: rspamd's configuration, read with these options of configdump, has our map and no
# other.
names_our_map() {
    local dump
    dump="$(limited rspamadm "$@" dkim_signing 2> /dev/null)" || return 1
    [[ "$(grep -E '^[[:space:]]*selector_map[^A-Za-z0-9_]' <<< "$dump")" == "selector_map = \"$OUR_MAP\";" ]]
}

milter_answers() { (exec 3<> /dev/tcp/127.0.0.1/11332) 2> /dev/null; }

# check_rspamd NEW: rspamadm reads a copy of /etc/rspamd with the new file in it.
check_rspamd() {
    local copy="$WORK_DIR/rspamd" target out options
    target="$copy/${DKIM_CONF#/etc/rspamd/}"
    if [[ "$MAP_IN_USE" == "$GUIDE_MAP" && -e "$GUIDE_MAP" ]] && ! limited cmp -s "$GUIDE_MAP" "$OUR_MAP"; then
        echo "$OUR_MAP is not the same as $GUIDE_MAP, so mail could be signed with a wrong key. Compare them with diff."
        return 1
    fi
    # What cannot be seen now would not prove anything later.
    if ! milter_answers; then
        echo 'rspamd does not answer on 127.0.0.1, port 11332, where Postfix of the ISPmail guide expects it.'
        return 1
    fi
    if ! { copy_config /etc/rspamd "$copy" local.d && rm -f "$target" && cp "$1" "$target"; } 2>> "$LOG_FILE"; then
        echo "rspamd's configuration could not be copied for a check. See the end of $LOG_FILE."
        return 1
    fi
    options=(--var=CONFDIR="$copy" --var=LOCAL_CONFDIR="$copy")
    if ! out="$(limited rspamadm "${options[@]}" configtest -c "$copy/rspamd.conf" 2>&1)"; then
        printf 'rspamd would not accept it:\n%s\n' "$(excerpt "${out//"$copy"//etc/rspamd}")"
        return 1
    fi
    if ! names_our_map "${options[@]}" configdump -c "$copy/rspamd.conf"; then
        echo "rspamd would not read $OUR_MAP then, because something else sets selector_map as well. Look for it in /etc/rspamd/override.d/dkim_signing.conf."
        return 1
    fi
}

rspamd_is_ready() { milter_answers && names_our_map configdump && was_reloaded rspamd; }
