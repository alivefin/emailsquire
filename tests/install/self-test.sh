#!/usr/bin/env bash
# Tests the install tests themselves: run.sh and lib.sh must notice what goes wrong.
# Usage: tests/install/self-test.sh
#
# Each file in tests/install/self-test/ is a scenario. All must end in FAIL except passes.sh, and what
# run.sh prints for one must contain the text of each of its `# expect: ` lines.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

status=0
problem() { printf 'self-test: %s\n' "$*" >&2; status=1; }

output="$(mktemp)"
trap 'rm -f "$output" "$output.case"' EXIT
code=0
SCENARIO_DIR=self-test tests/install/run.sh 2>&1 | tee "$output" || code="${PIPESTATUS[0]}"

[ "$code" -eq 1 ] || problem "run.sh exited with $code instead of 1"
failing=''
for file in tests/install/self-test/*.sh; do
    name="$(basename "$file" .sh)"
    result=FAIL
    if [ "$name" = passes ]; then result=PASS; else failing="$failing $name"; fi
    # The part of the output that belongs to this scenario.
    awk -v name="$name" '/^==> Scenario / { on = ($3 == name) } /^==> (FAILED|All passed):/ { on = 0 } on' "$output" > "$output.case"
    grep -q "^==> $result $name " "$output.case" || problem "$name did not end in $result"
    while IFS= read -r text; do
        grep -qF -e "$text" "$output.case" || problem "$name did not report: $text"
    done < <(sed -n 's/^# expect: //p' "$file")
done
[ "$(tail -n 1 "$output")" = "==> FAILED:$failing" ] || problem 'run.sh did not list exactly the failing scenarios at the end'

echo
if [ "$status" -eq 0 ]; then
    echo 'self-test: OK, every scenario ended as it should'
fi
exit "$status"
