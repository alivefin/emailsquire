#!/usr/bin/env bash
# Tests the command-line client (clients/agent/emailsquire/scripts/emailsquire) against a stub of the API
# on this computer. Needs PHP, curl and jq. The client runs in the Bash that runs this file:
#
#   tests/client/run.sh              the first Bash in PATH
#   /bin/bash tests/client/run.sh    Bash 3.2 on macOS
#
# A curl that comes first in PATH notes the arguments and the environment it got and then runs the real one.
# shellcheck disable=SC2016 # the quoted $ belong to jq, PHP, the curl below and hostile arguments
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
client="$repo_root/clients/agent/emailsquire/scripts/emailsquire"
token=esq_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-_9Zz
other_token=esq_BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
api=/api/v1/token

# The settings of whoever runs this must not decide the result.
unset EMAILSQUIRE_CONFIG_DIR http_proxy https_proxy all_proxy no_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY

work="$(mktemp -d)"
server=''
cleanup() {
    if [ -n "$server" ]; then
        kill "$server" 2> /dev/null || true
        wait "$server" 2> /dev/null || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir "$work/bin" "$work/home" "$work/stub" "$work/tmp"
export HOME="$work/home" TMPDIR="$work/tmp" CALLS="$work/calls" REAL_CURL
REAL_CURL="$(command -v curl)"
printf '%s\n' '#!/bin/bash' \
    '{ echo "call: $*"; env; } >> "$CALLS"' \
    'exec "$REAL_CURL" "$@"' > "$work/bin/curl"
chmod +x "$work/bin/curl"
export PATH="$work/bin:$PATH"
: > "$CALLS"
: > "$work/printed"

# ---------------------------------------------------------------------------------------------------
# The stub

for _ in 1 2 3 4 5; do
    port="$(php -n -r '$s = stream_socket_server("tcp://127.0.0.1:0"); echo explode(":", stream_socket_get_name($s, false))[1];')"
    STUB_DIR="$work/stub" php -n -S "127.0.0.1:$port" "$repo_root/tests/client/stub-server.php" > "$work/server.log" 2>&1 &
    server=$!
    for _ in $(seq 50); do
        # Ours answered only if it is still running: another program may have taken the port first.
        if "$REAL_CURL" -q -s -o /dev/null "http://127.0.0.1:$port/" && kill -0 "$server" 2> /dev/null; then break 2; fi
        kill -0 "$server" 2> /dev/null || break
        sleep 0.1
    done
    kill "$server" 2> /dev/null || true
    server=''
done
if [ -z "$server" ]; then
    cat "$work/server.log" >&2
    echo 'error: the stub server did not start' >&2
    exit 1
fi
url="http://127.0.0.1:$port"

# ---------------------------------------------------------------------------------------------------
# Helpers

passed=0
failed=0
name=''
ok() { passed=$((passed + 1)); }
bad() {
    failed=$((failed + 1))
    printf 'FAIL %s: %s\n' "$name" "$1"
    sed 's/^/     stderr: /' "$work/err"
}

# test_case NAME: starts a test with nothing sent, the default answer and a saved token.
test_case() {
    name="$1"
    rm -rf "$work/stub/answer.json" "$work/config"
    : > "$work/stub/requests"
    : > "$work/err"
    export EMAILSQUIRE_CONFIG_DIR="$work/config"
    save "url=$url" "token=$token"
}
save() {
    mkdir -p "$work/config"
    chmod 700 "$work/config"
    printf '%s\n' "$@" > "$work/config/credentials"
    chmod 600 "$work/config/credentials"
}
# answer STATUS BODY [NAME VALUE]...: what the stub answers from now on.
answer() {
    jq -n --arg status "$1" --arg body "$2" '{status: ($status | tonumber), body: $body, headers: ([$ARGS.positional as $a
        | range(0; $a | length; 2) | {($a[.]): $a[. + 1]}] | add // {})}' --args "${@:3}" > "$work/stub/answer.json"
}
problem=(Content-Type application/problem+json)

