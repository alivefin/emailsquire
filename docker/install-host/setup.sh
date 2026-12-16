#!/bin/bash
# Completes the server of docker/trixie-host/ispmail.sh for the install tests: what the guide's installer
# also leaves behind (Apache with a webmail, DKIM keys) and some data. Runs once, while the image is built.
set -euo pipefail
here="$(dirname "$0")"

# The container is privileged, so it shares the kernel and the consoles with the machine it runs on.
# Keep systemd's hands off them: systemd-binfmt, for one, removes the machine's registrations when it
# stops, and then amd64 images no longer run on an ARM Mac.
systemctl mask systemd-binfmt.service proc-sys-fs-binfmt_misc.automount proc-sys-fs-binfmt_misc.mount \
  systemd-sysctl.service systemd-modules-load.service systemd-logind.service getty.target

# With systemd there is a journal, as on a real server.
postconf -X maillog_file
# Dovecot puts sockets here and fails if it starts before Postfix has created the directory.
install -d -o postfix -g root -m 0700 /var/spool/postfix/private

# --- Data: the guide's schema, read by mailserver@127.0.0.1 as ispmail.sh configures the services.
install -d -o mysql -g mysql /run/mysqld
mariadbd-safe > /dev/null 2>&1 &
for _ in $(seq 1 100); do mariadb -e 'SELECT 1' > /dev/null 2>&1 && break; sleep 0.2; done
mariadb <<'SQL'
CREATE DATABASE mailserver;
CREATE USER 'mailserver'@'127.0.0.1' IDENTIFIED BY 'mailserver-test';
GRANT SELECT ON mailserver.* TO 'mailserver'@'127.0.0.1';
SQL
sed 's/{{schema}}/mailserver/g' "$here/trixie.sql" | mariadb
# john keeps the guide's published password; mary gets her own. The guide's demo alias is left out.
mary="$(doveadm pw -s BLF-CRYPT -p marys-own-password)"
mariadb mailserver <<SQL
DELETE FROM virtual_aliases;
UPDATE virtual_users SET password = '$mary' WHERE email = 'mary@example.org';
INSERT INTO virtual_domains (name) VALUES ('example.net');
SQL
mariadb-admin shutdown
wait

# --- DKIM: a key for each domain, and the guide's selector map. The tests check signatures against the
# DNS records in /srv/emailsquire-test/dkim, not against whatever key rspamd has at that moment.
install -d /srv/emailsquire-test/dkim
for entry in 'example.org 2026010101' 'example.net 2026020202'; do
  key="/var/lib/rspamd/dkim/${entry/ /.}.key"
  openssl genrsa -out "$key" 2048
  printf 'v=DKIM1; k=rsa; p=%s\n' "$(openssl rsa -in "$key" -pubout -outform DER | base64 -w0)" \
    > "/srv/emailsquire-test/dkim/${entry/ /.}.txt"
  chown _rspamd:_rspamd "$key"
  chmod u=r,go= "$key"
  echo "$entry" >> /etc/rspamd/dkim_selectors.map
done

# --- Certificates for the two web names. The tests give admin's to emailsquire-setup.
install -d -m 0755 /etc/ssl/emailsquire-test
for name in mail.example.test admin.example.test; do
  openssl req -x509 -newkey rsa:2048 -noenc -days 7300 -subj "/CN=$name" -addext "subjectAltName=DNS:$name" \
    -keyout "/etc/ssl/emailsquire-test/$name.key" -out "/etc/ssl/emailsquire-test/$name.crt"
  chmod 0600 "/etc/ssl/emailsquire-test/$name.key"
done

# --- Apache: Roundcube's place is taken by a page that shows how PHP runs, in the file where certbot
# puts the guide's site.
install -d /var/www/webmail
echo '<?php echo PHP_SAPI;' > /var/www/webmail/index.php
cat > /etc/apache2/sites-available/000-default-le-ssl.conf <<'C'
<VirtualHost *:443>
    ServerName mail.example.test
    DocumentRoot /var/www/webmail
    SSLEngine on
    SSLCertificateFile /etc/ssl/emailsquire-test/mail.example.test.crt
    SSLCertificateKeyFile /etc/ssl/emailsquire-test/mail.example.test.key
</VirtualHost>
C
a2enmod -q ssl
a2ensite -q 000-default-le-ssl

# Where tests/install/run.sh copies the scenarios and the release archive.
mkdir -p /srv/emailsquire-test/release
# Each container gets an id of its own at its first start.
: > /etc/machine-id
# From now on installing a package starts its services.
rm /usr/sbin/policy-rc.d
