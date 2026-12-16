#!/usr/bin/env bash
# Each change must show up in a snapshot. The failures are handled here so that one container is enough
# for all of them; they count all the same. Each line of output starts with the name of the change, so
# that one change cannot stand in for another.
# expect: app-schema: | +database emailsquire  utf8mb4_unicode_ci
# expect: app-schema: | +table emailsquire.users  BASE TABLE
# expect: app-schema: | +column emailsquire.users.id  int(11) not null PRI
# expect: deleted-row: | -rows mailserver.virtual_users  checksum
# expect: new-column: | +column mailserver.virtual_users.enabled  tinyint(1) not null default 1
# expect: vmail: | +/var/vmail  d 0700 vmail:vmail
# expect: rspamd: | +/var/lib/rspamd  d 0750 root:_rspamd
# expect: postfix: | +/var/spool/postfix/private  d 0755 postfix:root
# expect: log: | +/var/log/emailsquire-setup.log  f 0600 root:root
# expect: backups: | +/var/backups/emailsquire  d 0700 root:root
# expect: usr-local: | +/usr/local/bin/new  f 0755 root:root  sha256
# expect: etc: | +/etc/new  f 0644 root:root  sha256
# expect: unit: | +unit certbot.timer  disabled
# expect: grant: | +grant  GRANT SELECT ON `mailserver`.* TO `new`@`localhost`
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

# sees NAME COMMAND...: runs the command and shows what it changed.
sees() {
    local before name="$1"
    shift
    before="$(snapshot)"
    "$@"
    { (assert_same_snapshot "$before" "$(snapshot)") || true; } 2>&1 | sed "s/^ */$name: /"
}

every_change() {
    sees app-schema mariadb -e 'CREATE DATABASE emailsquire COLLATE utf8mb4_unicode_ci; CREATE TABLE emailsquire.users (id INT PRIMARY KEY)'
    sees deleted-row delete_john
    sees new-column mariadb mailserver -e 'ALTER TABLE virtual_users ADD enabled TINYINT(1) NOT NULL DEFAULT 1'
    sees vmail chmod 0700 /var/vmail
    sees rspamd chown root /var/lib/rspamd
    sees postfix chmod 0755 /var/spool/postfix/private
    sees log install -m 0600 /dev/null /var/log/emailsquire-setup.log
    sees backups install -d -m 0700 /var/backups/emailsquire
    sees usr-local install -m 0755 /dev/null /usr/local/bin/new
    sees etc install -m 0644 /dev/null /etc/new
    sees unit systemctl disable --quiet --now certbot.timer
    sees grant mariadb -e "CREATE USER 'new'@'localhost'; GRANT SELECT ON mailserver.* TO 'new'@'localhost'"
}
run_parts every_change