# run ARGUMENT...: runs the client. What it is given on stdin comes from $input.
input=''
run() { run_with "$BASH" "$@"; }
# run_with SHELL ARGUMENT...: the same with another command, given as words, to start the client.
run_with() {
    before="$(grep -c '^call: ' "$CALLS" || true)"
    : > "$work/stub/requests"
    code=0
    printf '%s' "$input" > "$work/in"
    # shellcheck disable=SC2086 # its words
    $1 "$client" "${@:2}" < "$work/in" > "$work/out" 2> "$work/err" || code=$?
    cat "$work/out" "$work/err" >> "$work/printed"
}
exits() { if [ "$code" -eq "$1" ]; then ok; else bad "exit code $code instead of $1"; fi; }
# sent FILTER...: exactly one request arrived, and each jq filter is true for it.
sent() {
    local filter
    if [ "$(wc -l < "$work/stub/requests")" -ne 1 ]; then bad "$(wc -l < "$work/stub/requests") requests instead of 1"; return; fi
    for filter in "$@"; do
        if jq -e "$filter" "$work/stub/requests" > /dev/null; then ok; else bad "not true: $filter, for $(cat "$work/stub/requests")"; fi
    done
}
# Nothing arrived at the stub, and curl was not even started: it could have gone to another server.
sent_nothing() {
    if [ -s "$work/stub/requests" ]; then bad "sent $(cat "$work/stub/requests")"; else ok; fi
    if [ "$(grep -c '^call: ' "$CALLS" || true)" -eq "$before" ]; then ok; else bad 'curl was started'; fi
}
printed() { if [ "$(cat "$work/out")" = "$1" ]; then ok; else bad "stdout is not '$1' but '$(cat "$work/out")'"; fi; }
complained() { if grep -qF -e "$1" "$work/err"; then ok; else bad "stderr does not contain '$1'"; fi; }
refused() { exits 2; sent_nothing; printed ''; if [ -s "$work/err" ]; then ok; else bad 'no message'; fi; }
is() { if [ "$1" = "$2" ]; then ok; else bad "'$1' instead of '$2'"; fi; }
# shellcheck disable=SC2012 # the files are ours, and stat differs between macOS and Linux
mode_of() { ls -ld "$1" | cut -c 1-10; }
saved() { is "$(cat "$work/config/credentials")" "$(printf 'url=%s\ntoken=%s' "$1" "$2")"; }

# ---------------------------------------------------------------------------------------------------
# Reading

test_case 'get sends the query, the token and GET'
run get domains q='a b+c'
exits 0
printed '{"ok": true}'
sent '.method == "GET"' ".path == \"$api/domains\"" '.query == {"q": "a b+c"}' ".token == \"$token\"" '.body == ""'

test_case 'get sends several values, and what looks like a file or an option as text'
run get audit-log per_page=5 user_email=@/etc/hosts q=@- -K=x 'cursor=a=b@c&d%20é'
exits 0
sent '.query == {"per_page": "5", "user_email": "@/etc/hosts", "q": "@-", "-K": "x", "cursor": "a=b@c&d%20é"}'

test_case 'get cannot send another method'
run get DELETE
sent '.method == "GET"' ".path == \"$api/DELETE\""
for method in POST PUT PATCH DELETE; do
    run get "$method" domains
    refused
    run get domains "$method"
    refused
done
run get --request DELETE domains
refused
run get -XDELETE
sent '.method == "GET"' ".path == \"$api/-XDELETE\""

test_case 'get refuses an argument that is not key=value'
for argument in 'q@/etc/hosts' 'q' '@/etc/hosts' '=x' '=@/etc/hosts' '' 'a b=c' 'a[]=c' 'q@/etc/hosts=x' $'q\nx=1' 'é=1'; do
    run get domains "$argument"
    refused
done

test_case 'self prints what the server says, unchanged'
answer 200 $'{ "name":"L\\u00e4ppäri",\n  "n": 12345678901234567890.10 }\n\n'
run self
exits 0
sent '.method == "GET"' ".path == \"$api/self\""
printf '{ "name":"L\\u00e4ppäri",\n  "n": 12345678901234567890.10 }\n\n' > "$work/expected"
if cmp -s "$work/expected" "$work/out"; then ok; else bad 'stdout differs from the answer'; fi

test_case 'the client can be started directly'
code=0
"$client" get domains > "$work/out" 2> "$work/err" || code=$?
exits 0
printed '{"ok": true}'

test_case 'paths that work'
for path in blocked-addresses/spam@example.net blocked-addresses/spam%40example.net domains/example.org/forwarding/a+b \
    domains/example.org/forwarding/o%27brien domains/example.org/forwarding/50%25 domains/example.org/mailboxes/first.last; do
    run get "$path"
    exits 0
    sent ".path == \"$api/$path\""
