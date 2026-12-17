#!/usr/bin/env bash
# The console's certificate and its site after the installation: a new certificate in the same place, one that is
# gone, and what visitors get who come without a name. Apache also serves the webmail, which must not suffer.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/serve-lib.sh
. "$(dirname "$0")/../serve-lib.sh"

CA_FILE=$STATE_DIR/ca.crt
OWN=/root/own
OWN_OPTIONS=("${CERTBOT_OPTIONS[@]}" --cert="$OWN.crt" --key="$OWN.key")
HOOK=/etc/letsencrypt/renewal-hooks/deploy/reload-apache
# What setup prints first if the webmail is down because of the console's site.
DISABLE='a2dissite emailsquire.conf'
START='systemctl start apache2'

fingerprint() { openssl x509 -noout -fingerprint -sha256 "$@"; }
# The certificate that visitors of the console get is $CERTS/NAME.
assert_served() {
    assert_eq "$(fingerprint -in "$CERTS/$1.crt")" \
        "$(openssl s_client -connect "$OWN_ADDRESS:443" -servername "$ADMIN_HOST" < /dev/null 2> /dev/null | fingerprint)"
}
# put CERT: in certbot's place, as a renewal does it. put_own CERT: in the place of --cert and --key.
put() { install -d "$LIVE_DIR"; cp "$CERTS/$1.crt" "$LIVE_DIR/fullchain.pem"; cp "$CERTS/$1.key" "$LIVE_DIR/privkey.pem"; }
put_own() { cp "$CERTS/$1.crt" "$OWN.crt"; cp "$CERTS/$1.key" "$OWN.key"; }
apache_reads() { stat -c '%i %.Y' /run/apache2/apache2.pid; }
# What somebody gets who opens the server by its address.
by_address() { curl -q -sk --max-time 30 --noproxy '*' "$1://$OWN_ADDRESS/api/v1/me" -w ' %{http_code}'; }
# The commands that setup has printed, as the owner would run them.
commands() { grep -E '^ +(cd /etc/apache2 |a2dissite |systemctl |printf )' <<< "$OUT" | sed 's/^ *//'; }

