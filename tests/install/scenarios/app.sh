#!/usr/bin/env bash
# Installs the app itself: packages, user, directories, links, .env, database and caches. The first run is
# killed in the middle of the migration, so that the later ones have something to repair. What setup does
# after these steps is tested in other scenarios, so the exit code of a whole run is not checked here.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

ENV_FILE=/etc/emailsquire/.env
STATE_FILE=/var/lib/emailsquire/state
LOG_FILE=/var/log/emailsquire-setup.log
APP_DIR=/var/lib/emailsquire
TRASH_DIR=/var/vmail/.emailsquire-trash
# Root's own. Links that another user planted lead here, and setup must not follow them.
VICTIM=/srv/victim
# What every run of setup printed.
PRINTED=$STATE_DIR/printed

# ---------------------------------------------------------------------------------------------------
# Helpers

# Collects the arguments and the environment of every process, every 50 ms, until stop_watching.
start_watching() {
    python3 - "$STATE_DIR/processes" &> "$STATE_DIR/watcher" <<'PY' &
import os, signal, sys, time
running = True
def stop(*_):
    global running
    running = False
signal.signal(signal.SIGTERM, stop)
seen = set()
while running:
    start = time.monotonic()
    for pid in filter(str.isdigit, os.listdir('/proc')):
        for name in ('cmdline', 'environ'):
            try:
                with open(f'/proc/{pid}/{name}', 'rb') as file:
                    seen.add(file.read().replace(b'\0', b' '))
            except OSError:
                pass
    time.sleep(max(0, 0.05 - (time.monotonic() - start)))
with open(sys.argv[1], 'wb') as file:
    file.write(b'\n'.join(seen))
PY
    WATCHER=$!
}
stop_watching() {
    kill "$WATCHER"
    wait "$WATCHER"
}

# run_setup: setup, with the output kept for the check for secrets.
run_setup() {
    # shellcheck disable=SC2119 # no more options than its own
    setup
    printf '%s\n' "$OUT" >> "$PRINTED"
    assert_not_contains "$OUT" 'stopped unexpectedly'
}

# went_through OUTPUT: the run did every step of this scenario and no step failed after them. The error that
# is left out says that setup cannot do the rest yet.
went_through() {
    assert_contains "$1" 'Building the view cache'
    assert_eq '' "$(grep '^error:' <<< "$1" | grep -v 'cannot finish the installation yet' || true)"
}

env_value() { sed -n "s/^$1=//p" "$ENV_FILE"; }

app_tables() {
    mariadb -NBe "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'emailsquire' ORDER BY 1"
}

# ---------------------------------------------------------------------------------------------------

# Kills setup and everything it started when the database has at least 4 tables and no more can be added.
killed_migration() {
    local setup_pid holder="$STATE_DIR/holder" deadline=$((SECONDS + 600)) code=0
    mariadb --unbuffered -NB &> "$holder" <<'SQL' &
SELECT CONNECTION_ID();
DELIMITER //
BEGIN NOT ATOMIC
    WHILE (SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'emailsquire') < 4 DO
        DO SLEEP(0.005);
    END WHILE;
END //
DELIMITER ;
FLUSH TABLES WITH READ LOCK;
SELECT 'locked';
DO SLEEP(1000);
SQL
    local holder_pid=$!
    setsid "$RELEASE_DIR/scripts/emailsquire-setup" "${SETUP_OPTIONS[@]}" < /dev/null &> "$STATE_DIR/first-run" &
    setup_pid=$!
    until grep -q locked "$holder"; do
        if ((SECONDS >= deadline)) || ! kill -0 "$setup_pid"; then
            fail "setup did not get as far as its migration:"$'\n'"$(indent < "$STATE_DIR/first-run")"
        fi
        sleep 0.05
    done
    kill -9 -- "-$setup_pid"
    wait "$setup_pid" || code=$?
    assert_eq 137 "$code"
    mariadb -e "KILL $(head -n 1 "$holder")"
    wait "$holder_pid" || true
    until [[ "$(mariadb -NBe "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE DB = 'emailsquire'")" == 0 ]]; do sleep 0.1; done

    cat "$STATE_DIR/first-run" >> "$PRINTED"
    assert_contains "$(< "$STATE_FILE")" migration=running
    assert_contains "$(< "$STATE_FILE")" schema_created=1
    assert_contains "$(app_tables)" users
    assert_not_contains "$(app_tables)" audit_log
}

