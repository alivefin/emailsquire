#!/usr/bin/env bash
# What emailsquire-setup does before it changes anything: its options and questions, the checks, the plan
# and --dry-run. Every run here except the last part's leaves the server exactly as it was.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

MAIN=/etc/apache2/sites-available/000-default-le-ssl.conf
DKIM_CONF=/etc/rspamd/local.d/dkim_signing.conf
ENV_FILE=/etc/emailsquire/.env
STATE_FILE=/var/lib/emailsquire/state
# With a space, a quote, a hash and a backslash: it must reach MariaDB unchanged.
DB_PASSWORD="pa ss#'w\"1\\x"

# A snapshot hashes every file of the release, and this scenario takes a lot of them. So vendor/, which
# has most of the files, lies elsewhere, and the times of its files show whether anything changed there.
VENDOR=$TEST_DIR/vendor

# Also what snapshot does not look at: a check must not leave temporary files behind either.
everything() {
    snapshot
    find "$VENDOR" -printf '%p %C@\n' | sort | sha256sum
    # systemd gives some services a directory there with a new name at every start.
    find /tmp /var/tmp /root -mindepth 1 -maxdepth 1 ! -name 'systemd-private-*' -printf '%p\n' | sort
}

# raw_setup [ARG...]: emailsquire-setup with only these arguments. Sets OUT and RC, as setup does.
raw_setup() {
    RC=0
    OUT="$("$RELEASE_DIR/scripts/emailsquire-setup" "$@" < /dev/null 2>&1)" || RC=$?
    printf 'emailsquire-setup %s: exit code %s\n' "$*" "$RC"
    indent <<< "$OUT"
}

# typed ANSWERS [ARG...]: the same in a terminal, where ANSWERS are typed.
typed() {
    local answers="$1" command
    shift
    printf -v command '%q ' "$RELEASE_DIR/scripts/emailsquire-setup" "$@"
    RC=0
    OUT="$(printf '%b' "$answers" | timeout 120 script -qec "$command" /dev/null 2>&1)" || RC=$?
    OUT="${OUT//$'\r'/}"
    printf 'in a terminal, emailsquire-setup %s: exit code %s\n' "$*" "$RC"
    indent <<< "$OUT"
}

# ends_with CODE COMMAND...
ends_with() {
    local code="$1"
    shift
    "$@"
    assert_eq "$code" "$RC"
}

# unchanged CODE COMMAND...: the same, and the server is as before.
unchanged() {
    local before
    before="$(everything)"
    ends_with "$@"
    assert_same_snapshot "$before" "$(everything)"
}

# says TEXT...: each text is in the output.
says() {
    local text
    for text in "$@"; do assert_contains "$OUT" "$text"; done
}

wrong_usage() {
    local host before
    before="$(everything)"
    for host in Admin_x 'a.b;c' -a.example.org localhost 192.0.2.1 ''; do
        ends_with 2 setup --admin-host="$host"
        says 'host name'
    done
    ends_with 2 setup --admin-email=nobody
    says 'nobody' 'email address'
    ends_with 2 setup --webmail-url=http://x
    says 'http://x' 'https://'
    ends_with 2 setup --doveadm-port=80x
    ends_with 2 setup --cert=/no/such.crt
    says '/no/such.crt'
    ends_with 2 setup --no-such-option
    says '--no-such-option' '--help'
    # Control characters of an argument do not reach the terminal.
    ends_with 2 setup --admin-host=$'x\e[31m.example.org'
    assert_not_contains "$OUT" $'\e'

    ends_with 2 raw_setup --yes --admin-host="$ADMIN_HOST" --mail-host="$MAIL_HOST" \
        --admin-email="$ADMIN_EMAIL" --cert="$CERT_DIR/$ADMIN_HOST.crt"
    says '--key'
    ends_with 2 raw_setup --yes --mail-host="$MAIL_HOST"
    says '--admin-host=' '--admin-email='
    assert_not_contains "$OUT" '--mail-host='
    # Nobody can answer or confirm.
    ends_with 2 raw_setup
    says '--yes'

    ends_with 0 raw_setup --help
    says '--dry-run' '--doveadm-port='
    ends_with 1 raw_setup --upgrade
    says 'not available yet'
    ends_with 3 other_user
    says 'root'
    assert_same_snapshot "$before" "$(everything)"
}
other_user() {
    RC=0
    OUT="$(runuser -u nobody -- "$RELEASE_DIR/scripts/emailsquire-setup" --dry-run < /dev/null 2>&1)" || RC=$?
}

