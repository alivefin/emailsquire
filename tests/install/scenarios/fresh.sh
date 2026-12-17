#!/usr/bin/env bash
# A new server from the start to the end: one run of emailsquire-setup in a terminal, and the first
# administrator signs in with the link that it shows. What has to go wrong is in serve-failures.sh.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/serve-lib.sh
. "$(dirname "$0")/../serve-lib.sh"

PASSWORD="A long one for mary, $(date +%s%N)"

installs() {
    RELEASE_DIR="$(extract_release)"
    delete_john
    # The app asks haveibeenpwned.com about a new password. The tests must not.
    echo '127.0.0.1 api.pwnedpasswords.com' >> /etc/hosts
    local others
    others="$(running_state 2> /dev/null | grep -A 3 -E '^Id=(mariadb|postfix)' || true)"

    echo '-- the installation'
    start_watching
    in_terminal '' "${SETUP_OPTIONS[@]}"
    stop_watching
    assert_eq 0 "$RC"
    says "$DONE" "https://$ADMIN_HOST" 'authenticator app'
    assert_not_contains "$OUT" 'stopped unexpectedly'
    assert_eq "$others" "$(running_state | grep -A 3 -E '^Id=(mariadb|postfix)' || true)"
    assert_eq "state=tarball version=$(< "$RELEASE_DIR/VERSION") schema_created=0" \
        "$(for key in state version schema_created; do grep "^$key=" "$STATE_FILE"; done | paste -s -d ' ')"
    [[ ! -e "$PENDING" ]] || fail 'there is a pending change'

    echo '-- the link is on the terminal and nowhere else'
    local link token place
    link="$(links)"
    assert_eq 1 "$(wc -l <<< "$link")"
    [[ "$link" =~ ^https://$ADMIN_HOST/setup/([A-Za-z0-9]{20,})\?email=mary%40example\.org$ ]] || fail "the link is '$link'"
    token="${BASH_REMATCH[1]}"
    # The test's own container has the output in a pipe and not in a file.
    grep -q 'First admin' "$LOG_FILE" || fail "$LOG_FILE has nothing about the run"
    for place in "$LOG_FILE" "$STATE_DIR/processes" /etc /var/lib/emailsquire /var/log /var/backups /tmp /run/emailsquire-setup; do
        [[ -e "$place" ]] || continue
        if grep -rqaF -e "$token" "$place"; then fail "the link is in $place"; fi
    done
    assert_no_secrets "$LOG_FILE" "$STATE_DIR/processes"

    serves
    sets_password "$token"
    sends_mail
    fail2ban_watches
    assert_units_run
    assert_mail_works
    assert_modphp_works

    echo '-- another run changes nothing and shows no link'
    changes_nothing in_terminal '' "${SETUP_OPTIONS[@]}"
    assert_eq 0 "$RC"
    says "$DONE"
    assert_eq '' "$(links)"
    on_host restart
}

serves() {
    echo '-- what the console serves'
    assert_console_works
    assert_eq '200 404 404 404' "$(status_of /) $(status_of /.env) $(status_of /index.php/x) $(status_of /build/missing.js)"
    local asset
    asset="$(console / | grep -oE '/build/assets/[^"]+\.js' | head -n 1)"
    assert_eq 200 "$(status_of "$asset")"
    assert_eq "301 https://$ADMIN_HOST/x" "$(curl -q -sS -o /dev/null -w '%{http_code} %{redirect_url}' \
        --resolve "$ADMIN_HOST:80:$OWN_ADDRESS" "http://$ADMIN_HOST/x")"
    runuser -u www-data -- test ! -r "$ENV_FILE" || fail "Apache's user can read $ENV_FILE"
}

# post PATH BODY: as the browser does it. Prints the status.
post() {
    local jar="$STATE_DIR/cookies" csrf
    console /api/v1/auth/csrf -o /dev/null -c "$jar" -b "$jar"
    csrf="$(awk '$6 == "XSRF-TOKEN" { print $7 }' "$jar" | python3 -c 'import sys, urllib.parse; print(urllib.parse.unquote(sys.stdin.read().strip()))')"
    console "$1" -b "$jar" -c "$jar" -o "$STATE_DIR/answer" -w '%{http_code}' -H "X-XSRF-TOKEN: $csrf" -H "Origin: https://$ADMIN_HOST" \
        -H 'Accept: application/json' -H 'Content-Type: application/json' --data "$2"
}

sets_password() {
    echo '-- the link sets the password'
    rm -f "$STATE_DIR/cookies"
    assert_eq 200 "$(post /api/v1/auth/setup "{\"token\": \"$1\", \"email\": \"$ADMIN_EMAIL\", \"password\": \"$PASSWORD\", \"password_confirmation\": \"$PASSWORD\"}")"
    assert_contains "$(< "$STATE_DIR/answer")" "$ADMIN_EMAIL"
    rm -f "$STATE_DIR/cookies"
}

# The worker takes it from the queue and gives it to Postfix over STARTTLS, and Dovecot delivers it.
sends_mail() {
    echo '-- the console sends mail'
    local deadline=$((SECONDS + 60))
    assert_eq 202 "$(post /api/v1/auth/forgot-password "{\"email\": \"$ADMIN_EMAIL\"}")"
    until grep -rqF "From: EmailSquire <emailsquire@$MAIL_HOST>" /var/vmail/example.org/mary/Maildir/new 2> /dev/null; do
        ((SECONDS < deadline)) || fail "no mail arrived:"$'\n'"$(journalctl --no-pager -n 30 -u emailsquire-queue -u 'postfix*' | indent)"
        sleep 0.5
    done
}

fail2ban_watches() {
    echo '-- fail2ban sees a wrong password'
    local deadline=$((SECONDS + 30))
    assert_eq 422 "$(post /api/v1/auth/login "{\"email\": \"$ADMIN_EMAIL\", \"password\": \"wrong\"}")"
    # It never bans the server itself, but it says that it has seen the line.
    until grep -qF "[emailsquire] Ignore $OWN_ADDRESS by ignoreself rule" /var/log/fail2ban.log; do
        ((SECONDS < deadline)) || fail "fail2ban saw nothing:"$'\n'"$(tail -n 20 /var/log/fail2ban.log | indent)"
        sleep 0.5
    done
    assert_contains "$(fail2ban-client status)" sshd
}

assert_units_run() {
    local unit
    for unit in "${OUR_UNITS[@]}" fail2ban.service php8.4-fpm.service; do
        assert_eq "$unit enabled active" "$unit $(systemctl is-enabled "$unit") $(systemctl is-active "$unit")"
    done
    assert_eq 'emailsquire www-data 660' "$(stat -c '%U %G %a' /run/php/emailsquire/fpm.sock)"
    fail2ban-client status emailsquire > /dev/null || fail 'fail2ban does not know the jail'
}

after_restart() {
    RELEASE_DIR="$(extract_release)"
    within_a_minute assert_console_works
    assert_units_run
    assert_mail_works
    assert_modphp_works
    # The timers do their work.
    local deadline=$((SECONDS + 90))
    until [[ "$(systemctl show --property=Result,ExecMainStartTimestampMonotonic emailsquire-schedule.service)" == *$'=success\n'*=[1-9]* ]] \
        || [[ "$(systemctl show --property=ExecMainStartTimestampMonotonic --value emailsquire-schedule.service)" != 0 ]]; do
        ((SECONDS < deadline)) || fail 'the scheduler did not run'
        sleep 1
    done
    assert_eq success "$(systemctl show --property=Result --value emailsquire-schedule.service)"
}
# PHP-FPM may not listen yet.
within_a_minute() {
    local deadline=$((SECONDS + 60))
    until [[ "$(status_of /api/v1/me 2> /dev/null || true)" == 401 ]]; do
        ((SECONDS < deadline)) || break
        sleep 0.5
    done
    "$@"
}

run_parts installs after_restart