# The next run may start over only if nothing can be lost.
keeps_the_tables() {
    local tables
    tables="$(app_tables)"
    stops() {
        run_setup
        assert_eq 1 "$RC"
        assert_contains "$OUT" "$1"
        assert_eq "$tables" "$(app_tables)"
        assert_eq "$ENV_BEFORE" "$(sha256sum "$ENV_FILE")"
    }
    mariadb emailsquire -e "SET sql_mode = ''; INSERT INTO users (email) VALUES ('someone@example.org')"
    sed -i '/^schema_created=/d' "$STATE_FILE"
    stops 'Nothing was removed'
    echo 'schema_created=1' >> "$STATE_FILE"
    stops 'already has an account'
    mariadb emailsquire -e 'DELETE FROM users'
    sed -i '/^schema_created=/d' "$STATE_FILE"
    stops 'did not create'
    echo 'schema_created=1' >> "$STATE_FILE"

    # There is no answer to how many rows `users` has.
    mariadb emailsquire -e 'RENAME TABLE users TO saved; CREATE TABLE gone (id INT); CREATE VIEW users AS SELECT * FROM gone; DROP TABLE gone'
    tables="$(app_tables)"
    stops 'MariaDB did not answer'
    mariadb emailsquire -e 'DROP VIEW users; RENAME TABLE saved TO users'
}

# What a run leaves behind when it is stopped between two commands, and links that the users planted who own
# the directories.
half_done() {
    local cache
    cache="$APP_DIR/cache/$(< "$RELEASE_DIR/VERSION")"
    install -d -m 0755 "$VICTIM"
    echo precious > "$VICTIM/file"
    rm "$RELEASE_DIR/storage" "$RELEASE_DIR/bootstrap/cache" /opt/emailsquire/current
    mv -T "$RELEASE_DIR/bootstrap/cache.dist" "$RELEASE_DIR/bootstrap/cache"
    ln -s /nowhere /opt/emailsquire/current.new
    echo 'APP_KEY=half' > "$ENV_FILE.new"
    echo 'half' > "$STATE_FILE.new"
    chown root:root /etc/emailsquire
    chmod 0755 "$APP_DIR/storage"
    runuser -u emailsquire -- bash -euc '
        rmdir "$1/storage/framework/views" "$1/storage/app/public"
        ln -s "$2" "$1/storage/app/public"
        ln -s "$2/new" "$3/events.php"
        echo "<?php return [" > "$3/config.php"' - "$APP_DIR" "$VICTIM" "$cache"

    # A server on which nobody has made a DKIM key yet.
    mv /var/lib/rspamd/dkim "$STATE_DIR/dkim"

    # Root would give the directory behind this one to vmail.
    rmdir "$TRASH_DIR"
    runuser -u vmail -- ln -s "$VICTIM" "$TRASH_DIR"
    run_setup
    assert_eq 1 "$RC"
    assert_contains "$OUT" "$TRASH_DIR is not a directory"
    rm "$TRASH_DIR"
}