done

test_case 'paths that are refused'
for path in '' / /self self/ domains//x . ./self domains/. domains/./x .. ../me domains/../../me domains/..%2fme a..b \
    'self?x=1' 'self#x' http://example.org/ https://example.org file:///etc/hosts //example.org/x \
    %2e%2e/me domains/%2E%2E/me domains/%2e/x domains%2fx domains%2Fx domains%5cx 'domains\x' '..\me' \
    %252e%252e/me domains%252Fx domains%25252fx domains%5Cx %00 domains%0ax domains%0D%0Ax %7f %1F 'a b' $'a\tb' $'self\n' $'self\r' $'a\001b' \
    50% %4 %zz %4g 'x{1,2}' 'x[1-3]' 'é' 'a"b' '$(id)' '`id`' 'a;b' 'a|b' '*'; do
    run get "$path"
    refused
    run write POST "$path"
    refused
done

# ---------------------------------------------------------------------------------------------------
# Writing

test_case 'write sends the method and the body'
body='{"targets": ["@/etc/hosts", "ä\u00e4\ud83d\ude00\"\\\n\u0000%20 $(id)"], "n": {"a": [1, 2.5, -3e2, {}, [], null, false]}}'
for method in POST PUT PATCH DELETE; do
    run write "$method" domains/example.org/forwarding/sales "$body"
    exits 0
    printed '{"ok": true}'
    sent ".method == \"$method\"" ".path == \"$api/domains/example.org/forwarding/sales\"" '.type == "application/json"' ".token == \"$token\""
    sent .valid
    is "$(jq -S '.body | fromjson' "$work/stub/requests")" "$(printf '%s' "$body" | jq -S .)"
    run write "$method" blocked-addresses/spam@example.net
    exits 0
    sent ".method == \"$method\"" '.body == ""'
done

run write PATCH domains/example.org/settings '{}'
sent '.body == "{}"' .valid

test_case 'write sends nothing that only jq takes for JSON'
for json in '{"a":01}' '{"a":.5}' '{"a":+1}' '{"a":1.}' '{"a":-01}' $'\xef\xbb\xbf{"a":1}' $'{"a":"\xff"}' $'{"a":"x\ny"}' $'{"a":"\t"}' \
    '{"a":"\ud800"}' $'{"a":"\x7f"}' '{"a":1,}' '{"a":1E+2}'; do
    run write PATCH domains/example.org/settings "$json"
    if [ "$code" -eq 2 ]; then sent_nothing; else exits 0; sent .valid; fi
done

test_case 'write refuses text that would arrive damaged'
# jq puts U+FFFD in place of a byte that is not UTF-8 and of half a surrogate pair.
replacement=$'\xef\xbf\xbd'
for json in $'{"a":"Anna \xff"}' $'{"a":"\xe4iti"}' $'{"a":"\xc3"}' $'{"a":"\xe2\x82"}' $'{"a":"\xc0\xaf"}' $'{"a":"\xed\xa0\x80"}' $'{"a":"\xf4\x90\x80\x80"}' \
    $'{"\xff":1}' "{\"a\":\"$replacement\""$',"b":"\xff"}' $'{"a":"\xff'"$replacement\"}" \
    '{"a":"\ud800"}' '{"a":"\udc00"}' '{"a":"\uDBFFx"}' '{"a":"\uDfFf"}' '{"a":"\ud83d\ud83d\ude00"}' '{"a":"\ud83d\n\ude00"}' '{"a":"\ude00\ud83d"}' \
    '{"a":"\ud83d\\\ude00"}' '{"a":"\\\udc00"}' '{"\udc00":1}' '{"a":{"b":["\udc00"]}}' "{\"a\":\"$replacement\\udc00\"}" '{"a":"\ufffd\udc00"}'; do
    run write PATCH domains/example.org/mailboxes/anna "$json"
    refused
    complained 'UTF-8'
done

test_case 'write sends text that only looks damaged'
long="$(printf 'xä€😀%.0s' $(seq 3000))"
for json in "{\"a\":\"$replacement\"}" '{"a":"\ufffd"}' '{"a":"\ud83d\ude00\uD83D\uDE00"}' '{"a":"\\udc00 \\\\ud800"}' '{"a":"\\\ud83d\ude00"}' '{"a":"\ud7ff\ue000"}' \
    "{\"a\":\"$long\"}"$'\n\n'; do
    run write PATCH domains/example.org/mailboxes/anna "$json"
    exits 0
    sent .valid
    is "$(jq -S '.body | fromjson' "$work/stub/requests")" "$(printf '%s' "$json" | jq -S .)"