certificates() {
    local name
    install -d -m 0700 "$CERTS"
    for name in good second third fourth; do make_cert "$name" "$ADMIN_HOST" -days 60; done
    # Nothing is wrong with it for `apache2ctl -t`, and then Apache ends.
    make_cert weak "$ADMIN_HOST" -days 60 -newkey rsa:1024
    make_cert soon "$ADMIN_HOST" -not_after "$(in_days '+20 hours')"
    cat "$CERTS"/*.crt > "$CA_FILE"
}

# ---------------------------------------------------------------------------------------------------

default_site() {
    local before name
    echo "-- the first site has Debian's name, so nothing changes for visitors without a name"
    run_setup "${CERTBOT_OPTIONS[@]}" --dry-run
    assert_eq 0 "$RC"
    assert_not_contains "$OUT" 'IP address'

    echo '-- the webmail is in webmail.conf'
    a2dissite -q 000-default.conf 000-default-le-ssl.conf
    mv /etc/apache2/sites-available/000-default.conf /etc/apache2/sites-available/webmail.conf
    mv /etc/apache2/sites-available/000-default-le-ssl.conf /etc/apache2/sites-available/webmail-le-ssl.conf
    a2ensite -q webmail.conf webmail-le-ssl.conf
    systemctl reload apache2
    before="$(snapshot)"
    within_seconds 15 webmail_has_the_address
    run_setup "${CERTBOT_OPTIONS[@]}" --dry-run
    assert_eq 0 "$RC"
    says 'IP address' 'webmail.conf (port 80)' 'webmail-le-ssl.conf (port 443)'
    # The first answer is for the webmail's address.
    stops 3 in_terminal '\nn\n' "${CERTBOT_OPTIONS[@]:1}"
    says 'take the place of webmail.conf (port 80), webmail-le-ssl.conf (port 443)' 'Nothing was changed.'
    assert_not_contains "$OUT" 'Apply this plan?'
    assert_same_snapshot "$before" "$(snapshot)"

    echo '-- the advice, before the installation'
    bash -ec "$(commands)"
    assert_modphp_works
    run_setup "${CERTBOT_OPTIONS[@]}" --dry-run
    assert_eq 0 "$RC"
    assert_not_contains "$OUT" 'IP address'
    for name in webmail webmail-le-ssl; do
        a2dissite -q "000-$name.conf"
        mv "/etc/apache2/sites-available/000-$name.conf" "/etc/apache2/sites-available/$name.conf"
        a2ensite -q "$name.conf"
    done
    systemctl reload apache2

    echo '-- installed with --yes, the console has that place, as the plan said'
    install -D /dev/null /etc/letsencrypt/accounts/acme-v02.api.letsencrypt.org/directory/1/regr.json
    certbot_does works
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    says 'IP address' 'webmail-le-ssl.conf'
    assert_served good
    assert_contains "$(by_address https)" unauthenticated
    assert_modphp_works
    # Nothing is said about it once the site is there.
    local advice="$OUT"
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    assert_not_contains "$OUT" 'IP address'

    echo '-- the advice, after the installation'
    OUT="$advice"
    bash -ec "$(commands | grep -v '^printf')"
    within_seconds 15 webmail_has_the_address
    changes_nothing completes run_setup "${CERTBOT_OPTIONS[@]}"
}
webmail_has_the_address() {
    [[ "$(by_address https)" == *404 && "$(by_address http)" == *404 ]]
}

renewals() {
    local calls reads
    echo '-- nothing reloads Apache after a renewal'
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    says 'goes on with the old one' 'refuse the console' "$(date -u -d "$(openssl x509 -in "$CERTS/good.crt" -noout -enddate | cut -d = -f 2)" +%F)" "$HOOK"
    bash -ec "$(commands)"
    [[ -x "$HOOK" ]] || fail "there is no $HOOK"
    reads="$(apache_reads)"
    "$HOOK"
    sleep 1
    [[ "$reads" != "$(apache_reads)" ]] || fail 'the hook does not reload Apache'
    changes_nothing completes run_setup "${CERTBOT_OPTIONS[@]}"
    assert_not_contains "$OUT" 'goes on with the old one'

    echo '-- certbot has renewed the certificate, and nobody has reloaded Apache'
    put second
    assert_served good
    calls="$(certbot_calls)"
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    assert_served second
    assert_eq "$calls" "$(certbot_calls)"
    changes_nothing completes run_setup "${CERTBOT_OPTIONS[@]}"

    echo '-- only the chain is another one'
    cat "$CERTS/second.crt" "$CERTS/good.crt" > "$LIVE_DIR/fullchain.pem"
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    assert_eq 2 "$(openssl s_client -connect "$OWN_ADDRESS:443" -servername "$ADMIN_HOST" -showcerts < /dev/null 2> /dev/null | grep -c 'BEGIN CERTIFICATE')"
    changes_nothing completes run_setup "${CERTBOT_OPTIONS[@]}"

    echo '-- it expires soon, so setup gets another one'
    put soon
    certbot_does works third
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    assert_eq $((calls + 1)) "$(certbot_calls)"
    assert_served third

    echo '-- files of --cert and --key that are replaced'
    put_own good
    completes run_setup "${OWN_OPTIONS[@]}"
    assert_served good
    put_own second
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    assert_served second
    changes_nothing completes run_setup "${CERTBOT_OPTIONS[@]}"
}

failed_reloads() {
    local reads
    echo '-- the reload does nothing'
    put_own third
    reload_with /bin/true
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    says "$OWN.crt" 'old certificate' 'systemctl reload apache2'
    reload_normally
    assert_served second
    assert_console_works

    echo "-- something else in Apache's configuration is broken by then"
    reload_with '/bin/sh -c "exit 1"'
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    says 'old certificate'
    reload_normally
    assert_served second

    echo '-- Apache ends at the reload'
    put_own weak
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    says "$OWN.crt" 'Apache ended' 'has disabled' 'runs again' 'run setup again'
    assert_not_served
    assert_modphp_works
    assert_eq active "$(systemctl is-active apache2)"
    # The same once more: now it is the change of the site that fails.
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    assert_not_served
    assert_modphp_works
    put_own third
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    assert_served third

    echo "-- the owner's site"
    echo '# by the owner' >> "$SITE_CONF"
    systemctl reload apache2
    # It reads the files a moment later.
    sleep 1
    put_own second
    reads="$(apache_reads)"
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    says "another certificate than $OWN.crt" 'systemctl reload apache2'
    assert_eq "$reads" "$(apache_reads)"
    assert_served third
    systemctl reload apache2
    sleep 1
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    assert_not_contains "$OUT" 'another certificate'
    assert_served second
    rm "$SITE_CONF"
    a2dissite -q emailsquire || true
    completes run_setup "${CERTBOT_OPTIONS[@]}"
}

# ---------------------------------------------------------------------------------------------------
# The console's site keeps Apache from starting

webmail_is_down() {
    [[ "$(systemctl is-active apache2 || true)" != active ]] || fail 'Apache runs'
    if curl -q -sk --max-time 5 "https://$OWN_ADDRESS/" > /dev/null; then fail 'something answers'; fi
}
# Apache has stopped and cannot start again.
apache_goes_down() {
    if systemctl restart apache2 2> /dev/null; then fail 'Apache has started'; fi
    webmail_is_down
}
# refused_while_down COMMAND...: refused, and the first thing is how to get the webmail back. That works.
refused_while_down() {
    local before
    before="$(snapshot)"
    stops 3 "$@"
    assert_no_false_ok
    assert_same_snapshot "$before" "$(snapshot)"
    assert_eq "$DISABLE"$'\n'"$START" "$(commands | head -n 2)"
    # Before anything else that is wrong.
    assert_not_contains "${OUT%%"$DISABLE"*}" 'to be fixed'
    webmail_is_down
    echo '-- the commands that setup has printed'
    bash -ec "$(commands | head -n 2)"
    assert_modphp_works
    assert_not_served
}
assert_no_false_ok() {
    if grep -E 'ok: running.*Apache' <<< "$OUT"; then fail 'Apache is not ok'; fi
}
recovers() {
    completes "$@"
    assert_no_false_ok
    says 'Apache is down because of' 'Starting Apache'
    assert_modphp_works
}

certbots_is_gone() {
    local calls
    echo "-- certbot's certificate is gone, and Apache still runs"
    certbot_does works fourth
    completes run_setup "${CERTBOT_OPTIONS[@]}" --cert= --key=
    calls="$(certbot_calls)"
    rm -r "$LIVE_DIR"
    run_setup "${CERTBOT_OPTIONS[@]}" --dry-run
    assert_eq 0 "$RC"
    assert_no_false_ok
    says 'would not start again'
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    assert_eq $((calls + 1)) "$(certbot_calls)"
    assert_served fourth

    echo '-- and Apache is down'
    rm -r "$LIVE_DIR"
    apache_goes_down
    local before
    before="$(snapshot)"
    run_setup "${CERTBOT_OPTIONS[@]}" --dry-run
    assert_eq 0 "$RC"
    says 'Apache is down because of'
    stops 3 in_terminal 'n\n' "${CERTBOT_OPTIONS[@]:1}"
    says "$DISABLE" "$START"
    assert_same_snapshot "$before" "$(snapshot)"
    webmail_is_down
    # The owner has tried it again and again, so that systemd refuses to start Apache for some seconds.
    local try
    for try in 1 2 3 4 5 6; do
        if systemctl start apache2 2> /dev/null; then fail "Apache has started at try $try"; fi
    done
    recovers run_setup "${CERTBOT_OPTIONS[@]}"
    assert_served fourth

    echo '-- certbot fails as well, and the webmail is back all the same'
    rm -r "$LIVE_DIR"
    apache_goes_down
    certbot_does fails
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    assert_modphp_works
    assert_not_served
    certbot_does works fourth
    completes run_setup "${CERTBOT_OPTIONS[@]}"

    echo '-- another site is broken as well'
    rm -r "$LIVE_DIR"
    echo nonsense > /etc/apache2/conf-enabled/test.conf
    apache_goes_down
    stops 3 run_setup "${CERTBOT_OPTIONS[@]}"
    assert_no_false_ok
    says nonsense
    assert_not_contains "$OUT" "$DISABLE"
    rm /etc/apache2/conf-enabled/test.conf
    recovers run_setup "${CERTBOT_OPTIONS[@]}"
}

own_one_is_gone() {
    echo '-- the files of --cert and --key are gone, and Apache still runs'
    put_own good
    completes run_setup "${OWN_OPTIONS[@]}"
    rm "$OWN.crt"
    stops 3 run_setup "${CERTBOT_OPTIONS[@]}"
    says "$OWN.crt" '--cert= --key=' "$DISABLE" 'Nothing was changed.'
    assert_no_false_ok

    echo '-- and Apache is down'
    apache_goes_down
    refused_while_down run_setup "${CERTBOT_OPTIONS[@]}"
    says "$OWN.crt" '--cert= --key='
    a2ensite -q emailsquire
    apache_goes_down
    put_own second
    mv "$OWN.crt" "$OWN-new.crt"
    recovers run_setup "${CERTBOT_OPTIONS[@]}" --cert="$OWN-new.crt" --key="$OWN.key"
    assert_served second
    mv "$OWN-new.crt" "$OWN.crt"
    completes run_setup "${OWN_OPTIONS[@]}"

    echo '-- another program has taken the port meanwhile'
    rm "$OWN.crt"
    apache_goes_down
    python3 -m http.server --bind 0.0.0.0 443 --directory /var/empty &> /dev/null &
    local listener=$!
    until port_answers 443; do sleep 0.1; done
    stops 3 run_setup "${CERTBOT_OPTIONS[@]}"
    says 'first stop python3, which listens on port 443. Then run these two commands:' 'Apache needs port 443'
    kill "$listener"
    wait "$listener" || true
    bash -ec "$(commands | head -n 2)"
    assert_modphp_works

    echo '-- Apache accepts its configuration and ends because of the key'
    put_own second
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    put_own weak
    apache_goes_down
    touch /var/lib/emailsquire/maintenance
    refused_while_down run_setup "${CERTBOT_OPTIONS[@]}"
    says maintenance
    a2ensite -q emailsquire
    apache_goes_down
    rm /var/lib/emailsquire/maintenance
    # It cannot be used, but the webmail is back.
    stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    assert_modphp_works
    assert_not_served
    put_own good
    completes run_setup "${CERTBOT_OPTIONS[@]}"

    echo "-- the owner's site is the reason"
    echo '# by the owner' >> "$SITE_CONF"
    rm "$OWN.crt"
    apache_goes_down
    refused_while_down run_setup "${CERTBOT_OPTIONS[@]}"
    says "$SITE_LINK"
    put_own good
    rm "$SITE_CONF"
    completes run_setup "${CERTBOT_OPTIONS[@]}"

    echo '-- Apache was only stopped'
    systemctl stop apache2
    stops 3 run_setup "${CERTBOT_OPTIONS[@]}"
    assert_no_false_ok
    says "$START"
    systemctl start apache2
    wait_for_services
}

installed() {
    RELEASE_DIR="$(extract_release)"
    delete_john
    certificates
    local step
    for step in default_site renewals failed_reloads certbots_is_gone own_one_is_gone; do
        printf -- '--- %s\n' "$step"
        "$step"
    done
    completes run_setup "${CERTBOT_OPTIONS[@]}" --cert= --key=
    rm -r "$LIVE_DIR"
    touch "$APACHE_IS_DOWN"
    on_host restart
}

after_restart_without_certbots() {
    RELEASE_DIR="$(extract_release)"
    webmail_is_down
    echo '-- setup is refused for another reason'
    touch /var/lib/emailsquire/maintenance
    refused_while_down run_setup "${CERTBOT_OPTIONS[@]}"
    rm /var/lib/emailsquire/maintenance
    a2ensite -q emailsquire
    apache_goes_down
    recovers run_setup "${CERTBOT_OPTIONS[@]}"
    assert_served fourth
    assert_mail_works

    put_own good
    completes run_setup "${OWN_OPTIONS[@]}"
    rm "$OWN.crt"
    on_host restart
}

after_restart_without_own() {
    RELEASE_DIR="$(extract_release)"
    webmail_is_down
    # An option that cannot be used is found even before the checks.
    stops 2 run_setup "${OWN_OPTIONS[@]}"
    assert_eq "$DISABLE"$'\n'"$START" "$(commands | head -n 2)"
    refused_while_down run_setup "${CERTBOT_OPTIONS[@]}"
    says "$OWN.crt"
    a2ensite -q emailsquire
    apache_goes_down
    # The files are back, but Apache is not.
    put_own second
    recovers run_setup "${CERTBOT_OPTIONS[@]}"
    assert_served second
    rm "$APACHE_IS_DOWN"
    changes_nothing completes run_setup "${CERTBOT_OPTIONS[@]}"
    assert_mail_works
    assert_modphp_works
}

run_parts installed after_restart_without_certbots after_restart_without_own
