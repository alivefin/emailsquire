#!/usr/bin/env bash
# shellcheck disable=SC2034 # the scenarios use the variables
# What fresh.sh, serve-failures.sh and certificates.sh share. Source it after lib.sh, inside the container.

ENV_FILE=/etc/emailsquire/.env
CONF_FILE=/etc/emailsquire/setup.conf
STATE_FILE=/var/lib/emailsquire/state
LOG_FILE=/var/log/emailsquire-setup.log
PENDING=/var/lib/emailsquire/pending
SITE_CONF=/etc/apache2/sites-available/emailsquire.conf
SITE_LINK=/etc/apache2/sites-enabled/emailsquire.conf
TIMERS=(emailsquire-dkim.timer emailsquire-maildir.timer emailsquire-maildir-purge.timer emailsquire-schedule.timer)
OUR_UNITS=(emailsquire-fpm.service emailsquire-queue.service "${TIMERS[@]}")
DONE='EmailSquire is installed and answers at https://'
# Without --cert and --key.
CERTBOT_OPTIONS=("${SETUP_OPTIONS[@]:0:4}")
LIVE_DIR=/etc/letsencrypt/live/$ADMIN_HOST
CERTS=$STATE_DIR/certs
# The certificates that the console may have.
CA_FILE="$CERT_DIR/$ADMIN_HOST.crt"
# An address that visitors could use. Apache may have other sites on 127.0.0.1.
OWN_ADDRESS="$(hostname -I | awk '{ print $1 }')"

# in_terminal ANSWERS ARG...: emailsquire-setup with only these ARGs in a terminal, where ANSWERS are typed. Sets
# OUT and RC, as setup does.
in_terminal() {
    local answers="$1" command
    shift
    printf -v command '%q ' "$RELEASE_DIR/scripts/emailsquire-setup" "$@"
    RC=0
    OUT="$(printf '%b' "$answers" | timeout 600 script -qec "$command" /dev/null 2>&1)" || RC=$?
    OUT="${OUT//$'\r'/}"
    printf 'in a terminal, emailsquire-setup %s: exit code %s\n' "$*" "$RC"
    indent <<< "$OUT"
}

# within_seconds SECONDS COMMAND...: it succeeds within that time.
within_seconds() {
    local deadline=$((SECONDS + $1))
    shift
    until "$@" &> /dev/null; do
        ((SECONDS < deadline)) || fail "not within the time: $*"
        sleep 0.2
    done
}

# says TEXT...: each text is in the output.
says() {
    local text
    for text in "$@"; do assert_contains "$OUT" "$text"; done
}

# console PATH [CURL-OPTION...]: asks the console as a visitor would, and checks its certificate.
console() {
    curl -q -sS --max-time 30 --noproxy '*' --cacert "$CA_FILE" --resolve "$ADMIN_HOST:443:$OWN_ADDRESS" \
        "${@:2}" "https://$ADMIN_HOST$1"
}
status_of() { console "$1" -o /dev/null -w '%{http_code}'; }

assert_console_works() {
    assert_contains "$(console /api/v1/me -w ' %{http_code} %{content_type}')" '"code":"unauthenticated"'
    assert_eq '401 application/problem+json' "$(console /api/v1/me -o /dev/null -w '%{http_code} %{content_type}')"
}
# Nobody gets the console, under its own name either.
assert_not_served() {
    local answer
    answer="$(curl -q -sk --max-time 30 --noproxy '*' --resolve "$ADMIN_HOST:443:$OWN_ADDRESS" "https://$ADMIN_HOST/api/v1/me" 2>&1)" || true
    assert_not_contains "$answer" unauthenticated
    [[ ! -e "$SITE_LINK" && ! -L "$SITE_LINK" ]] || fail "$SITE_LINK is there"
}

# post PATH BODY: as the browser does it. Prints the status.
post() {
    local jar="$STATE_DIR/cookies" csrf
    console /api/v1/auth/csrf -o /dev/null -c "$jar" -b "$jar"
    csrf="$(awk '$6 == "XSRF-TOKEN" { print $7 }' "$jar" | python3 -c 'import sys, urllib.parse; print(urllib.parse.unquote(sys.stdin.read().strip()))')"
    console "$1" -b "$jar" -c "$jar" -o "$STATE_DIR/answer" -w '%{http_code}' -H "X-XSRF-TOKEN: $csrf" -H "Origin: https://$ADMIN_HOST" \
        -H 'Accept: application/json' -H 'Content-Type: application/json' --data "$2"
}

