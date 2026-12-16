#!/usr/bin/env bash
# A part that exits 0 too early must not pass, and the next part must not be forgotten.
# expect: error: the scenario exited 0 before its last part was finished
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

first() { exit 0; }
second() { echo 'never reached'; }
run_parts first second
