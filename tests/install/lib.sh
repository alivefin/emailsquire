#!/usr/bin/env bash
# Helpers for the install scenarios in tests/install/scenarios/. They run as root inside a container of
# docker/install-host; tests/install/run.sh starts it and runs them.
#
# A scenario starts with
#
#     #!/usr/bin/env bash
#     # shellcheck source=tests/install/lib.sh
#     . "$(dirname "$0")/../lib.sh"
#
# which turns on strict error handling and waits until the server's services answer. The checks are in a
# function, and the last line runs it:
#
#     dry_run() {
#         delete_john
#         before="$(snapshot)"
#         setup --dry-run
#         assert_eq 0 "$RC"
#         assert_contains "$OUT" 'dkim_signing.conf'
#         assert_same_snapshot "$before" "$(snapshot)"
#     }
#     run_parts dry_run
#
# The first check or command that fails ends the scenario and names its line. Bash goes on after a failure
# in "$(...)" used as an argument, but the scenario still fails at the end: lib.sh records failed
# commands, and run.sh looks for Bash's own error messages, such as "unbound variable". So handle a
# command that may fail, in the background too: `command || RC=$?` or `if command; then`. A failed
# assert or `fail` always counts, even when its exit code is handled.
# Not noticed in "$(...)" used as an argument: a bare `exit N`, and a Bash error whose message is
# redirected, as in "$({ cat "$unset"; } 2>&1)". Assign to a variable first (x="$(...)"): then any failure
# ends the scenario.
#
# A container cannot restart itself, so a scenario that needs a restart is split into several such
# functions, its parts. Each one ends with `on_host restart`, except the last. run.sh restarts the
# container after a part and then starts the scenario again with the next one:
#
#     before_restart() { echo value > "$STATE_DIR/note"; on_host restart; }
#     after_restart() { assert_eq value "$(cat "$STATE_DIR/note")"; }
#     run_parts before_restart after_restart
#
#  - Every part is a new shell: variables are gone. Keep what the next part needs in $STATE_DIR. A
#    restart empties /tmp and /run.
#  - The restart happens while programs the part left in the background still run, as on a real server.
#    Start those with their output redirected to a file: run.sh stops listening when the part ends.
#  - The journal is kept, but `journalctl -b` shows all of it: a container has the host's boot id.
#
# The server: domains example.org and example.net, mailboxes john@example.org (still with the guide's
# published password, summersun) and mary@example.org (marys-own-password), a DKIM key for each domain,
# a webmail stand-in under mod_php at https://mail.example.test, and no EmailSquire. certbot is always a
# stand-in, and no name of Let's Encrypt leads anywhere: see $CERTBOT.

set -Eeuo pipefail
shopt -s inherit_errexit

# run.sh reads failed, finished and host-action in it.
STATE_DIR=/var/lib/emailsquire-install-test
TEST_DIR=/srv/emailsquire-test
RELEASE_ARCHIVE="$(echo "$TEST_DIR"/release/emailsquire-*.tar.gz)"

# The names setup is run with, and the image's self-signed certificates (with .key beside each .crt):
# admin.example.test.crt for the console, mail.example.test.crt for the webmail stand-in.
ADMIN_HOST=admin.example.test
MAIL_HOST=mail.example.test
ADMIN_EMAIL=mary@example.org
CERT_DIR=/etc/ssl/emailsquire-test
# The selector the image signs example.org with. Its DNS record is in $TEST_DIR/dkim.
DKIM_SELECTOR=2026010101

mkdir -p "$STATE_DIR"

# ---------------------------------------------------------------------------------------------------
# Failing

# Shows a failure, and records it for run.sh.
report_failure() { printf 'FAIL %s\n' "$*" | tee -a "$STATE_DIR/failed" >&2; }

