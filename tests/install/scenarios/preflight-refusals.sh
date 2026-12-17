#!/usr/bin/env bash
# The servers that emailsquire-setup refuses, and what it says about them. Nothing may change on any of them.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/preflight-lib.sh
. "$(dirname "$0")/../preflight-lib.sh"

refusals() {
    prepare_release
    mariadb-dump mailserver > "$STATE_DIR/with-john.sql"
    group demo_mailbox
    # From here on that is not a problem, except where a case puts john back.
    delete_john
    group notices_changes refused_server refused_sites refused_accounts unchecked existing_install
}

# On the server as the guide leaves it.
demo_mailbox() {
    unchanged 3 setup
    says 'john@example.org' 'published password'
}

refused_server() {
    # A check must not repair anything either: `postfix check` would make this directory.
    rmdir /var/spool/postfix/hold
    unchanged 3 setup --admin-host="$MAIL_HOST"
    unchanged 0 setup --dry-run
    [[ ! -e /var/spool/postfix/hold ]] || fail 'a check made a directory'
    install -d -o postfix -g root -m 0700 /var/spool/postfix/hold

    # An installation of packages that somebody else began.
    cp -p /var/lib/dpkg/status "$STATE_DIR/dpkg-status"
    sed -i '/^Package: curl$/,/^$/s/^Status: .*/Status: install ok half-configured/' /var/lib/dpkg/status
    unchanged 3 setup
    says curl 'dpkg --configure -a'
    cp -p "$STATE_DIR/dpkg-status" /var/lib/dpkg/status
    # Some packages of other vendors come without checksums, which dpkg --audit complains about for ever.
    mv /var/lib/dpkg/info/curl.md5sums "$STATE_DIR/"
    unchanged 0 setup --dry-run
    mv "$STATE_DIR/curl.md5sums" /var/lib/dpkg/info/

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

    # Only the journal shows whether Dovecot accepts a change. A file that is not ours is never changed. Whether one
    # of ours is, is tested in live-files.
    local ours=/etc/dovecot/conf.d/99-emailsquire.conf
    echo 'log_path = /var/log/dovecot.log' > /etc/dovecot/conf.d/98-log.conf
    unchanged 3 setup
    says /var/log/dovecot.log 'log_path = syslog' 'systemctl restart dovecot' "$ours" 'useradd --system' DOVEADM_API_KEY
    echo '# by the owner' > "$ours"
    unchanged 0 setup --dry-run
    rm "$ours"
    ln -s /dev/null "$ours"
    unchanged 0 setup --dry-run
    rm "$ours" /etc/dovecot/conf.d/98-log.conf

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
    exec 8>> /run/emailsquire-setup.lock
    flock 8
    unchanged 3 setup --dry-run
    says 'already running'
    exec 8>&-
    # Another account cannot keep setup from running: neither where the lock is nor where it was before.
    runuser -u www-data -- flock -n /run/lock/emailsquire-setup.lock sleep 60 &
    until pgrep -u www-data -x sleep > /dev/null; do sleep 0.1; done
    ! runuser -u www-data -- flock -n /run/emailsquire-setup.lock true 2> /dev/null || fail 'www-data can take the lock'
    unchanged 0 setup --dry-run
    pkill -u www-data -x sleep
    rm -f /run/lock/emailsquire-setup.lock
}