refusals() {
    unchanged 3 setup
    says 'john@example.org' 'published password'

    # From here on that is not a problem, except where a case puts john back.
    mariadb-dump mailserver > "$STATE_DIR/with-john.sql"
    delete_john

    unchanged 3 setup --admin-host="$MAIL_HOST"
    says "$MAIL_HOST is already used by" 000-default-le-ssl.conf

    # Apache does not list an alias by itself when only one site has the port.
    sed -i "/ServerName/a ServerAlias $ADMIN_HOST" "$MAIN"
    unchanged 3 setup
    says "$ADMIN_HOST is already used by" 000-default-le-ssl.conf
    sed -i '/ServerAlias/d' "$MAIN"

    # Apache gives a name to the first site that matches, so a wildcard in an earlier file would win.
    sed -i '/ServerName/a ServerAlias *.example.test' "$MAIN"
    unchanged 3 setup
    says 'already used by' 000-default-le-ssl.conf '*.example.test'
    sed -i '/ServerAlias/d' "$MAIN"

    python3 -m http.server --bind 127.0.0.1 8080 --directory /var/empty &> /dev/null &
    local listener=$!
    until port_answers 8080; do sleep 0.1; done
    unchanged 3 setup
    says 'port 8080' python3
    unchanged 0 setup --dry-run --doveadm-port=8081
    says 'port 8081'
    kill "$listener"
    wait "$listener" || true

    echo 'doveadm_api_key = not-ours-secret' > /etc/dovecot/conf.d/10-local.conf
    unchanged 3 setup
    says 10-local.conf
    assert_not_contains "$OUT" not-ours-secret
    rm /etc/dovecot/conf.d/10-local.conf

    mariadb -e "CREATE USER 'emailsquire_app'@'localhost' IDENTIFIED BY 'x'"
    unchanged 3 setup
    says "'emailsquire_app'@'localhost'"
    mariadb -e "DROP USER 'emailsquire_app'@'localhost'"

    mariadb -e 'CREATE DATABASE emailsquire; CREATE TABLE emailsquire.users (id INT)'
    unchanged 3 setup
    says APP_KEY
    install -D -m 0600 /dev/null /var/backups/emailsquire/old/.env
    install -D -m 0600 /dev/null /var/backups/emailsquire/new/.env
    touch -d '2 days ago' /var/backups/emailsquire/old/.env
    unchanged 3 setup
    says /var/backups/emailsquire/new/.env
    rm -r /var/backups/emailsquire
    mariadb -e 'DROP DATABASE emailsquire'

    mariadb mailserver < "$STATE_DIR/with-john.sql"
    systemctl stop rspamd
    unchanged 3 setup
    says 'rspamd is not running' 'published password'
    systemctl start rspamd
    # "Dovecot cannot be asked" is not "the password was changed".
    systemctl stop dovecot
    unchanged 3 setup
    says 'Dovecot is not running' 'could not be checked'
    systemctl start dovecot
    wait_for_services
    delete_john

    # Broken configuration, and a control character in a name that is printed.
    echo $'\x1b]0;evil\x07' > /etc/apache2/conf-enabled/broken.conf
    echo 'nonsense {' > /etc/dovecot/conf.d/10-broken.conf
    cp -p "$DKIM_CONF" "$STATE_DIR/dkim_signing.conf"
    echo 'x = {' >> "$DKIM_CONF"
    unchanged 3 setup
    says broken.conf 10-broken.conf 'dkim_signing.conf:'
    assert_not_contains "$OUT" $'\e'
    rm /etc/apache2/conf-enabled/broken.conf /etc/dovecot/conf.d/10-broken.conf

    # Another selector map, and two maps that differ. The second is a reason to stop only while rspamd
    # reads the guide's.
    sed 's|/etc/rspamd/dkim_selectors.map|/etc/rspamd/elsewhere.map|' "$STATE_DIR/dkim_signing.conf" > "$DKIM_CONF"
    unchanged 3 setup
    says /etc/rspamd/elsewhere.map
    cp -p "$STATE_DIR/dkim_signing.conf" "$DKIM_CONF"
    install -d -o root -g _rspamd -m 0770 /etc/rspamd/emailsquire
    echo 'example.org other' > /etc/rspamd/emailsquire/dkim_selectors.map
    unchanged 3 setup
    says /etc/rspamd/dkim_selectors.map /etc/rspamd/emailsquire/dkim_selectors.map 'differ'
    sed -i 's|/etc/rspamd/dkim_selectors.map|/etc/rspamd/emailsquire/dkim_selectors.map|' "$DKIM_CONF"
    unchanged 0 setup --dry-run
    cp -p "$STATE_DIR/dkim_signing.conf" "$DKIM_CONF"
    rm -r /etc/rspamd/emailsquire

    chown root /var/vmail
    mariadb -e 'RENAME TABLE mailserver.virtual_aliases TO mailserver.renamed'
    unchanged 3 setup
    says /var/vmail virtual_aliases
    mariadb -e 'RENAME TABLE mailserver.renamed TO mailserver.virtual_aliases'
    chown vmail /var/vmail

    cp -a "$RELEASE_DIR" /root/x
    RELEASE_DIR=/root/x unchanged 3 setup
    says /opt/emailsquire/releases/
    rm -r /root/x

    # Two runs at once.
    exec 8>> /run/lock/emailsquire-setup.lock
    flock 8
    unchanged 3 setup --dry-run
    says 'already running'
    exec 8>&-
}

