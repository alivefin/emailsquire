#!/usr/bin/env bash
# What emailsquire-setup does before it changes anything: its options and questions, the plan and
# --dry-run. Only the last function confirms runs, which end at the packages. preflight-refusals.sh has
# the checks of the server.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/preflight-lib.sh
. "$(dirname "$0")/../preflight-lib.sh"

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

wrong_usage() {
    local host
    for host in Admin_x 'a.b;c' -a.example.org localhost 192.0.2.1 ''; do
        unchanged 2 setup --admin-host="$host"
        says 'host name'
    done
    unchanged 2 setup --admin-email=nobody
    says 'nobody' 'email address'
    unchanged 2 setup --webmail-url=http://x
    says 'http://x' 'https://'
    unchanged 2 setup --doveadm-port=80x
    unchanged 2 setup --cert=/no/such.crt
    says '/no/such.crt'
    unchanged 2 setup --no-such-option
    says '--no-such-option' '--help'
    # Control characters of an argument do not reach the terminal.
    unchanged 2 setup --admin-host=$'x\e[31m.example.org'
    assert_not_contains "$OUT" $'\e'

    unchanged 2 raw_setup --yes --admin-host="$ADMIN_HOST" --mail-host="$MAIL_HOST" \
        --admin-email="$ADMIN_EMAIL" --cert="$CERT_DIR/$ADMIN_HOST.crt"
    says '--key'
    unchanged 2 raw_setup --yes --mail-host="$MAIL_HOST"
    says '--admin-host=' '--admin-email='
    assert_not_contains "$OUT" '--mail-host='
    # Nobody can answer or confirm.
    unchanged 2 raw_setup
    says '--yes'

    unchanged 0 raw_setup --help
    says '--dry-run' '--doveadm-port='
    unchanged 3 raw_setup --upgrade
    says 'run emailsquire-setup without --upgrade'
    unchanged 3 other_user
    says 'root'
}
other_user() {
    RC=0
    OUT="$(runuser -u nobody -- "$RELEASE_DIR/scripts/emailsquire-setup" --dry-run < /dev/null 2>&1)" || RC=$?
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

    # The owner's own last line is not part of the difference, also if it does not end.
    cp -p "$DKIM_CONF" "$STATE_DIR/dkim.conf"
    printf '# hush' >> "$DKIM_CONF"
    unchanged 0 setup --dry-run
    says '+selector_map = "/etc/rspamd/emailsquire/dkim_selectors.map";'
    assert_not_contains "$OUT" hush
    cp -p "$STATE_DIR/dkim.conf" "$DKIM_CONF"

    # A package that is on hold is installed as well.
    apt-mark hold apache2 > /dev/null
    unchanged 0 setup --dry-run
    assert_not_contains "$(grep '^Install these packages' <<< "$OUT")" apache2
    apt-mark unhold apache2 > /dev/null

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

# Whether a new installation leaves the timer off that deletes old archives for good.
# shellcheck disable=SC2016 # the inner shell expands it
old_trash() {
    local trash=/var/vmail/.emailsquire-trash drop_in=/etc/systemd/system/emailsquire-maildir-purge.service.d/owner.conf
    # looks EXPECTED [COMMANDS]: EXPECTED is whether something is there, where, and after how many days it is deleted.
    looks() {
        assert_eq "$1" "$("${as_root[@]}" bash -c "set -Eeuo pipefail; RELEASE_DIR=$RELEASE_DIR
            for part in lib preflight steps serve; do . $RELEASE_DIR/scripts/setup/\$part.sh; done
            ${2:-}"'
            detect_install; echo "$OLD_TRASH ${PURGE_TRASHES[*]} $PURGE_DAYS"' 2>&1)"
    }
    purge_with() { printf '[Service]\nExecStart=\nExecStart=/usr/bin/php /opt/emailsquire/current/helpers/maildir.php purge %s\n' "$1" > "$drop_in"; }
    local as_root=(env)
    looks "no $trash 30"
    install -d -o vmail -g vmail -m 0700 "$trash"
    looks "no $trash 30"
    looks "yes $trash 30" 'limited() { return 1; }; as_user() { return 1; }'
    touch "$trash/.anything"
    looks "yes $trash 30"
    unchanged 0 setup --dry-run
    says "$trash was not empty when this installation began" 'systemctl enable --now emailsquire-maildir-purge.timer'

    # The helper deletes where its unit says.
    install -d "${drop_in%/*}" /srv/trash /srv/mail/.emailsquire-trash
    purge_with '--trash-dir=/srv/trash --retention-days=7'
    looks 'no /srv/trash 7'
    touch /srv/trash/.anything
    looks 'yes /srv/trash 7'
    purge_with '--mail-root=/srv/mail'
    looks 'no /srv/mail/.emailsquire-trash 30'
    # systemd runs every command, until an empty one takes them back.
    printf 'ExecStart=/usr/bin/php /opt/emailsquire/current/helpers/maildir.php purge --trash-dir=/srv/empty --retention-days=9\n' >> "$drop_in"
    looks 'no /srv/mail/.emailsquire-trash /srv/empty '
    touch /srv/mail/.emailsquire-trash/.anything
    looks 'yes /srv/mail/.emailsquire-trash /srv/empty '
    printf 'ExecStart=\nExecStart=/usr/bin/php /opt/emailsquire/current/helpers/maildir.php purge --trash-dir=/srv/empty\n' >> "$drop_in"
    looks 'no /srv/empty 30'
    printf 'ExecStartPre=/usr/local/bin/purge\n' >> "$drop_in"
    looks 'yes  '
    # Where that is cannot be told.
    purge_with '"--trash-dir=/srv/my trash"'
    looks 'yes  '
    purge_with '$TRASH_OPTION'
    looks 'yes  '
    purge_with '--trash-dir=/srv/empty ; /usr/local/bin/purge'
    looks 'yes  '
    purge_with '--trash-dir=/srv/../srv/empty'
    looks 'yes  '
    purge_with '--trash-dir=%h/trash'
    looks 'yes  '
    unchanged 0 setup --dry-run
    says 'setup cannot tell in which directory emailsquire-maildir-purge.service deletes'
    printf '[Service]\nExecStart=\nExecStart=/usr/local/bin/purge\n' > "$drop_in"
    looks 'yes  '
    rm -r /srv/trash /srv/mail /etc/systemd/system/emailsquire-maildir-purge.service.d /var/vmail/.emailsquire-trash
    touch "$trash"
    looks "yes $trash 30"
    rm "$trash"

    # On a network file system root may see less than vmail. "Not there" counts only if somebody can see that.
    local mode owner
    mode="$(stat -c %a /var/vmail)" owner="$(stat -c %U:%G /var/vmail)"
    as_root=(setpriv --inh-caps=-all '--bounding-set=-dac_override,-dac_read_search')
    chmod 0700 /var/vmail
    if "${as_root[@]}" ls /var/vmail &> /dev/null; then fail 'root can see everything'; fi
    looks "no $trash 30"
    install -d -o vmail -g vmail -m 0700 "$trash"
    looks "no $trash 30"
    touch "$trash/.anything"
    looks "yes $trash 30"
    rm -r "$trash"
    chown _rspamd /var/vmail
    looks "yes $trash 30"
    chown "$owner" /var/vmail
    chmod "$mode" /var/vmail
}

# apt_answers LINE: from here on apt-get installs nothing. It says LINE when it has to simulate.
apt_answers() {
    stub /usr/bin/apt-get "echo \"\$*\" >> $STATE_DIR/apt-calls" "[[ \"\$*\" != *--simulate* ]] || echo '$1'"
}

confirmed() {
    # The first step fails, so nothing but the state, the answers and the log is written.
    stub /usr/bin/apt-get 'echo "E: no network"' 'exit 100'
    # shellcheck disable=SC2119 # no more options than its own
    setup
    unstub
    assert_eq 1 "$RC"
    says 'E: no network' 'run setup again'
    assert_eq $'takes_over=no\nold_trash=no\nstate=setup-started' "$(< "$STATE_FILE")"
    # Other packages of a mail server are neither removed nor upgraded.
    local line
    for line in 'Remv postfix [3.10.5-1]' 'Inst postfix [3.10.5-1] (3.10.6-1 Debian:13/stable [arm64])'; do
        apt_answers "$line"
        # shellcheck disable=SC2119
        setup
        unstub
        assert_eq 1 "$RC"
        says postfix
    done
    assert_not_contains "$(grep -v -e --simulate "$STATE_DIR/apt-calls")" ' install '
    if getent passwd emailsquire; then fail 'setup went on without its packages'; fi

    assert_eq 'root:root 600' "$(stat -c '%U:%G %a' /etc/emailsquire/setup.conf)"
    assert_eq 'root:root 600' "$(stat -c '%U:%G %a' /var/log/emailsquire-setup.log)"
    assert_contains "$(< /var/log/emailsquire-setup.log)" "$DKIM_CONF"
    # The answers are kept, and an option wins over them.
    unchanged 0 raw_setup --dry-run
    says "https://$ADMIN_HOST" "$ADMIN_EMAIL"
    unchanged 0 raw_setup --dry-run --admin-host=other.example.test --cert= --key=
    says https://other.example.test
}

checks() {
    prepare_release
    delete_john
    group notices_changes wrong_usage dry_run old_trash states library
    confirmed
}
run_parts checks
