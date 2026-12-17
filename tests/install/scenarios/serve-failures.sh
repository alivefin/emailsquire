#!/usr/bin/env bash
# What can go wrong while emailsquire-setup gets the console to its visitors: its first certificate, the services'
# own files, doctor, and the change to Apache, which also serves the webmail. After every failure the webmail works,
# the console is not served, and the next run goes on. What happens to the certificate later is in certificates.sh.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/serve-lib.sh
. "$(dirname "$0")/../serve-lib.sh"

CA_FILE=$STATE_DIR/ca.crt
MODULES=$STATE_DIR/modules-before
CREATE_ADMIN='/opt/emailsquire/current/scripts/root-artisan emailsquire:create-admin'

# ---------------------------------------------------------------------------------------------------
# Helpers

# Apache is as it was before setup, also on the disk.
apache_is_as_before() {
    assert_not_served
    [[ ! -e "$SITE_CONF" && ! -e "$SITE_CONF.emailsquire-new" ]] || fail "$SITE_CONF is there"
    assert_eq "$(< "$MODULES")" "$(enabled_modules)"
    [[ ! -e "$PENDING" ]] || fail 'there is a pending change'
    [[ ! -e /run/emailsquire-setup ]] || fail 'the private copy was left behind'
    assert_modphp_works
}
no_unit_is_on() {
    local unit
    for unit in "${OUR_UNITS[@]}"; do
        [[ "$(systemctl is-active "$unit" || true)" =~ ^(inactive|failed)$ ]] || fail "$unit is running"
        [[ "$(systemctl is-enabled "$unit" 2> /dev/null || true)" != enabled ]] || fail "$unit is enabled"
    done
}

# apache_step CERT: only the change to Apache, with $CERTS/CERT.
apache_step() { library "take_lock; recover_pending; open_log; CERT_FILE=$CERTS/$1.crt KEY_FILE=$CERTS/$1.key; step_certificate; step_apache"; }

# killed_in_reload: setup is killed while the reload of Apache hangs.
killed_in_reload() {
    local pid deadline=$((SECONDS + 120)) code=0
    reload_with '/bin/sleep 600'
    setsid "$RELEASE_DIR/scripts/emailsquire-setup" "${CERTBOT_OPTIONS[@]}" < /dev/null &> "$STATE_DIR/killed-run" &
    pid=$!
    until [[ -e "$PENDING" ]] && pgrep -f '^/bin/sleep 600' > /dev/null; do
        if ((SECONDS >= deadline)) || ! kill -0 "$pid"; then
            fail "setup did not get as far as the reload:"$'\n'"$(indent < "$STATE_DIR/killed-run")"
        fi
        sleep 0.05
    done
    kill -9 -- "-$pid"
    wait "$pid" 2> /dev/null || code=$?
    assert_eq 137 "$code"
}

# ---------------------------------------------------------------------------------------------------

