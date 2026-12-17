#!/usr/bin/env bash
# emailsquire-setup on a server where EmailSquire was installed by hand, with what its owner has changed since. It
# must keep all of that, add what is missing, and not disturb the console, which is in use meanwhile.
# shellcheck disable=SC2016 # PHP and other shells expand what is in single quotes
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/serve-lib.sh
. "$(dirname "$0")/../serve-lib.sh"
# shellcheck source=tests/install/hand-install.sh
. "$(dirname "$0")/../hand-install.sh"

RELEASE_DIR=/opt/emailsquire/releases/by-hand
FPM_CONF=/etc/emailsquire/php-fpm.conf
WORKER_DROP_IN=/etc/systemd/system/emailsquire-queue.service.d/owner.conf
GENERATED=/var/lib/emailsquire/generated
MAINTENANCE=/var/lib/emailsquire/maintenance
# In MariaDB, and quoted in .env.
PASSWORD="pa ss#'w\"1"
ADMIN_PASSWORD='A long one for mary, 4711'
# What the owner has written into files that setup shows the differences of. No run may print it.
OWNERS_SECRET=owners-secret-5f1c
# What every run of setup printed.
PRINTED=$STATE_DIR/printed
# Everything else is in .env.
OPTIONS=(--yes)
ALL_UNITS=(emailsquire-{dkim,maildir,maildir-purge,schedule}.{service,timer} emailsquire-{fpm,queue}.service)

# ---------------------------------------------------------------------------------------------------
# Helpers

# run ARG...: setup, with the output kept for the check for secrets.
run() {
    run_setup "${OPTIONS[@]}" "$@"
    printf '%s\n' "$OUT" >> "$PRINTED"
}
finishes() {
    run "$@"
    assert_eq 0 "$RC"
    says "$DONE"
    [[ ! -e "$PENDING" ]] || fail 'there is a pending change'
    assert_answers
}
# Only addresses in the owner's list get the console, and this server's own is not one of them.
assert_answers() {
    assert_eq '403 401 200' "$(status_of /api/v1/me) $(status_of /api/v1/portal/me) $(status_of /)"
    assert_contains "$(console /api/v1/portal/me)" '"code":"unauthenticated"'
}
app_answers() { [[ "$(status_of /api/v1/portal/me)" == 401 ]]; }
answers_within() {
    within_seconds "$1" app_answers
    assert_answers
}
signs_in() {
    rm -f "$STATE_DIR/cookies"
    assert_eq 200 "$(post /api/v1/auth/login "{\"email\": \"$ADMIN_EMAIL\", \"password\": \"$ADMIN_PASSWORD\"}")"
}

# The files of the owner that setup has to keep.
owners_files() { sha256sum "$ENV_FILE" "$SITE_CONF" "$FPM_CONF" "$WORKER_DROP_IN" /etc/emailsquire/php.ini /etc/dovecot/conf.d/99-emailsquire.conf; }

helper_grants() { mariadb -NBe "SHOW GRANTS FOR '$1'@'localhost'" | grep helper_tasks; }