refused_sites() {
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

    # The same for a site that is alone on one address, or on another port. Names with spaces and
    # parentheses are valid for a file.
    local odd='/etc/apache2/sites-enabled/my site(1).conf' where
    for where in 192.0.2.7:443 '[2001:db8::7]:443' '*:8443'; do
        printf '%s\n' "<VirtualHost $where>" 'ServerName other.example' "ServerAlias $ADMIN_HOST" '</VirtualHost>' > "$odd"
        unchanged 3 setup
        says "$ADMIN_HOST is already used by" "$odd"
    done
    printf '%s\n' '<VirtualHost *:443>' "ServerName $ADMIN_HOST" '</VirtualHost>' > "$odd"
    unchanged 3 setup
    says "$ADMIN_HOST is already used by" "$odd"

    # Visitors of an address with a site of its own never get to a site on *:443.
    printf '%s\n' '<VirtualHost 192.0.2.7:443>' 'ServerName other.example' '</VirtualHost>' > "$odd"
    unchanged 3 setup
    says 192.0.2.7:443 "$odd" '*:443'
    # Nor does that matter on another port, or if our own site is on that address too.
    sed -i 's/:443/:8443/' "$odd"
    unchanged 0 setup --dry-run
    sed -i 's/:8443/:443/' "$odd"
    printf '%s\n' '<VirtualHost 192.0.2.7:443>' "ServerName $ADMIN_HOST" '</VirtualHost>' > /etc/apache2/sites-enabled/emailsquire.conf
    unchanged 0 setup --dry-run
    rm /etc/apache2/sites-enabled/emailsquire.conf

    # A site for the server itself, such as a status page, keeps nobody from the console.
    for where in 127.0.0.1:80 127.0.0.1:443 127.0.1.1:443 '[::1]:443' '[::ffff:127.0.0.1]:443' localhost:80 '127.0.0.1:*'; do
        printf '%s\n' "<VirtualHost $where>" 'ServerName status.example' '</VirtualHost>' > "$odd"
        unchanged 0 setup --dry-run
    done
    # With the console's name it would answer for the console on the server itself, wherever its file sorts.
    for where in "ServerName $ADMIN_HOST" "ServerAlias $ADMIN_HOST" 'ServerAlias *.example.test'; do
        printf '%s\n' '<VirtualHost 127.0.0.1:443>' 'ServerName status.example' "$where" '</VirtualHost>' > "$odd"
        unchanged 3 setup
        says "$ADMIN_HOST is already used by" "$odd"
        assert_not_contains "$OUT" '<VirtualHost'
    done
    # With a public address as well, only that address is a problem.
    printf '%s\n' '<VirtualHost 127.0.0.1:443 192.0.2.7:443>' 'ServerName status.example' '</VirtualHost>' > "$odd"
    unchanged 3 setup
    says "192.0.2.7:443 in $odd"
    assert_not_contains "$OUT" 127.0.0.1:443
    rm "$odd"
}

refused_accounts() {
    mariadb -e "CREATE USER 'emailsquire_app'@'localhost' IDENTIFIED BY 'x'"
    unchanged 3 setup
    says "'emailsquire_app'@'localhost'"
    mariadb -e "DROP USER 'emailsquire_app'@'localhost'"
    says 'DROP USER'
    # The host can be any text. Nobody must paste it into a shell.
    mariadb -e "CREATE USER 'vmail'@'\$(touch /tmp/pasted)' IDENTIFIED BY 'x'"
    unchanged 3 setup
    says "'vmail'@"
    assert_not_contains "$OUT" 'DROP USER'
    mariadb -e "DROP USER 'vmail'@'\$(touch /tmp/pasted)'"

    # Every account has what PUBLIC has, the future ones too. The first is not in information_schema.
    local grant
    for grant in '*.*' 'mailserver.*' 'mailserver.virtual_users'; do
        mariadb -e "GRANT SELECT ON $grant TO PUBLIC"
        unchanged 3 setup
        says PUBLIC
        mariadb -e "REVOKE SELECT ON $grant FROM PUBLIC"
    done
}

