#!/usr/bin/env bash
# emailsquire-setup --upgrade on a server where v0.2.0 was installed by hand: what it refuses, a background job that
# is at work, and a restart of the server in the middle of the migration.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/serve-lib.sh
. "$(dirname "$0")/../serve-lib.sh"
# shellcheck source=tests/install/hand-install.sh
. "$(dirname "$0")/../hand-install.sh"
# shellcheck source=tests/install/upgrade-lib.sh
. "$(dirname "$0")/../upgrade-lib.sh"

JOB_DROP_IN=$UNITS/emailsquire-maildir.service.d/test.conf
MODULE=/opt/emailsquire-modules/example

# refuses TEXT...: the upgrade is refused with these texts, and the old version goes on as before. The new release's
# own directory and its caches may have been prepared.
whats_there() { snapshot | grep -vE '^(/opt/emailsquire/releases/v99|/var/lib/emailsquire/cache|/var/log/emailsquire-setup.log)'; }
refuses() {
    local before
    before="$(whats_there)"
    upgrade
    assert_eq 3 "$RC"
    says "$@"
    assert_same_snapshot "$before" "$(whats_there)"
    runs_on "$OLD_DIR"
}

never_set_up() {
    echo '-- there is no EmailSquire'
    local before
    RELEASE_DIR="$(extract_release v99.0.0 "$FIRST_PROBE")"
    before="$(snapshot)"
    upgrade
    assert_eq 3 "$RC"
    says 'run emailsquire-setup' "$RELEASE_DIR/scripts/emailsquire-setup"
    assert_same_snapshot "$before" "$(snapshot)"
}

refusals() {
    local before lacking
    echo '-- a dry run'
    before="$(snapshot)"
    run_setup --upgrade --dry-run
    assert_eq 0 "$RC"
    says 'from v0.2.0 to v99.0.0' "$FIRST_PROBE" 'This was a dry run: nothing was changed.'
    assert_same_snapshot "$before" "$(snapshot)"

    echo '-- the app may write in the directory of setup'"'"'s records, and has planted a link and a line for cron'
    chown emailsquire /var/lib/emailsquire
    runuser -u emailsquire -- ln -s /etc/cron.d/es-review /var/lib/emailsquire/state.new
    runuser -u emailsquire -- sh -c 'echo "* * * * * root id > /root/es-review-pwned" > /var/lib/emailsquire/state'
    refuses 'chown root /var/lib/emailsquire'
    chown root /var/lib/emailsquire
    refuses '/var/lib/emailsquire/state' 'rm /var/lib/emailsquire/state'
    rm /var/lib/emailsquire/state
    # The link stays: setup must not follow it.

    echo '-- somebody else has stopped EmailSquire for maintenance'
    touch "$MAINTENANCE"
    before="$(snapshot)"
    upgrade
    assert_eq 3 "$RC"
    says "$MAINTENANCE exists"
    assert_same_snapshot "$before" "$(snapshot)"
    rm "$MAINTENANCE"

    echo '-- an older release'
    RELEASE_DIR="$(extract_release v0.1.9)"
    refuses 'older than' v0.2.0
    rm -r "$RELEASE_DIR"
    RELEASE_DIR=/opt/emailsquire/releases/v99.0.0

    echo '-- no room for the copy of the database'
    install -d -m 0700 "$BACKUPS"
    mount -t tmpfs -o size=1m,mode=0700 none "$BACKUPS"
    refuses 'room' "$BACKUPS"
    umount "$BACKUPS"
    rmdir "$BACKUPS"

    echo '-- PHP lacks an extension, and a package is missing'
    phpdismod -v 8.4 -s cli intl
    refuses 'intl'
    phpenmod -v 8.4 -s cli intl
    dpkg --remove --force-depends php8.4-intl
    refuses 'apt-get install php8.4-intl'
    lacking="$(commands_after 'These packages are missing')"
    DEBIAN_FRONTEND=noninteractive bash -euc "$lacking -y"

    echo '-- a module that is not only root'"'"'s'
    install -d /opt/emailsquire-modules
    cp -R "$GUIDE_DIR/tests/fixtures/modules/example" "$MODULE"
    install -d "$MODULE/public"
    touch "$MODULE/public/entry.js" "$MODULE/public/entry.css"
    chown -R nobody "$MODULE"
    echo "EMAILSQUIRE_MODULES=$MODULE" >> "$ENV_FILE"
    refuses example not_root_owned 'v0.2.0 goes on running'
    [[ ! -e "$BACKUPS" ]] || fail 'there is a copy of the database'
    # From here on it is a good one, with a migration of its own.
    chown -R root:root "$MODULE"
    chmod -R go-w "$MODULE"

    echo '-- something that the new release finds wrong before anything is stopped'
    cp -p "$ENV_FILE" "$STATE_DIR/env"
    echo 'EMAILSQUIRE_REQUIRE_TWO_FACTOR=off' >> "$ENV_FILE"
    refuses 'EMAILSQUIRE_REQUIRE_TWO_FACTOR is off in production'
    cp -p "$STATE_DIR/env" "$ENV_FILE"
}