dry_run() {
    unchanged 0 setup --dry-run --admin-host=Admin.Example.Test.
    says "https://$ADMIN_HOST" php8.4-fpm php8.4-curl fail2ban 'nothing was changed'
    local file
    for file in /etc/emailsquire/{.env,setup.conf,php.ini,php-fpm.conf} /etc/dovecot/conf.d/99-emailsquire.conf \
        /etc/rspamd/emailsquire/dkim_selectors.map /etc/apache2/sites-available/emailsquire.conf \
        /etc/fail2ban/{filter,jail}.d/emailsquire.conf /opt/emailsquire/current /var/log/emailsquire-setup.log \
        "$RELEASE_DIR"/deploy/systemd/*; do
        file="${file/#"$RELEASE_DIR"\/deploy\/systemd//etc/systemd/system}"
        says "$file"
    done
    says "--- $DKIM_CONF" '-selector_map = "/etc/rspamd/dkim_selectors.map";' \
        '+selector_map = "/etc/rspamd/emailsquire/dkim_selectors.map";'
    local service
    for service in dovecot rspamd apache2 fail2ban; do
        grep -q "Reload.*$service" <<< "$OUT" || fail "the plan does not say that $service is reloaded"
    done

    # Through the link that points to the release. There is no guide map on a fresh server.
    ln -s "$RELEASE_DIR" /opt/emailsquire/current
    mv /etc/rspamd/dkim_selectors.map "$STATE_DIR/"
    RELEASE_DIR=/opt/emailsquire/current unchanged 0 setup --dry-run
    mv "$STATE_DIR/dkim_selectors.map" /etc/rspamd/
    rm /opt/emailsquire/current

    # Where the console's name leads. /etc/hosts is not part of a snapshot.
    local own
    own="$(hostname -I | awk '{ print $1 }')"
    cp /etc/hosts "$STATE_DIR/hosts"
    echo "$own $ADMIN_HOST" >> /etc/hosts
    unchanged 0 setup --dry-run
    assert_not_contains "$OUT" 'does not lead to this server'
    cp "$STATE_DIR/hosts" /etc/hosts
    echo "203.0.113.9 $ADMIN_HOST" >> /etc/hosts
    unchanged 0 setup --dry-run
    says 203.0.113.9 'does not lead to this server'

    # In a terminal. Each question is asked again after an invalid answer; Enter takes the suggestion.
    # The name that leads elsewhere needs a "yes" of its own before the plan is confirmed.
    unchanged 3 typed "localhost\n$ADMIN_HOST\n\nnobody\n$ADMIN_EMAIL\nhttp://x\n\ny\nn\n"
    says 'host name' "[$MAIL_HOST]" "'nobody'" "'http://x'" 'Continue anyway?' 'Apply this plan?' 'Nothing was changed'
    unchanged 3 typed 'n\n' --admin-host="$ADMIN_HOST" --mail-host="$MAIL_HOST" --admin-email="$ADMIN_EMAIL" --webmail-url=
    says 'Continue anyway?'
    assert_not_contains "$OUT" 'Apply this plan?'
    cp "$STATE_DIR/hosts" /etc/hosts
}

states() {
    local state
    install -d /var/lib/emailsquire
    for state in upgrading removed package adopting nonsense; do
        echo "state=$state" > "$STATE_FILE"
        unchanged 3 setup
        says "$STATE_FILE"
    done
    echo 'state=upgrading' > "$STATE_FILE"
    unchanged 3 setup --dry-run
    says '--upgrade'

    # An interrupted setup: our own accounts may be there, but not with more than our privileges.
    echo 'state=setup-started' > "$STATE_FILE"
    mariadb -e "CREATE USER 'vmail'@'localhost' IDENTIFIED VIA unix_socket"
    unchanged 0 setup --dry-run
    mariadb -e "CREATE ROLE extra; GRANT extra TO 'vmail'@'localhost'"
    unchanged 3 setup --dry-run
    says vmail extra
    mariadb -e "DROP ROLE extra; DROP USER 'vmail'@'localhost'"

    # Its tables may be there as well, as long as nobody has an account in them.
    echo 'schema_created=1' >> "$STATE_FILE"
    mariadb -e 'CREATE DATABASE emailsquire; CREATE TABLE emailsquire.users (id INT)'
    unchanged 0 setup --dry-run
    mariadb -e 'INSERT INTO emailsquire.users VALUES (1)'
    unchanged 3 setup --dry-run
    says APP_KEY
    mariadb -e 'DROP DATABASE emailsquire'
    rm -r /var/lib/emailsquire
}

# write_env [LINE...]: a hand-made .env; LINEs come last and win.
write_env() {
    local quoted="${DB_PASSWORD//\\/\\\\}"
    install -d -m 0750 /etc/emailsquire
    {
        printf 'APP_ENV=production\nAPP_URL=https://%s\nDB_DATABASE=emailsquire\nDB_USERNAME=emailsquire_app\n' "$ADMIN_HOST"
        printf 'DB_PASSWORD="%s"\n' "${quoted//\"/\\\"}"
        printf 'EMAILSQUIRE_MAIL_HOST=imap.example.test\nDOVEADM_URL=http://127.0.0.1:8082/doveadm/v1\n'
        printf '%s\n' "$@"
    } > "$ENV_FILE"
}

existing_install() {
    mariadb <<SQL
CREATE DATABASE emailsquire;
CREATE TABLE emailsquire.helper_tasks (id INT, status INT);
CREATE USER 'emailsquire_app'@'localhost' IDENTIFIED BY 'pa ss#\'w"1\\\\x';
CREATE USER 'vmail'@'localhost' IDENTIFIED VIA unix_socket;
CREATE USER '_rspamd'@'localhost' IDENTIFIED VIA unix_socket;
GRANT SELECT, INSERT ON mailserver.virtual_users TO 'emailsquire_app'@'localhost';
GRANT SELECT, UPDATE (status) ON emailsquire.helper_tasks TO '_rspamd'@'localhost';
GRANT SELECT, UPDATE ON emailsquire.helper_tasks TO 'vmail'@'localhost';
SQL
    # Nothing has to be asked, and the values in .env win.
    write_env ''
    unchanged 0 raw_setup --dry-run --mail-host="$MAIL_HOST"
    says "https://$ADMIN_HOST" 'imap.example.test' 'port 8082' "REVOKE UPDATE ON emailsquire.helper_tasks FROM 'vmail'@'localhost'"
    assert_not_contains "$OUT" "FROM '_rspamd'@'localhost'"
    assert_not_contains "$OUT" 'pa ss'

    # Our own file may have the API key, and Dovecot may listen on the port already.
    printf '%s\n' 'doveadm_api_key = ours' 'service doveadm {' '  inet_listener http {' '    listen = 127.0.0.1' \
        '    port = 8082' '  }' '}' > /etc/dovecot/conf.d/99-emailsquire.conf
    systemctl restart dovecot
    until port_answers 8082; do sleep 0.1; done
    unchanged 0 raw_setup --dry-run
    rm /etc/dovecot/conf.d/99-emailsquire.conf
    unchanged 3 raw_setup --dry-run
    says 'port 8082' DOVEADM_URL
    systemctl restart dovecot

    unchanged 3 setup --admin-host=other.example.test
    says APP_URL other.example.test

    # All in one run.
    write_env APP_ENV=local DB_DATABASE=mailserver DB_URL=mysql://secret-in-url@x/y DB_MIGRATOR_USERNAME=someone \
        DB_PASSWORD=secret-but-wrong
    mariadb -e "ALTER USER 'vmail'@'localhost' IDENTIFIED BY 'x'; GRANT SELECT ON mailserver.* TO 'emailsquire_app'@'localhost'"
    unchanged 3 raw_setup --dry-run
    says APP_ENV DB_DATABASE DB_URL DB_MIGRATOR_USERNAME DB_PASSWORD "'vmail'@'localhost'" unix_socket 'SELECT on mailserver'
    assert_not_contains "$OUT" secret-

    # A file that cannot be read may hold a secret in the place that the parser names.
    write_env 'DB_PASSWORD=secret unquoted'
    unchanged 3 raw_setup --dry-run
    says "$ENV_FILE"
    assert_not_contains "$OUT" secret

    rm -r /etc/emailsquire
    mariadb -e "DROP DATABASE emailsquire; DROP USER 'emailsquire_app'@'localhost', 'vmail'@'localhost', '_rspamd'@'localhost'"
}

# The functions of scripts/setup/lib.sh that the later steps build on.
# shellcheck disable=SC2016 # in_library expands them
library() {
    in_library() { bash -c 'set -Eeuo pipefail; RELEASE_DIR=$1; . "$1/scripts/setup/lib.sh"; eval "$2"' - "$RELEASE_DIR" "$1" 2>&1; }
    in_library 'state_set state setup-started; state_set version v1; state_set state tarball; state_set schema_created 1'
    assert_eq tarball "$(in_library 'state_get state')"
    assert_eq v1 "$(in_library 'state_get version')"
    assert_eq '' "$(in_library 'state_get migration')"
    assert_eq 'root:root 644' "$(stat -c '%U:%G %a' "$STATE_FILE")"
    assert_eq "$STATE_FILE" "$(find /var/lib/emailsquire -type f)"
    write_env "EMPTY="
    assert_eq "$DB_PASSWORD" "$(in_library 'env_get DB_PASSWORD')"
    assert_eq '0 1' "$(in_library 'a=0; env_get EMPTY || a=$?; b=0; env_get MISSING || b=$?; echo "$a $b"')"

    RC=0
    OUT="$(in_library 'say before; open_log; say after; run "Counting" seq 1 30; echo "not logged"; run "Failing step" bash -c "seq 101 130; exit 7"; echo unreachable')" || RC=$?
    assert_eq 1 "$RC"
    says before after 'Failing step' 111 130
    assert_not_contains "$OUT" 110
    assert_not_contains "$OUT" unreachable
    local log
    log="$(< /var/log/emailsquire-setup.log)"
    for text in before after 30 110 'Failing step'; do assert_contains "$log" "$text"; done
    assert_eq 'root:root 600' "$(stat -c '%U:%G %a' /var/log/emailsquire-setup.log)"

    rm -r /etc/emailsquire /var/lib/emailsquire /var/log/emailsquire-setup.log
}

confirmed() {
    # shellcheck disable=SC2119 # no more options than its own
    setup
    assert_eq 1 "$RC"
    says 'cannot install'
    assert_eq 'root:root 600' "$(stat -c '%U:%G %a' /etc/emailsquire/setup.conf)"
    assert_eq 'root:root 600' "$(stat -c '%U:%G %a' /var/log/emailsquire-setup.log)"
    assert_contains "$(< /var/log/emailsquire-setup.log)" "$DKIM_CONF"
    # The answers are kept, and an option wins over them.
    unchanged 0 raw_setup --dry-run
    says "https://$ADMIN_HOST" "$ADMIN_EMAIL"
    unchanged 0 raw_setup --dry-run --admin-host=other.example.test
    says https://other.example.test
}

checks() {
    RELEASE_DIR="$(extract_release)"
    mv "$RELEASE_DIR/vendor" "$VENDOR"
    ln -s "$VENDOR" "$RELEASE_DIR/vendor"
    local before
    before="$(everything)"
    wrong_usage
    refusals
    dry_run
    states
    existing_install
    library
    # Every case has cleaned up after itself, so each one started from the same server.
    wait_for_services
    mariadb mailserver < "$STATE_DIR/with-john.sql"
    assert_same_snapshot "$before" "$(everything)"
    delete_john
    confirmed
}
run_parts checks
