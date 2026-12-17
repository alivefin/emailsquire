#!/usr/bin/env bash
# Installs EmailSquire as people did before emailsquire-setup: by hand, with the quick install of v0.2.0's guide.
# Source it after lib.sh and serve-lib.sh, inside the container.
#
# The commands, the settings for PHP, Apache and Dovecot and the units are those of v0.2.0 itself: run.sh takes
# them from its tag. So none of the units has the condition for maintenance. The code is of the release that is
# tested, unless the scenario asks for another archive, such as that of old_archive.
# shellcheck disable=SC2016,SC2034,SC2329 # the guide's commands use the variables and functions, and it has backticks

# run.sh puts the sources of v0.2.0 here.
GUIDE_DIR=$TEST_DIR/v0.2.0
# The output of the guide's last command, with the administrator's secret link.
ADMIN_LINK=$STATE_DIR/admin-link

# guide_block MARKER [LANGUAGE [HEADING]]: prints the first block of that language after the first line that contains
# MARKER, without its indentation. With HEADING the marker counts only below that one.
guide_block() {
    local text
    text="$(marker="$1" language="${2:-sh}" heading="${3:-}" awk '
        heading == "" { heading = ENVIRON["heading"]; below = (heading == "") }
        !below { below = ($0 == heading); next }
        !found { found = index($0, ENVIRON["marker"]); next }
        !inside && $1 == "```" ENVIRON["language"] { inside = 1; indentation = index($0, "`"); next }
        inside && $1 == "```" { exit }
        inside { print substr($0, indentation) }
    ' "$GUIDE_DIR/docs/install.md")"
    [[ -n "$text" ]] || fail "the guide has no block after '$1'"
    printf '%s\n' "$text"
}

# guide_step TEXT: the first commands after TEXT in the quick install, with what a person would do differently at
# a terminal: say yes to apt-get, and go on after the failures that the guide expects.
guide_step() {
    guide_block "$1" sh '## Quick install' | sed -E \
        -e 's/^apt-get install/& -y/' \
        -e "s# deploy/# $GUIDE_DIR/deploy/#" \
        -e '/^ *grep selector_map /s/$/ || true/' \
        -e '/emailsquire:doctor/s/$/ || true/'
}

# old_archive: makes an archive of v0.2.0 as its build script did, and prints its name. It has neither VERSION nor
# emailsquire-setup. Only vendor/ and the built pages are those of the release that is tested.
old_archive() {
    local dir=$STATE_DIR/v0.2.0 archive=$STATE_DIR/emailsquire-v0.2.0.tar.gz
    mkdir "$dir"
    cp -a "$GUIDE_DIR/." "$dir/"
    (cd "$dir" && rm -rf packages tests docs docker .github compose.yml phpunit.xml phpstan.neon psalm.xml pint.json AGENTS.md CLAUDE.md)
    tar -xzf "$RELEASE_ARCHIVE" -C "$dir" ./vendor ./public/build ./bootstrap/cache
    tar -czf "$archive" -C "$dir" .
    rm -r "$dir"
    printf '%s\n' "$archive"
}

# hand_install [ARCHIVE [ID]]: steps 1 to 13, with the code in ARCHIVE (the release that is tested) in
# /opt/emailsquire/releases/ID. The guide lets people choose that name, so it is not the version. Sets RELEASE_DIR.
# certbot is a stand-in that hands out the certificate of the image.
hand_install() {
    local archive="${1:-$RELEASE_ARCHIVE}" id="${2:-by-hand}"
    RELEASE_DIR=/opt/emailsquire/releases/$id
    install -d -m 0700 "$CERTS"
    cp "$CERT_DIR/$ADMIN_HOST.crt" "$CERTS/good.crt"
    cp "$CERT_DIR/$ADMIN_HOST.key" "$CERTS/good.key"
    certbot_does works
    cp "$archive" /tmp/emailsquire-release.tar.gz
    (
        EMAILSQUIRE_VERSION="$id" EMAILSQUIRE_RELEASE="$RELEASE_DIR"
        DB_PASS="$(openssl rand -hex 24)" DOVEADM_KEY="$(openssl rand -hex 32)"
        export DEBIAN_FRONTEND=noninteractive
        # There is nobody to read, and the console's name is not in DNS.
        less() { cat "$@" > /dev/null; }
        curl() { command curl -q -sS --cacert "$CA_FILE" --resolve "$ADMIN_HOST:443:$OWN_ADDRESS" "$@"; }

        eval "$(guide_step 'Install the packages')"
        eval "$(guide_step 'Create the service user')"
        eval "$(guide_step 'Unpack the release')"
        # v0.2.0 had no such script, so its guide takes this away.
        if [[ -e "$RELEASE_DIR/scripts/emailsquire-setup" ]]; then chmod 0755 "$RELEASE_DIR/scripts/emailsquire-setup"; fi
        eval "$(guide_step 'Write `.env`')"
        eval "$(guide_step 'Create the app tables')"
        eval "$(guide_step 'Serve the console')"
        guide_block 'Create `/etc/emailsquire/php-fpm.conf`' ini > /etc/emailsquire/php-fpm.conf
        guide_block 'Create `/etc/systemd/system/emailsquire-fpm.service`' ini > /etc/systemd/system/emailsquire-fpm.service
        guide_block 'Create `/etc/apache2/sites-available/emailsquire.conf`' apache > "$SITE_CONF"
        touch /etc/letsencrypt/options-ssl-apache.conf # made by the real certbot
        eval "$(guide_step 'Then create three files')"
        eval "$(guide_step 'Install the background units')"
        eval "$(guide_step "Give EmailSquire Dovecot's auth socket")"
        eval "$(guide_step "Move rspamd's DKIM selector map")"
        eval "$(guide_step 'Run doctor, then start')"
        eval "$(guide_step 'Fix every failure')"
        # fail2ban refuses the jail: the app has written no log yet. So the files are there and nobody is banned.
        eval "$(guide_step 'Ban repeated sign-in failures')" || true
        eval "$(guide_step 'Create your server admin account')" > "$ADMIN_LINK"
    ) < /dev/null
    rm "$CERTBOT" /tmp/emailsquire-release.tar.gz
    wait_for_services
}

# The password that set_admin_password gives the administrator, and what sign_in signs in with.
ADMIN_PASSWORD='A long one for mary, 4711'
# set_admin_password: opens the link of hand_install, as a person does in a browser.
set_admin_password() {
    # The app asks haveibeenpwned.com about a new password. The tests must not.
    echo '127.0.0.1 api.pwnedpasswords.com' >> /etc/hosts
    OUT="$(< "$ADMIN_LINK")"
    [[ "$(links)" =~ /setup/([A-Za-z0-9]+)\? ]] || fail 'there is no link for the administrator'
    assert_eq 200 "$(post /api/v1/auth/setup "{\"token\": \"${BASH_REMATCH[1]}\", \"email\": \"$ADMIN_EMAIL\", \"password\": \"$ADMIN_PASSWORD\", \"password_confirmation\": \"$ADMIN_PASSWORD\"}")"
}
signs_in() {
    rm -f "$STATE_DIR/cookies"
    assert_eq 200 "$(post /api/v1/auth/login "{\"email\": \"$ADMIN_EMAIL\", \"password\": \"$ADMIN_PASSWORD\"}")"
}
