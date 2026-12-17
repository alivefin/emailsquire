#!/usr/bin/env bash
# shellcheck disable=SC2034 # the scenarios use the variables
# What the upgrade scenarios share. Source it after lib.sh, serve-lib.sh and hand-install.sh, inside the container.

MAINTENANCE=/var/lib/emailsquire/maintenance
BACKUPS=/var/backups/emailsquire
CURRENT=/opt/emailsquire/current
UNITS=/etc/systemd/system
OLD_DIR=/opt/emailsquire/releases/v0.2.0
FIRST_PROBE=2099_01_01_000000_upgrade_probe
SECOND_PROBE=2099_01_02_000000_second_probe
# What every run of setup printed.
PRINTED=$STATE_DIR/printed

# v0.2.0 itself, installed with its guide, with an administrator.
install_old_release() {
    delete_john
    hand_install "$(old_archive)" v0.2.0
    set_admin_password
    signs_in
    [[ ! -e "$STATE_FILE" && ! -e "$RELEASE_DIR/VERSION" && ! -e "$RELEASE_DIR/scripts/emailsquire-setup" ]] || fail 'this is not v0.2.0'
}

# The setup of RELEASE_DIR with --upgrade, with the output kept for the check for secrets.
upgrade() {
    run_setup --upgrade
    printf '%s\n' "$OUT" >> "$PRINTED"
}
# runs_on DIRECTORY: EmailSquire runs wholly on this release, and nothing is left of an upgrade.
runs_on() {
    assert_eq "$1" "$(realpath "$CURRENT")"
    [[ ! -e "$MAINTENANCE" ]] || fail 'the marker is still there'
    [[ ! -e "$STATE_FILE" ]] || assert_not_contains "$(< "$STATE_FILE")" upgrade
    within_seconds 10 console_answers_401
    assert_console_works
}
console_answers_401() { [[ "$(status_of /api/v1/me)" == 401 ]]; }
upgraded_to() {
    assert_eq 0 "$RC"
    says "EmailSquire now runs the release ${1##*/}"
    runs_on "$1"
    grep -qx state=tarball "$STATE_FILE" || fail "the state is not tarball"
    grep -qx "version=${1##*/}" "$STATE_FILE" || fail "the state does not have the version"
}

# is_off [STATUS]: the console and everything that EmailSquire does by itself. STATUS is what Apache answers, which is not
# 503 if `current` leads nowhere.
active_units() { (systemctl is-active "${OUR_UNITS[@]}" || true) | grep -c '^active$' || true; }
is_off() {
    [[ -e "$MAINTENANCE" ]] || fail 'there is no marker'
    grep -qx state=upgrading "$STATE_FILE" || fail 'the state is not upgrading'
    assert_eq 0 "$(active_units)"
    assert_eq "${1:-503}" "$(status_of /api/v1/me)"
}

# A row that exists only since the old release ran last.
add_row() { mariadb emailsquire -e "INSERT INTO password_reset_tokens (email, token, created_at) VALUES ('$1', 'x', NOW())"; }
has_row() { assert_eq 1 "$(mariadb -NBe "SELECT COUNT(*) FROM emailsquire.password_reset_tokens WHERE email = '$1'")"; }
table_exists() { [[ "$(mariadb -NBe "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'emailsquire' AND TABLE_NAME = '$1'")" == 1 ]]; }
probe() { if [[ -n "$1" ]]; then echo "$1" > "$STATE_DIR/probe"; else rm -f "$STATE_DIR/probe"; fi; }

# The commands that setup has printed under the line that contains TEXT, as they are.
commands_after() {
    text="$1" awk '!found { found = index($0, ENVIRON["text"]); next } /^    / { print substr($0, 5); some = 1; next } some { exit }' <<< "$OUT"
}

# follow TEXT: does what setup has printed under that line, as a person does who copies it. Sets OUT and RC.
follow() {
    local commands
    commands="$(commands_after "$1")"
    [[ -n "$commands" ]] || fail "no commands after '$1'"
    paste_in "$commands"
}
# paste_in COMMANDS: the same for commands that were copied earlier.
paste_in() {
    echo "-- following the advice:"
    indent <<< "$1"
    RC=0
    OUT="$(cd /root && env -i PATH="$PATH" HOME=/root TERM=dumb bash -c "$1" < /dev/null 2>&1)" || RC=$?
    indent <<< "$OUT"
    printf '%s\n' "$OUT" >> "$PRINTED"
}

# app_can_read TABLE: the app of the release in use, as its user.
app_can_read() {
    (cd / && runuser -u emailsquire -- php -r "
        require '$CURRENT/vendor/autoload.php';
        \$app = require '$CURRENT/bootstrap/app.php';
        \$app->make(Illuminate\\Contracts\\Console\\Kernel::class)->bootstrap();
        echo Illuminate\\Support\\Facades\\DB::table('$1')->count();") > /dev/null || fail "the app cannot read $1"
}
