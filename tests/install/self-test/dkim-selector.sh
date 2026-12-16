#!/usr/bin/env bash
# rspamd signs with a selector that was never published.
# expect: signed with 2026999999._domainkey.example.org, not with 2026010101._domainkey.example.org
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

wrong_selector() {
    cp -p /var/lib/rspamd/dkim/example.org.{2026010101,2026999999}.key
    sed -i 's/^example.org .*/example.org 2026999999/' /etc/rspamd/dkim_selectors.map
    systemctl restart rspamd
    assert_mail_works
}
run_parts wrong_selector