done

test_case 'write refuses what is not a known method'
for method in GET HEAD OPTIONS TRACE post Put '' ' POST' 'POST ' $'POST\n' '*' '-X' PURGE; do
    run write "$method" domains '{}'
    refused
done

test_case 'write refuses what is not one JSON object'
for json in '' ' ' '{' '{"a":1} {"b":2}' '{"a":1}{' '@/etc/hosts' '@-' '-' 'targets=x' "{'a': 1}" '[]' '"x"' 1 null true '{"a": nan}' \
    '{"a": [NaN]}' '{"a": Infinity}' '{"a": {"b": -Infinity}}' '{"a": 1e999}'; do
    run write PUT domains/example.org/forwarding/sales "$json"
    refused
done

test_case 'a 204 prints nothing'
answer 204 ''
run write DELETE blocked-addresses/spam@example.net
exits 0
printed ''
is "$(cat "$work/err")" ''

test_case 'an answer that is not JSON is an error'
answer 200 '<html>Sign in to the hotel</html>' Content-Type text/html
run get domains
exits 1
printed ''
complained 'http_200: '
if grep -q hotel "$work/err"; then bad 'the body was printed'; else ok; fi
for json in '' nan '{"a":Infinity}' '{} {}' '{'; do
    answer 200 "$json"
    run get domains
    exits 1
    printed ''
    complained 'http_200: '
done

test_case 'an answer without end'
for size in 11000000 3000000; do
    # Without a Content-Length, so that curl has to count.
    printf '{"status": 422, "size": %s, "body": "{\\"code\\":\\"too_long\\",\\"detail\\":\\"", "headers": {"Content-Type": "application/problem+json"}}' \
        "$size" > "$work/stub/answer.json"
    run get domains
    exits 1
    if [ "$(wc -c < "$work/err")" -lt 1200 ]; then ok; else bad 'the message is too long'; fi
    if [ "$size" -gt 10485760 ]; then complained 'connection_failed: '; else complained 'http_422: '; fi
done

test_case 'a long detail is cut'
answer 422 "{\"code\":\"too_long\",\"detail\":\"$(printf 'ä%.0s' $(seq 5000))\"}" "${problem[@]}"
run get domains
exits 1
complained 'too_long: ää'
if [ "$(wc -c < "$work/err")" -lt 2100 ] && jq -Rse 'contains("\ufffd") | not' "$work/err" > /dev/null; then ok; else bad 'not cut, or in the middle of a letter'; fi

# ---------------------------------------------------------------------------------------------------
# Errors

test_case 'a problem is printed as code and detail'
answer 403 '{"title":"Forbidden","status":403,"detail":"The token lacks the ability mailboxes.","code":"token_ability"}' "${problem[@]}"
run write POST domains/example.org/mailboxes '{}'
exits 1
printed ''
is "$(cat "$work/err")" 'token_ability: The token lacks the ability mailboxes.'
sent '.method == "POST"'

test_case 'a problem without a detail'
answer 404 '{"title":"Not Found","status":404,"code":"not_found"}' "${problem[@]}"
run get domains/example.com/settings
exits 1
is "$(cat "$work/err")" 'not_found: Not Found'

test_case 'a problem names the fields that were wrong'
answer 422 '{"title":"The given data was invalid.","code":"validation_failed","errors":{"targets.0":["Not an address.","Too long."],"note":["Required."]}}' "${problem[@]}"
run write PUT domains/example.org/forwarding/sales '{"targets":["x"]}'
exits 1
is "$(cat "$work/err")" 'validation_failed: The given data was invalid. targets.0: Not an address. Too long. note: Required.'

test_case 'a gateway error without a problem'
answer 502 '<html><h1>Bad gateway</h1></html>' Content-Type text/html
run get domains
exits 1
printed ''
complained 'http_502: '
if grep -q '<h1>' "$work/err"; then bad 'the body was printed'; else ok; fi

test_case 'an error body that only looks like a problem'
for type in text/html application/json; do
    answer 500 '{"code":"secret_code","detail":"secret detail"}' Content-Type "$type"
    run get domains
    exits 1
    complained 'http_500: '
    if grep -q secret "$work/err"; then bad 'the body was printed'; else ok; fi