refused_certificates() {
    local before
    install -d -m 0700 "$CERTS"
    make_cert good "$ADMIN_HOST" -days 60
    make_cert other other.example.test -days 60
    make_cert expired "$ADMIN_HOST" -not_before "$(in_days '-9 days')" -not_after "$(in_days '-1 day')"
    make_cert soon "$ADMIN_HOST" -not_after "$(in_days '+20 hours')"
    make_cert later "$ADMIN_HOST" -not_before "$(in_days '+2 days')" -not_after "$(in_days '+9 days')"
    make_cert weak "$ADMIN_HOST" -days 60 -newkey rsa:1024
    openssl pkey -in "$CERTS/good.key" -aes256 -passout pass:x -out "$CERTS/locked.key"
    echo nonsense > "$CERTS/nonsense.crt"
    cat "$CERT_DIR/$ADMIN_HOST.crt" "$CERTS/good.crt" > "$CA_FILE"

    before="$(snapshot)"
    refused() {
        echo "-- $1 with $2"
        stops 3 run_setup "${CERTBOT_OPTIONS[@]}" --cert="$CERTS/$1" --key="$CERTS/$2"
        says "${@:3}" '--cert=' 'Nothing was changed.'
    }
    refused expired.crt expired.key "$CERTS/expired.crt" 'expire'
    refused soon.crt soon.key 'expire'
    refused later.crt later.key 'not valid yet'
    refused other.crt other.key "$ADMIN_HOST"
    refused good.crt other.key "$CERTS/other.key" 'does not belong'
    refused good.crt locked.key "$CERTS/locked.key" passphrase
    refused nonsense.crt good.key "$CERTS/nonsense.crt"

    echo '-- another program has the port for https'
    mv /etc/apache2/mods-enabled/ssl.load /etc/apache2/mods-enabled/ssl.conf "$STATE_DIR/"
    mv /etc/apache2/sites-enabled/000-default-le-ssl.conf "$STATE_DIR/"
    systemctl restart apache2
    python3 -m http.server --bind 0.0.0.0 443 --directory /var/empty &> /dev/null &
    local listener=$!
    until port_answers 443; do sleep 0.1; done
    stops 3 run_setup "${CERTBOT_OPTIONS[@]}"
    says 'port 443' python3
    kill "$listener"
    wait "$listener" || true
    run_setup "${CERTBOT_OPTIONS[@]}" --dry-run
    assert_eq 0 "$RC"
    grep -qE 'Apache modules.* ssl' <<< "$OUT" || fail 'the plan does not name ssl'
    mv "$STATE_DIR/ssl.load" "$STATE_DIR/ssl.conf" /etc/apache2/mods-enabled/
    mv "$STATE_DIR/000-default-le-ssl.conf" /etc/apache2/sites-enabled/
    systemctl restart apache2
    wait_for_services

    echo '-- the plan'
    run_setup "${SETUP_OPTIONS[@]}" --dry-run
    assert_eq 0 "$RC"
    grep -qE 'Apache modules.* proxy proxy_fcgi headers rewrite' <<< "$OUT" || fail 'the plan does not name the modules'
    says "$SITE_LINK" "${OUR_UNITS[@]}" laravel.log
    assert_same_snapshot "$before" "$(snapshot)"
}

broken_files() {
    local deploy="$RELEASE_DIR/deploy" file jails
    # broken FILE TEXT...: a release whose FILE is not accepted. Nothing of it is left behind.
    broken() {
        echo "-- $1 is not accepted"
        stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
        says "${@:2}" 'run setup again'
        assert_eq "$jails" "$(fail2ban-client status) $(systemctl show --property=MainPID fail2ban php8.4-fpm)"
        no_unit_is_on
        apache_is_as_before
        cp -p "$STATE_DIR/${1##*/}" "$deploy/$1"
    }
    for file in systemd/emailsquire-queue.service php/php-fpm.conf fail2ban/jail.d/emailsquire.conf apache/emailsquire.conf.in; do
        cp -p "$deploy/$file" "$STATE_DIR/"
    done
    sed -i 's|^ExecStart=.*|ExecStart=nothing|' "$deploy/systemd/emailsquire-queue.service"
    # The first run installs the packages. Stopped here, there is nothing to compare with yet.
    run_setup "${CERTBOT_OPTIONS[@]}"
    jails="$(fail2ban-client status) $(systemctl show --property=MainPID fail2ban php8.4-fpm)"
    assert_contains "$jails" sshd
    broken systemd/emailsquire-queue.service emailsquire-queue.service
    assert_eq '' "$(find /etc/systemd/system -name 'emailsquire-*')"
    echo 'nonsense = 1' >> "$deploy/php/php-fpm.conf"
    broken php/php-fpm.conf nonsense
    [[ ! -e /etc/emailsquire/php-fpm.conf && ! -e /etc/emailsquire/php.ini ]] || fail 'the files of PHP-FPM are there'
    echo 'x[' >> "$deploy/fail2ban/jail.d/emailsquire.conf"
    broken fail2ban/jail.d/emailsquire.conf fail2ban
    assert_eq '' "$(find /etc/fail2ban -name 'emailsquire*')"
    # fail2ban-client -t accepts this, and then the jail does not start.
    echo 'failregex = ^(<HOST>' >> "$deploy/fail2ban/jail.d/emailsquire.conf"
    reload_limit 15
    broken fail2ban/jail.d/emailsquire.conf 'did not start' 'are removed again: /etc/fail2ban/filter.d/emailsquire.conf /etc/fail2ban/jail.d/emailsquire.conf'
    reload_limit 60
    assert_not_contains "$OUT" 'put back'
    assert_eq '' "$(find /etc/fail2ban -name 'emailsquire*')"
}

