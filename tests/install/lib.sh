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
# which turns on strict error handling and waits until the server's services answer. After that it is a
# plain script: call the helpers below, and the first one that fails ends it with the line it was on.
#
#     delete_john
#     before="$(snapshot)"
#     setup --dry-run
#     assert_eq 0 "$RC"
#     assert_contains "$OUT" 'dkim_signing.conf'
#     assert_same_snapshot "$before" "$(snapshot)"
#
# A container cannot restart itself, so a scenario that needs a restart is split into parts. Each part
# is a function that ends with `on_host restart`, except the last one, and the last line of the
# scenario names them in order. run.sh restarts the container after a part and then starts the
# scenario again with the next one:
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
# a webmail stand-in under mod_php at https://mail.example.test, and no EmailSquire.

set -Eeuo pipefail
shopt -s inherit_errexit

STATE_DIR=/var/lib/emailsquire-install-test
RELEASE_ARCHIVE="$(echo /srv/emailsquire-test/release/emailsquire-*.tar.gz)"

# The names setup is run with, and the image's self-signed certificates (with .key beside each .crt):
# admin.example.test.crt for the console, mail.example.test.crt for the webmail stand-in.
ADMIN_HOST=admin.example.test
MAIL_HOST=mail.example.test
ADMIN_EMAIL=mary@example.org
CERT_DIR=/etc/ssl/emailsquire-test

mkdir -p "$STATE_DIR"

# ---------------------------------------------------------------------------------------------------
# Failing

