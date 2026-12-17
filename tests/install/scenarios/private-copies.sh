#!/usr/bin/env bash
# Setup checks a change in a private copy of a service's configuration, and also looks at such copies before it has
# asked anything. Directories of the original can be links. Whatever setup does in a copy, the original stays as it is.
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"
# shellcheck source=tests/install/serve-lib.sh
. "$(dirname "$0")/../serve-lib.sh"

APACHE=/etc/apache2
COPY=/run/emailsquire-setup/apache2
NONSENSE=$STATE_DIR/nonsense.conf

etc() { snapshot | grep '^/etc'; }
# unchanged COMMAND...: nothing in /etc is another one afterwards.
unchanged() {
    local before
    before="$(etc)"
    "$@"
    assert_same_snapshot "$before" "$(etc)"
}

# make_link KIND PATH: PATH is a link to the directory that was there, which is beside it now.
make_link() {
    mv "$2" "$2-real"
    case "$1" in
        absolute) ln -s "$2-real" "$2" ;;
        relative) ln -s "${2##*/}-real" "$2" ;;
        chain)
            ln -s "${2##*/}-real" "$2-between"
            ln -s "$2-between" "$2"
            ;;
    esac
}
undo_link() {
    rm -f "$1" "$1-between"
    mv "$1-real" "$1"
}

# Everything that setup does in a copy of Apache's configuration. The copy has to be a whole one, too.
all_uses() {
    local start='LOG_FILE=/dev/null; make_work_dir'
    library "$start; copy_apache; test_apache_copy"
    assert_eq 0 "$RC"
    says 'Syntax OK'
    library "$start; works_without_site"
    assert_eq 0 "$RC"
    library "$start; SITES=''; list_sites_with_ours; echo \"\$SITES_WITH_OURS\""
    says emailsquire-setup.invalid
    library "$start; copy_apache; disable_modules $COPY headers; ls $COPY/mods-enabled"
    says rewrite.load
    assert_not_contains "$OUT" headers.load
    library "$start; NEW_MODULES=(substitute); check_site $SITE_CONF && ls $COPY/mods-enabled"
    says substitute.load
    library "$start; NEW_MODULES=(); check_site $NONSENSE"
    assert_eq 1 "$RC"
    says 'would not accept' nonsense
    run_setup "${CERTBOT_OPTIONS[@]}" --dry-run
    assert_eq 0 "$RC"
}
copies_of_apache() {
    local path
    make_link "$1" "$2"
    unchanged all_uses
    undo_link "$2"
}
apache_itself() { copies_of_apache absolute "$APACHE"; }
sites_enabled() { copies_of_apache relative "$APACHE/sites-enabled"; }
sites_available() { copies_of_apache absolute "$APACHE/sites-available"; }
mods_enabled() { copies_of_apache chain "$APACHE/mods-enabled"; }
conf_enabled() { copies_of_apache chain "$APACHE/conf-enabled"; }

# The console's site keeps Apache from starting, so that setup tries the configuration without it.
before_the_confirmation() {
    make_link absolute "$APACHE/sites-enabled"
    rm -r "$LIVE_DIR"
    unchanged run_setup "${CERTBOT_OPTIONS[@]}" --dry-run
    assert_eq 0 "$RC"
    says 'would not start again'
    [[ -L "$SITE_LINK" ]] || fail "$SITE_LINK is gone"
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    undo_link "$APACHE/sites-enabled"
}

# broken_release FILE TEXT: setup refuses a release whose FILE has a mistake, and the files in use stay.
broken_release() {
    local file="$RELEASE_DIR/deploy/$1"
    cp -p "$file" "$STATE_DIR/release-file"
    echo "$2" >> "$file"
    unchanged stops 1 run_setup "${CERTBOT_OPTIONS[@]}"
    cp -p "$STATE_DIR/release-file" "$file"
    completes run_setup "${CERTBOT_OPTIONS[@]}"
}
broken_site() {
    make_link absolute "$APACHE/sites-available"
    broken_release apache/emailsquire.conf.in nonsense
    undo_link "$APACHE/sites-available"
}
dovecot() {
    # Not beside it: setup looks for other API keys in all of /etc/dovecot, and would take its own for one.
    mv /etc/dovecot/conf.d /etc/dovecot-conf.d
    ln -s /etc/dovecot-conf.d /etc/dovecot/conf.d
    broken_release dovecot/99-emailsquire.conf.in 'broken {'
    rm /etc/dovecot/conf.d
    mv /etc/dovecot-conf.d /etc/dovecot/conf.d
}
fail2ban() {
    make_link relative /etc/fail2ban/jail.d
    broken_release fail2ban/jail.d/emailsquire.conf 'x['
    undo_link /etc/fail2ban/jail.d
    make_link absolute /etc/fail2ban
    broken_release fail2ban/jail.d/emailsquire.conf 'x['
    undo_link /etc/fail2ban
}
rspamd() {
    local new="$STATE_DIR/dkim_signing.conf"
    cp /etc/rspamd/local.d/dkim_signing.conf "$new"
    echo 'broken {' >> "$new"
    make_link chain /etc/rspamd/local.d
    unchanged library "LOG_FILE=/dev/null; make_work_dir; MAP_IN_USE=; check_rspamd $new"
    assert_eq 1 "$RC"
    says 'would not accept'
    undo_link /etc/rspamd/local.d
}

