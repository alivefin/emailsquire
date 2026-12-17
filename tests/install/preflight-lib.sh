#!/usr/bin/env bash
# shellcheck disable=SC2034 # the scenarios use the variables
# What preflight.sh and preflight-refusals.sh share. Source it after lib.sh, inside the container.
#
# A full snapshot takes seconds, and these scenarios start emailsquire-setup many times. So `unchanged`
# checks quickly for each run that nothing was written to the places in changed_files and temporary_files,
# and that MariaDB got no writing statement. `group` takes a snapshot before and after several runs, which
# also shows units and grants. Neither looks anywhere else. So a run that has to leave the server unchanged
# belongs in a group, and a new place that setup writes to belongs in changed_files.

MAIN=/etc/apache2/sites-available/000-default-le-ssl.conf
DKIM_CONF=/etc/rspamd/local.d/dkim_signing.conf
ENV_FILE=/etc/emailsquire/.env
STATE_FILE=/var/lib/emailsquire/state
# With a space, a quote, a hash and a backslash: it must reach MariaDB unchanged.
DB_PASSWORD="pa ss#'w\"1\\x"
# Most files of the release are in vendor/. It lies here, outside what a snapshot hashes.
VENDOR=$TEST_DIR/vendor
MARKER=$STATE_DIR/marker

# Extracts the release and sets RELEASE_DIR.
prepare_release() {
    RELEASE_DIR="$(extract_release)"
    mv "$RELEASE_DIR/vendor" "$VENDOR"
    ln -s "$VENDOR" "$RELEASE_DIR/vendor"
}

# raw_setup [ARG...]: emailsquire-setup with only these arguments. Sets OUT and RC, as setup does.
raw_setup() {
    RC=0
    OUT="$("$RELEASE_DIR/scripts/emailsquire-setup" "$@" < /dev/null 2>&1)" || RC=$?
    printf 'emailsquire-setup %s: exit code %s\n' "$*" "$RC"
    indent <<< "$OUT"
}

# What a run left in the directories for temporary files. systemd gives some services a directory there
# with a new name at every start.
temporary_files() {
    find /tmp /var/tmp /root -mindepth 1 -maxdepth 1 ! -name 'systemd-private-*' -printf 'temporary %p\n' | sort
    # The lock stays: removed, a run that has just opened it would hold a lock that nobody else sees.
    find /run -maxdepth 1 -name 'emailsquire*' ! -name emailsquire-setup.lock -printf 'temporary %p\n'
}
# How many statements that change something MariaDB has received since it started.
database_writes() {
    mariadb -NBe "SHOW GLOBAL STATUS WHERE Variable_name REGEXP '^Com_(alter|create|drop|rename|grant|revoke|insert|update|delete|replace|truncate|load|call)' AND Value > 0" 2> /dev/null || echo 'MariaDB is not running'
}
# Files and directories in these places with a change (of content, owner, mode or name) since MARKER was
# written.
changed_files() {
    local roots=() path
    for path in /etc /usr/local /opt/emailsquire /var/lib/emailsquire /var/lib/rspamd/dkim /var/backups "$VENDOR"; do
        if [[ -e "$path" ]]; then roots+=("$path"); fi
    done
    find "${roots[@]}" '(' -path /etc/hosts -o -path /etc/hostname -o -path /etc/resolv.conf ')' -prune -o -cnewer "$MARKER" -printf 'changed %p\n'
    # Only these themselves: programs that run keep writing inside them.
    find /var/log/emailsquire-setup.log /var/spool/postfix /var/vmail -maxdepth 0 -cnewer "$MARKER" -printf 'changed %p\n' 2> /dev/null || true
}

# ends_with CODE COMMAND...
ends_with() {
    local code="$1"
    shift
    "$@"
    assert_eq "$code" "$RC"
}

# unchanged CODE COMMAND...: the same, and the run wrote nothing.
unchanged() {
    local before
    before="$(temporary_files; database_writes)"
    touch "$MARKER"
    # File times advance in steps of a few milliseconds; a change in the same step would not be newer.
    sleep 0.02
    ends_with "$@"
    assert_same_snapshot "$before"$'\n' "$(temporary_files; database_writes; changed_files)"$'\n'
}

# group FUNCTION...: the functions clean up after themselves, so the server is as before each of them.
group() {
    local name before
    before="$(snapshot)"
    for name in "$@"; do
        printf -- '--- %s\n' "$name"
        "$name"
    done
    wait_for_services
    assert_same_snapshot "$before" "$(snapshot)"
}

# `unchanged` itself must notice a file, a deleted file and a statement.
notices_changes() {
    local change
    echo x > /etc/install-test
    for change in 'echo y > /etc/install-test' 'rm /etc/install-test' 'mkdir /var/spool/postfix/new' 'touch /tmp/new' \
        'touch /var/lib/rspamd/dkim/new' 'mariadb mailserver -e "UPDATE virtual_users SET quota = quota"'; do
        # The failure is expected, so it must not be recorded.
        # shellcheck disable=SC2329 # fail calls it
        if (STATE_DIR=/nowhere; RC=0; report_failure() { :; }; unchanged 0 eval "$change") &> /dev/null; then
            fail "not noticed: $change"
        fi
    done
    rmdir /var/spool/postfix/new
    rm /tmp/new /var/lib/rspamd/dkim/new
}

# says TEXT...: each text is in the output.
says() {
    local text
    for text in "$@"; do assert_contains "$OUT" "$text"; done
}

# write_env [LINE...]: a hand-made .env; LINEs come last and win.
write_env() {
    local quoted="${DB_PASSWORD//\\/\\\\}"
    install -d -m 0750 /etc/emailsquire
    {
        printf 'APP_ENV=production\nAPP_URL=https://%s\nDB_CONNECTION=mysql\nDB_SOCKET=/run/mysqld/mysqld.sock\nDB_DATABASE=emailsquire\nDB_USERNAME=emailsquire_app\n' "$ADMIN_HOST"
        printf 'DB_PASSWORD="%s"\n' "${quoted//\"/\\\"}"
        printf 'EMAILSQUIRE_MAIL_HOST=imap.example.test\nDOVEADM_URL=http://127.0.0.1:8082/doveadm/v1\n'
        printf '%s\n' "$@"
    } > "$ENV_FILE"
}
