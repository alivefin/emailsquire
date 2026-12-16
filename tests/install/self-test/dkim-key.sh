#!/usr/bin/env bash
# rspamd signs with another key than the one in DNS.
# expect: the DKIM signature does not match the record of 2026010101._domainkey.example.org
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

wrong_key() {
    key=/var/lib/rspamd/dkim/example.org.2026010101.key
    openssl genrsa -out "$key" 2048
    systemctl restart rspamd
    assert_mail_works
}
run_parts wrong_key
