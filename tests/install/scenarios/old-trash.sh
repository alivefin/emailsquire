#!/usr/bin/env bash
# A new installation on a server whose /var/vmail still has the archives of an earlier one: the timer that deletes
# them for good must not start by itself. See old-trash-resumed.sh for a run that is killed.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/serve-lib.sh
. "$(dirname "$0")/../serve-lib.sh"

installs() {
    RELEASE_DIR="$(extract_release)"
    delete_john
    make_archive

    echo '-- an earlier installation was removed by hand, while its timer ran'
    cp "$RELEASE_DIR"/deploy/systemd/emailsquire-maildir-purge.* /etc/systemd/system/
    systemctl daemon-reload
    purge_is_not_due
    systemctl enable --now "$PURGE"
    rm "/etc/systemd/system/${PURGE:?}" "/etc/systemd/system/${PURGE_SERVICE:?}"
    systemctl daemon-reload
    assert_eq 'not-found failed' "$(states_of "$PURGE")"
    purge_is_due

    completes run_setup "${SETUP_OPTIONS[@]}"
    archive_is_there
    assert_eq 'disabled inactive' "$(states_of "$PURGE")"
    local unit text
    for unit in "${OUR_UNITS[@]}"; do
        if [[ "$unit" != "$PURGE" ]]; then assert_eq "$unit enabled active" "$unit $(states_of "$unit")"; fi
    done
    for text in "${OUT%%Creating the user*}" "${OUT##*"$DONE"}"; do
        assert_contains "$text" "$TRASH_DIR was not empty when this installation began"
        assert_contains "$text" 'older than 30 days'
        assert_contains "$text" "systemctl enable --now $PURGE"
    done

    echo '-- the next run does not turn it on either'
    changes_nothing completes run_setup "${SETUP_OPTIONS[@]}"
    purge_is_due
    on_host restart
}

after_restart() {
    archive_is_there
    assert_eq 'disabled inactive' "$(states_of "$PURGE")"

    echo '-- the owner turns it on'
    purge_is_due
    systemctl enable --now "$PURGE"
    within_seconds 20 test ! -e "$ARCHIVE"
    RELEASE_DIR="$(extract_release)"
    completes run_setup "${SETUP_OPTIONS[@]}"
    assert_eq 'enabled active' "$(states_of "$PURGE")"
}
run_parts installs after_restart