certificates_and_doctor() {
    echo '-- certbot has no account, and nobody can agree to the terms'
    certbot_does 'works'
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    says account "certbot certonly --apache --cert-name $ADMIN_HOST -d $ADMIN_HOST" '--cert='
    assert_eq 0 "$(certbot_calls)"

    echo '-- certbot fails'
    install -D /dev/null /etc/letsencrypt/accounts/acme-v02.api.letsencrypt.org/directory/1/regr.json
    certbot_does 'fails'
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    says 'Some challenges have failed' 'port 80' /var/log/letsencrypt/letsencrypt.log '--cert=' 'run setup again'
    assert_eq "certonly --apache --cert-name $ADMIN_HOST -d $ADMIN_HOST --non-interactive" "$(tail -n 1 "$STATE_DIR/certbot-calls")"
    apache_is_as_before

    echo '-- certbot asks, and Postfix stops before doctor looks'
    certbot_does 'asks stops-postfix'
    # The plan, and the answer for certbot.
    stops 1 in_terminal 'y\nI agree\n' "${CERTBOT_OPTIONS[@]:1}"
    assert_eq 'I agree yes' "$(< "$STATE_DIR/certbot-answer") $(< "$STATE_DIR/certbot-terminal")"
    assert_eq "certonly --apache --cert-name $ADMIN_HOST -d $ADMIN_HOST" "$(tail -n 1 "$STATE_DIR/certbot-calls")"
    assert_not_contains "$(< "$STATE_DIR/certbot-files")" emailsquire-setup.lock
    # The title and the detail of the check.
    says 'SMTP server for outgoing mail' '127.0.0.1:25' 'run setup again'
    assert_not_contains "$OUT" 'Postfix sender login maps'
    no_unit_is_on
    apache_is_as_before
    assert_contains "$(< "$STATE_FILE")" state=setup-started
    systemctl restart postfix
    wait_for_services
}

# What doctor says, if it says something else than expected. Nothing of it may count as passed.
answers_of_doctor() {
    # shellcheck disable=SC2016 # the inner shell expands it
    gate() {
        library 'open_log; canned() { cat "$1"; return "$2"; }
            doctor_app() { canned '"$STATE_DIR/app.json ${APP_CODE:-1}"'; }; doctor_root() { canned '"$STATE_DIR/root.json ${ROOT_CODE:-0}"'; }
            doctor_gate; echo passed'
    }
    change() { python3 -c "import json, sys; rows = json.load(open('$STATE_DIR/$1.good')); by = {row['id']: row for row in rows}; $2; json.dump(rows, open('$STATE_DIR/$1.json', 'w'))"; }
    good() { change app pass; change root pass; }
    (cd / && runuser -u emailsquire -- php "$RELEASE_DIR/artisan" emailsquire:doctor --require-server --json) > "$STATE_DIR/app.good" || true
    "$RELEASE_DIR/scripts/root-artisan" emailsquire:doctor --require-server --json > "$STATE_DIR/root.good"
    good
    gate
    assert_eq 'passed 0' "$(tail -n 1 <<< "$OUT") $RC"
    # refused_gate WHICH CHANGE TEXT...
    refused_gate() {
        echo "-- doctor: $2"
        good
        change "$1" "$2"
        gate
        assert_eq 1 "$RC"
        assert_not_contains "$OUT" passed
        says "${@:3}"
    }
    refused_gate app "by['mail.smtp'].update(status='fail', title='The title', detail='the\\x1b[31m detail')" 'The title' 'detail'
    assert_not_contains "$OUT" $'\e'
    refused_gate root "by['fs.dkim_dir'].update(status='skip')" 'DKIM key directory'
    refused_gate root "by['fs.dkim_selector_map'].update(status='warn')" 'DKIM selector map'
    ROOT_CODE=1 refused_gate root "by['postfix.sender_login_maps'].update(status='fail')" 'Postfix sender login maps'
    refused_gate root "rows.remove(by['fs.dkim_dir'])" doctor
    refused_gate app "rows.remove(by['mail.smtp'])" doctor
    # What modules add cannot make up for a check of the core, whatever it calls itself.
    local module="{'id': 'acme.check', 'title': 'x', 'status': 'ok', 'detail': None, 'items': []}"
    refused_gate app "rows.remove(by['mail.smtp']); rows.append($module)" doctor
    refused_gate app "rows.remove(by['mail.smtp']); rows.append({**$module, 'id': 'mail.smtp'})" doctor
    refused_gate root "rows.remove(by['modules.loaded']); rows.insert(0, $module)" doctor
    # One that crashed before it could say its id has the name of its class.
    APP_CODE=1 refused_gate app "by['mail.smtp'].update(id='MailSmtp', title='MailSmtp', status='fail', detail='It crashed')" 'MailSmtp: It crashed'
    APP_CODE=1 refused_gate app "by['mail.smtp'].update(id='MailSmtp', status='ok')" 'no complete answer'
    refused_gate app "by['mail.smtp'].update(status='fine')" doctor
    refused_gate app "by['mail.smtp'].update(id='database.connection')" doctor
    refused_gate app 'rows.clear()' doctor
    good
    echo 'PHP Fatal error' > "$STATE_DIR/app.json"
    gate
    assert_eq 1 "$RC"
    good
    # An exit code that does not fit to the list.
    APP_CODE=0 gate
    assert_eq 1 "$RC"
    APP_CODE=255 gate
    assert_eq 1 "$RC"
    ROOT_CODE=255 gate
    assert_eq 1 "$RC"
    # Accepted: root's caches are its own, and a warning is only shown.
    good
    change root "by['runtime.caches'].update(status='warn')"
    change app "by['mail.webmail_url'].update(status='warn', title='A warning', detail='about this'); rows.append($module)"
    gate
    assert_eq 0 "$RC"
    says 'A warning' 'about this' passed
}