# The links of the setup command in OUT, one on each line.
links() { grep -oE 'https://[^ ]+/setup/[^ ]+' <<< "$OUT" || true; }

enabled_modules() { (cd /etc/apache2/mods-enabled && ls); }

# What must not change if nothing is restarted or reloaded: the main processes with their start times, Apache's
# pid file, which it writes at every reload, and the workers of rspamd.
running_state() {
    systemctl show --property=Id,MainPID,ActiveEnterTimestampMonotonic,UnitFileState mariadb postfix dovecot rspamd apache2 \
        fail2ban php8.4-fpm "${OUR_UNITS[@]}"
    stat -c 'apache %i %.Y' /run/apache2/apache2.pid
    pgrep -f '^rspamd: (normal|controller|rspamd_proxy) process'
}
# And what systemd has done to services since the cursor. Those that a timer starts come and go.
journal_end() { journalctl -q -n 0 --show-cursor | sed -n 's/^-- cursor: //p'; }
service_changes() {
    journalctl --sync
    journalctl -q -o cat --after-cursor="$1" | grep -E '^(Reloading|Reloaded|Starting|Started|Stopping|Stopped|Restart)' \
        | grep -vE 'emailsquire-(dkim|maildir|maildir-purge|schedule)\.service|(logrotate|certbot|apt|phpsessionclean|man-db|dpkg|e2scrub|fstrim|systemd)' || true
}

# changes_nothing COMMAND...: no file, unit or database, and no service was restarted or reloaded.
changes_nothing() {
    local before state end
    # The first run of this helper, a minute after the installation, makes its lock file.
    if [[ ! -e /var/lib/rspamd/dkim/.emailsquire-dkim.lock ]]; then systemctl start emailsquire-dkim.service 2> /dev/null || true; fi
    before="$(snapshot)"
    state="$(running_state)"
    end="$(journal_end)"
    "$@"
    assert_same_snapshot "$before" "$(snapshot)"
    assert_eq "$state" "$(running_state)"
    assert_eq '' "$(service_changes "$end")"
}

# ---------------------------------------------------------------------------------------------------
# Runs of setup that are meant to fail, and certificates

# run_setup ARG...: without a terminal and with only these ARGs.
run_setup() {
    RC=0
    OUT="$("$RELEASE_DIR/scripts/emailsquire-setup" "$@" < /dev/null 2>&1)" || RC=$?
    printf 'emailsquire-setup %s: exit code %s\n' "$*" "$RC"
    indent <<< "$OUT"
    assert_not_contains "$OUT" 'stopped unexpectedly'
}
# stops CODE COMMAND...: the run ends with this exit code and does not say that it has finished.
stops() {
    "${@:2}"
    assert_eq "$1" "$RC"
    assert_not_contains "$OUT" "$DONE"
}
completes() {
    "$@"
    assert_eq 0 "$RC"
    says "$DONE"
    [[ ! -e "$PENDING" ]] || fail 'there is a pending change'
    assert_console_works
}

# make_cert FILE NAME [OPTION...]: FILE.crt and FILE.key, self-signed.
make_cert() {
    openssl req -x509 -newkey rsa:2048 -noenc -subj "/CN=$2" -addext "subjectAltName=DNS:$2" \
        -keyout "$CERTS/$1.key" -out "$CERTS/$1.crt" "${@:3}" 2> /dev/null
}
in_days() { date -u -d "$1" +%Y%m%d%H%M%SZ; }