# Packages such as phpmyadmin have their file elsewhere in /etc, with a relative link to it.
ordinary_links() {
    install -d /etc/webmail
    echo 'Alias /mailadmin /var/www/webmail' > /etc/webmail/apache.conf
    ln -s ../../webmail/apache.conf "$APACHE/conf-available/webmail.conf"
    ln -s ../conf-available/webmail.conf "$APACHE/conf-enabled/webmail.conf"
    ln -s /etc/webmail/apache.conf "$APACHE/sites-enabled/absolute.conf"
    unchanged all_uses
    library "LOG_FILE=/dev/null; make_work_dir; copy_apache; cat $COPY/conf-enabled/webmail.conf $COPY/sites-enabled/absolute.conf"
    assert_eq 2 "$(grep -c mailadmin <<< "$OUT")"
    a2dissite -q emailsquire
    rm "$SITE_CONF"
    completes run_setup "${CERTBOT_OPTIONS[@]}"
}

# a2ensite links to ../sites-available, which is beside the real directory.
elsewhere() {
    local path real=/srv/apache/sites-enabled before
    a2dissite -q emailsquire
    install -d /srv/apache
    for path in "$APACHE"/sites-enabled/*; do ln -sfn "$(realpath "$path")" "$path"; done
    mv "$APACHE/sites-enabled" "$real"
    ln -s "$real" "$APACHE/sites-enabled"
    systemctl reload apache2
    before="$(ls -l "$real")"
    unchanged stops 3 run_setup "${CERTBOT_OPTIONS[@]}"
    says "$real" '../sites-available' 'Nothing was changed.'
    assert_eq "$before" "$(ls -l "$real")"
    bash -ec "$(grep -E '^ +ln -' <<< "$OUT")"
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    [[ -L "$real/emailsquire.conf" ]] || fail 'the site is not there'
}

# Apache loads every file in sites-enabled, so there no site could be off.
same_directory() {
    local dir="$STATE_DIR/apache" pending="$STATE_DIR/pending"
    mv "$APACHE/sites-enabled" "$STATE_DIR/sites-enabled"
    ln -s sites-available "$APACHE/sites-enabled"
    unchanged stops 3 run_setup "${CERTBOT_OPTIONS[@]}"
    says 'is the same directory as /etc/apache2/sites-available' 'Nothing was changed.'
    echo '-- the command that it shows'
    bash -euc "$(grep -o 'rm /etc/apache2/sites-enabled && .*' <<< "$OUT")"
    assert_eq "$(cd "$APACHE/sites-available" && printf '%s\n' *.conf)" "$(cd "$APACHE/sites-enabled" && printf '%s\n' *)"
    apache2ctl -t
    rm -r "$APACHE/sites-enabled"
    mv "$STATE_DIR/sites-enabled" "$APACHE/sites-enabled"

    echo '-- a change that a run was stopped in there is undone'
    mkdir -p "$dir/sites-available"
    ln -s sites-available "$dir/sites-enabled"
    echo '# staged' > "$dir/sites-available/emailsquire.conf"
    echo x > "$pending"
    library "APACHE_DIR=$dir SITE_CONF=$dir/sites-available/emailsquire.conf SITE_LINK=$dir/sites-enabled/emailsquire.conf
        PENDING_FILE=$pending LOG_FILE=/dev/null; mark_reload() { :; }; note_swap() { :; }; within() { :; }
        PENDING=([file]=\$SITE_CONF [service]=apache2 [backup]=- [old]=- [new]=\$(hash_of \$SITE_CONF) [site]=off [modules]=)
        code=0; undo_change || code=\$?; echo \"code \$code: \$UNDO_TEXT\""
    says 'code 0' 'does not exist'
    [[ ! -e "$dir/sites-available/emailsquire.conf" && ! -e "$pending" ]] || fail 'the file or the record is left'
    [[ -L "$SITE_LINK" ]] || fail 'the console'"'"'s own site was disabled'
    rm -r "$dir"
}

# mods-enabled is in another place without mods-available beside it, and no module has to be enabled.
mods_elsewhere() {
    local path real=/srv/apache/mods-enabled
    install -d /srv/apache
    for path in "$APACHE"/mods-enabled/*; do ln -sfn "$(realpath "$path")" "$path"; done
    mv "$APACHE/mods-enabled" "$real"
    ln -s "$real" "$APACHE/mods-enabled"
    unchanged completes run_setup "${CERTBOT_OPTIONS[@]}"
    rm "$APACHE/mods-enabled"
    mv "$real" "$APACHE/mods-enabled"
}

installed() {
    RELEASE_DIR="$(extract_release)"
    delete_john
    install -d -m 0700 "$CERTS"
    make_cert good "$ADMIN_HOST" -days 60
    CA_FILE="$CERTS/good.crt"
    install -D /dev/null /etc/letsencrypt/accounts/acme-v02.api.letsencrypt.org/directory/1/regr.json
    certbot_does works
    completes run_setup "${CERTBOT_OPTIONS[@]}"
    { cat "$SITE_CONF"; echo nonsense; } > "$NONSENSE"
    local step
    for step in apache_itself sites_enabled sites_available mods_enabled conf_enabled before_the_confirmation broken_site \
        dovecot fail2ban rspamd ordinary_links elsewhere same_directory mods_elsewhere; do
        printf -- '--- %s\n' "$step"
        "$step"
    done
    assert_modphp_works
    assert_mail_works
}

run_parts installed
