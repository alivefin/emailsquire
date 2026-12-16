#!/usr/bin/env bash
# The power fails while setup installs packages: setup, apt-get and dpkg are killed while dpkg unpacks one.
# The next run has to repair that, and may change no other package of the mail server. What somebody else's
# installation left unfinished is for the owner, with commands that work.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

WANTED=(php8.4-fpm php8.4-curl fail2ban)

list_packages() { dpkg-query -W -f '${binary:Package} ${Version} ${Status}\n' | grep -v 'not-installed$' | LC_ALL=C sort; }

status_of() { dpkg-query -W -f '${db:Status-Eflag} ${db:Status-Status} ${Version}' "$1"; }
# mark PACKAGE FLAG STATUS: as dpkg would have left it.
mark() { sed -i "/^Package: $1\$/,/^\$/s/^Status: .*/Status: install $2 $3/" /var/lib/dpkg/status; }
recorded() { sed -n 's/^packages=//p' /var/lib/emailsquire/state; }

# killed_at PACKAGE COMMAND...: dpkg has begun to replace the files of PACKAGE, and needs dpkg-deb for them.
killed_at() {
    stub /usr/bin/dpkg-deb \
        "if [[ \"\$*\" == *--fsys-tarfile* && \"\$*\" == *$1_* ]]; then pkill -9 -f scripts/emailsquire-setup; pkill -9 -x apt-get; kill -9 \$PPID; exit 1; fi" \
        "exec $STATE_DIR/real-dpkg-deb \"\$@\""
    RC=0
    "${@:2}" || RC=$?
    while pgrep -f dpkg > /dev/null; do sleep 0.1; done
    unstub
    assert_eq 137 "$RC"
    assert_contains "$(status_of "$1")" 'reinstreq half-installed'
}
setup_killed_at() {
    killed_at "$1" setup
    assert_contains " $(recorded) " " $1 "
    assert_not_contains " $(recorded) " ' libc-bin '
}

repaired() {
    # shellcheck disable=SC2119
    setup
    assert_contains "$OUT" 'Building the view cache'
    assert_eq '' "$(dpkg --audit)"
    assert_eq '' "$(recorded)"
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

# A package that is not from Debian: version 1 is installed, version 2 is in the package sources.
install_owners_tool() {
    local version dir=/srv/repository
    for version in 1 2; do
        install -d "$dir/$version/DEBIAN"
        printf '%s\n' 'Package: owners-tool' "Version: $version" 'Architecture: all' 'Maintainer: Owner <owner@example.org>' \
            'Description: not of setup' > "$dir/$version/DEBIAN/control"
        dpkg-deb --build "$dir/$version" "$dir/owners-tool_${version}_all.deb"
    done
    {
        cat "$dir/2/DEBIAN/control"
        echo 'Filename: ./owners-tool_2_all.deb'
        stat -c 'Size: %s' "$dir/owners-tool_2_all.deb"
        sha256sum "$dir/owners-tool_2_all.deb" | sed 's/^\([^ ]*\).*/SHA256: \1/'
    } > "$dir/Packages"
    echo "deb [trusted=yes] file:$dir ./" > /etc/apt/sources.list.d/owner.list
    dpkg -i "$dir/owners-tool_1_all.deb"
    apt-get update
}

# follow_advice: runs the commands that setup names, in their order, until setup accepts the server.
follow_advice() {
    local commands command
    setup --dry-run
    assert_eq 3 "$RC"
    commands="$(grep -oE '(dpkg --configure -a|apt-get --fix-broken install|apt-get install --reinstall .*)$' <<< "$OUT")"
    while read -r command; do
        printf '+ %s\n' "$command"
        # shellcheck disable=SC2086 # it is a command with its arguments
        DEBIAN_FRONTEND=noninteractive $command < /dev/null || true
        setup --dry-run
        if ((RC == 0)); then return 0; fi
    done <<< "$commands"
    fail "the advice did not help:"$'\n'"$commands"
}

# Setup had not begun when these were interrupted.
interrupted_by_others() {
    local state
    echo 'APT::Get::Assume-Yes "true";' > /etc/apt/apt.conf.d/99test
    for state in 'reinstreq unpacked' 'reinstreq half-installed' 'ok half-installed' 'ok unpacked'; do
        # shellcheck disable=SC2086 # two arguments
        mark whois $state
        follow_advice
    done
    killed_at python3-pkg-resources apt-get install "${WANTED[@]}"
    follow_advice
    remove_added
    killed_at php8.4-fpm apt-get install "${WANTED[@]}"
    setup --dry-run
    assert_contains "$OUT" 'if setup still reports this'
    follow_advice
    remove_added
    rm /etc/apt/apt.conf.d/99test
}

# An owner's package was damaged after setup had begun. Setup must not repair that with another version.
owners_package() {
    local state
    for state in 'reinstreq half-installed' 'ok unpacked'; do
        # shellcheck disable=SC2086 # two arguments
        mark owners-tool $state
        # shellcheck disable=SC2119
        setup
        assert_eq "$state 1" "$(status_of owners-tool)"
        assert_contains "$(status_of php8.4-fpm)" 'reinstreq half-installed'
        assert_eq 3 "$RC"
        assert_contains "$OUT" 'owners-tool (version 1 here, 2 in the package sources)'
        assert_not_contains "$OUT" php8.4-fpm
    done
    assert_not_contains "$OUT" --reinstall
    mark owners-tool ok installed
}

packages() {
    RELEASE_DIR="$(extract_release)"
    delete_john
    install_owners_tool
    DEBIAN_FRONTEND=noninteractive apt-get -y install whois
    cp /usr/bin/dpkg-deb "$STATE_DIR/real-dpkg-deb"
    cp /usr/bin/apt-get "$STATE_DIR/real-apt-get"
    list_packages > "$STATE_DIR/packages"

    interrupted_by_others

    # One of the packages that setup asks for.
    setup_killed_at php8.4-fpm
    owners_package
    # dpkg was running a trigger of this one, which is not setup's. That changes no version.
    mark libc-bin ok half-configured
    repaired
    remove_added

    # One that those need. The wanted ones can then be complete while this one is not.
    setup_killed_at python3-pkg-resources
    repaired
    remove_added

    # A repair that would bring another version of a package that was there before.
    setup_killed_at fail2ban
    stub /usr/bin/apt-get '[[ "$*" != *--simulate*--fix-broken* ]] || { echo "Inst libc-bin [1] (2 Debian:13 [arm64])"; exit 0; }' \
        "exec $STATE_DIR/real-apt-get \"\$@\""
    # shellcheck disable=SC2119
    setup
    unstub
    assert_eq 1 "$RC"
    assert_contains "$OUT" 'upgrade libc-bin from 1 to 2'
    assert_contains "$OUT" '    apt-get --fix-broken install'

    # apt-get --fix-broken does not always succeed. Then the package is installed again by its name.
    stub /usr/bin/apt-get '[[ "$*" != *--fix-broken ]] || exit 100' "exec $STATE_DIR/real-apt-get \"\$@\""
    mark fail2ban reinstreq half-installed
    repaired
    unstub
}
run_parts packages
