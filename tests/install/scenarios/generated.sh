#!/usr/bin/env bash
# The functions of scripts/setup/lib.sh that write files from templates: render and install_generated.
# shellcheck disable=SC1003,SC2016 # some lines end with a backslash, and the library's shell expands the commands
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

DEST=/etc/install-test.conf
GENERATED=/var/lib/emailsquire/generated
BACKUPS=/var/backups/emailsquire

# library COMMANDS: runs them in a shell that has the library. Sets OUT and RC.
library() {
    RC=0
    OUT="$(bash -c 'set -Eeuo pipefail; RELEASE_DIR=$1; . "$1/scripts/setup/lib.sh"; eval "$2"' - "$RELEASE_DIR" "$1" 2>&1)" || RC=$?
}
install_text() { library "printf '%s\n' '$1' | install_generated $DEST 0640 root:mail"; }

rendering() {
    local template="$STATE_DIR/template"
    printf '%s\n' '# a comment' 'A=x@@ONE@' 'B=@TWO@/@ONE@ someone@example.org @lower@' > "$template"
    printf 'C=@ONE@' >> "$template"
    # Each value is put in as it is, also one that looks like a placeholder or means something to sed.
    library 'VALUES=([ONE]="&\\1|@TWO@" [TWO]="\$(id) * "); render '"$template"
    assert_eq 0 "$RC"
    assert_eq '# a comment
A=x@&\1|@TWO@
B=$(id) * /&\1|@TWO@ someone@example.org @lower@
C=&\1|@TWO@' "$OUT"

    library "VALUES=([ONE]=1); render $template"
    assert_eq 1 "$RC"
    assert_contains "$OUT" '@TWO@'
    library "VALUES=([ONE]=1 [TWO]=\$'secret\nB=2'); render $template"
    assert_eq 1 "$RC"
    assert_not_contains "$OUT" secret
}

installing() {
    install_text one
    assert_eq '0 one' "$RC $(< "$DEST")"
    assert_eq 'root:mail 640' "$(stat -c '%U:%G %a' "$DEST")"
    assert_eq "$(sha256sum "$DEST")" "$(< "$GENERATED")"

    # Ours and unmodified: a new version replaces it, and the old one is kept where only root can read it.
    [[ ! -e "$BACKUPS" ]] || fail 'there is a backup although nothing was replaced'
    install_text two
    assert_eq '0 two' "$RC $(< "$DEST")"
    local copy
    copy="$(find "$BACKUPS" -type f)"
    assert_eq "one root:mail 640" "$(< "$copy") $(stat -c '%U:%G %a' "$copy")"
    [[ "$copy" =~ ^$BACKUPS/setup-[0-9-]+$DEST$ ]] || fail "the backup is $copy"
    assert_eq '' "$(find "$BACKUPS" -type d ! -perm 0700)"
    assert_eq "$(sha256sum "$DEST")" "$(< "$GENERATED")"
    local before
    before="$(stat -c '%i %Y' "$DEST" "$GENERATED")"
    install_text two
    assert_eq "$before" "$(stat -c '%i %Y' "$DEST" "$GENERATED")"
    assert_eq "$copy" "$(find "$BACKUPS" -type f)"

    # Two in the same second, also of the same file in one run: neither replaces the other.
    library "date() { echo 20260101-000000; }; OLD_HASH=\$(hash_of $DEST); backup $DEST; BACKUP_DIR=''; backup $DEST; backup $DEST"
    assert_eq 0 "$RC"
    assert_eq 4 "$(find "$BACKUPS" -type f | wc -l)"

    # Stopped just before the file was replaced, and just after.
    library "record_generated $DEST $(sha256sum < "$DEST" | cut -d ' ' -f 1) $(echo three | sha256sum | cut -d ' ' -f 1)"
    install_text four
    assert_eq '0 four' "$RC $(< "$DEST")"
    library "record_generated $DEST $(sha256sum < "$DEST" | cut -d ' ' -f 1) $(echo five | sha256sum | cut -d ' ' -f 1)"
    echo five > "$DEST"
    install_text six
    assert_eq '0 six' "$RC $(< "$DEST")"
    assert_eq "$(sha256sum "$DEST")" "$(< "$GENERATED")"

    # The same when there was no file before: the next release still has to recognise ours.
    rm "$DEST" "$GENERATED"
    library "mv() { command mv \"\$@\"; if [[ \"\$*\" == *\" $DEST\" ]]; then kill -9 \$\$; fi; }
        install_generated $DEST 0640 root:mail <<< one"
    assert_eq '137 one' "$RC $(< "$DEST")"
    install_text two
    assert_eq '0 two' "$RC $(< "$DEST")"

    # Changed by the operator.
    echo mine > "$DEST"
    install_text seven
    assert_eq '0 mine' "$RC $(< "$DEST")"
    assert_contains "$OUT" '-(a line that is not shown here, because it could have a secret)'
    assert_contains "$OUT" '+seven'
    assert_not_contains "$OUT" '-mine'

    # There before setup was, and a file that the operator switched off with a link.
    rm "$GENERATED"
    install_text eight
    assert_eq '0 mine' "$RC $(< "$DEST")"
    ln -sf /dev/null "$DEST"
    install_text nine
    assert_eq '0 /dev/null' "$RC $(readlink "$DEST")"
    assert_eq "$DEST" "$(echo "$DEST"*)"
    rm "$DEST"
}