done
for json in '' 'not json' '{"code":"a","detail":"b"}{"code":"c","detail":"d"}' '{"code":"a","detail":nan}' '[]' '"x"' '{}' '{"code":["x"],"detail":{"a":1},"errors":7}' '{"code":"No Code\n"}' '{"errors":{"a":{"b":1}}}'; do
    answer 500 "$json" "${problem[@]}"
    run get domains
    exits 1
    complained 'http_500: '
    is "$(wc -l < "$work/err" | tr -d ' ')" 1
done

test_case 'the type of a problem in capitals'
answer 403 '{"code":"token_ability","detail":"No."}' Content-Type 'Application/Problem+JSON; charset=utf-8'
run get domains
is "$(cat "$work/err")" 'token_ability: No.'

test_case 'a write that failed on the server may have changed something'
for status in 200 500 502 504 403 302; do
    answer "$status" '<html></html>' Content-Type text/html
    run write POST domains '{}'
    exits 1
    case "$status" in
        2* | 5*) complained "http_$status: "; complained 'may have been made' ;;
        *) if grep -q 'may have' "$work/err"; then bad 'warns about a change that was refused'; else ok; fi ;;
    esac
    run get domains
    if grep -q 'may have' "$work/err"; then bad 'a read warns about a change'; else ok; fi
done
answer 500 '{"code":"server_error","detail":"Oops."}' "${problem[@]}"
run write POST domains '{}'
complained 'server_error: Oops. The change may have been made'

test_case 'a redirect is not followed'
for status in 301 302 307 308; do
    answer "$status" '' Location "$url$api/elsewhere"
    run get domains
    exits 1
    printed ''
    complained "http_$status: "
    sent ".path == \"$api/domains\""
done

test_case 'a 429 names the time to wait and is not repeated'
answer 429 '{"title":"Too Many Requests","detail":"Slow down.","code":"too_many_requests"}' "${problem[@]}" Retry-After 37
run get domains
exits 1
is "$(cat "$work/err")" 'too_many_requests: Slow down. Try again in 37 seconds.'
sent '.method == "GET"'
answer 429 '{"title":"Too Many Requests","detail":"Slow down.","code":"too_many_requests"}' "${problem[@]}" Retry-After $'x\033[31m'
run get domains
is "$(cat "$work/err")" 'too_many_requests: Slow down.'
answer 429 'x' Content-Type text/plain Retry-After 5
run get domains
complained 'Try again in 5 seconds.'

test_case 'text from the server cannot steer the terminal'
answer 422 '{"code":"bad_\u001b[31m","detail":"a\u001b]0;x\u0007b\nc\rd\u009be\u202ef\u007fg\u061ch ä"}' "${problem[@]}"
run get domains
exits 1
is "$(cat "$work/err")" 'http_422: a ]0;x b c d e f g h ä'

test_case 'headers that are not UTF-8'
answer 500 '{"code":"server_error","detail":"Oops."}' Content-Type 'application/problem+json; x=%FF' X-Other '%FF%FE' Retry-After 5
run_with "env -u LC_ALL LANG=en_US.UTF-8 $BASH" get domains
exits 1
is "$(cat "$work/err")" 'server_error: Oops. Try again in 5 seconds.'

test_case 'a problem that repeats the token'
answer 500 "{\"code\":\"server_error\",\"detail\":\"No $token here.\"}" "${problem[@]}"
run get domains
is "$(cat "$work/err")" 'server_error: No [token] here.'

test_case 'a token where the message is cut'
# Cut first, the message would end in the middle of the token, and that part would no longer look like one.
for before_it in 940 960 975; do
    answer 500 "{\"code\":\"server_error\",\"detail\":\"$(printf 'x%.0s' $(seq "$before_it"))$token$(printf 'y%.0s' $(seq 100))\"}" "${problem[@]}"
    run get domains
    exits 1
    complained 'x[token]y'
    is "$(wc -c < "$work/err" | tr -d ' ')" 1001
    if grep -qF esq_ "$work/err"; then bad 'a part of the token was printed'; else ok; fi
done

test_case 'the server is not there'
save "url=http://127.0.0.1:1" "token=$token"
run get domains
exits 1
printed ''
complained 'connection_failed: '
if grep -q 'may have' "$work/err"; then bad 'a read warns about a change'; else ok; fi
run write POST domains '{}'
exits 1
complained 'may have'

