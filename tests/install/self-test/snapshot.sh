#!/usr/bin/env bash
# Each change must show up in a snapshot. The failures are handled here so that one container is enough
# for all of them; they count all the same.
# expect: +database emailsquire  utf8mb4_unicode_ci
# expect: +table emailsquire.users  BASE TABLE
# expect: +column emailsquire.users.id  int(11) not null PRI
# expect: -rows mailserver.virtual_users  checksum
# expect: +column mailserver.virtual_users.enabled  tinyint(1) not null default 1
# expect: +/var/vmail  d 0700 vmail:vmail
# expect: +/var/lib/rspamd  d 0750 root:_rspamd
# expect: +/var/spool/postfix/private  d 0755 postfix:root
# expect: +/var/log/emailsquire-setup.log  f 0600 root:root
# expect: +/var/backups/emailsquire  d 0700 root:root
# expect: +/usr/local/bin/new  f 0755 root:root  sha256
# expect: +/etc/new  f 0644 root:root  sha256
# expect: +unit certbot.timer  disabled
# expect: +grant  GRANT SELECT ON `mailserver`.* TO `new`@`localhost`
# shellcheck source=tests/install/lib.sh
. "$(dirname "$0")/../lib.sh"

# sees COMMAND...: runs it and shows what it changed.
sees() {
    local before
    before="$(snapshot)"
    "$@"
    (assert_same_snapshot "$before" "$(snapshot)") || true
}

every_change() {
    sees mariadb -e 'CREATE DATABASE emailsquire COLLATE utf8mb4_unicode_ci; CREATE TABLE emailsquire.users (id INT PRIMARY KEY)'
    sees delete_john
    sees mariadb mailserver -e 'ALTER TABLE virtual_users ADD enabled TINYINT(1) NOT NULL DEFAULT 1'
    sees chmod 0700 /var/vmail
    sees chown root /var/lib/rspamd
    sees chmod 0755 /var/spool/postfix/private
    sees install -m 0600 /dev/null /var/log/emailsquire-setup.log
    sees install -d -m 0700 /var/backups/emailsquire
    sees install -m 0755 /dev/null /usr/local/bin/new
    sees install -m 0644 /dev/null /etc/new
    sees systemctl disable --quiet --now certbot.timer
    sees mariadb -e "CREATE USER 'new'@'localhost'; GRANT SELECT ON mailserver.* TO 'new'@'localhost'"
}
run_parts every_change
