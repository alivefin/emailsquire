#!/usr/bin/env bash
# The power fails while setup installs packages: setup, apt-get and dpkg are killed while dpkg unpacks one.
# The next run has to repair that, and may change no other package of the mail server.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

WANTED=(php8.4-fpm php8.4-curl fail2ban)

list_packages() { dpkg-query -W -f '${binary:Package} ${Version} ${Status}\n' | grep -v 'not-installed$' | LC_ALL=C sort; }

# killed_at PACKAGE: dpkg has begun to replace the files of PACKAGE, and needs dpkg-deb for them.
killed_at() {
    stub /usr/bin/dpkg-deb \
        "if [[ \"\$*\" == *--fsys-tarfile* && \"\$*\" == *$1_* ]]; then pkill -9 -f scripts/emailsquire-setup; pkill -9 -x apt-get; kill -9 \$PPID; exit 1; fi" \
        "exec $STATE_DIR/real-dpkg-deb \"\$@\""
    # shellcheck disable=SC2119 # no more options than its own
    setup
    while pgrep -f dpkg > /dev/null; do sleep 0.1; done
    unstub
    assert_eq 137 "$RC"
    assert_eq "reinstreq half-installed" "$(dpkg-query -W -f '${db:Status-Eflag} ${db:Status-Status}' "$1")"
}

repaired() {
    # shellcheck disable=SC2119
    setup
    assert_contains "$OUT" 'Building the view cache'
    assert_eq '' "$(dpkg --audit)"
    apt-get check
    apt-get --simulate install whois "${WANTED[@]}" > /dev/null
    assert_eq 'installed installed installed ' "$(dpkg-query -W -f '${db:Status-Status} ' "${WANTED[@]}")"
    assert_eq '' "$(comm -23 "$STATE_DIR/packages" <(list_packages))"
    assert_mail_works
    assert_modphp_works
}

# Back to the packages of the beginning. Not with autoremove: a killed apt-get has not noted which ones it
# added by itself.
remove_added() {
    local added
    mapfile -t added < <(comm -13 "$STATE_DIR/packages" <(list_packages) | cut -d ' ' -f 1)
    DEBIAN_FRONTEND=noninteractive apt-get -y purge "${added[@]}" &> "$STATE_DIR/removed"
    assert_eq '' "$(comm -3 "$STATE_DIR/packages" <(list_packages))"
}

packages() {
    RELEASE_DIR="$(extract_release)"
    delete_john
    cp /usr/bin/dpkg-deb "$STATE_DIR/real-dpkg-deb"
    cp /usr/bin/apt-get "$STATE_DIR/real-apt-get"
    list_packages > "$STATE_DIR/packages"

    # One of the packages that setup asks for.
    killed_at php8.4-fpm
    repaired
    remove_added

    # One that those need. The wanted ones can then be complete while this one is not.
    killed_at python3-pkg-resources
    repaired
    remove_added

    # apt-get --fix-broken does not always succeed. Then the package is installed again by its name.
    killed_at fail2ban
    stub /usr/bin/apt-get '[[ "$*" != *--fix-broken ]] || exit 100' "exec $STATE_DIR/real-apt-get \"\$@\""
    repaired
    unstub
}
run_parts packages