# ---------------------------------------------------------------------------------------------------
# The user's environment

test_case "curl's own configuration is not used"
printf '%s\n' 'request = DELETE' 'header = "X-Extra: 1"' 'location' > "$HOME/.curlrc"
CURL_HOME="$HOME" run get domains
sent '.method == "GET"' '.extra == null'
rm "$HOME/.curlrc"
calls="$(grep -c '^call: ' "$CALLS")"
is "$(grep -c '^call: -q ' "$CALLS")" "$calls"

test_case 'a token for this computer does not go to a proxy'
http_proxy=http://127.0.0.1:1 ALL_PROXY=http://127.0.0.1:1 run get domains
exits 0

test_case 'options of the shell and variables with the same names'
# Every word of the client as an exported variable: one it uses itself would be exported with its new value.
names=(REPLY=x)
while IFS= read -r variable; do names+=("$variable=x"); done < <(grep -oE '[A-Za-z_]+' "$client" | sort -u \
    | grep -vxE 'PATH|HOME|TMPDIR|LC_ALL|IFS|EMAILSQUIRE_CONFIG_DIR|_')
printf '%s\n%s\n' "$url" "$token" > "$work/in"
# The programs that the client starts, each noting its arguments and environment first.
mkdir "$work/spy"
for program in cat find id jq mktemp mv chmod mkdir rm sed tail tr; do
    printf '#!/bin/bash\n{ echo "$0 $*"; env; } >> "%s"\nexec "%s" "$@"\n' "$work/spied" "$(command -v "$program")" > "$work/spy/$program"
    chmod +x "$work/spy/$program"
done
for options in xtrace verbose allexport allexport:xtrace:verbose noglob; do
    for arguments in 'self' 'get domains q=a' 'write POST domains {}' 'get refused' 'write POST refused'; do
        rm -f "$work/stub/answer.json"
        expected=0
        if [[ "$arguments" == *refused ]]; then
            expected=1
            answer 500 "{\"code\":\"server_error\",\"detail\":\"No $token here.\"}" Content-Type "application/problem+json; token=$token" Retry-After 5
        fi
        code=0
        : > "$work/stub/requests"
        # shellcheck disable=SC2086 # three words
        env "${names[@]}" PATH="$work/spy:$PATH" SHELLOPTS="$options" "$BASH" "$client" $arguments > "$work/out" 2> "$work/err" || code=$?
        cat "$work/out" "$work/err" >> "$work/printed"
        exits "$expected"
        sent ".token == \"$token\""
    done
    rm -f "$work/stub/answer.json"
    code=0
    env "${names[@]}" PATH="$work/spy:$PATH" SHELLOPTS="$options" "$BASH" "$client" login < "$work/in" > "$work/out" 2> "$work/err" || code=$?
    cat "$work/out" "$work/err" >> "$work/printed"
    exits 0
done


# Bash 3.2 does not read BASHOPTS, so -O sets the same option there.
test_case 'a shell that ignores capitals'
input="$url"$'\n'"ESQ_${token#esq_}"$'\n'
for shell in "env BASHOPTS=nocasematch $BASH" "$BASH -O nocasematch"; do
    run_with "$shell" write post domains '{}'
    refused
    run_with "$shell" login
    refused
done

test_case 'a missing program'
mkdir "$work/few"
for program in bash env find id; do ln -s "$(command -v "$program")" "$work/few/$program"; done
for missing in curl jq; do
    rm -f "$work/few/curl" "$work/few/jq"
    for program in curl jq; do
        [ "$program" = "$missing" ] || ln -s "$(command -v "$program")" "$work/few/$program"
    done
    for command in self login; do
        code=0
        PATH="$work/few" "$BASH" "$client" "$command" < /dev/null > "$work/out" 2> "$work/err" || code=$?
        exits 2
        complained "$missing"
    done
done

# ---------------------------------------------------------------------------------------------------
# Signing in and out

test_case 'login trims the token, checks it and saves it'
rm -rf "$work/config"
input="  $url/  "$'\n\n'"  $token"$'\t\r\n  \n'
run login
exits 0
sent '.method == "GET"' ".path == \"$api/self\"" ".token == \"$token\""
saved "$url" "$token"
is "$(mode_of "$work/config/credentials")" '-rw-------'
is "$(mode_of "$work/config")" 'drwx------'
is "$(ls -A "$work/config")" credentials