# A job that has begun is neither stopped nor interrupted by anything that the upgrade changes.
job_in_progress() {
    echo '-- a job is at work'
    local id
    systemctl disable --now emailsquire-maildir-purge.timer
    systemctl stop emailsquire-dkim.timer
    install -d "${JOB_DROP_IN%/*}"
    printf '[Service]\nExecStart=\nExecStart=/bin/sleep 20\n' > "$JOB_DROP_IN"
    systemctl daemon-reload
    systemctl start --no-block emailsquire-maildir.service
    within_seconds 5 sh -c '[ "$(systemctl show --property=ActiveState --value emailsquire-maildir.service)" = activating ]'
    id="$(systemctl show --property=InvocationID --value emailsquire-maildir.service)"
    add_row before-the-first@example.org
    start_watching
    upgrade
    stop_watching
    upgraded_to "$RELEASE_DIR"
    [[ ! -e /etc/cron.d/es-review && ! -L /var/lib/emailsquire/state.new ]] || fail 'setup has followed the planted link'
    says 'emailsquire-maildir.service'
    assert_eq success "$(systemctl show --property=Result --value emailsquire-maildir.service)"
    assert_eq '' "$(journalctl -q -o cat "_SYSTEMD_INVOCATION_ID=$id" | grep -i terminat || true)"
    assert_contains "$(journalctl -q -o cat "INVOCATION_ID=$id")" 'Finished emailsquire-maildir.service'
    rm "$JOB_DROP_IN"
    rmdir "${JOB_DROP_IN%/*}" 2> /dev/null || true
    systemctl daemon-reload
}

upgraded() {
    echo '-- after the upgrade'
    table_exists upgrade_probe || fail 'the migration did not run'
    app_can_read upgrade_probe
    app_can_read example_notes
    has_row before-the-first@example.org
    assert_eq 'disabled inactive' "$(states_of emailsquire-maildir-purge.timer)"
    assert_eq 'enabled inactive' "$(states_of emailsquire-dkim.timer)"
    says emailsquire-dkim.timer emailsquire-maildir-purge.timer
    assert_eq '0600 0700' "$(stat -c %04a "$BACKUPS/upgrade-v99.0.0/emailsquire.sql" "$BACKUPS/upgrade-v99.0.0" | paste -s -d ' ')"
    assert_contains "$(tail -n 1 "$BACKUPS/upgrade-v99.0.0/emailsquire.sql")" '-- Dump completed'
    # Nobody had changed them, so they are those of this release now. The guide of v0.2.0 had another php-fpm.conf.
    cmp "$RELEASE_DIR/deploy/systemd/emailsquire-queue.service" "$UNITS/emailsquire-queue.service"
    says '/etc/emailsquire/php-fpm.conf was changed on this server and is kept'
    echo '-- fail2ban starts without the directory of the log'
    rm -r /var/lib/emailsquire/storage/logs
    systemctl restart fail2ban
    within_seconds 30 fail2ban-client status emailsquire
    assert_contains "$(fail2ban-client status)" sshd
    assert_eq emailsquire "$(stat -c %U /var/lib/emailsquire/storage/logs/laravel.log)"
    signs_in
    assert_mail_works
    assert_modphp_works
    [[ -d "$OLD_DIR" ]] || fail 'the old release is gone'

    echo '-- the same release again'
    changes_nothing upgrade
    assert_eq 0 "$RC"
    says 'nothing to upgrade'
    echo '-- a normal run of it has nothing to do either'
    systemctl start emailsquire-dkim.timer
    run_setup --yes
    assert_eq 0 "$RC"
    changes_nothing run_setup --yes
    assert_eq 0 "$RC"
}

# The server goes down while MariaDB works on the second migration.
in_the_middle() {
    echo '-- the server restarts in the middle of the migration'
    add_row before-the-second@example.org
    RELEASE_DIR="$(extract_release v99.1.0 "$FIRST_PROBE" "$SECOND_PROBE")"
    probe sleep
    setsid "$RELEASE_DIR/scripts/emailsquire-setup" --upgrade < /dev/null &> "$STATE_DIR/stopped-run" &
    within_seconds 120 table_exists second_probe
    grep -qx migration=running "$STATE_FILE" || fail 'the state does not say that the migration runs'
    on_host restart
}

before_restart() {
    never_set_up
    install_old_release
    RELEASE_DIR=/opt/emailsquire/releases/v99.0.0
    refusals
    job_in_progress
    upgraded
    in_the_middle
}

after_restart() {
    local hash dump=$BACKUPS/upgrade-v99.1.0/emailsquire.sql
    RELEASE_DIR=/opt/emailsquire/releases/v99.1.0
    cat "$STATE_DIR/stopped-run" >> "$PRINTED"
    sleep 5
    is_off
    assert_mail_works
    assert_modphp_works
    table_exists second_probe || fail 'the table is not there, so this shows nothing'
    hash="$(sha256sum "$dump")"

    echo '-- a normal run says how it goes on'
    stops 3 run_setup --yes
    says "$RELEASE_DIR/scripts/emailsquire-setup --upgrade" /opt/emailsquire/releases/v99.0.0/scripts/emailsquire-setup
    is_off

    echo '-- the next run starts from the copy'
    probe ''
    follow 'try again'
    upgraded_to "$RELEASE_DIR"
    assert_eq "$hash" "$(sha256sum "$dump")"
    table_exists second_probe || fail 'the migration did not run'
    app_can_read second_probe
    has_row before-the-first@example.org
    has_row before-the-second@example.org
    assert_eq 'disabled inactive' "$(states_of emailsquire-maildir-purge.timer)"
    signs_in
    assert_mail_works
    assert_no_secrets "$PRINTED" "$LOG_FILE" "$STATE_DIR/processes"
}

run_parts before_restart after_restart
