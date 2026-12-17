#!/usr/bin/env bash
# The functions of scripts/setup/lib.sh that write files from templates: render and install_generated.
# shellcheck disable=SC2016 # the library's shell expands the commands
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
    local line hidden='-(a line that is not shown here, because it could have a secret)'
    while IFS= read -r line; do
        printf '%s\n' "$line" > "$DEST"
        install_text new
        assert_eq "0 -$line" "$RC $(grep '^-[^-]' <<< "$OUT")"
    done << 'TEXT'
pm.max_children = 8
listen.mode=0660
[www]
Nice=5
OnCalendar=*:0/5
    Require ip 192.0.2.0/24 2001:db8::/64
<Location "/api/v1">
</Location>
  port = 8081
    SSLCertificateFile /etc/ssl/console.crt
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
CustomLog "|/usr/bin/send --token=hush" combined
Environment=TOKEN=hush
ExecStart=/usr/bin/send hush
SetCredential=token:hush
SetEnv TOKEN hush
Header set X-Token hush
RequestHeader set X-Token hush
Require expr "%{HTTP:X-Token} == 'hush'"
<If "%{HTTP:X-Token} == 'hush'">
  doveadm_api_key = hush
Description=hush \
TEXT
    # The second line belongs to the first.
    printf '%s\n' "Environment=TOKEN=\\" 'Nice=hush' 'Nice=5' > "$DEST"
    install_text new
    assert_eq "$hidden $hidden -Nice=5" "$(grep '^-[^-]' <<< "$OUT" | paste -s -d ' ')"
    # The release's own line with the key.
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