# A check that gives no answer must not count as passed.
unchecked() {
    local program
    for program in /usr/bin/ss /usr/sbin/apache2ctl /usr/bin/rspamadm /usr/bin/doveconf; do
        cp "$program" "$STATE_DIR/real-${program##*/}"
    done
    local real_apache="exec $STATE_DIR/real-apache2ctl \"\$@\"" real_rspamadm="exec $STATE_DIR/real-rspamadm \"\$@\""

    python3 -m http.server --bind 127.0.0.1 8080 --directory /var/empty &> /dev/null &
    local listener=$!
    until port_answers 8080; do sleep 0.1; done
    # Each of them fails, and then hangs. The real limit is too long to wait for it here.
    cp /usr/bin/timeout "$STATE_DIR/real-timeout"
    local short_limit="shift 2; exec $STATE_DIR/real-timeout --kill-after=1 2 \"\$@\"" how
    for how in 'exit 1' 'exec sleep 1000'; do
        stub /usr/bin/timeout "$short_limit"
        stub /usr/bin/ss "$how"
        stub /usr/sbin/apache2ctl "[[ \"\$*\" != *DUMP_VHOSTS* ]] || $how" "$real_apache"
        stub /usr/bin/rspamadm "[[ \"\$*\" != *configdump* ]] || $how" "$real_rspamadm"
        stub /usr/sbin/dovecot "$how"
        stub /usr/bin/doveconf "[[ \"\$*\" != *doveadm_api_key* ]] || $how" "exec $STATE_DIR/real-doveconf \"\$@\""
        unchanged 3 setup --dry-run
        could_not_check 'port 8080' 'Apache sites' 'DKIM selectors' 'Dovecot version' 'doveadm_api_key'
        unstub
    done

    # Each of them succeeds without an answer.
    stub /usr/bin/ss 'exit 0'
    stub /usr/sbin/apache2ctl '[[ "$*" != *DUMP_VHOSTS* ]] || exit 0' "$real_apache"
    stub /usr/bin/rspamadm '[[ "$*" != *configdump* ]] || exit 0' "$real_rspamadm"
    stub /usr/sbin/dovecot 'echo'
    unchanged 3 setup --dry-run
    could_not_check 'port 8080' 'Apache sites' 'DKIM selectors' 'Dovecot version'
    unstub

    # Something else than a list of listeners, also after the heading of one, and a list without a heading.
    local heading='State Recv-Q Send-Q Local Address:Port Peer Address:Port Process' text
    for text in 'hello world' "$heading"$'\n''hello world' 'LISTEN 0 5 127.0.0.1:9 0.0.0.0:*'; do
        stub /usr/bin/ss "printf '%s\n' '$text'"
        unchanged 3 setup --dry-run
        could_not_check 'port 8080'
        unstub
    done
    # A heading alone is a valid answer: nothing listens, so Apache does not either.
    stub /usr/bin/ss "echo '$heading'"
    unchanged 3 setup --dry-run
    says '2 problems' 'Apache does not listen on port 80,' 'Apache does not listen on port 443,'
    unstub
    local apache='*:* users:(("apache2",pid=1,fd=4))'
    stub /usr/bin/ss "echo '$heading'; echo 'LISTEN 0 511 *:80 $apache'; echo 'LISTEN 0 511 *:443 $apache'"
    unchanged 0 setup --dry-run
    unstub
    kill "$listener"
    wait "$listener" || true

    # Every program hangs, whatever it is asked. A configuration that could not be checked is reported once.
    stub /usr/bin/timeout "$short_limit"
    for program in /usr/bin/ss /usr/sbin/apache2ctl /usr/bin/rspamadm /usr/bin/doveconf /usr/bin/mariadb /usr/sbin/postconf /usr/bin/getent; do
        stub "$program" 'exec sleep 1000'
    done
    # Without `unchanged`, which needs the database itself.
    touch "$MARKER"
    ends_with 3 setup
    could_not_check 'system user vmail' 'port 8080' "Postfix's configuration" \
        "Dovecot's configuration" "rspamd's configuration" "Apache's configuration"
    says MariaDB
    assert_eq '' "$(changed_files)"
    unstub
}
# could_not_check WHAT...: each has a problem of its own that says so.
could_not_check() {
    local what lines
    lines="$(grep -F 'could not be checked' <<< "$OUT" || true)"
    for what in "$@"; do
        [[ "$lines" == *"$what"* ]] || fail "the output does not say that this could not be checked: $what"
    done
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
    # An installation has noted which migrations were made.
    local file
    mariadb -e 'CREATE TABLE emailsquire.migrations (id INT AUTO_INCREMENT PRIMARY KEY, migration VARCHAR(255), batch INT)'
    for file in "$RELEASE_DIR"/database/migrations/*.php; do
        file="${file##*/}"
        mariadb -e "INSERT INTO emailsquire.migrations (migration, batch) VALUES ('${file%.php}', 1)"
    done
    # Nothing has to be asked, and the values in .env win.
    write_env ''
    unchanged 0 raw_setup --dry-run --mail-host="$MAIL_HOST"
    says "https://$ADMIN_HOST" 'imap.example.test' 'port 8082' "REVOKE UPDATE ON emailsquire.helper_tasks FROM 'vmail'@'localhost'"
    assert_not_contains "$OUT" "FROM '_rspamd'@'localhost'"
    assert_not_contains "$OUT" 'pa ss'

    # No program gets the password in its environment, also if the caller exported a variable with a name
    # that setup uses itself.
    cp /usr/bin/mariadb "$STATE_DIR/real-mariadb"
    stub /usr/bin/mariadb "tr '\\0' '\\n' < /proc/\$\$/environ >> $STATE_DIR/environments" "exec $STATE_DIR/real-mariadb \"\$@\""
    password=x value=x answer=x PROXY_OF_CALLER=x raw_setup --dry-run
    unstub
    assert_eq 0 "$RC"
    assert_contains "$(< "$STATE_DIR/environments")" LC_ALL=C
    assert_not_contains "$(< "$STATE_DIR/environments")" 'pa ss'
    assert_not_contains "$(< "$STATE_DIR/environments")" PROXY_OF_CALLER

    # Bash's own variables, exported by the caller: these two, and then all of them. Some lose their meaning
    # when they are unset.
    local names exported
    names="$(env -i /bin/bash -pc 'compgen -v' | grep -vxE '_|PATH|PPID|BASH_VERSINFO|SHELLOPTS|BASHOPTS')"
    names+=' BASH_XTRACEFD BASH_COMPAT BASH_SUBSHELL FUNCNAME FUNCNEST TMOUT GLOBIGNORE POSIXLY_CORRECT '
    for exported in EUID=1 BASH_XTRACEFD=1 "${names//[[:space:]]/=1 }"; do
        RC=0
        # shellcheck disable=SC2086 # several arguments
        OUT="$(env $exported "$RELEASE_DIR/scripts/emailsquire-setup" --dry-run < /dev/null 2>&1)" || RC=$?
        [[ "$RC" == 0 && "$OUT" == *'This was a dry run'* && "$OUT" != *scripts/* ]] \
            || fail "with $exported in the environment (exit code $RC):"$'\n'"$(indent <<< "$OUT")"
    done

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

    # More than our privileges, in the ways that SHOW GRANTS or information_schema do not make obvious.
    mariadb -e "GRANT PROXY ON 'root'@'localhost' TO 'vmail'@'localhost'; GRANT USAGE ON *.* TO '_rspamd'@'localhost' WITH GRANT OPTION;
        CREATE USER 'emailsquire_app'@'%' IDENTIFIED BY 'x'; GRANT ALL ON *.* TO 'emailsquire_app'@'%'; GRANT SELECT ON mailserver.* TO PUBLIC"
    # With this setting, text in double quotes is a name for MariaDB.
    mariadb -e "SET GLOBAL sql_mode = 'ANSI_QUOTES'"
    unchanged 3 raw_setup --dry-run
    says 'PROXY on root@localhost' 'GRANT OPTION on all databases' "'emailsquire_app'@'%'" PUBLIC
    mariadb -e "SET GLOBAL sql_mode = DEFAULT"
    mariadb -e "REVOKE PROXY ON 'root'@'localhost' FROM 'vmail'@'localhost'; REVOKE GRANT OPTION ON *.* FROM '_rspamd'@'localhost';
        DROP USER 'emailsquire_app'@'%'; REVOKE SELECT ON mailserver.* FROM PUBLIC"
    unchanged 0 raw_setup --dry-run

    # A connection to somewhere else, and values that the app replaces by a default.
    write_env DB_CONNECTION=sqlite DB_SOCKET= DB_HOST=db.example.org DB_PORT=3307 DB_USERNAME= DB_PASSWORD= EMAILSQUIRE_GUIDE_SCHEMA=
    unchanged 3 raw_setup --dry-run
    says DB_CONNECTION DB_HOST DB_PORT DB_USERNAME DB_PASSWORD EMAILSQUIRE_GUIDE_SCHEMA
    write_env DB_SOCKET=/run/other.sock DB_PASSWORD=CHANGE-ME
    unchanged 3 raw_setup --dry-run
    says DB_SOCKET /run/other.sock DB_PASSWORD
    # Without a password in .env, an account that needs none would let the app in.
    mariadb -e "ALTER USER 'emailsquire_app'@'localhost' IDENTIFIED BY ''"
    write_env ''
    sed -i '/^DB_PASSWORD=/d; /^DB_USERNAME=/d; /^DB_CONNECTION=/d' "$ENV_FILE"
    unchanged 3 raw_setup --dry-run
    says DB_PASSWORD DB_USERNAME DB_CONNECTION
    mariadb -e "ALTER USER 'emailsquire_app'@'localhost' IDENTIFIED BY 'pa ss#\\'w\"1\\\\x'"
    # Over TCP to this server is fine.
    write_env DB_SOCKET=null DB_HOST=127.0.0.1
    unchanged 0 raw_setup --dry-run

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

run_parts refusals