# Ends the scenario. Names the line of the scenario, not the one in this file.
fail() {
    local i
    for ((i = 1; i < ${#BASH_SOURCE[@]} - 1; i++)); do
        [[ "${BASH_SOURCE[i]}" == */lib.sh ]] || break
    done
    printf 'FAIL %s:%s: %s\n' "${BASH_SOURCE[i]##*/}" "${BASH_LINENO[i - 1]}" "$*" >&2
    exit 1
}
# The same for a command that fails without an assertion. Every shell around it reports it as well.
trap 'printf "FAIL %s:%s: exit code %s from: %s\n" "${BASH_SOURCE[0]##*/}" "$LINENO" "$?" "$BASH_COMMAND" >&2' ERR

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
    is_active apache2 && port_answers 443 || echo apache2
}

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

# ---------------------------------------------------------------------------------------------------
# EmailSquire

# extract_release [VERSION]: extracts the archive under /opt/emailsquire/releases/ and prints the
# directory. With VERSION, the same release pretends to be that version. A release that is already there
# is left as it is, so a later part of a scenario can ask for its directory again.
extract_release() {
    local version dir
    version="${1:-$(tar -xzOf "$RELEASE_ARCHIVE" ./VERSION)}"
    dir="/opt/emailsquire/releases/$version"
    if [[ ! -d "$dir" ]]; then
        # No chown or chmod afterwards: the archive itself must have the right modes.
        install -d -o root -g root -m 0755 /opt/emailsquire /opt/emailsquire/releases "$dir"
        tar -xzf "$RELEASE_ARCHIVE" --no-same-owner -C "$dir"
        printf '%s\n' "$version" > "$dir/VERSION"
    fi
    printf '%s\n' "$dir"
}

# setup [ARG...]: runs emailsquire-setup with --yes and the test names, without a terminal. ARGs come
# last. Its output, stdout and stderr together, is in $OUT and its exit code in $RC; a failure does not
# end the scenario. It runs from $RELEASE_DIR if that is set, else from extract_release's directory.
setup() {
    local dir="${RELEASE_DIR:-}"
    [[ -n "$dir" ]] || dir="$(extract_release '')"
    RC=0
    OUT="$("$dir/scripts/emailsquire-setup" --yes --admin-host="$ADMIN_HOST" --mail-host="$MAIL_HOST" \
        --admin-email="$ADMIN_EMAIL" --cert="$CERT_DIR/$ADMIN_HOST.crt" --key="$CERT_DIR/$ADMIN_HOST.key" \
        "$@" < /dev/null 2>&1)" || RC=$?
    printf 'emailsquire-setup %s: exit code %s\n' "$*" "$RC"
    indent <<< "$OUT"
}

# ---------------------------------------------------------------------------------------------------
# What must keep working

# A message to mary@example.org arrives and carries a DKIM signature for example.org. It goes in over
# port 25 from 127.0.0.1, which rspamd counts as a local network, the only kind it signs for.
assert_mail_works() {
    local id file='' deadline out headers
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
    # One header per line, without white space.
    headers="$(awk '/^\r?$/ { exit } /^[ \t]/ { printf "%s", $0; next } { printf "\n%s", $0 }' "$file" | tr -d ' \t\r')"
    grep -iE '^DKIM-Signature:(.*;)?d=example\.org;' <<< "$headers" > /dev/null \
        || fail "the message arrived without a DKIM signature for example.org:"$'\n'"$(sed '/^\r*$/,$d' "$file" | indent)"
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
#  - every file under /etc, /opt/emailsquire, /var/lib/emailsquire and /var/lib/rspamd/dkim: path, type,
#    mode, owner, and a hash of the content or the target of a link
#  - the units that are enabled, disabled or masked, and those that are active or failed
#  - SHOW GRANTS for every database account
# Two calls print the same if nothing changed in between. What changes by itself is left out:
#  - /etc/hosts, /etc/hostname and /etc/resolv.conf: Docker writes them at every start
#  - what is inside EmailSquire's logs, caches, sessions and compiled views: the app writes them while it
#    runs (the directories themselves are in)
#  - whether a unit runs that has no [Install] section or that a timer starts: those come and go. That
#    they exist and how they are enabled is in
# Times are left out as well, so a service that was only restarted does not show.
snapshot() {
    local roots=() root
    for root in /etc /opt/emailsquire /var/lib/emailsquire /var/lib/rspamd/dkim; do
        if [[ -e "$root" ]]; then roots+=("$root"); fi
    done
    local skip=(
        '(' -path /etc/hosts -o -path /etc/hostname -o -path /etc/resolv.conf
        -o -path '/var/lib/emailsquire/cache/*/*'
        -o -path '/var/lib/emailsquire/storage/logs/*'
        -o -path '/var/lib/emailsquire/storage/framework/cache/*'
        -o -path '/var/lib/emailsquire/storage/framework/sessions/*'
        -o -path '/var/lib/emailsquire/storage/framework/views/*' ')' -prune
    )
    {
        find "${roots[@]}" "${skip[@]}" -o -type f -print0 | xargs -0 sha256sum --zero | tr '\0' '\n'
        echo
        find "${roots[@]}" "${skip[@]}" -o -printf '%p\t%y\t%04m %u:%g\t%l\n'
    } | awk -F '\t' '
        !listing && $0 == "" { listing = 1; next }
        !listing { hash[substr($0, 67)] = substr($0, 1, 16); next }
        { print $1 "  " $2 " " $3 ($2 == "f" ? "  sha256 " hash[$1] : $2 == "l" ? "  -> " $4 : "") }
    ' | LC_ALL=C sort

    systemctl list-unit-files --no-legend --plain --type=service,socket,timer,path \
        | awk '{ print "unit " $1 "  " $2 }' | LC_ALL=C sort
    local units
    mapfile -t units < <(systemctl list-units --all --no-legend --plain --type=service,socket,timer,path | awk '{ print $1 }')
    systemctl show --property=Id,UnitFileState,ActiveState,TriggeredBy -- "${units[@]}" | awk -F = '
        function unit() {
            if ((active == "active" || active == "failed") && state != "static" && by !~ /\.timer/) print "unit " id "  " active
            id = active = state = by = ""
        }
        $1 == "Id" { id = $2 } $1 == "ActiveState" { active = $2 }
        $1 == "UnitFileState" { state = $2 } $1 == "TriggeredBy" { by = $2 }
        $0 == "" { unit() } END { unit() }
    ' | LC_ALL=C sort

    mariadb -NBe "SELECT CONCAT('SHOW GRANTS FOR ', QUOTE(User), '@', QUOTE(Host), ';') FROM mysql.user WHERE is_role = 'N'" \
        | mariadb -NB | sed 's/^/grant  /' | LC_ALL=C sort
}

# assert_same_snapshot BEFORE AFTER: shows the lines that differ, - as before and + as after.
assert_same_snapshot() {
    local difference
    difference="$(diff -U0 <(printf '%s\n' "$1") <(printf '%s\n' "$2") | grep -vE '^(---|\+\+\+|@@)' || true)"
    [[ -z "$difference" ]] || fail "the server changed:"$'\n'"$(LC_ALL=C sort -s -k1.2,2 <<< "$difference" | indent)"
}

# ---------------------------------------------------------------------------------------------------
# Parts

parts_left=0

# run_parts NAME...: runs the part whose turn it is. run.sh counts them in $PART.
run_parts() {
    local part="${PART:-1}" name
    ((part <= $#)) || fail "there is no part $part"
    name="${!part}"
    parts_left=$(($# - part))
    printf -- '--- %s\n' "$name"
    "$name"
    ((parts_left == 0)) || fail "$name must end with on_host, because another part follows it"
}

# on_host ACTION: ends this part; run.sh does ACTION on the host and then runs the next part. The only
# action so far is `restart`, which shuts the container down cleanly and starts it again. More can be
# added to host_action in run.sh.
on_host() {
    ((parts_left > 0)) || fail "on_host needs a part after this one: see run_parts"
    printf '%s\n' "$1" > "$STATE_DIR/host-action"
    exit 0
}

wait_for_services