# Ends the scenario. Names the line of the scenario, not the one in this file.
fail() {
    local i
    for ((i = 1; i < ${#BASH_SOURCE[@]} - 1; i++)); do
        [[ "${BASH_SOURCE[i]}" == */lib.sh ]] || break
    done
    report_failure "${BASH_SOURCE[i]##*/}:${BASH_LINENO[i - 1]}: $*"
    exit 1
}
# The same for a command that fails without an assertion. Every shell around it reports it as well.
trap 'report_failure "${BASH_SOURCE[0]##*/}:$LINENO: exit code $? from: $BASH_COMMAND"' ERR

indent() { sed 's/^/    | /'; }

# assert_eq EXPECTED ACTUAL
assert_eq() {
    [[ "$1" == "$2" ]] || fail "expected '$1', got '$2'"
}

# assert_contains TEXT PART: PART is plain text, not a pattern.
assert_contains() {
    [[ "$1" == *"$2"* ]] || fail "'$2' is missing from:"$'\n'"$(indent <<< "$1")"
}

# assert_not_contains TEXT PART
assert_not_contains() {
    [[ "$1" != *"$2"* ]] || fail "'$2' must not be in:"$'\n'"$(indent <<< "$1")"
}

# ---------------------------------------------------------------------------------------------------
# The server

# Quiet, because systemd itself may not answer yet right after a start.
is_active() { systemctl is-active --quiet "$1" 2> /dev/null; }
port_answers() { (exec 3<> "/dev/tcp/127.0.0.1/$1") 2> /dev/null; }

# Prints the services that do not answer yet. systemd calls some of them active before they listen, and
# others (postfix.service is one) although nothing runs, so each has to show that it works.
missing_services() {
    is_active mariadb && mariadb -e 'SELECT 1' &> /dev/null || echo mariadb
    is_active rspamd && port_answers 11332 || echo rspamd
    is_active dovecot && port_answers 143 && [[ -S /var/spool/postfix/private/dovecot-lmtp ]] || echo dovecot
    is_active postfix && port_answers 25 || echo postfix
    [[ -e "$APACHE_IS_DOWN" ]] || { is_active apache2 && port_answers 443; } || echo apache2
}

# A part that leaves Apache unable to start makes this file, so that the next one does not wait for it. That
# part removes it.
APACHE_IS_DOWN=$STATE_DIR/apache-is-down

# Waits until MariaDB, rspamd, Dovecot, Postfix and Apache answer. Sourcing this file does it already.
wait_for_services() {
    local deadline=$((SECONDS + 120)) missing
    while missing="$(missing_services)" && [[ -n "$missing" ]]; do
        if ((SECONDS >= deadline)); then
            # shellcheck disable=SC2086 # one argument for each service
            { systemctl status --no-pager --lines=15 $missing || true; } 2>&1 | indent >&2
            fail "not answering after 120 seconds: ${missing//$'\n'/, }"
        fi
        sleep 0.5
    done
}

# Deletes john@example.org, whose published password setup refuses.
delete_john() {
    mariadb mailserver -e "DELETE FROM virtual_users WHERE email = 'john@example.org'"
}

# No test may ask Let's Encrypt for anything, also not if setup has a mistake. So certbot is replaced for good,
# as dpkg-divert does it: neither unstub nor a restart nor an installation of the package brings the real one
# back. The stand-in runs the script $CERTBOT. Without that file nobody has expected a call, and the scenario fails.
CERTBOT=$STATE_DIR/certbot
replace_certbot() {
    if [[ -e /usr/bin/certbot.real ]]; then return 0; fi
    dpkg-divert --quiet --local --rename --divert /usr/bin/certbot.real --add /usr/bin/certbot
    chmod 0000 /usr/bin/certbot.real
    cat > /usr/bin/certbot <<TEXT
#!/bin/bash
# Its timer may run at any time.
if [[ " \$* " == *' renew '* ]]; then exit 0; fi
if [[ -e $CERTBOT ]]; then exec bash $CERTBOT "\$@"; fi
echo "FAIL certbot was called, and the scenario has not said what it does: \$*" | tee -a $STATE_DIR/failed >&2
exit 1
TEXT
    chmod 0755 /usr/bin/certbot
}

# stub PROGRAM [LINE...]: PROGRAM, a full path, is replaced by a script of these lines until unstub.
STUBS=()
stub() {
    local file="$STATE_DIR/stub-${1##*/}"
    { echo '#!/bin/bash'; printf '%s\n' "${@:2}"; } > "$file"
    chmod 0755 "$file"
    mount --bind "$file" "$1"
    STUBS+=("$1")
}
unstub() {
    umount "${STUBS[@]}"
    STUBS=()
}

# ---------------------------------------------------------------------------------------------------
# EmailSquire

# extract_release [VERSION [PROBE...]]: extracts the archive under /opt/emailsquire/releases/ and prints the
# directory. With VERSION, the same release pretends to be that version. Each PROBE gives it one more migration,
# a copy of fixtures/2099_01_01_000000_upgrade_probe.php under that name, such as 2099_01_01_000000_upgrade_probe.
# A release that is already there is left as it is, so a later part of a scenario can ask for its directory again.
extract_release() {
    local version dir probe
    version="${1:-$(tar -xzOf "$RELEASE_ARCHIVE" ./VERSION)}"
    dir="/opt/emailsquire/releases/$version"
    if [[ ! -d "$dir" ]]; then
        # No chown or chmod afterwards: the archive itself must have the right modes.
        install -d -o root -g root -m 0755 /opt/emailsquire /opt/emailsquire/releases "$dir"
        tar -xzf "$RELEASE_ARCHIVE" --no-same-owner -C "$dir"
        printf '%s\n' "$version" > "$dir/VERSION"
        for probe in "${@:2}"; do
            install -m 0644 "$TEST_DIR/install/fixtures/2099_01_01_000000_upgrade_probe.php" "$dir/database/migrations/$probe.php"
        done
    fi
    printf '%s\n' "$dir"
}

# What setup runs emailsquire-setup with, for a scenario that has to start it in another way.
SETUP_OPTIONS=(
    --yes --admin-host="$ADMIN_HOST" --mail-host="$MAIL_HOST" --admin-email="$ADMIN_EMAIL"
    --cert="$CERT_DIR/$ADMIN_HOST.crt" --key="$CERT_DIR/$ADMIN_HOST.key"
)

# setup [ARG...]: runs emailsquire-setup with --yes and the test names, without a terminal. ARGs come
# last. Its output, stdout and stderr together, is in $OUT and its exit code in $RC; a failure does not
# end the scenario. It runs from $RELEASE_DIR if that is set, else from extract_release's directory.
setup() {
    local dir="${RELEASE_DIR:-}"
    [[ -n "$dir" ]] || dir="$(extract_release '')"
    RC=0
    OUT="$("$dir/scripts/emailsquire-setup" "${SETUP_OPTIONS[@]}" "$@" < /dev/null 2>&1)" || RC=$?
    printf 'emailsquire-setup %s: exit code %s\n' "$*" "$RC"
    indent <<< "$OUT"
}

# reload_limit SECONDS: how long setup in $RELEASE_DIR waits until a service has shown that a reload took effect. It is
# a minute, which a scenario with a reload that does nothing need not wait for. Put the 60 back after it.
reload_limit() {
    sed -i "s/^RELOAD_LIMIT=[0-9]*/RELOAD_LIMIT=$1/" "$RELEASE_DIR/scripts/setup/lib.sh"
    grep -q "^RELOAD_LIMIT=$1 " "$RELEASE_DIR/scripts/setup/lib.sh" || fail 'setup has no such limit'
}

# ---------------------------------------------------------------------------------------------------
# Secrets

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

# assert_no_secrets FILE...: no secret of .env is in these files, also not encoded as Dovecot's API takes it.
assert_no_secrets() {
    local name secret place
    for name in APP_KEY DB_PASSWORD DOVEADM_API_KEY; do
        secret="$(sed -n "s/^$name=//p" /etc/emailsquire/.env)"
        secret="${secret#base64:}"
        [[ ${#secret} -ge 44 ]] || fail "$name is too short"
        for place in "$@"; do
            if grep -qaF -e "$secret" -e "$(printf '%s' "$secret" | base64 -w 0)" "$place"; then fail "$name is in $place"; fi
        done
    done
}

# ---------------------------------------------------------------------------------------------------
# What must keep working

# A message to mary@example.org arrives with a valid DKIM signature of the key the image came with.
assert_mail_works() {
    local record
    record="$(< "$TEST_DIR/dkim/example.org.$DKIM_SELECTOR.txt")"
    assert_mail_signed_with "$DKIM_SELECTOR" "$record"
}

# assert_mail_signed_with SELECTOR RECORD: the same for another key of example.org, for example one made
# in the console. RECORD is the text of its DNS record (v=DKIM1; k=rsa; p=...), as the console shows it.
# The message goes in over port 25 from 127.0.0.1, which rspamd counts as a local network, the only kind
# it signs for.
assert_mail_signed_with() {
    local selector="$1" record="$2" id file='' deadline out
    wait_for_services # a service that was just restarted may not listen yet
    id="install-test-$(date +%s%N)"
    out="$(swaks --tls --server 127.0.0.1 --from mary@example.org --to mary@example.org \
        --header "Subject: $id" --body 'A message of the install tests.' 2>&1)" \
        || fail "Postfix did not take the message:"$'\n'"$(indent <<< "$out")"
    deadline=$((SECONDS + 30))
    while [[ -z "$file" ]]; do
        file="$(grep -rlF "Subject: $id" /var/vmail/example.org/mary/Maildir/new 2> /dev/null || true)"
        if [[ -z "$file" ]] && ((SECONDS >= deadline)); then
            fail "the message to mary@example.org did not arrive in 30 seconds:"$'\n'"$(
                { postqueue -p; journalctl --no-pager -n 30 -u 'postfix*' -u dovecot -u rspamd; } 2>&1 | indent
            )"
        fi
        sleep 0.2
    done
    out="$(python3 "$TEST_DIR/install/dkim-verify.py" example.org "$selector" "$record" < "$file" 2>&1)" \
        || fail "$out; the message's headers:"$'\n'"$(sed '/^\r*$/,$d' "$file" | indent)"
}

# The webmail stand-in answers under its own name and certificate, and PHP runs inside Apache.
assert_modphp_works() {
    local sapi
    sapi="$(curl -sS --max-time 20 --cacert "$CERT_DIR/$MAIL_HOST.crt" --resolve "$MAIL_HOST:443:127.0.0.1" "https://$MAIL_HOST/" 2>&1)" \
        || fail "https://$MAIL_HOST/ does not answer: $sapi"
    assert_eq apache2handler "$sapi"
}

# ---------------------------------------------------------------------------------------------------
# Snapshots

# snapshot: prints what setup could have changed on the server, one line for each thing:
#  - every file under /etc, /usr/local, /opt/emailsquire, /var/lib/emailsquire and /var/lib/rspamd/dkim:
#    path, type, mode, owner, and a hash of the content or the target of a link
#  - type, mode and owner only of /var/vmail, /var/lib/rspamd, Postfix's private directory,
#    /var/backups/emailsquire and /var/log/emailsquire-setup.log
#  - the units that are enabled, disabled or masked, and those that are active or failed
#  - every database, table and column, a checksum of each table in mailserver, and SHOW GRANTS for every
#    database account
# Two calls print the same if nothing changed in between. What changes by itself is left out:
#  - /etc/hosts, /etc/hostname and /etc/resolv.conf: Docker writes them at every start
#  - what is inside EmailSquire's logs, caches, sessions and compiled views: the app writes them while it
#    runs (the directories themselves are in)
#  - what is inside /var/vmail, /var/lib/rspamd and Postfix's private directory: mail, rspamd's own data
#    and sockets
#  - the text of setup's log and the names of its backups: every run may add to them
#  - the rows of the app's tables: sessions, jobs and cache entries come and go
#  - whether a unit runs that has no [Install] section or that a timer starts: those come and go. That
#    they exist and how they are enabled is in
#  - the DKIM helper's lock file: its timer makes it at the first run, a minute after the start
# Times are left out as well, so a service that was only restarted does not show.
snapshot() {
    local whole=() single=() path units listed
    for path in /etc /usr/local /opt/emailsquire /var/lib/emailsquire /var/lib/rspamd/dkim; do
        if [[ -e "$path" ]]; then whole+=("$path"); fi
    done
    for path in /var/vmail /var/lib/rspamd /var/spool/postfix/private /var/backups/emailsquire \
        /var/log/emailsquire-setup.log; do
        if [[ -e "$path" || -L "$path" ]]; then single+=("$path"); fi
    done
    local skip=(
        '(' -path /etc/hosts -o -path /etc/hostname -o -path /etc/resolv.conf
        -o -path /var/lib/rspamd/dkim/.emailsquire-dkim.lock
        -o -path '/var/lib/emailsquire/cache/*/*'
        -o -path '/var/lib/emailsquire/storage/logs/*'
        -o -path '/var/lib/emailsquire/storage/framework/cache/*'
        -o -path '/var/lib/emailsquire/storage/framework/sessions/*'
        -o -path '/var/lib/emailsquire/storage/framework/views/*' ')' -prune
    )
    {
        find "${whole[@]}" "${skip[@]}" -o -type f -print0 | xargs -0 sha256sum --zero | tr '\0' '\n'
        echo
        find "${whole[@]}" "${skip[@]}" -o -printf '%p\t%y\t%04m %u:%g\t%l\n'
    } | awk -F '\t' '
        !listing && $0 == "" { listing = 1; next }
        !listing { hash[substr($0, 67)] = substr($0, 1, 16); next }
        { print $1 "  " $2 " " $3 ($2 == "f" ? "  sha256 " hash[$1] : $2 == "l" ? "  -> " $4 : "") }
    ' | LC_ALL=C sort
    find "${single[@]}" -maxdepth 0 -printf '%p  %y %04m %u:%g\n'

    systemctl list-unit-files --no-legend --plain --type=service,socket,timer,path \
        | awk '{ print "unit " $1 "  " $2 }' | LC_ALL=C sort
    listed="$(systemctl list-units --all --no-legend --plain --type=service,socket,timer,path | awk '{ print $1 }')"
    mapfile -t units <<< "$listed"
    systemctl show --property=Id,UnitFileState,ActiveState,TriggeredBy -- "${units[@]}" | awk -F = '
        function unit() {
            if ((active == "active" || active == "failed") && state != "static" && by !~ /\.timer/) print "unit " id "  " active
            id = active = state = by = ""
        }
        $1 == "Id" { id = $2 } $1 == "ActiveState" { active = $2 }
        $1 == "UnitFileState" { state = $2 } $1 == "TriggeredBy" { by = $2 }
        $0 == "" { unit() } END { unit() }
    ' | LC_ALL=C sort

    mariadb -NB <<'SQL' | LC_ALL=C sort
SELECT CONCAT('database ', SCHEMA_NAME, '  ', DEFAULT_COLLATION_NAME) FROM information_schema.SCHEMATA
 WHERE SCHEMA_NAME NOT IN ('mysql', 'sys', 'information_schema', 'performance_schema');
SELECT CONCAT('table ', TABLE_SCHEMA, '.', TABLE_NAME, '  ', TABLE_TYPE) FROM information_schema.TABLES
 WHERE TABLE_SCHEMA NOT IN ('mysql', 'sys', 'information_schema', 'performance_schema');
SELECT CONCAT('column ', TABLE_SCHEMA, '.', TABLE_NAME, '.', COLUMN_NAME, '  ',
              CONCAT_WS(' ', COLUMN_TYPE, IF(IS_NULLABLE = 'NO', 'not null', 'null'),
                        NULLIF(COLUMN_KEY, ''), NULLIF(EXTRA, ''), CONCAT('default ', COLUMN_DEFAULT)))
  FROM information_schema.COLUMNS
 WHERE TABLE_SCHEMA NOT IN ('mysql', 'sys', 'information_schema', 'performance_schema');
SQL
    mariadb -NBe "SELECT CONCAT('CHECKSUM TABLE mailserver.\`', TABLE_NAME, '\` EXTENDED;') FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = 'mailserver' AND TABLE_TYPE = 'BASE TABLE'" \
        | mariadb -NB | awk -F '\t' '{ print "rows " $1 "  checksum " $2 }' | LC_ALL=C sort
    mariadb -NBe "SELECT CONCAT('SHOW GRANTS FOR ', QUOTE(User), '@', QUOTE(Host), ';') FROM mysql.user WHERE is_role = 'N'" \
        | mariadb -NB | sed 's/^/grant  /' | LC_ALL=C sort
}

# assert_same_snapshot BEFORE AFTER: shows the lines that differ, - as before and + as after.
assert_same_snapshot() {
    local difference
    [[ -n "$1" && -n "$2" ]] || fail 'a snapshot is empty'
    if [[ "$1" != "$2" ]]; then
        # diff itself exits 1 here.
        difference="$(diff -U0 <(printf '%s\n' "$1") <(printf '%s\n' "$2") \
            | sed -E '/^(---|\+\+\+|@@)/d' | LC_ALL=C sort -s -k1.2,2 | indent)" || true
        fail "the server changed:"$'\n'"$difference"
    fi
}

# ---------------------------------------------------------------------------------------------------
# Parts

parts_left=0

# run_parts NAME...: the last line of every scenario. Runs the part whose turn it is (run.sh counts them
# in $PART) and records when the last one has finished: run.sh does not accept a scenario without that.
run_parts() {
    local part="${PART:-1}" name
    ((part <= $#)) || fail "there is no part $part"
    name="${!part}"
    parts_left=$(($# - part))
    printf -- '--- %s\n' "$name"
    "$name"
    ((parts_left == 0)) || fail "$name must end with on_host, because another part follows it"
    touch "$STATE_DIR/finished"
}

# on_host ACTION: ends this part; run.sh does ACTION on the host and then runs the next part. The only
# action so far is `restart`, which shuts the container down cleanly and starts it again. More can be
# added to host_action in run.sh.
on_host() {
    ((parts_left > 0)) || fail "on_host needs a part after this one: see run_parts"
    printf '%s\n' "$1" > "$STATE_DIR/host-action"
    exit 0
}

replace_certbot
wait_for_services
