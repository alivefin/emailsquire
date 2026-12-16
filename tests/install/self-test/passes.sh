#!/usr/bin/env bash
# What must not count as a failure: a command whose exit code is handled, a background job that was killed,
# a Bash error in the output of a script under test, and mail signed with the key that the caller names.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

handled() {
    false || RC=$?
    assert_eq 1 "$RC"
    if value="$(cat /no-such-file 2> /dev/null)"; then fail "read $value"; fi
    sleep 60 &
    kill -9 "$!"
    wait "$!" || RC=$?
    assert_eq 137 "$RC"
    echo '/opt/emailsquire/releases/v1/scripts/emailsquire-setup: line 7: x: unbound variable'

    key=/var/lib/rspamd/dkim/example.org.new.key
    openssl genrsa -out "$key" 2048
    chown _rspamd "$key"
    sed -i 's/^example.org .*/example.org new/' /etc/rspamd/dkim_selectors.map
    systemctl restart rspamd
    assert_mail_signed_with new "v=DKIM1; k=rsa; p=$(openssl rsa -in "$key" -pubout -outform DER | base64 -w0)"
}
run_parts handled