# certbot_does WHAT [CERT]: what the stand-in does from now on; it hands out $CERTS/CERT, or "good". It notes how
# it was called, and whether it has the terminal and setup's lock. Like the real one (4.0.0) for `certonly --apache`, it
# notes Apache as the installer, which it reloads after each renewal.
certbot_does() {
    printf 'what=" %s " cert=%s S=%s LIVE=%s\n' "$1" "$CERTS/${2:-good}" "$STATE_DIR" "$LIVE_DIR" > "$CERTBOT"
    cat >> "$CERTBOT" <<'TEXT'
echo "$*" >> $S/certbot-calls
ls -l /proc/$$/fd > $S/certbot-files
[[ -t 0 && -t 1 ]] && echo yes > $S/certbot-terminal || echo no > $S/certbot-terminal
if [[ "$what" == *" asks "* ]]; then read -rp "Do you agree to the terms? " answer; echo "$answer" > $S/certbot-answer; fi
if [[ "$what" == *" fails "* ]]; then echo "Some challenges have failed." >&2; exit 1; fi
apache2ctl -t || exit 1
mkdir -p $LIVE; cp $cert.crt $LIVE/fullchain.pem; cp $cert.key $LIVE/privkey.pem
mkdir -p /etc/letsencrypt/renewal
cat > /etc/letsencrypt/renewal/${LIVE##*/}.conf <<END
# renew_before_expiry = 30 days
version = 4.0.0
archive_dir = /etc/letsencrypt/archive/${LIVE##*/}
cert = $LIVE/cert.pem
privkey = $LIVE/privkey.pem
chain = $LIVE/chain.pem
fullchain = $LIVE/fullchain.pem

# Options used in the renewal process
[renewalparams]
account = 00000000000000000000000000000000
authenticator = apache
installer = apache
server = https://acme-v02.api.letsencrypt.org/directory
key_type = ecdsa
END
if [[ "$what" == *" stops-postfix "* ]]; then postfix stop; fi
TEXT
}
certbot_calls() { if [[ -e "$STATE_DIR/certbot-calls" ]]; then wc -l < "$STATE_DIR/certbot-calls"; else echo 0; fi; }

# reload_with COMMAND: what `systemctl reload apache2` does from now on, also after a restart.
reload_with() {
    install -d /etc/systemd/system/apache2.service.d
    printf '[Service]\nExecReload=\nExecReload=%s\n' "$1" > /etc/systemd/system/apache2.service.d/test.conf
    systemctl daemon-reload
}
reload_normally() {
    rm -r /etc/systemd/system/apache2.service.d
    systemctl daemon-reload
}

# library COMMANDS: runs them in a shell that has the functions of setup. Sets OUT and RC.
library() {
    RC=0
    OUT="$(bash -c "set -Eeuo pipefail; shopt -s inherit_errexit; RELEASE_DIR=$RELEASE_DIR; DRY_RUN=no ASSUME_YES=yes
        for part in lib preflight steps serve upgrade; do . $RELEASE_DIR/scripts/setup/\$part.sh; done
        ADMIN_HOST=$ADMIN_HOST MAIL_HOST=$MAIL_HOST ADMIN_EMAIL=$ADMIN_EMAIL; trap leave EXIT
        $1" 2>&1)" || RC=$?
    indent <<< "$OUT"
}

# ---------------------------------------------------------------------------------------------------
# Mail of a deleted mailbox

TRASH_DIR=/var/vmail/.emailsquire-trash
PURGE=emailsquire-maildir-purge.timer
PURGE_SERVICE=emailsquire-maildir-purge.service
# Deleted for good as soon as the timer for it starts: it is older than 30 days.
ARCHIVE=$TRASH_DIR/example.org/anna-20260101000000

make_archive() {
    # shellcheck disable=SC2016 # the inner shell expands it
    (cd / && runuser -u vmail -- bash -euc 'umask 077; mkdir -p "$1/cur"; echo precious > "$1/cur/mail"' - "$ARCHIVE")
}
# The helper that deletes needs a moment.
archive_is_there() {
    sleep 2
    [[ -e "$ARCHIVE/cur/mail" ]] || fail "the archived mail is gone:"$'\n'"$(journalctl -q -o cat -u emailsquire-maildir-purge)"
}
# As if the timer had last run three days ago, so that it catches up as soon as it starts.
purge_is_due() {
    install -d /var/lib/systemd/timers
    touch -d '3 days ago' "/var/lib/systemd/timers/stamp-$PURGE"
}

purge_is_not_due() {
    install -d /var/lib/systemd/timers
    touch "/var/lib/systemd/timers/stamp-$PURGE"
}

state_of() { systemctl is-enabled "$1" || true; }
states_of() { printf '%s %s' "$(state_of "$1")" "$(systemctl is-active "$1" || true)"; }

# killed_when_it_says TEXT ARG...: setup with these ARGs is killed as soon as it has printed TEXT.
killed_when_it_says() {
    local pid code=0
    setsid "$RELEASE_DIR/scripts/emailsquire-setup" "${@:2}" < /dev/null &> "$STATE_DIR/killed-run" &
    pid=$!
    until grep -q "$1" "$STATE_DIR/killed-run"; do
        kill -0 "$pid" || fail "$(< "$STATE_DIR/killed-run")"
        sleep 0.02
    done
    kill -9 -- "-$pid"
    wait "$pid" 2> /dev/null || code=$?
    assert_eq 137 "$code"
}