# What systemd has read for a unit: `systemctl show -p Conditions` prints only "[unprintable]".
assert_stops_for_maintenance() {
    local unit name
    for unit in "${ALL_UNITS[@]}"; do
        name="${unit//-/_2d}"
        assert_contains "$(busctl get-property org.freedesktop.systemd1 "/org/freedesktop/systemd1/unit/${name//./_2e}" org.freedesktop.systemd1.Unit Conditions)" \
            "\"ConditionPathExists\" false true \"$MAINTENANCE\""
    done
}

# is-active exits with 3 for a unit that is off.
unit_states() { (systemctl is-active "${OUR_UNITS[@]}" || true) | sort -u; }

# Asks for the page and for an answer of the app, over and over, until stop_asking. Notes the time and the status.
start_asking() {
    rm -f "$STATE_DIR/asking"
    touch "$STATE_DIR/asking"
    (
        while [[ -e "$STATE_DIR/asking" ]]; do
            for path in / /api/v1/portal/me; do printf '%s %s %s\n' "$(date +%s.%N)" "$(status_of "$path" 2> /dev/null || true)" "$path"; done
        done
    ) > "$STATE_DIR/answers" &
    ASKING=$!
}
# Sets FAILED to the requests that got something else than an answer of the app.
stop_asking() {
    rm "$STATE_DIR/asking"
    wait "$ASKING"
    FAILED="$(grep -vE ' (200 /|401 /api/v1/portal/me)$' "$STATE_DIR/answers" || true)"
    echo "$(wc -l < "$STATE_DIR/answers") requests, without an answer of the app: $(grep -c . <<< "$FAILED" || true)"
    indent <<< "$FAILED"
}

# ---------------------------------------------------------------------------------------------------
# The server as its owner has it

installed_by_hand() {
    delete_john
    # The app asks haveibeenpwned.com about a new password. The tests must not.
    echo '127.0.0.1 api.pwnedpasswords.com' >> /etc/hosts
    hand_install
    OUT="$(< "$ADMIN_LINK")"
    [[ "$(links)" =~ /setup/([A-Za-z0-9]+)\? ]] || fail 'there is no link for the administrator'
    assert_eq 200 "$(post /api/v1/auth/setup "{\"token\": \"${BASH_REMATCH[1]}\", \"email\": \"$ADMIN_EMAIL\", \"password\": \"$ADMIN_PASSWORD\", \"password_confirmation\": \"$ADMIN_PASSWORD\"}")"

    echo '-- what the owner has changed since'
    # The guide's own list of addresses, in the site for HTTPS.
    { sed '$d' "$SITE_CONF"; printf 'SetEnv OWNER_TOKEN %s\n' "$OWNERS_SECRET"; guide_block 'Optionally restrict console API access' apache; echo '</VirtualHost>'; } > "$SITE_CONF.new"
    mv "$SITE_CONF.new" "$SITE_CONF"
    sed -i 's/^pm.max_children = .*/pm.max_children = 8/' "$FPM_CONF"
    printf 'pm.status_listen = 127.0.0.1:9001 ; not %s\n' "$OWNERS_SECRET" >> "$FPM_CONF"
    printf '; the old password was %s\nenv[OWNER_TOKEN] = %s\n' "$OWNERS_SECRET" "$OWNERS_SECRET" >> "$FPM_CONF"
    printf 'session.save_path = "tcp://127.0.0.1?auth=%s"\n' "$OWNERS_SECRET" >> /etc/emailsquire/php.ini
    sed -i "s/^\[Service\]$/&\nEnvironment=OWNER_TOKEN=$OWNERS_SECRET/" /etc/systemd/system/emailsquire-schedule.service
    install -d "${WORKER_DROP_IN%/*}"
    printf '[Service]\nNice=5\n' > "$WORKER_DROP_IN"
    mariadb <<< "ALTER USER 'emailsquire_app'@'localhost' IDENTIFIED BY 'pa ss#\\'w\"1'"
    sed -i '/^DB_PASSWORD=/d' "$ENV_FILE"
    echo 'DB_PASSWORD="pa ss#'"'"'w\"1"' >> "$ENV_FILE"
    (cd / && runuser -u emailsquire -- php "$RELEASE_DIR/artisan" config:cache)
    # An older release needed this.
    mariadb -e "GRANT UPDATE ON emailsquire.helper_tasks TO 'vmail'@'localhost'"
    systemctl daemon-reload
    systemctl restart emailsquire-fpm emailsquire-queue
    systemctl reload apache2
    answers_within 10
    signs_in
    [[ ! -e "$CONF_FILE" && ! -e "$STATE_FILE" && ! -e "$GENERATED" ]] || fail 'setup has been here'

    same_password
    refusals
}

# Laravel and setup read the same password from .env, and so does a file with another way to quote.
same_password() {
    echo '-- the password in .env'
    local quoted laravel original
    original="$(< "$ENV_FILE")"
    for quoted in "$(sed -n 's/^DB_PASSWORD=//p' "$ENV_FILE")" "'\"in quotes\"'" "\"'in quotes'\"" 'plain' '"$x ${APP_NAME} \\ \$"'; do
        { grep -v '^DB_PASSWORD=' <<< "$original"; printf 'DB_PASSWORD=%s\n' "$quoted"; } > "$ENV_FILE"
        laravel="$(cd / && runuser -u emailsquire -- env APP_CONFIG_CACHE=/nowhere/config.php php -r '
            require $argv[1]."/vendor/autoload.php";
            $app = require $argv[1]."/bootstrap/app.php";
            $app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
            echo config("database.connections.mysql.password");' "$RELEASE_DIR")"
        library 'printf "%s" "$(env_get DB_PASSWORD)"'
        assert_eq "$laravel" "$OUT"
    done
    printf '%s\n' "$original" > "$ENV_FILE"
    library 'printf "%s" "$(env_get DB_PASSWORD)"'
    assert_eq "$PASSWORD" "$OUT"
}

# ---------------------------------------------------------------------------------------------------

# refused OPTION TEXT...: with this option (or an empty one) setup says this and changes nothing.
refused() {
    local before option=()
    if [[ -n "$1" ]]; then option=("$1"); fi
    before="$(snapshot)"
    run "${option[@]}"
    assert_eq 3 "$RC"
    says "${@:2}" 'Nothing was changed.'
    assert_same_snapshot "$before" "$(snapshot)"
}
# with_env LINE TEXT...: the same, with this line in .env in the place of the one with the same key.
with_env() {
    cp -p "$ENV_FILE" "$STATE_DIR/env"
    sed -i "/^${1%%=*}=/d" "$ENV_FILE"
    printf '%s\n' "$1" >> "$ENV_FILE"
    refused '' '1 problem has to be fixed' "${@:2}"
    cp -p "$STATE_DIR/env" "$ENV_FILE"
}

# With an archive of another release, setup would change the tables without a copy of them.
another_release_is_refused() {
    echo '-- another release'
    local installed="$RELEASE_DIR" RELEASE_DIR option
    RELEASE_DIR="$(extract_release v99.0.0)"
    for option in '' --dry-run; do refused "$option" "$installed" "$RELEASE_DIR/scripts/emailsquire-setup --upgrade"; done
    rm -r "$RELEASE_DIR"
}

refusals() {
    local before files
    before="$(snapshot)"
    files="$(owners_files)"

    echo '-- another name'
    refused --admin-host=other.example.test '1 problem has to be fixed' APP_URL "https://$ADMIN_HOST"
    echo '-- values in .env'
    with_env 'DB_PASSWORD=not-the-right-one' 'does not accept DB_PASSWORD'
    assert_not_contains "$OUT" not-the-right-one
    with_env 'APP_ENV=local' "APP_ENV in $ENV_FILE is 'local'"
    with_env 'DB_DATABASE=mailserver' "DB_DATABASE in $ENV_FILE is 'mailserver'"
    with_env "DB_URL=mysql://root:$OWNERS_SECRET@localhost/mailserver" 'DB_URL is set'
    with_env 'DB_MIGRATOR_USERNAME=root' 'DB_MIGRATOR_USERNAME is set'
    echo '-- accounts in MariaDB'
    mariadb -e "ALTER USER 'vmail'@'localhost' IDENTIFIED BY 'known'"
    refused '' '1 problem has to be fixed' "'vmail'@'localhost' can be used in another way"
    mariadb -e "ALTER USER 'vmail'@'localhost' IDENTIFIED VIA unix_socket"
    mariadb -e "GRANT SELECT ON mailserver.* TO 'emailsquire_app'@'localhost'"
    refused '' '1 problem has to be fixed' 'SELECT on mailserver'
    mariadb -e "REVOKE SELECT ON mailserver.* FROM 'emailsquire_app'@'localhost'"

    another_release_is_refused

    assert_eq "$files" "$(owners_files)"
    assert_same_snapshot "$before" "$(snapshot)"
    assert_answers
}

# ---------------------------------------------------------------------------------------------------

takes_over() {
    local files plan dropped unit
    files="$(owners_files)"
    start_asking
    start_watching
    finishes --mail-host=other.example.test
    stop_watching
    stop_asking

    echo '-- the plan'
    plan="${OUT%%Creating the user*}"
    assert_contains "$plan" "REVOKE UPDATE ON emailsquire.helper_tasks FROM 'vmail'@'localhost'"
    assert_contains "$plan" '--mail-host=other.example.test is not used'
    assert_contains "$plan" "the one that your own $SITE_LINK names"
    assert_contains "$plan" 'First admin:        there is one already'
    for unit in "${ALL_UNITS[@]}"; do assert_contains "$plan" "/etc/systemd/system/$unit.d/emailsquire-maintenance.conf"; done

    echo '-- what the owner has is kept and shown'
    assert_eq "$files" "$(owners_files)"
    says "$SITE_CONF was changed on this server and is kept" '-    Require ip 192.0.2.0/24 2001:db8::/64' '-<Location /api/v1>' \
        "$FPM_CONF was changed on this server and is kept" '-pm.max_children = 8' '+pm.max_children = 5' \
        '99-emailsquire.conf was changed on this server and is kept'
    assert_eq 'emailsquire-maintenance.conf
owner.conf' "$(ls "${WORKER_DROP_IN%/*}")"
    assert_eq 5 "$(systemctl show --property=Nice --value emailsquire-queue)"
    grep -qx "ADMIN_HOST=$ADMIN_HOST" "$CONF_FILE" || fail "$CONF_FILE does not have the name from .env"

    echo '-- what was missing'
    assert_eq 'schema_created=0 state=tarball' "$(grep -E '^(state|schema_created)=' "$STATE_FILE" | sort | paste -s -d ' ')"
    assert_stops_for_maintenance
    assert_eq 'GRANT SELECT, UPDATE (`attempts`, `last_error`, `note`, `result`, `run_after`, `status`, `updated_at`) ON `emailsquire`.`helper_tasks` TO `vmail`@`localhost`' \
        "$(helper_grants vmail | python3 -c 'import re, sys; print(re.sub(r"\((.*?)\)", lambda m: "(" + ", ".join(sorted(m[1].split(", "))) + ")", sys.stdin.read().strip()))')"
    fail2ban-client status emailsquire > /dev/null || fail 'fail2ban does not know the jail'
    assert_eq /var/lib/emailsquire/cache/by-hand "$(readlink "$RELEASE_DIR/bootstrap/cache")"
    assert_eq by-hand "$(ls /var/lib/emailsquire/cache)"

    echo '-- who used the console meanwhile'
    # Its services were restarted once, because setup had never started them. Nothing else may have disturbed it.
    if [[ -n "$FAILED" ]]; then
        dropped="$(awk 'NR == 1 { first = $1 } { last = $1 } END { printf "%.2f", last - first }' <<< "$FAILED")"
        echo "the console was away for $dropped seconds"
        awk -v away="$dropped" 'BEGIN { exit !(away < 3) }' || fail "the console was away for $dropped seconds"
    fi

    signs_in
    assert_mail_works
    assert_modphp_works
    maintenance_stops_them
    runs_again
    activates_a_key
    stopped_in_the_middle
    on_host restart
}

maintenance_stops_them() {
    echo '-- while there is maintenance'
    touch "$MAINTENANCE"
    systemctl restart "${OUR_UNITS[@]}"
    assert_eq inactive "$(unit_states)"
    rm "$MAINTENANCE"
    systemctl start "${OUR_UNITS[@]}"
    answers_within 10
}

runs_again() {
    echo '-- another run restarts nothing, and nobody notices it'
    start_asking
    changes_nothing finishes
    stop_asking
    assert_eq '' "$FAILED"
}

# as_the_app CODE: PHP with the app, as its user. $dkim and $domain are there.
as_the_app() {
    (cd / && runuser -u emailsquire -- php -r "
        require '$RELEASE_DIR/vendor/autoload.php';
        \$app = require '$RELEASE_DIR/bootstrap/app.php';
        \$app->make(Illuminate\\Contracts\\Console\\Kernel::class)->bootstrap();
        \$dkim = app(App\\MailServer\\Dkim::class);
        \$domain = App\\MailServer\\Models\\Domain::query()->where('name', 'example.org')->firstOrFail();
        $1")
}
# After that our selector map is another one than the guide's old one, for good.
activates_a_key() {
    echo '-- after a DKIM key was activated'
    local selector record
    as_the_app '$dkim->generate($domain);'
    systemctl start emailsquire-dkim.service
    selector="$(as_the_app 'echo $dkim->state($domain)["keys"][0]["selector"];')"
    record="$(as_the_app 'echo $dkim->state($domain)["keys"][0]["txt"];')"
    as_the_app "\$dkim->activate(\$domain, '$selector', true);"
    systemctl start emailsquire-dkim.service
    assert_contains "$(< /etc/rspamd/emailsquire/dkim_selectors.map)" "example.org $selector"
    ! cmp -s /etc/rspamd/emailsquire/dkim_selectors.map /etc/rspamd/dkim_selectors.map || fail 'the two maps are the same'
    changes_nothing finishes
    printf '%s\n%s\n' "$selector" "$record" > "$STATE_DIR/key"
    mail_works
}
mail_works() {
    local key
    mapfile -t key < "$STATE_DIR/key"
    assert_mail_signed_with "${key[@]}"
}

# The console goes on, and the next run finishes. As before the first run, setup has left nothing that says so.
stopped_in_the_middle() {
    echo '-- stopped in the middle'
    local pid code=0 grants
    grants="$(helper_grants vmail | tr -d '`, ' | fold -w 1 | sort | paste -s)"
    rm "$CONF_FILE" "$STATE_FILE" "$GENERATED"
    setsid "$RELEASE_DIR/scripts/emailsquire-setup" "${OPTIONS[@]}" < /dev/null &> "$STATE_DIR/killed-run" &
    pid=$!
    until grep -q 'Building the route cache' "$STATE_DIR/killed-run"; do kill -0 "$pid" || fail "$(< "$STATE_DIR/killed-run")"; sleep 0.02; done
    kill -9 -- "-$pid"
    wait "$pid" 2> /dev/null || code=$?
    assert_eq 137 "$code"
    assert_answers
    # REVOKE takes the privileges on the columns too. A run could have been stopped before it gave them back.
    mariadb -e "REVOKE UPDATE ON emailsquire.helper_tasks FROM 'vmail'@'localhost'"

    # There is still somebody's data in the database.
    another_release_is_refused
    finishes
    assert_eq "$grants" "$(helper_grants vmail | tr -d '`, ' | fold -w 1 | sort | paste -s)"
    assert_eq by-hand "$(ls /var/lib/emailsquire/cache)"
    assert_contains "$(< "$STATE_FILE")" state=tarball
}

# ---------------------------------------------------------------------------------------------------

after_restart() {
    answers_within 60
    assert_eq active "$(unit_states)"
    mail_works
    other_file_names
    nobody_gets_in
    no_secrets
}

# site NAME: enables the file that stdin has.
site() {
    cat > "/etc/apache2/sites-available/$1"
    a2ensite -q "$1"
}
reload_apache() {
    apache2ctl -t
    systemctl reload apache2
    sleep 1
}

# The names that certbot gives its files. The first one only leads to the second.
other_file_names() {
    echo '-- the console has a site with another name'
    local end files
    a2dissite -q emailsquire
    mv "$SITE_CONF" "$STATE_DIR/site"
    end="$(grep -n -m 1 '</VirtualHost>' "$STATE_DIR/site" | cut -d : -f 1)"
    head -n "$end" "$STATE_DIR/site" | site console.conf
    tail -n "+$((end + 1))" "$STATE_DIR/site" | site console-le-ssl.conf
    sed -i '/emailsquire.conf$/d' "$GENERATED"
    reload_apache
    finishes
    [[ ! -e "$SITE_CONF" && ! -L "$SITE_LINK" ]] || fail 'setup has added a second site'
    says /etc/apache2/sites-enabled/console-le-ssl.conf
    assert_not_contains "$OUT" "$SITE_CONF"
    changes_nothing finishes

    echo '-- it does not work, behind its list of addresses'
    files="$(< /etc/apache2/sites-available/console-le-ssl.conf)"
    sed -i 's#/run/php/emailsquire/fpm.sock#/run/php/emailsquire/gone.sock#' /etc/apache2/sites-available/console-le-ssl.conf
    reload_apache
    stops 1 run
    says 'Apache does not serve the console' console-le-ssl.conf
    assert_contains "$(< "$STATE_FILE")" state=setup-started
    printf '%s\n' "$files" > /etc/apache2/sites-available/console-le-ssl.conf
    reload_apache

    echo '-- one more site has the name'
    site zz-second.conf << TEXT
<VirtualHost *:443>
    ServerName $ADMIN_HOST
    SSLEngine on
    SSLCertificateFile $CERT_DIR/$ADMIN_HOST.crt
    SSLCertificateKeyFile $CERT_DIR/$ADMIN_HOST.key
</VirtualHost>
TEXT
    reload_apache
    stops 3 run
    says "$ADMIN_HOST is already used by another Apache site" zz-second.conf
    a2dissite -q zz-second
    rm /etc/apache2/sites-available/zz-second.conf
    reload_apache
    finishes
}

# The whole site is only for some addresses. Then setup cannot see the console, and says neither that it works nor
# that it does not.
nobody_gets_in() {
    echo '-- only some addresses get anything at all'
    local file=/etc/apache2/sites-available/console-le-ssl.conf
    sed -i -e '/<Location \/api\/v1\/auth\/>/,$d' -e 's#<Location /api/v1>#<Location />#' "$file"
    echo '</VirtualHost>' >> "$file"
    reload_apache
    assert_eq '403 403' "$(status_of /) $(status_of /api/v1/portal/me)"
    run
    assert_eq 0 "$RC"
    assert_not_contains "$OUT" "$DONE"
    says 'could not see the console' "$ADMIN_HOST" 'status 403'
    assert_contains "$(< "$STATE_FILE")" state=tarball
    says 'may refuse everybody' error.log
    changes_nothing run

    echo '-- everybody is refused, and the only list of addresses is for something else'
    cp -p "$file" "$STATE_DIR/closed"
    sed -i -e 's/Require ip .*/Require all granted/' \
        -e 's#^</VirtualHost>#<Location /server-status>\n    Require local\n</Location>\n&#' "$file"
    echo '<Location />
    Require all denied
</Location>' > /etc/apache2/conf-enabled/zz-closed.conf
    sed -i '/<Location \/>/,/<\/Location>/d' "$file"
    reload_apache
    assert_eq '403 403' "$(status_of /) $(status_of /api/v1/portal/me)"
    run
    assert_not_contains "$OUT" "$DONE"
    says 'may refuse everybody' error.log
    rm /etc/apache2/conf-enabled/zz-closed.conf
    cp -p "$STATE_DIR/closed" "$file"
    reload_apache

    echo '-- Apache may not read the release, which is a 403 as well'
    chmod 0700 "$RELEASE_DIR/public"
    stops 1 run
    says 'Apache does not serve the console'
    chmod 0755 "$RELEASE_DIR/public"

    echo '-- a 403 without such a list'
    # Apache has read another file than the one that is there now.
    sed -i 's/Require ip .*/Require all denied/' "$file"
    reload_apache
    sed -i 's/Require all denied/Require all granted/' "$file"
    stops 1 run
    says 'status 403' 'let that address in'
    reload_apache
    run
    assert_eq 0 "$RC"
    says "$DONE"
}

no_secrets() {
    local name secret place
    for place in "$PRINTED" "$LOG_FILE" "$STATE_DIR/processes"; do
        [[ -s "$place" ]] || fail "$place is empty"
        for name in APP_KEY DOVEADM_API_KEY; do
            secret="$(sed -n "s/^$name=//p" "$ENV_FILE")"
            secret="${secret#base64:}"
            [[ ${#secret} -ge 44 ]] || fail "$name is too short"
            if grep -qaF -e "$secret" -e "$(printf '%s' "$secret" | base64 -w 0)" "$place"; then fail "$name is in $place"; fi
        done
        if grep -qaF -e "$PASSWORD" -e 'pa ss#' "$place"; then fail "DB_PASSWORD is in $place"; fi
        if grep -qaF "$OWNERS_SECRET" "$place"; then fail "the owner's secret is in $place"; fi
    done
}

first_part() {
    installed_by_hand
    takes_over
}

run_parts first_part after_restart
