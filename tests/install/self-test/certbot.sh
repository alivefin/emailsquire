#!/usr/bin/env bash
# certbot is called although the scenario has no stand-in for it, and what it says is thrown away.
# expect: FAIL certbot was called, and the scenario has not said what it does: certonly -d example.org
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

calls() {
    stub /usr/bin/stty 'exit 0'
    unstub
    certbot certonly -d example.org &> /dev/null || true
}

run_parts calls