services_fail() {
    echo '-- PHP-FPM does not start'
    certbot_does 'fails'
    install -d /etc/systemd/system/emailsquire-fpm.service.d
    printf '[Service]\nExecStartPre=/bin/false\n' > /etc/systemd/system/emailsquire-fpm.service.d/test.conf
    systemctl daemon-reload
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    says emailsquire-fpm.service 'journalctl' 'run setup again'
    no_unit_is_on
    # All unit files are there and off now. The next run still has to take this for a new installation, not for one whose
    # owner has turned them off.
    grep -qx takes_over=no "$STATE_FILE" || fail 'the state file does not say that this is a new installation'
    apache_is_as_before
    assert_eq active "$(systemctl is-active php8.4-fpm)"
    rm -r /etc/systemd/system/emailsquire-fpm.service.d
    systemctl daemon-reload
    systemctl reset-failed emailsquire-fpm.service || true
}

apache_fails() {
    local template="$RELEASE_DIR/deploy/apache/emailsquire.conf.in" pid_file

    echo '-- the reload fails'
    reload_with /bin/false
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    says 'systemctl reload apache2 failed' "$SITE_CONF is as it was before" 'systemctl status apache2' 'run setup again'
    apache_is_as_before

    echo '-- the reload does nothing'
    reload_limit 15
    reload_with /bin/true
    stops 1 apache_step good
    says 'apache2 did not show'
    apache_is_as_before
    reload_normally
    reload_limit 60

    echo '-- Apache refuses the site'
    pid_file="$(stat -c '%i %Y' /run/apache2/apache2.pid)"
    echo 'nonsense' >> "$template"
    stops 1 apache_step good
    says "Invalid command 'nonsense'" /etc/apache2/ 'not reloaded'
    assert_not_contains "$OUT" /run/emailsquire-setup
    assert_eq "$pid_file" "$(stat -c '%i %Y' /run/apache2/apache2.pid)"
    cp -p "$STATE_DIR/emailsquire.conf.in" "$template"
    apache_is_as_before

    # `apache2ctl -t` finds nothing wrong with such a key, and then Apache ends when it is reloaded.
    echo '-- Apache ends at the reload'
    local start=$SECONDS
    stops 1 apache_step weak
    says 'apache2 ended' "$SITE_CONF is as it was before"
    apache_is_as_before
    ((SECONDS - start < 15)) || fail "the webmail was down for up to $((SECONDS - start)) seconds"

    echo '-- something else uses a module when the change is undone'
    reload_with '/bin/sh -c "echo RequestHeader unset X-Test > /etc/apache2/conf-enabled/test.conf; exit 1"'
    stops 1 apache_step good
    says 'stay enabled' headers
    assert_not_served
    assert_modphp_works
    apache2ctl -t
    rm /etc/apache2/conf-enabled/test.conf
    a2dismod -q headers
    reload_normally
    # Whatever is left must not matter for the next case.
    while read -r file; do
        if ! grep -qxF "$file" "$MODULES"; then rm "/etc/apache2/mods-enabled/$file"; fi
    done < <(enabled_modules)
    systemctl restart apache2
    apache_is_as_before
}