# What the owner has written is shown only where it cannot be a secret.
showing_differences() {
    local line long i unit hidden='-(a line that is not shown here, because it could have a secret)'
    while IFS= read -r line; do
        printf '%s\n' "$line" > "$DEST"
        install_text new
        assert_eq "0 -$line" "$RC $(grep '^-[^-]' <<< "$OUT")"
    done << 'TEXT'
pm = static
pm.max_children = 8
pm.process_idle_timeout = 30s
listen.mode=0660
listen = 127.0.0.1:9000
error_log = /var/log/fpm.log
user = www-data
memory_limit = 256M
expose_php = On
opcache.memory_consumption=192
[www]
Nice=-5
Type=oneshot
OnCalendar=*:0/5
OnBootSec=1min 30s
PrivateTmp=no
ReadWritePaths=/var/lib/emailsquire/storage /srv/more
    Require ip 192.0.2.0/24 2001:db8::/64
    Require all denied
    Allow from 192.0.2.7
<VirtualHost 192.0.2.7:443>
<Location "/api/v1">
</Location>
  port = 8081
    listen = 192.0.2.7
    SSLCertificateFile /etc/ssl/console.crt
    SSLCertificateKeyFile "/etc/ssl/console.key"
    CustomLog /var/log/apache2/console.log combined
    ErrorLog ${APACHE_LOG_DIR}/console.log
    LogLevel debug
TEXT
    while IFS= read -r line; do
        printf '%s\n' "$line" > "$DEST"
        install_text new
        assert_eq "0 $hidden" "$RC $(grep '^-[^-]' <<< "$OUT")"
        assert_not_contains "$OUT" hush
    done << 'TEXT'
# hush
; hush
env[TOKEN] = hush
php_admin_value[session.save_path] = "tcp://127.0.0.1?auth=hush"
pm.max_children = 8 ; hush
pm.status_path = /status-hush
ping.response = hush
user = hush
listen = hush
[hush]
opcache.preload = "ftp://u:hush@h/x"
opcache.preload = /srv/hush.php
disable_functions = hush
error_log = syslog:daemon:hush
CustomLog "|/usr/bin/send --token=hush" combined
CustomLog /var/log/x.log "%h hush"
CustomLog /var/log/x.log combined "expr=%{HTTP:X-Token} == 'hush'"
CustomLog /var/log/x.log combined env=hush
ErrorLog syslog:local7:hush
ErrorLog "|/usr/bin/send hush"
SSLCertificateKeyFile "pkcs11:object=console?pin-value=hush"
SSLCertificateFile pkcs11:object=hush
Include "/etc/apache2/x.conf" hush
<Location "/hook/hush">
<Location /hook/hush>
<LocationMatch "^/hush">
<Directory /srv/hush>
<If "%{HTTP:X-Token} == 'hush'">
<Files hush>
Allow from env=hush
Require env hush
Require ip 192.0.2.7 hush
Require host hush.example.org
Require expr "%{HTTP:X-Token} == 'hush'"
Environment=TOKEN=hush
ExecStart=/usr/bin/send hush
Description=hush
SetCredential=token:hush
After=hush.service
OnCalendar=hush
ReadWritePaths=/srv hush
SetEnv TOKEN hush
Header set X-Token hush
RequestHeader set X-Token hush
ServerName hush.example.org
  doveadm_api_key = hush
doveadm_allowed_commands = hush
service hush {
Nice=5 \
TEXT

    # values EXPECTED LINE...: several lines. EXPECTED has x for each one that is hidden, and . for the others.
    values() {
        local expected="$1" shown=''
        shift
        printf '%b\n' "$@" > "$DEST"
        install_text new
        assert_eq 0 "$RC"
        assert_not_contains "$OUT" hush
        while IFS= read -r line; do
            if [[ "$line" == "$hidden" ]]; then shown+=x; else shown+=.; fi
        done < <(sed 1,3d <<< "$OUT" | grep '^-')
        assert_eq "$expected" "$shown"
    }
    # What belongs to the line before it, after which lines count again.
    values xx. 'Environment=TOKEN=\\' 'Nice=4711' 'Nice=5'
    values xxx. 'Environment=TOKEN=\\' '# hush' 'Nice=4711' 'Nice=5'
    values xxxx. 'Environment=TOKEN=\\' '; hush' '# hush' 'Nice=4711' 'Nice=5'
    values xx. 'Environment=TOKEN=\\\r' 'Nice=4711\r' 'Nice=5'
    values xxx. 'Environment=A=b \\' 'C=d \\' 'Nice=4711' 'Nice=5'
    values xx 'SetEnv TOKEN \\' 'user = www-data'
    # Up to the quote that ends the value.
    values xx 'env[KEY] = "line1' 'user = hush"'
    values xxx. 'env[KEY] = "line1' 'user = www-data' '"' 'pm = static'
    values xxxx. 'env[KEY] = "line1' 'user = www-data' 'pm.max_children = 4711' 'last"' 'pm = static'
    values xxx. "env[KEY] = 'line1" 'user = www-data' "'" 'pm = static'
    values xxx 'env[KEY] = "a \\" b' 'user = www-data' '"'
    values xxx. 'env[KEY] = "it'"'"'s' 'user = www-data' '"' 'pm = static'
    values xx. 'env[A] = "a"' 'env[B] = "b"' 'pm = static'
    # An apostrophe in a comment starts nothing.
    values x. "; the owner's hush" 'pm = static'
    # The lines of the release between them count as well.
    printf '%s\n' 'env[KEY] = "line1' 'same 1' 'same 2' 'same 3' 'same 4' 'same 5' 'same 6' 'same 7' 'same 8' 'user = www-data' '"' > "$DEST"
    library "printf '%s\n' new 'same 1' 'same 2' 'same 3' 'same 4' 'same 5' 'same 6' 'same 7' 'same 8' | install_generated $DEST 0640 root:mail"
    assert_contains "$OUT" ' same 1'
    assert_not_contains "$OUT" www-data
    assert_not_contains "$OUT" line1

    # Neither a line nor a file of any length may hold setup up. After a quote in a line that is too long to read, nothing
    # is known about the next ones.
    quickly() {
        local before=$SECONDS
        install_text new
        assert_eq 0 "$RC"
        ((SECONDS - before <= 30)) || fail "$1 took $((SECONDS - before)) seconds"
        assert_not_contains "$OUT" hush
    }
    long="$(head -c 300000 /dev/zero | tr '\0' 'x')"
    printf '%s\n' "env[A] = \"$long hush" 'pm = static' 'user = www-data' > "$DEST"
    quickly 'a long value'
    assert_eq "3 0" "$(grep -cF -- "$hidden" <<< "$OUT") $(grep -cE 'static|www-data' <<< "$OUT" || true)"
    printf '%s\n' "env[A] = $long hush" 'pm = static' > "$DEST"
    quickly 'a long line without a quote'
    assert_contains "$OUT" '-pm = static'
    printf '%s\n' "env[A] = $long hush \\" 'pm = static' > "$DEST"
    quickly 'a long line that goes on'
    assert_not_contains "$OUT" '-pm = static'
    for ((i = 0; i < 6000; i++)); do printf '%s\n' "env[A$i] = \"a 'b' \\\" hush\"" 'pm.max_children = 8' '; a comment'; done > "$DEST"
    quickly 'a long file'
    assert_contains "$OUT" '-pm.max_children = 8'
    assert_contains "$OUT" 'more lines'

    # The command for the rest shows all of it.
    unit=/etc/systemd/system/emailsquire-queue.service
    for ((i = 0; i < 600; i++)); do echo "Nice=$i"; done > "$unit"
    library "install_generated $unit 0644 root:root < \$RELEASE_DIR/deploy/systemd/${unit##*/}"
    [[ "$OUT" =~ \(([0-9]+)\ more\ lines[^:]*:\ (diff\ -u\ [^\)]*)\) ]] || fail "$OUT"
    assert_eq "$((400 + BASH_REMATCH[1]))" "$( (eval "${BASH_REMATCH[2]}" || true) | wc -l)"
    rm "$unit"

    # The release's own line with the key.
    echo 'pm = static' > "$DEST"
    library "printf '%s\n' ' doveadm_api_key = hush' | install_generated $DEST 0640 root:mail"
    assert_contains "$OUT" '+(a line that is not shown here'
    assert_not_contains "$OUT" hush
    rm "$DEST"
}

# Installed by hand from the release that is in use: nobody has changed it.
installed_by_hand() {
    local unit=/etc/systemd/system/emailsquire-queue.service current="$STATE_DIR/in-use" file
    for file in "$unit" "$unit.d/owner.conf"; do
        mkdir -p "$current/deploy/systemd" "${file%/*}"
        echo old > "$current/deploy/systemd/${file##*/}"
        echo old > "$file"
        library "CURRENT_LINK=$current; install_generated $file 0644 root:root <<< new"
        assert_eq 0 "$RC"
    done
    assert_eq 'new old' "$(< "$unit") $(< "$unit.d/owner.conf")"
    echo changed > "$unit"
    library "CURRENT_LINK=$current; install_generated $unit 0644 root:root <<< newer"
    assert_eq '0 changed' "$RC $(< "$unit")"
    rm -r "$unit" "$unit.d" "$current"
}

generated() {
    RELEASE_DIR="$(extract_release)"
    rendering
    installing
    showing_differences
    installed_by_hand
}
run_parts generated
