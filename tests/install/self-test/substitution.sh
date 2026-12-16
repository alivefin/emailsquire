#!/usr/bin/env bash
# Bash goes on after a failure in "$(...)" used as an argument; the scenario must fail all the same.
# expect: substitution.sh:10: exit code 1 from: cat /var/log/no-such.log
# expect: substitution.sh:11: exit code 1 from: systemctl --no-such-option
# expect: error: the scenario went on after a failure
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

failures_in_arguments() {
    assert_not_contains "$(cat /var/log/no-such.log)" 'secret-password'
    assert_eq '' "$(systemctl --no-such-option)"
    echo 'the last line was reached'
}
run_parts failures_in_arguments