until_killed() {
    RELEASE_DIR="$(extract_release)"
    delete_john
    enabled_modules > "$MODULES"
    local step
    for step in refused_certificates broken_files certificates_and_doctor answers_of_doctor services_fail apache_fails; do
        printf -- '--- %s\n' "$step"
        "$step"
    done
    echo '-- setup is killed while Apache is reloaded, and the server restarts'
    killed_in_reload
    [[ -e "$SITE_LINK" && -e "$SITE_CONF" ]] || fail 'it was not killed after the swap'
    assert_contains "$(enabled_modules)" proxy_fcgi
    on_host restart
}

# ---------------------------------------------------------------------------------------------------

after_the_kill() {
    RELEASE_DIR="$(extract_release)"
    # Apache started with what was on the disk.
    assert_modphp_works
    assert_mail_works
    local good line before
    good="$(< "$PENDING")"
    before="$(enabled_modules)"
    for line in 'modules=../../x' 'modules=proxy php8.4' 'site=' 'site=x' 'file=/etc/passwd' 'service=dovecot'; do
        printf '%s\n%s\n' "$good" "$line" > "$PENDING"
        echo "-- the record says $line"
        stops 3 run_setup "${CERTBOT_OPTIONS[@]}"
        says "$PENDING" "$SITE_CONF"
        assert_eq "$before" "$(enabled_modules)"
    done
    printf '%s\n' "$good" > "$PENDING"

    echo '-- the undo'
    reload_normally
    library 'take_lock; recover_pending'
    assert_eq 0 "$RC"
    says "$SITE_CONF is as it was before" proxy_fcgi
    apache_is_as_before

    echo '-- the next run completes, without a terminal and so without a link'
    certbot_does 'fails'
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    assert_eq enabled "$(systemctl is-enabled "${OUR_UNITS[@]}" | sort -u)"
    assert_eq active "$(systemctl is-active "${OUR_UNITS[@]}" | sort -u)"
    says "$CREATE_ADMIN $ADMIN_EMAIL"
    assert_eq '' "$(links)"
    assert_eq 0 "$(mariadb -NBe 'SELECT COUNT(*) FROM emailsquire.users')"
    assert_mail_works
    assert_modphp_works

    echo '-- the command as it was printed'
    OUT="$(cd /tmp && bash -c "$(grep -oE "$CREATE_ADMIN .*" <<< "$OUT")" 2>&1)"
    assert_eq 1 "$(links | wc -l)"
    assert_eq 200 "$(status_of "/setup/$(links | sed 's|.*/setup/||')")"
}

