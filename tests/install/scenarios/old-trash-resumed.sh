#!/usr/bin/env bash
# A new installation on a server that has old archives, as in old-trash.sh, but the first run is killed: the next one
# has to know why the timer that deletes them is off.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/serve-lib.sh
. "$(dirname "$0")/../serve-lib.sh"

installs() {
    RELEASE_DIR="$(extract_release)"
    delete_john
    make_archive
    purge_is_due

    echo '-- killed before anything is enabled'
    killed_when_it_says 'Checking the installation with doctor' "${SETUP_OPTIONS[@]}"
    assert_eq 'disabled inactive' "$(states_of "$PURGE")"
    # The first run has decided it, whatever is in the trash now.
    mv "$TRASH_DIR/example.org" "$STATE_DIR/"
    completes run_setup "${SETUP_OPTIONS[@]}"
    assert_eq 'disabled inactive' "$(states_of "$PURGE")"
    says "systemctl enable --now $PURGE" 'older than 30 days'
    mv "$STATE_DIR/example.org" "$TRASH_DIR/"
    changes_nothing completes run_setup "${SETUP_OPTIONS[@]}"
    purge_is_due
    on_host restart
}

after_restart() {
    archive_is_there
    assert_eq 'disabled inactive' "$(states_of "$PURGE")"
    assert_eq 'enabled active' "$(states_of emailsquire-maildir.timer)"
}
run_parts installs after_restart