test_case 'login replaces an older token, also one in a file with the wrong mode'
save "url=$url" "token=$other_token"
chmod 644 "$work/config/credentials"
chmod 755 "$work/config"
input="$url"$'\n'"$token"
run login
exits 0
saved "$url" "$token"
is "$(mode_of "$work/config/credentials")" '-rw-------'
is "$(mode_of "$work/config")" 'drwx------'

test_case 'a login that fails keeps the old file'
save "url=$url" "token=$other_token"
answer 401 '{"title":"Unauthorized","detail":"No.","code":"token_invalid"}' "${problem[@]}"
input="$url"$'\n'"$token"$'\n'
run login
exits 1
is "$(cat "$work/err")" 'token_invalid: No.'
saved "$url" "$other_token"
is "$(ls -A "$work/config")" credentials
answer 200 '<html></html>' Content-Type text/html
run login
exits 1
saved "$url" "$other_token"

test_case 'login accepts only what GET /self answers'
save "url=$url" "token=$other_token"
for json in '{"ok":true}' '{}' '[]' '"name"' null \
    '{"name":"L","abilities":["read"],"domains":"all","expires_at":"2027"}' \
    '{"name":"L","abilities":["read"],"expires_at":"2027","user":{}}' \
    '{"name":"L","abilities":"read","domains":"all","expires_at":"2027","user":{}}'; do
    answer 200 "$json"
    run login
    exits 1
    saved "$url" "$other_token"
done
answer 204 ''
run login
exits 1
saved "$url" "$other_token"
answer 200 '{"name":"L","abilities":["read"],"domains":["example.org"],"expires_at":"2027","user":{"name":"A"},"more":1}'
run login
exits 0

test_case 'addresses that login refuses'
for address in http://example.org http://localhost.example.org http://127.0.0.1.example.org http://127.0.0.1@example.org \
    http://localhost@example.org "http://localhost:$port@example.org" https://user:pass@example.org 'http://[::1]' 'https://[::1]' http://127.1 http://0.0.0.0 \
    example.org ftp://example.org file:///etc/hosts https:// https:/// https://-x.example.org https://.example.org "$url/login" "$url/api/v1" "$url//" "$url?x" "$url#x" \
    "$url/?x" https://example.org: https://example.org:x https://example.org:123456 'https://exa mple.org' 'https://example.org"' \
    'https://example.org\x' 'https://{a,b}.example.org' 'https://é.example.org' "http://127.0.0.1:$port:$port"; do
    input="$address"$'\n'"$token"$'\n'
    run login
    refused
    saved "$url" "$token"
done

test_case 'addresses that login accepts'
for address in "http://localhost:$port" "HTTP://LocalHost:$port/" "http://127.0.0.1:$port"; do
    input="$address"$'\n'"$token"$'\n'
    run login
    exits 0
    sent ".path == \"$api/self\""
done
# The stub speaks no TLS, so this gets as far as the connection.
input="https://127.0.0.1:$port"$'\n'"$token"$'\n'
run login
exits 1
complained 'connection_failed: '

test_case 'tokens that login refuses'
for wrong in '' esq_ x "${token}A" "${token%?}" "${token%?}\"" "esq-${token#esq_}" "$token $token" "${token%??}é" \
    "${token%?}\\" "$token\"" "$token\\nurl=http://example.org"; do
    input="$url"$'\n'"$wrong"$'\n'
    run login
    refused
    saved "$url" "$token"
    # Not for the ones so short that the message has them.
    if [ "${#wrong}" -gt 10 ] && grep -qF -e "$wrong" "$work/err"; then bad 'the token was printed'; else ok; fi
done

test_case 'login needs a terminal'
rm -rf "$work/config"
input="$url"$'\n'"$token"$'\n'
unset EMAILSQUIRE_CONFIG_DIR
run login
refused
complained terminal
is "$(ls -A "$HOME")" ''

test_case 'the folder is ~/.config/emailsquire'
mkdir -p "$HOME/.config/emailsquire"
cp -p "$work/config/credentials" "$HOME/.config/emailsquire/credentials"
unset EMAILSQUIRE_CONFIG_DIR
run self
exits 0
rm -rf "$HOME/.config"

