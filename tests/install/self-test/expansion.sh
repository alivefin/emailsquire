#!/usr/bin/env bash
# An error in an expansion ends the "$(...)" it is in, without the ERR trap. The scenario must fail all the
# same. Parts make the first one likely: a variable of the part before is not set any more.
# expect: expansion.sh: line 14: log: unbound variable
# expect: expansion.sh: line 15: log: set log first
# expect: expansion.sh: line 16: 1 / 0: division by 0
# expect: the last line was reached
# expect: error: the scenario went on after an error that Bash reported
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

errors_in_expansions() {
    # shellcheck disable=SC2154 # unset on purpose
    assert_not_contains "$(cat "$log")" 'secret-password'
    assert_not_contains "$(cat "${log:?set log first}")" 'secret-password'
    assert_eq '' "$(printf '%s' "$((1 / 0))")"
    echo 'the last line was reached'
}
run_parts errors_in_expansions
