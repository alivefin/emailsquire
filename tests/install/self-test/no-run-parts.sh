#!/usr/bin/env bash
# Without run_parts nothing says that the scenario reached its end.
# expect: error: the scenario exited 0 before its last part was finished
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

assert_eq 1 1
