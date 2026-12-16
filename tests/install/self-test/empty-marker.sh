#!/usr/bin/env bash
# With a full disk a failure is recorded as an empty file. It must count.
# expect: error: the scenario went on after a failure
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

full_disk() { : > "$STATE_DIR/failed"; }
run_parts full_disk