# Which addresses the console is asked on.
addresses() {
    addresses_of() {
        stub "$(command -v ip)" "printf '%s\\n' '1: lo inet 127.0.0.1/8 scope host lo' '1: lo inet6 ::1/128 scope host' '2: eth0 inet6 fe80::1/64 scope link'" \
            "printf '2: eth0 inet %s scope global eth0\\n' $*"
        library 'ADMIN_HOST=console.test; own_addresses | paste -s -d " "'
        unstub
    }
    echo '192.0.2.8 console.test' >> /etc/hosts
    addresses_of 2001:db8::7/64 192.0.2.7/24 192.0.2.8/24
    assert_eq '192.0.2.8 192.0.2.7 2001:db8::7' "$OUT"
    addresses_of 2001:db8::7/64
    assert_eq 2001:db8::7 "$OUT"
    # The console is asked with an IPv6 address as well.
    echo 'Listen [::1]:443' > /etc/apache2/conf-enabled/test.conf
    systemctl restart apache2
    # shellcheck disable=SC2016 # the inner shell expands it
    library 'ADDRESSES="192.0.2.99 ::1"; console_answers; echo "on $CONSOLE_ADDRESS"'
    assert_eq 'on ::1' "$OUT"
    rm /etc/apache2/conf-enabled/test.conf
    systemctl restart apache2

    # Setup may say that it could not see the console only if every address refuses it. "wrong" is a 401 of somebody else.
    # asked STATUS...: one address for each, which answers with it. Says whether that counts as an answer.
    # shellcheck disable=SC2016 # the inner shell expands it
    asked() {
        library 'ask_console() { echo; case "$1" in wrong*) printf 401 ;; *) printf "%s" "${1%-*}" ;; esac; }
            has_access_rules() { :; }; as_user() { :; }
            ADDRESSES="'"$*"'"; if console_answers; then echo "unseen $CONSOLE_UNSEEN"; else echo "no: $VERIFY_PROBLEM"; fi'
    }
    asked 403-1 403-2
    assert_eq 'unseen 403' "$OUT"
    asked 403-1 wrong-2
    assert_contains "$OUT" 'unseen 40'
    for status in 503 500 000 404 200; do
        asked 403-1 "$status-2"
        assert_contains "$OUT" 'no: '
        if [[ "$status" == 000 ]]; then says 'no answer' 000-2; else says "status $status" "$status-2"; fi
        asked "$status-1" 403-2
        assert_contains "$OUT" 'no: '
        says "$status-1"
    done
    stub "$(command -v ip)" "echo '1: lo inet 127.0.0.1/8 scope host lo'"
    library 'open_log; find_certificate; step_apache'
    unstub
    assert_eq 1 "$RC"
    says 'no network address'
}

owners_changes() {
    local template="$RELEASE_DIR/deploy/apache/emailsquire.conf.in" before
    # The old site answers as well, so only the proof of the reload can tell.
    echo '-- the reload of a newer site does nothing'
    before="$(sha256sum "$SITE_CONF")"
    echo '# A newer release.' >> "$template"
    reload_limit 15
    reload_with /bin/true
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    says 'apache2 did not show' "$SITE_CONF is as it was before" 'systemctl reload apache2'
    assert_eq "$before" "$(sha256sum "$SITE_CONF")"
    [[ -e "$SITE_LINK" && ! -e "$PENDING" ]] || fail 'the site is not as it was before'
    assert_contains "$(enabled_modules)" proxy_fcgi
    reload_normally
    reload_limit 60
    assert_console_works

    echo '-- the owner changes the site after an interruption'
    killed_in_reload
    pkill -f '^/bin/sleep 600'
    reload_normally
    echo '# by the owner' >> "$SITE_CONF"
    before="$(sha256sum "$SITE_CONF")"
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    says "$SITE_CONF was changed" kept 'systemctl reload apache2' 'apache2 may still use its old configuration'
    assert_eq "$before" "$(sha256sum "$SITE_CONF")"
    cp -p "$STATE_DIR/emailsquire.conf.in" "$template"

    echo '-- the owner has switched the site off, and it stays as the owner wrote it'
    a2dissite -q emailsquire
    systemctl reload apache2
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    assert_eq "$before" "$(sha256sum "$SITE_CONF")"
    rm "$SITE_CONF"
    a2dissite -q emailsquire || true
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    assert_not_contains "$(< "$SITE_CONF")" 'by the owner'

    echo '-- the owner has changed the pool, switched off a timer and the jail'
    sed -i 's/^pm.max_children = .*/pm.max_children = 7/' /etc/emailsquire/php-fpm.conf
    systemctl disable -q --now emailsquire-dkim.timer
    ln -sf /dev/null /etc/systemd/system/emailsquire-dkim.timer
    systemctl disable -q emailsquire-log.service
    systemctl daemon-reload
    sed -i 's/^enabled = .*/enabled = false/' /etc/fail2ban/jail.d/emailsquire.conf
    systemctl reload fail2ban
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    says 'The unit emailsquire-dkim.timer is masked' 'the jail emailsquire is disabled'
    assert_eq 7 "$(php-fpm8.4 -tt --fpm-config /etc/emailsquire/php-fpm.conf -c /etc/emailsquire/php.ini 2>&1 | sed -n 's/.*pm.max_children = //p')"
    # Once where it is kept and once at the end.
    ((2 <= $(grep -c /etc/emailsquire/php-fpm.conf <<< "$OUT"))) || fail 'the last message does not name the file'
    assert_eq disabled "$(systemctl is-enabled emailsquire-log.service || true)"
    changes_nothing completes run_setup "${CERTBOT_OPTIONS[@]}"
    systemctl enable -q emailsquire-log.service
}