test_case 'login does not write through a link'
input="$url"$'\n'"$token"$'\n'
mkdir "$work/target"
echo untouched > "$work/target/file"
rm "$work/config/credentials"
ln -s "$work/target/file" "$work/config/credentials"
run login
exits 1
sent_nothing
is "$(cat "$work/target/file")" untouched
rm "$work/config/credentials"
ln -s "$work/target" "$work/config/credentials"
run login
exits 1
is "$(ls -A "$work/target")" file
rm -rf "$work/config"
ln -s "$work/target" "$work/config"
run login
exits 1
is "$(ls -A "$work/target")" file
rm "$work/config"

test_case 'a credentials file that others could read or write is refused'
for mode in 644 640 604 660 700 400; do
    chmod "$mode" "$work/config/credentials"
    run self
    exits 1
    sent_nothing
    complained 'credentials_unsafe: '
done

test_case 'a credentials file that is a link is refused'
mv "$work/config/credentials" "$work/config/real"
ln -s real "$work/config/credentials"
run self
exits 1
sent_nothing

test_case "somebody else's credentials file is refused"
mkdir -p "$work/other"
printf '%s\n' '#!/bin/bash' 'echo 1' > "$work/other/id" # says that we are account 1, so the file is another's
chmod +x "$work/other/id"
input="$url"$'\n'"$token"$'\n'
for command in self login; do
    PATH="$work/other:$PATH" run "$command"
    exits 1
    sent_nothing
done
saved "$url" "$token"

test_case 'a credentials file with other content is refused'
bad_files=(
    "url=http://example.org"$'\n'"token=$token"
    "url=$url"$'\n'"token=$token"$'\n'"proxy=http://example.org"
    "url=$url"
    "token=$token"$'\n'"url=$url"
    "url=$url"$'\n'"token=${token%?}\""
    "url=$url"$'\n'"token=$token"$'\r'
    "url=$url\$(touch $work/ran)"$'\n'"token=$token"
    "export url=$url"$'\n'"token=$token"
    ''
)
for content in "${bad_files[@]}"; do
    save "$content"
    run self
    exits 1
    sent_nothing
done
if [ -e "$work/ran" ]; then bad 'the file was run'; else ok; fi

test_case 'without a login'
rm -rf "$work/config"
run self
exits 1
sent_nothing
complained 'not_logged_in: '

test_case 'logout'
: > "$work/config/.credentials.abc123"
run logout
exits 0
sent_nothing
is "$(ls -A "$work/config")" ''
if grep -q 'console' "$work/out"; then ok; else bad 'no reminder to revoke the token'; fi
run logout
exits 0

# ---------------------------------------------------------------------------------------------------
# Usage

test_case 'help'
run help
exits 0
sent_nothing
for command in login self get write logout; do
    if grep -q "emailsquire $command" "$work/out"; then ok; else bad "$command is not in the usage"; fi
done
is "$(cat "$work/err")" ''
cp "$work/out" "$work/usage"
run
exits 2
printed ''
if cmp -s "$work/usage" "$work/err"; then ok; else bad 'no usage on stderr'; fi

test_case 'wrong usage'
run frobnicate
refused
run get
refused
run write
refused
run write POST
refused
run write POST domains '{}' x
refused
run self x
refused
input="$url"$'\n'"$token"$'\n'
run login "$token"
refused
run logout x
refused
saved "$url" "$token"
for directory in relative -x; do
    EMAILSQUIRE_CONFIG_DIR="$directory" run self
    refused
done

# ---------------------------------------------------------------------------------------------------
# Over everything above

name='the token stays secret'
: > "$work/err"
if [ "$(grep -c '^call: ' "$CALLS")" -gt 50 ]; then ok; else bad 'the curl in PATH was not used'; fi
if grep -qE 'esq_[AB]' "$CALLS"; then bad 'a token is in the arguments or the environment of curl'; else ok; fi
if grep -qiE 'esq_[ab]' "$work/spied"; then bad 'a token is in the arguments or the environment of a program'; else ok; fi
if grep -qE 'esq_[AB]' "$work/printed"; then bad 'a token was printed'; else ok; fi
name='curl has time limits and no globbing'
calls="$(grep -c '^call: ' "$CALLS")"
for option in '--connect-timeout [1-9]' '--max-time [1-9]' '--globoff' '--max-filesize [1-9]'; do
    is "$(grep -c -e "^call: .* $option" "$CALLS")" "$calls"
done
name='nothing is left behind'
is "$(ls -A "$TMPDIR")" ''

printf '%s passed, %s failed, with Bash %s\n' "$passed" "$failed" "$BASH_VERSION"
[ "$failed" -eq 0 ]
