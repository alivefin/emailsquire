#!/usr/bin/env bash
# The test server itself: it looks like one that ispmail.sh set up, mail and the webmail stand-in work
# before and after a restart, and snapshot sees what it should.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

# login_works ADDRESS PASSWORD: whether Dovecot accepts the password.
login_works() { doveadm auth test "$1" "$2" &> /dev/null; }

before_restart() {
    for service in mariadb postfix dovecot rspamd apache2; do
        assert_eq active "$(systemctl is-active "$service")"
    done

    # The container shares the kernel with the machine it runs on: see docker/install-host/setup.sh.
    for service in systemd-binfmt systemd-sysctl systemd-modules-load systemd-logind getty@tty1; do
        assert_eq inactive "$(systemctl is-active "$service" || true)"
    done
    assert_eq '' "$(systemctl --failed --plain --no-legend)"

    # The package step of setup must have work to do, and the services it installs must start.
    for package in php8.4-fpm php8.4-curl fail2ban; do
        assert_eq '' "$(dpkg-query -W -f '${Status}' "$package" 2> /dev/null || true)"
    done
    [[ ! -e /usr/sbin/policy-rc.d ]] || fail 'policy-rc.d would keep new services from starting'

    login_works john@example.org summersun || fail 'john must still have the published password'
    login_works mary@example.org marys-own-password || fail "mary's password does not work"
    if login_works mary@example.org summersun; then fail 'mary must not have the published password'; fi
    for domain in example.org example.net; do
        assert_eq 1 "$(grep -c "^$domain " /etc/rspamd/dkim_selectors.map)"
    done

    assert_mail_works
    assert_modphp_works

    local before
    before="$(snapshot)"
    assert_same_snapshot "$before" "$(snapshot)"
    # The same content with another mode, owner or target counts as a change, and so does new content.
    echo one > /etc/install-test
    ln -s one /etc/install-test-link
    before="$(snapshot)"
    for change in 'chmod 0600 /etc/install-test' 'chown mail /etc/install-test' 'ln -sfn two /etc/install-test-link' \
        'echo two > /etc/install-test' 'systemctl disable --quiet --now certbot.timer' \
        "mariadb -e \"GRANT SELECT ON mailserver.* TO 'extra'@'localhost' IDENTIFIED BY 'x'\""; do
        eval "$change"
        after="$(snapshot)"
        [[ "$before" != "$after" ]] || fail "snapshot does not see: $change"
        before="$after"
    done
    printf '%s\n' "$before" > "$STATE_DIR/snapshot"

    on_host restart
}

after_restart() {
    assert_same_snapshot "$(cat "$STATE_DIR/snapshot")" "$(snapshot)"
    assert_mail_works
    assert_modphp_works

    delete_john
    if login_works john@example.org summersun; then fail 'john must be gone'; fi
}

run_parts before_restart after_restart