# A newer release has a jail that does not start. The one that worked comes back.
fail2ban_fails() {
    local deploy="$RELEASE_DIR/deploy/fail2ban" jail=/etc/fail2ban/jail.d/emailsquire.conf filter=/etc/fail2ban/filter.d/emailsquire.conf
    local before
    echo '-- a newer jail does not start'
    # owners_changes has switched it off.
    rm "$jail"
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    fail2ban-client status emailsquire
    before="$(stat -c '%n %a %U:%G' "$jail" "$filter"; sha256sum "$jail" "$filter")"
    cp -p "$deploy/jail.d/emailsquire.conf" "$STATE_DIR/jail"
    cp -p "$deploy/filter.d/emailsquire.conf" "$STATE_DIR/filter"
    echo 'failregex = ^(<HOST>' >> "$deploy/jail.d/emailsquire.conf"
    echo '# newer' >> "$deploy/filter.d/emailsquire.conf"
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    says 'did not start' "put back: $filter $jail"
    assert_not_contains "$OUT" 'removed again'
    assert_eq "$before" "$(stat -c '%n %a %U:%G' "$jail" "$filter"; sha256sum "$jail" "$filter")"
    fail2ban-client status emailsquire
    # They are still setup's own, so it tries again and does not keep them as the owner's.
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    says "put back: $filter $jail"
    systemctl restart fail2ban
    within_seconds 15 fail2ban-client status emailsquire

    echo '-- one of them is the owner'"'"'s, and the other one is new'
    echo '# by the owner' >> "$filter"
    rm "$jail"
    systemctl reload fail2ban
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    says "removed again: $jail"
    assert_not_contains "$OUT" 'put back'
    assert_contains "$(< "$filter")" 'by the owner'
    [[ ! -e "$jail" ]] || fail "$jail is there"
    assert_contains "$(fail2ban-client status)" sshd

    cp -p "$STATE_DIR/jail" "$deploy/jail.d/emailsquire.conf"
    cp -p "$STATE_DIR/filter" "$deploy/filter.d/emailsquire.conf"
    rm "$filter"
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    fail2ban-client status emailsquire
}

# An installation that was done by hand has no saved answers.
first_admin() {
    echo '-- nobody has said who the first administrator is'
    rm "$CONF_FILE"
    mariadb emailsquire -e 'DELETE FROM users'
    completes run_setup --yes
    says "$CREATE_ADMIN" '--admin-email='
    rm "$CONF_FILE"
    completes in_terminal '' --yes
    says "$CREATE_ADMIN" '--admin-email='
    assert_eq '' "$(links)"
    rm "$CONF_FILE"
    completes in_terminal "nobody\n$ADMIN_EMAIL\ny\n"
    says 'first administrator' "'nobody'"
    assert_eq 1 "$(links | wc -l)"

    echo '-- an administrator has a password'
    mariadb emailsquire -e 'UPDATE users SET password_set_at = NOW()'
    rm "$CONF_FILE"
    completes in_terminal 'y\n'
    assert_not_contains "$OUT" 'Email address of the first administrator:'
    assert_eq '' "$(links)"

    echo '-- what the app prints does not control the terminal'
    OUT="$(script -qec "bash -c 'set -Eeuo pipefail; RELEASE_DIR=$RELEASE_DIR; . $RELEASE_DIR/scripts/setup/lib.sh; printf \"a\\\\033[31mb\\\\n\" | to_terminal'" /dev/null < /dev/null)"
    assert_contains "$OUT" 'a?[31mb'
}

after_restart() {
    local step
    for step in after_the_kill addresses owners_changes fail2ban_fails first_admin; do
        printf -- '--- %s\n' "$step"
        "$step"
    done
    assert_mail_works
    assert_modphp_works
}

run_parts until_killed after_restart