# With names in the caller's environment that setup uses as well, which must not be handed on or obeyed.
completes() {
    APP_KEY=x DB_PASSWORD=x DOVEADM_API_KEY=x VALUES=x DB_MIGRATOR_SOCKET=/nowhere run_setup
    went_through "$OUT"
    assert_contains "$(< "$STATE_FILE")" migration=done
    assert_eq "$ENV_BEFORE" "$(sha256sum "$ENV_FILE")"
    assert_eq '' "$(find /etc/emailsquire /opt/emailsquire /var/lib/emailsquire -name '*.new')"
    assert_eq "root:root 755 $VICTIM
root:root 644 $VICTIM/file" "$(stat -c '%U:%G %a %n' "$VICTIM" "$VICTIM"/*)"
    mv "$STATE_DIR"/dkim/* /var/lib/rspamd/dkim/
}

installed() {
    local path want version
    version="$(< "$RELEASE_DIR/VERSION")"
    while read -r want path; do
        assert_eq "$want $path" "$(stat -c '%U:%G:%a %n' "$path")"
    done <<TEXT
root:emailsquire:640 $ENV_FILE
root:emailsquire:750 /etc/emailsquire
root:root:755 $APP_DIR
emailsquire:emailsquire:700 $APP_DIR/storage
emailsquire:emailsquire:700 $APP_DIR/storage/framework/views
emailsquire:emailsquire:700 $APP_DIR/cache
emailsquire:emailsquire:700 $APP_DIR/cache/$version
vmail:vmail:700 $TRASH_DIR
_rspamd:_rspamd:750 /var/lib/rspamd/dkim
root:_rspamd:770 /etc/rspamd/emailsquire
TEXT
    assert_eq '' "$(find "$APP_DIR/storage" "$APP_DIR/cache" ! -user emailsquire)"
    # The configuration cache has every secret of .env in it.
    for path in config routes-v7 events; do
        assert_eq 'emailsquire 0' "$(stat -c '%U %a' "$APP_DIR/cache/$version/$path.php" | sed 's/[0-7]00$/0/')"
    done
    assert_eq "$RELEASE_DIR" "$(readlink /opt/emailsquire/current)"
    assert_eq "$APP_DIR/storage" "$(readlink "$RELEASE_DIR/storage")"
    assert_eq "$APP_DIR/cache/$version" "$(readlink "$RELEASE_DIR/bootstrap/cache")"
    assert_eq "$ENV_FILE" "$(readlink "$RELEASE_DIR/.env")"

    assert_eq 32 "$(env_value APP_KEY | sed 's/^base64://' | base64 -d | wc -c)"
    [[ "$(env_value DB_PASSWORD)" =~ ^[0-9a-f]{48}$ ]] || fail 'DB_PASSWORD is not 48 hex characters'
    [[ "$(env_value DOVEADM_API_KEY)" =~ ^[0-9a-f]{64}$ ]] || fail 'DOVEADM_API_KEY is not 64 hex characters'
    assert_eq "https://$ADMIN_HOST" "$(env_value APP_URL)"
    assert_eq "emailsquire@$MAIL_HOST" "$(env_value EMAILSQUIRE_MAIL_FROM)"

    # With the account and the password of .env. 9 would mean that a migration is pending.
    (cd / && runuser -u emailsquire -- php "$RELEASE_DIR/artisan" migrate:status --pending=9) \
        || fail "the app cannot use its database, or a migration is pending"

    # The helpers sign in as their system user, without a password.
    for path in vmail _rspamd; do
        assert_eq 0 "$(cd / && runuser -u "$path" -- mariadb --no-defaults -NBe 'SELECT COUNT(*) FROM emailsquire.helper_tasks' 2>&1)"
        assert_eq "unix_socket " "$(mariadb -NBe "SELECT CONCAT(plugin, ' ', authentication_string) FROM mysql.user WHERE User = '$path' AND Host = 'localhost'")"
    done

    # The mail server's own packages are as they were, and PHP still runs inside Apache for the webmail.
    assert_eq '' "$(comm -23 "$STATE_DIR/packages" <(list_packages))"
    [[ ! -e /etc/apache2/conf-enabled/php8.4-fpm.conf ]] || fail "Debian's PHP-FPM was enabled in Apache"
    assert_modphp_works
    assert_mail_works
}
list_packages() { dpkg-query -W -f '${binary:Package} ${Version} ${Status}\n' | LC_ALL=C sort; }

# What setup starts as the app user must not reach root's terminal, log or lock.
app_is_kept_apart() {
    local log=/srv/probe.log
    cat > /srv/probe.php <<'PHP'
<?php
if ($terminal = @fopen('/dev/tty', 'w')) { fwrite($terminal, "on the terminal\n"); }
foreach (glob('/proc/self/fd/*') as $fd) { echo 'open: ', @readlink($fd), "\n"; }
echo @ftruncate(STDOUT, 0) ? "emptied\n" : "not emptied\n";
fwrite(STDERR, "to stderr\n");
exit(7);
PHP
    echo 'earlier lines' > "$log"
    # shellcheck disable=SC2016 # the inner shell expands it
    OUT="$(script -qec "bash -c 'set -Eeuo pipefail; RELEASE_DIR=$RELEASE_DIR; . $RELEASE_DIR/scripts/setup/lib.sh; take_lock
        code=0; as_app php /srv/probe.php >> $log 2> $log.stderr || code=\$?; echo code \$code'" /dev/null < /dev/null)"
    assert_contains "$OUT" 'code 7'
    assert_not_contains "$OUT" 'on the terminal'
    OUT="$(< "$log")"
    assert_contains "$OUT" 'earlier lines'
    assert_contains "$OUT" 'not emptied'
    assert_not_contains "$OUT" emailsquire-setup.lock
    assert_not_contains "$OUT" "$log"
    assert_not_contains "$OUT" /dev/pts
    assert_eq 'to stderr' "$(< "$log.stderr")"
}

# A process that the app leaves behind keeps its output open. Setup must not wait for it, must not lose
# anything that the command itself wrote, and must not stay locked by it after setup was killed.
app_leaves_a_process() {
    local log=/srv/left.log start library pid code leftover file
    library="set -Eeuo pipefail; RELEASE_DIR=$RELEASE_DIR; . $RELEASE_DIR/scripts/setup/lib.sh; take_lock"
    # shellcheck disable=SC2016 # the inner shells expand them
    for leftover in 'sleep 60 &' '(while :; do echo noise; echo noise >&2; done) &'; do
        start=$SECONDS
        OUT="$(bash -c "$library"'
            code=0; as_app bash -c "$1 seq 300000; seq 300000 >&2; printf end; printf end >&2; exit 7" > "$2" 2> "$2.stderr" || code=$?
            echo "code $code"' - "$leftover" "$log" < /dev/null)"
        assert_eq 'code 7' "$OUT"
        ((SECONDS - start < 20)) || fail "setup waited $((SECONDS - start)) seconds for: $leftover"
        # What the process itself printed stands anywhere between.
        for file in "$log" "$log.stderr"; do
            cmp <({ seq 300000; printf end; } | tr -d '\n') <(tr -d '\n' < "$file" | sed 's/noise//g') \
                || fail "$file is not what the command wrote, with: $leftover"
        done
        pkill -9 -u emailsquire || true
    done

    code=0
    bash -c "$library; echo locked; as_app sleep 60" > "$log" < /dev/null &
    pid=$!
    until grep -q locked "$log" && pgrep -u emailsquire -x sleep > /dev/null; do sleep 0.1; done
    kill -9 "$pid"
    wait "$pid" || code=$?
    assert_eq 137 "$code"
    flock -n /run/lock/emailsquire-setup.lock true || fail 'the lock is still held'
    pkill -9 -u emailsquire
}

# `bash -x` prints every command with its arguments.
second_run() {
    local before
    before="$(snapshot)"
    OUT="$(bash -x "$RELEASE_DIR/scripts/emailsquire-setup" "${SETUP_OPTIONS[@]}" < /dev/null 2>&1)" || true
    indent <<< "$OUT"
    printf '%s\n' "$OUT" >> "$PRINTED"
    went_through "$OUT"
    assert_same_snapshot "$before" "$(snapshot)"
}

no_secrets() {
    local name secret place
    # The places themselves have what they should have.
    assert_contains "$(tr -d '\0' < "$STATE_DIR/processes")" 'artisan migrate --database=migrator'
    grep -q 'emailsquire:grants\|privileges' "$LOG_FILE" || fail "$LOG_FILE has nothing about the run"
    for name in APP_KEY DB_PASSWORD DOVEADM_API_KEY; do
        secret="$(env_value "$name")"
        secret="${secret#base64:}"
        [[ ${#secret} -ge 44 ]] || fail "$name is too short"
        for place in "$PRINTED" "$LOG_FILE" "$STATE_DIR/processes"; do
            if grep -qaF -e "$secret" "$place"; then fail "$name is in $place"; fi
        done
    done
}

app() {
    RELEASE_DIR="$(extract_release)"
    delete_john
    list_packages > "$STATE_DIR/packages"
    start_watching
    local step
    for step in killed_migration keeps_the_tables half_done completes installed app_is_kept_apart app_leaves_a_process second_run; do
        printf -- '--- %s\n' "$step"
        "$step"
        ENV_BEFORE="$(sha256sum "$ENV_FILE")"
    done
    stop_watching
    no_secrets
}
run_parts app
