# Install and operate EmailSquire

This guide adds EmailSquire to a working ISPmail server on Debian Trixie. You keep the guide's Postfix, Dovecot 2.4, MariaDB and rspamd installation. EmailSquire uses the existing `virtual_domains`, `virtual_users` and `virtual_aliases` tables and creates its own schema beside them. Laravel migrations change only the app schema.

On a server set up with the ISPmail guide's installer, the [quick install](#quick-install) is all you need: it runs `scripts/emailsquire-setup`, which checks the server, shows what it will do and does it. Later releases are installed with the same script ([section 16](#16-upgrade-emailsquire)).

The numbered sections explain the parts of an installation. Sections 1 to 12 are also the manual way, for servers that `emailsquire-setup` refuses, such as one with another schema name or other paths than the guide's. Sections 13 to 18 are for every installation: doctor, importing from ISPmail Admin, optional features, modules, upgrades, backups and troubleshooting.

The examples use `mailserver` for the existing schema, `emailsquire` for the app schema, `admin.example.org` for the console and `mail.example.org` for IMAP and SMTP. Replace the example names, release identifier and all `REPLACE_...` values before running commands. No example password is suitable for use. Shell commands on the mail host are run as root unless they explicitly use `runuser`; build commands are run as your build user on a separate machine.

The release contains every configuration file that EmailSquire adds to the server, in `deploy/`. The ISPmail installer (`ispmail.sh` v0.5) already runs Apache with certbot on ports 80/443 and Roundcube under mod_php. EmailSquire gets its own Apache vhost and FPM master; leave Roundcube's vhost and PHP handler alone. The reasons behind the layout are in [backend-plan.md](backend-plan.md). Your backup destination is a local choice.

## Quick install

This is the way for a 64-bit Debian Trixie server set up with the ISPmail guide's installer and its default paths and names. You need root on the mail server and a release that contains `scripts/emailsquire-setup`. Mail keeps working during the installation.

1. **Point a DNS name for the console at this server**, here `admin.example.org`: an A record, and an AAAA record only if the server has IPv6. It must be a name of its own, not the webmail's. Ports 80 and 443 must be open: certbot gets the console's certificate over port 80, and the console itself answers on port 443. If you have a certificate of your own, see [Use your own certificate](#use-your-own-certificate).

2. **Remove the guide's example mailbox** if it is still there. Its password is published, so setup refuses to go on while it works:

   ```sh
   mariadb mailserver -e "DELETE FROM virtual_users WHERE email = 'john@example.org'"
   ```

3. **Get the release archive onto the server.** Build it on another machine as in [section 3](#3-get-the-code-and-build-a-release), then copy it over:

   ```sh
   scp dist/emailsquire-REPLACE_WITH_VERSION.tar.gz root@mail.example.org:/tmp/emailsquire-release.tar.gz
   ```

4. **Extract it on the server**, as root, into a directory named after its version. Do the rest in the same shell, because the next steps use `$dir`:

   ```sh
   version="$(tar -xzOf /tmp/emailsquire-release.tar.gz ./VERSION)"
   dir="/opt/emailsquire/releases/$version"
   install -d -o root -g root -m 0755 /opt/emailsquire /opt/emailsquire/releases "$dir"
   tar -xzf /tmp/emailsquire-release.tar.gz --no-same-owner -C "$dir"
   ```

   Change no modes or owners afterwards: the archive has the right ones. EmailSquire runs from this directory, so keep it there.

5. **Bring the server's packages up to date,** at a time when a short restart of the mail services does not matter. Setup installs only what is missing and never upgrades other packages. If what it installs needs newer versions of packages that are there, it stops and asks you to do this first:

   ```sh
   apt-get update && apt-get upgrade
   ```

6. **Look at the plan first.** This checks the server and changes nothing:

   ```sh
   "$dir/scripts/emailsquire-setup" --dry-run
   ```

   It asks for the console's name, the name that mail programs use, your email address and, if you want, the webmail's address. Then it lists either everything that has to be fixed first, and how, or what it would do.

7. **Install:**

   ```sh
   "$dir/scripts/emailsquire-setup"
   ```

   It asks the same questions, shows the plan and starts only after you answer `y`. certbot may ask for an email address and your agreement to its terms. Over SSH, run it inside `tmux` or `screen`: if the connection drops, setup ends where it is, and has to be run again.

8. **Open the link that it shows at the end** and set your password. The link is secret and works once, and it is only on the terminal, not in the log. If you lose it before you have set the password, run setup again for a new one. Then set up an authenticator app or a passkey, which the console asks for.

9. **Copy `/etc/emailsquire/.env` to a safe place outside the server.** Its `APP_KEY` encrypts the second factors, and without it nobody can read them in a backup of the database.

Read the list "Please note:" at the end of the output, if there is one. It names everything that is left for you to do. Then:

- If the server signs its mail with DKIM already, read the existing keys into the console: open each domain's DNS tab as the administrator and choose “Read keys from the server”. Mail is signed as before, also without this.
- [Import ISPmail Admin data](#14-import-from-ispmail-admin) if you used it.
- Set up [backups](#17-back-up-and-restore).

To install without questions, for example from a script, give the answers as options:

```sh
"$dir/scripts/emailsquire-setup" --yes --admin-host=admin.example.org \
    --mail-host=mail.example.org --admin-email=you@example.org
```

`--yes` also accepts what setup would otherwise ask about, such as a name that does not lead to this server yet. certbot must already have an account on the server, because setup does not agree to Let's Encrypt's terms for you; if it has none, setup stops and shows the command to run once. Without a terminal no link is shown either. Make one yourself then:

```sh
/opt/emailsquire/current/scripts/root-artisan emailsquire:create-admin you@example.org
```

`--webmail-url=` and the other options are in `"$dir/scripts/emailsquire-setup" --help`. Start the script directly as shown, not with `bash` in front of it.

### What setup changes

- It installs the Debian packages that are missing: PHP 8.4 with FPM, Apache, certbot and fail2ban. It never upgrades or removes other packages. On a server that had no fail2ban, Debian's fail2ban also turns on its jail for SSH: an address from which five logins fail within ten minutes is blocked for ten minutes. If you share an address with others, for example behind NAT, see `/etc/fail2ban/jail.d/defaults-debian.conf`.
- It creates the system user `emailsquire`, the database `emailsquire`, and the MariaDB accounts `emailsquire_app`, `vmail` and `_rspamd` with only the rights they need.
- It adds files of its own: `/etc/emailsquire/`, `/etc/dovecot/conf.d/99-emailsquire.conf`, `/etc/rspamd/emailsquire/` for the list of DKIM selectors, the Apache site `emailsquire.conf`, the units `emailsquire-*` and a fail2ban filter and jail. The link `/opt/emailsquire/current` leads to the release in use. The app keeps its files in `/var/lib/emailsquire/`, and the mail of deleted mailboxes goes to `/var/vmail/.emailsquire-trash/`.
- It changes one file that is not its own: in `/etc/rspamd/local.d/dkim_signing.conf`, `selector_map` gets a new path, so that the console can manage DKIM keys. The existing list of selectors is copied there. The plan shows the exact change.
- It enables the Apache modules that the console's site needs, if they are off: `mime`, `socache_shmcb`, `ssl`, `proxy`, `proxy_fcgi`, `headers` and `rewrite`.
- It reloads Dovecot, rspamd, Apache and fail2ban where something has changed. Each change is checked before it goes live, and taken back if the service does not accept it. Postfix and your webmail's site are not changed.

| Where | What |
| --- | --- |
| `/var/log/emailsquire-setup.log` | What each run did from the moment it began to change something. Dry runs and runs that were refused write nothing. It has no passwords, keys or links in it. |
| `/var/backups/emailsquire/setup-<date-time>/` | Every file that a run replaced, under its full path. |
| `/etc/emailsquire/.env` | The app's settings and secrets ([section 4](#4-configure-env)). |
| `/etc/emailsquire/setup.conf` | Your answers, for the next run. Once `.env` exists, its values count for the host names, the webmail and the port. The administrator's address and the paths of your own certificate still come from here. |

### Run it again

You can run setup again at any time. It continues an installation that was stopped, adds what is missing, and changes and restarts nothing if everything is in place. Run it from the release that is installed, which is also at `/opt/emailsquire/current/scripts/emailsquire-setup`. Another release needs [`--upgrade`](#16-upgrade-emailsquire).

- **Your changes stay.** If you have edited one of EmailSquire's files, setup keeps your version, shows how it differs from its own and names the file at the end. It hides lines that could hold a secret and gives the command that shows everything. `.env` is never rewritten; after you change it, a run of setup rebuilds the caches and restarts what uses them.
- **Units that you have disabled or masked stay off,** and setup says what does not happen without them. The only exception is `emailsquire-fpm.service`, because there is no console without it: setup enables it again if it is disabled, and refuses to go on if it is masked.
- **The timer that deletes old mail is handled with care.** `emailsquire-maildir-purge.timer` deletes the mail of deleted mailboxes 30 days after it was moved to `/var/vmail/.emailsquire-trash`. Setup turns it on only on a new installation with nothing in that directory. Otherwise look at what is in there, then turn it on yourself:

  ```sh
  systemctl enable --now emailsquire-maildir-purge.timer
  ```

### When setup stops

Setup says what is wrong and what to do about it. Its exit code tells how far it came:

| Exit code | Meaning |
| --- | --- |
| 0 | Done. |
| 1 | A step failed. Fix the cause and run the same command again; it continues. Details are at the end of `/var/log/emailsquire-setup.log`. |
| 2 | Wrong options, or no terminal to ask on. |
| 3 | Refused, or you did not confirm. Nothing was changed, except that a change to Dovecot, rspamd or Apache that an earlier run was stopped in is undone first. |

Some cases need more than the message:

- **certbot gets no certificate.** Check that the console's A and AAAA records lead to this server and that Let's Encrypt can reach port 80. Let's Encrypt allows only a few failed attempts an hour.
- **The webmail is down after setup was stopped or a certificate went missing.** Take the console's site away and start Apache. The next run of setup enables it again:

  ```sh
  a2dissite emailsquire.conf
  systemctl start apache2
  ```

- **Setup says that visitors who use the server's IP address would see the console.** Apache shows them the site whose file name comes first. The installer's sites are named `000-…` and stay first. If yours has a later name, the plan shows the commands that rename it; run them before you go on if you want to keep the webmail there.
- **Setup says that Apache has no site for port 80 or 443,** or only one for all ports. The console would then take over the webmail's own name too, so setup refuses. Run the commands that it prints, which make sure that the webmail keeps its place, and start again.
- **Dovecot logs to a file.** Setup needs the journal to see whether Dovecot accepts its file. The easy way is to set `log_path = syslog` and restart Dovecot. If you want to keep the log file, write the file yourself with steps 1 to 4 of [section 9](#9-add-the-dovecot-auth-socket-and-doveadm-api). Begin with step 1: without the user `emailsquire`, Dovecot does not start again with that file.
- **Dovecot already has an API key.** It can have only one. If nothing uses the old key, remove the line `doveadm_api_key` that setup names and start again. Otherwise `emailsquire-setup` cannot be used on this server: install by hand with sections 1 to 12, and later [upgrade by hand](#upgrade-by-hand).
- **Port 8080 is in use.** Choose another one for Dovecot's API with `--doveadm-port=`. Once `/etc/emailsquire/.env` exists, that option no longer counts: change the port in `DOVEADM_URL` there.
- **Setup says that other accounts can change places where it writes as root,** for example after `chown -R emailsquire /var/lib/emailsquire`. Root would then write through what another account has put there. Run the commands that it prints: they change only the directories and files that it names, so the app's storage and cache stay the app user's. Setup does not do that itself, because it cannot know why they were changed.
- **apt needs a proxy.** Set it in apt's own configuration, in `/etc/apt/apt.conf.d/`. Setup ignores `http_proxy` and all other variables of your shell.
- **Setup is finished but "could not see the console".** Your Apache rules do not let the server's own address in. Open the console from an address that they allow.

A service can need up to a minute to show that it has read a new file, so a pause there is normal.

### Use your own certificate

To use a certificate that you have, give setup both files with their full paths, the certificate with its chain:

```sh
"$dir/scripts/emailsquire-setup" --cert=/etc/ssl/admin.example.org.pem --key=/etc/ssl/private/admin.example.org.key
```

Apache reads them from that place, so leave them there. The paths are remembered. When you replace the files, run setup again or reload Apache (`systemctl reload apache2`), because Apache goes on with the old certificate until then. `--cert= --key=` changes back to certbot.

Certificates that setup gets with certbot are renewed and loaded without your help. If setup uses one that you got with certbot before, it checks whether anything reloads Apache after a renewal. If nothing does, it shows this command:

```sh
printf '#!/bin/sh\nsystemctl reload apache2\n' | install -D -m 0755 /dev/stdin /etc/letsencrypt/renewal-hooks/deploy/reload-apache
```

## 1. Check requirements

`emailsquire-setup` checks all of this and installs the missing packages. Follow sections 1 to 12 only if you install by hand.

1. Confirm that you already run the Trixie ISPmail stack. Its package names are `mariadb-server`, `postfix`, `postfix-mysql`, `dovecot-core`, `dovecot-imapd`, `dovecot-lmtpd`, `dovecot-mysql` and `rspamd`. This guide does not reinstall the mail stack. Restored Bookworm data on a Trixie server is supported, including legacy password hashes and a missing domain-name unique index; doctor reports these.

2. Install the application runtime and web-server packages you are missing:

   ```sh
   apt-get update
   apt-get install php8.4-fpm php8.4-cli php8.4-mysql php8.4-intl \
       php8.4-mbstring php8.4-xml php8.4-curl apache2 certbot \
       python3-certbot-apache fail2ban ca-certificates
   php -v
   php -m
   ```

   You need PDO MySQL, OpenSSL and POSIX in CLI PHP for the helpers, and the Laravel extensions in FPM. The project's PHP requirement is `^8.4`. Builds use Composer 2 and Node.js 22, as in CI; use at least 22.12 for the locked Vite dependencies. Neither is needed on the mail host when you deploy a built release.

3. Reserve a separate HTTPS origin for EmailSquire, apart from Roundcube. Passkeys require a secure browser origin, and the session cookie is Secure by default. `APP_URL` must name the exact HTTPS origin you will visit. Point its DNS at this server; section 6 obtains a certificate through the existing certbot setup before enabling the HTTPS vhost.

4. Check the existing users, directories and socket:

   ```sh
   getent passwd vmail _rspamd
   stat /var/vmail /var/lib/rspamd/dkim
   ls -l /run/mysqld/mysqld.sock
   ```

   Mail homes are `/var/vmail/<domain>/<local>/Maildir`; the helper archives the entire `<local>` home, including Sieve files. `/var/vmail` belongs to `vmail:vmail` (the test host uses `0750`), and the DKIM directory belongs to `_rspamd:_rspamd`. Do not give the app user access to mail contents or DKIM private keys. Keep the host clock synchronised for TOTP and task timestamps. Allow system DNS lookups and, if you enable HIBP checks, outbound HTTPS.

## 2. Create the OS user and prepare database access

`emailsquire-setup` does this section. These are the steps by hand.

1. Create the application user and deployment directories:

   ```sh
   useradd --system --user-group --no-create-home --shell /usr/sbin/nologin emailsquire
   install -d -o root -g root -m 0755 /opt/emailsquire/releases
   install -d -o root -g emailsquire -m 0750 /etc/emailsquire
   install -d -o root -g root -m 0755 /var/lib/emailsquire
   install -d -o emailsquire -g emailsquire -m 0750 /var/lib/emailsquire/storage
   install -d -o emailsquire -g emailsquire -m 0750 /var/lib/emailsquire/cache
   ```

   If `emailsquire` already exists, inspect it rather than re-creating it. PHP-FPM, the Laravel queue and scheduler run as this user. The maildir helper runs as `vmail`; the DKIM helper runs as `_rspamd`.

2. As the MariaDB administrator, create only the empty app schema:

   ```sh
   mariadb <<'SQL'
   CREATE DATABASE emailsquire CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
   SQL
   ```

   Use a single MariaDB instance and a single runtime connection: its default schema is `emailsquire`, and the guide tables are schema-qualified with `EMAILSQUIRE_GUIDE_SCHEMA`. This lets transactions span both schemas. Do not reuse the guide's `mailadmin` account or grant schema-wide privileges to the app. The app needs no DDL rights.

3. Plan the accounts now, but apply their grants after migrations in section 5. `emailsquire:grants` refuses to work unless it can see all the required app tables. Its defaults are:

   | Account | Authentication and access |
   | --- | --- |
   | `emailsquire_app@localhost` | Password from `DB_PASSWORD`; `SELECT, INSERT, UPDATE, DELETE` on the three guide tables and ordinary app tables, `INSERT, SELECT` on `audit_log`, and `SELECT` on `migrations`. Grants are per table. |
   | `vmail@localhost` | `unix_socket`, no password; only `SELECT (email)` on `mailserver.virtual_users`, plus task reads and updates to the result/status columns. |
   | `_rspamd@localhost` | `unix_socket`, no password; `SELECT` on `mailserver.virtual_domains`, plus task reads and updates to the result/status columns. |
   | `root@localhost` via `migrator` | Debian's root socket authentication, used by root-run migrations and grant generation; never the runtime connection. |

   Both helpers receive `SELECT` and `UPDATE (status, attempts, last_error, note, result, run_after, updated_at)` on `emailsquire.helper_tasks`. They cannot rewrite task instructions, insert tasks or write `applied_at`. Their MariaDB account names must match their effective OS user names.

   Check any existing accounts with `SHOW GRANTS`. `CREATE USER IF NOT EXISTS` neither resets their passwords/authentication nor removes excess grants. Prefer Debian's passwordless root socket authentication. If it is unavailable, use the separate root-controlled procedure in section 5 to supply administrator credentials only to the command that needs them. Never put a privileged password in the runtime `.env` or configuration cache.

## 3. Get the code and build a release

1. On your build machine, obtain the intended revision:

   ```sh
   git clone https://github.com/alivefin/emailsquire.git
   cd emailsquire
   git switch --detach REPLACE_WITH_REVIEWED_TAG_OR_COMMIT
   composer install --no-dev --classmap-authoritative --no-interaction
   npm ci && npm run build
   ```

   `npm run build` runs TypeScript checking and Vite. The result must include `vendor/autoload.php` and `public/build/manifest.json`. Do not run `composer setup` on the mail server: that development script also creates configuration, generates a key and runs migrations.

2. Build and verify the deployment tarball with the repository's scripts:

   ```sh
   scripts/build-release.sh
   scripts/verify-release.sh dist/*.tar.gz
   ```

   The build script rebuilds from committed `HEAD`, installs production Composer dependencies and builds the SPA; it does not package working-tree edits. CI's `release` job uploads the same tarball as the `emailsquire-release` artifact on `main`. Transfer the archive to the host. Build without production secrets; configuration caches are generated on the host.

3. On the mail host, extract as root into a new release directory. The archive has its files at the archive root, and its file `VERSION` names the release:

   ```sh
   EMAILSQUIRE_VERSION="$(tar -xzOf /tmp/emailsquire-release.tar.gz ./VERSION)"
   EMAILSQUIRE_RELEASE="/opt/emailsquire/releases/$EMAILSQUIRE_VERSION"
   install -d -o root -g root -m 0755 /opt/emailsquire /opt/emailsquire/releases "$EMAILSQUIRE_RELEASE"
   tar -xzf /tmp/emailsquire-release.tar.gz --no-same-owner -C "$EMAILSQUIRE_RELEASE"
   ```

   Use a new directory each time. With `--no-same-owner` everything belongs to root, and the modes come from the archive: directories `0755`, files `0644`, and `0755` for `scripts/emailsquire-setup` and `scripts/root-artisan`. So `vmail` and `_rspamd` can read their helpers, and no service user can change the code. Do not change the modes afterwards: without its own, `emailsquire-setup` does not start.

   With `emailsquire-setup`, stop here and run it. It does the next step and everything up to section 12.

4. By hand only: for this first installation, initialise persistent storage and move bootstrap cache outside the code tree:

   ```sh
   cp -a "$EMAILSQUIRE_RELEASE/storage/." /var/lib/emailsquire/storage/
   mv "$EMAILSQUIRE_RELEASE/storage" "$EMAILSQUIRE_RELEASE/storage.dist"
   ln -s /var/lib/emailsquire/storage "$EMAILSQUIRE_RELEASE/storage"
   mv "$EMAILSQUIRE_RELEASE/bootstrap/cache" "/var/lib/emailsquire/cache/$EMAILSQUIRE_VERSION"
   ln -s "/var/lib/emailsquire/cache/$EMAILSQUIRE_VERSION" "$EMAILSQUIRE_RELEASE/bootstrap/cache"
   chown -R emailsquire:emailsquire /var/lib/emailsquire/storage /var/lib/emailsquire/cache
   chmod -R go-rwx /var/lib/emailsquire/storage /var/lib/emailsquire/cache
   ln -s /etc/emailsquire/.env "$EMAILSQUIRE_RELEASE/.env"
   ln -s "$EMAILSQUIRE_RELEASE" /opt/emailsquire/current
   ```

   Each release gets its own cache directory. Cached configuration contains secrets, so it must not be world-readable. Shared storage keeps logs, compiled views and runtime files across releases. `storage.dist` holds only the release's original storage skeleton.

## 4. Configure `.env`

`emailsquire-setup` writes this file with new secrets if there is none, and never changes the contents of an existing one. Steps 1 and 2 are the manual way. The tables in steps 3 and 4 explain the settings for every installation. After you change a setting, run `/opt/emailsquire/current/scripts/emailsquire-setup` again, or rebuild the caches and restart the services yourself as in [section 5](#5-migrate-and-apply-grants).

1. By hand, on a fresh installation only, create `/etc/emailsquire/.env` from the example, then edit it as root. If it already exists, edit it without copying over it:

   ```sh
   install -o root -g emailsquire -m 0640 /opt/emailsquire/current/.env.example /etc/emailsquire/.env
   ```

   The release's `.env` symlink points here. The file remains `root:emailsquire 0640`, inaccessible to both helpers and Apache's `www-data`. Fill in at least these values:

   ```dotenv
   APP_NAME=EmailSquire
   APP_ENV=production
   APP_DEBUG=false
   APP_URL=https://admin.example.org
   APP_KEY=
   APP_LOCALE=en
   APP_FALLBACK_LOCALE=en
   APP_MAINTENANCE_DRIVER=file

   DB_CONNECTION=mysql
   DB_SOCKET=/run/mysqld/mysqld.sock
   DB_HOST=localhost
   DB_PORT=3306
   DB_DATABASE=emailsquire
   DB_USERNAME=emailsquire_app
   DB_PASSWORD=REPLACE_WITH_APP_DB_PASSWORD
   DB_CHARSET=utf8mb4
   DB_COLLATION=utf8mb4_unicode_ci
   EMAILSQUIRE_GUIDE_SCHEMA=mailserver

   SESSION_DRIVER=database
   SESSION_LIFETIME=30
   SESSION_COOKIE=__Host-emailsquire
   SESSION_SECURE_COOKIE=true
   SESSION_HTTP_ONLY=true
   SESSION_SAME_SITE=strict
   SESSION_PATH=/
   SESSION_DOMAIN=null
   SESSION_ENCRYPT=false
   CACHE_STORE=database
   QUEUE_CONNECTION=database
   DB_QUEUE_RETRY_AFTER=150
   FILESYSTEM_DISK=local

   LOG_CHANNEL=stack
   LOG_STACK=single
   LOG_LEVEL=info
   MAIL_MAILER=smtp
   MAIL_HOST=127.0.0.1
   MAIL_PORT=25
   MAIL_FROM_NAME="EmailSquire"
   EMAILSQUIRE_MAIL_FROM=emailsquire@mail.example.org
   EMAILSQUIRE_MAIL_HOST=mail.example.org
   EMAILSQUIRE_WEBMAIL_URL=https://webmail.example.org/
   EMAILSQUIRE_SUPPORT_CONTACT="Your support team, help@example.org"
   EMAILSQUIRE_SERVER_IPS=192.0.2.10,2001:db8::10

   EMAILSQUIRE_HIBP=true
   EMAILSQUIRE_REQUIRE_TWO_FACTOR=admins
   EMAILSQUIRE_API_TOKENS=admins
   EMAILSQUIRE_MANAGERS_CAN_SHARE=false
   DOVEADM_URL=http://127.0.0.1:8080/doveadm/v1
   DOVEADM_API_KEY=REPLACE_WITH_RANDOM_DOVEADM_KEY
   DOVECOT_AUTH_SOCKET=/run/dovecot/emailsquire-auth
   ```

2. Generate the first application key without having Artisan edit the configuration:

   ```sh
   cd /opt/emailsquire/current
   runuser -u emailsquire -- php artisan key:generate --show
   ```

   Put the printed value into `APP_KEY` as root. Preserve it across releases and backups. It encrypts TOTP secrets, recovery codes and sensitive queued mail jobs. `APP_PREVIOUS_KEYS` accepts comma-separated old keys for Laravel decryption during rotation. Do not generate a new key as an upgrade step.

   Passkey user handles use `PASSKEYS_USER_HANDLE_SECRET`, which defaults to `APP_KEY`. This optional setting lets you keep handles stable when rotating `APP_KEY`. Before rotation, preserve the existing `PASSKEYS_USER_HANDLE_SECRET` unchanged; if it has never been set, set it to the exact current `APP_KEY` string, including its `base64:` prefix, before replacing `APP_KEY`. Do not substitute a new random value for existing credentials. On a fresh installation you may choose a separate strong secret before enrolling any passkeys. Back it up and keep it stable across releases and restores. Rebuild config cache after setting it, and test account recovery and existing TOTP/passkeys before removing an old encryption key.

3. Review what the settings do:

   | Keys | Meaning |
   | --- | --- |
   | `APP_NAME`, `APP_ENV`, `APP_DEBUG` | Name, environment and error disclosure. Use `production` and `false`; the web app refuses debug mode in production. Never use `e2e` or `testing` on the mail server. |
   | `APP_URL` | URL for setup, reset and invitation links. Its host is the passkey RP ID; its scheme, host and port are the sole allowed passkey origin. Use one stable origin, with no application subdirectory. A hostname change affects enrolled passkeys. |
   | `APP_LOCALE`, `APP_FALLBACK_LOCALE` | English (`en`) or Finnish (`fi`); English is the default/fallback. Users and browsers can choose their language. `APP_FAKER_LOCALE` is for development fixtures. |
   | `APP_MAINTENANCE_DRIVER`, `APP_MAINTENANCE_STORE` | Use the file driver for this single-host layout. The store matters only for cache maintenance mode. |
   | `DB_CONNECTION`, `DB_DATABASE`, `DB_USERNAME`, `DB_PASSWORD` | Runtime connection and app schema; guide reads and writes use the same connection. Use `mysql` with MariaDB. |
   | `DB_SOCKET`, `DB_HOST`, `DB_PORT` | A non-empty socket selects the local Unix socket here; otherwise host/port select TCP. The grants' account host must match the connection. Leave `DB_URL` unset so it cannot override these settings. |
   | `DB_CHARSET`, `DB_COLLATION` | Keep `utf8mb4` / `utf8mb4_unicode_ci`. Maildir task matching relies on a case-insensitive collation. `MYSQL_ATTR_SSL_CA` is for an alternative TLS DB connection, not this socket layout. |
   | `DB_MIGRATOR_SOCKET`, `DB_MIGRATOR_USERNAME`, `DB_MIGRATOR_PASSWORD` | The `migrator` connection defaults to `/run/mysqld/mysqld.sock`, `root` and an empty password; its schema comes from `DB_DATABASE`. Leave these unset in runtime `.env`. Alternative administrator credentials belong only in the root-controlled command environment in section 5. `config:cache` serialises every connection, even unused ones, so never run it with privileged passwords in the environment. |
   | `EMAILSQUIRE_GUIDE_SCHEMA` | Existing guide schema, default `mailserver`; there is no separate guide connection. Match helper `--guide-schema` if you change it. |
   | `SESSION_DRIVER`, `SESSION_LIFETIME`, `SESSION_ENCRYPT` | Database sessions, 30-minute idle expiry, optional session-payload encryption. The app also enforces 12-hour console and 2-hour portal absolute limits. |
   | `SESSION_COOKIE`, `SESSION_SECURE_COOKIE`, `SESSION_HTTP_ONLY`, `SESSION_SAME_SITE`, `SESSION_PATH`, `SESSION_DOMAIN` | Keep `__Host-emailsquire`, Secure, HttpOnly, Strict, `/`, and no Domain. These require HTTPS. Keep `SESSION_EXPIRE_ON_CLOSE` at default `false` unless you want browser-close expiry. |
   | `SESSION_CONNECTION`, `SESSION_TABLE`, `SESSION_STORE`, `SESSION_PARTITIONED_COOKIE` | Leave unset/default: app connection, `sessions`, no separate store, no partitioned cookie. A different session table needs matching migrations/grants. |
   | `CACHE_STORE`, `CACHE_PREFIX` | Database cache supports rate limits, single-use codes/challenges and capabilities. Optional prefix, default derived from `APP_NAME`; keep it stable. Leave `DB_CACHE_CONNECTION`, `DB_CACHE_TABLE`, `DB_CACHE_LOCK_CONNECTION`, `DB_CACHE_LOCK_TABLE` at defaults for the app's cache/lock tables. |
   | `QUEUE_CONNECTION`, `DB_QUEUE_RETRY_AFTER` | Database jobs sent by the queue service. Retry-after defaults to 150 seconds and must exceed the DNS job's 100-second timeout. |
   | `DB_QUEUE_CONNECTION`, `DB_QUEUE_TABLE`, `DB_QUEUE`, `QUEUE_FAILED_DRIVER` | Leave default app connection, `jobs`, `default`, `database-uuids`; failed jobs go to `failed_jobs`. |
   | `FILESYSTEM_DISK` | Keep `local`; it is app storage, not Maildir access. No public storage symlink is required for the SPA. |
   | `LOG_CHANNEL`, `LOG_STACK`, `LOG_LEVEL` | `stack` with `single` writes `storage/logs/laravel.log`, the shipped fail2ban path. Include warning-level messages and arrange log rotation. `daily` uses dated files (`LOG_DAILY_DAYS`, default 14), requiring a jail logpath change. |
   | `LOG_DEPRECATIONS_CHANNEL`, `LOG_DEPRECATIONS_TRACE` | Default null channel and no trace; optional deprecation logging. Avoid exposing exception arguments. |
   | `MAIL_MAILER`, `MAIL_HOST`, `MAIL_PORT` | SMTP to local Postfix at `127.0.0.1:25`; every app email is queued. The app uses STARTTLS whenever Postfix offers it, as the ISPmail guide's Postfix requires. The certificate is not checked when `MAIL_HOST` is this machine (`localhost`, `127.*` or `[::1]`), because it never names that address; for any other host it is checked. |
   | `MAIL_SCHEME`, `MAIL_URL`, `MAIL_USERNAME`, `MAIL_PASSWORD` | Leave unset for local SMTP without auth; STARTTLS needs no setting. If `MAIL_URL` is set, its host replaces `MAIL_HOST`, also for the certificate check. The sources specify this local transport, not a remote relay deployment. |
   | `MAIL_EHLO_DOMAIN`, `MAIL_FROM_NAME` | EHLO defaults to `APP_URL`'s host; sender display name defaults to `APP_NAME`. |
   | `EMAILSQUIRE_MAIL_FROM` | Actual sender for all mail, overriding Laravel's from address. Default `emailsquire@<hostname>`; choose a valid address/domain whose delivery and SPF/DKIM you have checked. Doctor checks that the app can send from it and that Postfix accepts it as a sender, not SPF/DKIM or delivery. |
   | `EMAILSQUIRE_MAIL_HOST` | Mail client hostname on your TLS certificate, default this host's name. Welcome mail/portal show IMAP 993 with TLS and SMTP 587 with STARTTLS; DNS checks use it too. Distinct from SMTP `MAIL_HOST`. |
   | `EMAILSQUIRE_WEBMAIL_URL` | Optional link in welcome mail and portal. Require an HTTPS webmail URL in production, or leave it empty to omit the link. Code accepts HTTP unchanged as permissive validation; that does not guarantee TLS or make HTTP suitable for production. |
   | `EMAILSQUIRE_SUPPORT_CONTACT` | Optional plain text, at most 200 characters, for portal Help if the domain has no manager. Empty shows generic help. |
   | `EMAILSQUIRE_SERVER_IPS` | Comma-separated public IPv4/IPv6 for PTR/SPF checks. Empty uses the mail host's A/AAAA records. Set actual public addresses behind NAT; remove the documentation IPs above. |
   | `EMAILSQUIRE_HIBP` | Default true; rejects compromised passwords using the Have I Been Pwned range API. No plaintext password is sent. Set false only as a deliberate policy for a server without that outbound access. |
   | `EMAILSQUIRE_REQUIRE_TWO_FACTOR` | `emailsquire.require_two_factor`: `admins` by default, or `everyone` for all console users. Confirmed TOTP or a usable passkey satisfies it. `off` is for tests; doctor fails it in production. No mailbox-owner 2FA is added. |
   | `EMAILSQUIRE_API_TOKENS` | Who may create and use API tokens for scripts and AI agents: `admins` (server admins, the default, also when the line is missing), `everyone` (all console users) or `off`. Any other value means `off`. A token never does more than its user may. After a change, the tokens of users it no longer covers stop working, but they are not revoked: those that have not expired work again if you allow them again. Until then, users see the tokens they have left on My profile and can revoke them there. Section 18 has what revokes them. |
   | `EMAILSQUIRE_MANAGERS_CAN_SHARE` | Default false. True lets managers invite people and change domain access; server admins always can. |
   | `EMAILSQUIRE_MODULES`, `EMAILSQUIRE_MODULES_ROOT`, `EMAILSQUIRE_MODULES_REQUIRE_ROOT_OWNER` | Optional add-on modules (section 15a). `EMAILSQUIRE_MODULES` is a comma-separated list of module directories, empty by default, so nothing loads. `EMAILSQUIRE_MODULES_ROOT` is the directory every listed module must lie below, default `/opt/emailsquire-modules`. The ownership check is on by default; `false` turns it off only when `APP_ENV` is `testing`, `e2e` or `local`. Elsewhere the setting is ignored and doctor fails it. |
   | `DOVEADM_URL`, `DOVEADM_API_KEY` | Loopback Dovecot HTTP endpoint for quota reads/session kicks and its shared random key. Match Dovecot's `doveadm_api_key`. |
   | `DOVECOT_AUTH_SOCKET` | Password-verification socket for portal sign-in/password changes. Default `/run/dovecot/emailsquire-auth`; app-owned `0600`. |

4. Set path overrides only when your host differs from the guide. These are the defaults in `config/emailsquire.php`:

   ```dotenv
   EMAILSQUIRE_POSTFIX_MAIN_CF=/etc/postfix/main.cf
   EMAILSQUIRE_MAIL_ROOT=/var/vmail
   EMAILSQUIRE_TRASH_DIR=/var/vmail/.emailsquire-trash
   EMAILSQUIRE_DKIM_DIR=/var/lib/rspamd/dkim
   EMAILSQUIRE_DKIM_SELECTOR_MAP=/etc/rspamd/emailsquire/dkim_selectors.map
   EMAILSQUIRE_RSPAMD_CONFIG_DIR=/etc/rspamd
   EMAILSQUIRE_FPM_PHP_INI=/etc/emailsquire/php.ini
   ```

   `main.cf` is read by doctor/catch-all detection. Mail root/trash identify the archive paths; DKIM paths identify keys/map; rspamd config is checked for unsafe write access; FPM ini is the file doctor inspects. Helpers do not inherit these values: update their options and writable paths too. `EMAILSQUIRE_POSTFIX_MAIN_CF` accepts a relative fixture path; use an absolute path on the server.

   Some settings have no environment key. In `config/emailsquire.php`, OS users are `emailsquire`, `vmail`, `_rspamd`; retention is 30 days; default quota is 5 GiB (`quota = 0` means that default, never unlimited); setup links last 72 hours; source-lock timeout is 5 seconds; DNS budget is 30 seconds. If you change retention, match `--retention-days` in the purge unit. `owner_reserved_locals` reserves postmaster, abuse, hostmaster, webmaster, admin, administrator, root, security, mailer-daemon, noc, ssladmin, ssl-admin and info against owner alias claims. Self-service switches are per domain in the console: forwarding defaults on, aliases and external forwarding off; per-mailbox override storage is not used.

   Console hashing uses Laravel's defaults (bcrypt, with `BCRYPT_ROUNDS=12` in the example). The backend plan describes Argon2id; to select it explicitly, use `HASH_DRIVER=argon2id`, `ARGON_MEMORY=65536`, `ARGON_THREADS=1`, `ARGON_TIME=3`. Laravel's unmodified Argon time default is 4. Mailbox hashes always use `{BLF-CRYPT}` with bcrypt cost 12 independently of console hashing. Keep `HASH_VERIFY` enabled; do not change an existing account's hash driver without checking compatibility.

   The example's Redis, Memcached, AWS and broadcast settings are unused by this database/local/SMTP deployment. Alternative provider credentials in `config/services.php` are not needed. `VITE_APP_NAME` is a build-time setting; `PHP_CLI_SERVER_WORKERS` is for the development server. Keep auth guards/providers and Fortify configuration at defaults; no separate passkey RP setting is needed.

## 5. Migrate and apply grants

`emailsquire-setup` does steps 1 to 3 of this section. The rule about root in the next paragraph is for every installation.

Root must never run plain `php artisan` in a release: Laravel loads executable PHP caches owned by `emailsquire`, allowing a compromised service account to execute code as root. Use the shipped, root-owned `scripts/root-artisan` wrapper for every privileged command; it replaces all bootstrap caches, compiled views and storage with a fresh root-only temporary directory, removed when the command exits. So it always reads `.env` as it is now, and there is no cache to clear first. What such a command logs appears in the terminal (stderr), not in `laravel.log`. Run `artisan down` and `up` as `emailsquire`: through the wrapper they would act on the temporary directory, not on the app.

1. Run the migrations as the schema administrator before serving requests, then create the MariaDB accounts and give them their rights:

   ```sh
   cd /opt/emailsquire/current
   scripts/root-artisan migrate --database=migrator --force
   scripts/root-artisan emailsquire:grants --database=migrator --apply
   ```

   `--database=migrator` selects the named connection in `config/database.php`, using root's socket authentication and `DB_DATABASE` for the app schema. `--apply` creates the three accounts of section 2 if they do not exist and gives each one its rights, table by table. The app account gets `DB_PASSWORD` from `.env`, which is neither shown nor logged. The command can be repeated. For a different runtime account or host, pass `--app-user=... --host=...` matching `.env`.

   It only adds rights, and leaves the password of an existing account alone. Check the result, and correct an existing account's password or excess rights yourself:

   ```sh
   mariadb <<'SQL'
   SHOW GRANTS FOR 'emailsquire_app'@'localhost';
   SHOW GRANTS FOR 'vmail'@'localhost';
   SHOW GRANTS FOR '_rspamd'@'localhost';
   SQL
   ```

   A schema-wide grant cannot be narrowed by a table-level revoke; revoke it and apply the grants again.

   On an existing installation, stop app requests and background work first, as in [section 16](#upgrade-by-hand).

2. Two alternatives to the commands in step 1:

   **To read the SQL before it runs,** leave out `--apply`. The command then prints it:

   ```sh
   (umask 077; scripts/root-artisan emailsquire:grants --database=migrator > /root/emailsquire-grants.sql)
   ```

   Replace `CHANGE-ME` in the file with `DB_PASSWORD`, correctly SQL-escaped. Then apply the file and remove it, because it has the password in it:

   ```sh
   mariadb < /root/emailsquire-grants.sql && rm /root/emailsquire-grants.sql
   ```

   **If root cannot use MariaDB's socket without a password,** give the administrator's credentials only to the commands that need them. Replace the user name and the socket path. The prompt does not echo, and the variable exists only in the subshell:

   ```sh
   (
       set +x
       EMAILSQUIRE_MIGRATION_PASSWORD=$(systemd-ask-password 'MariaDB administrator password') || exit 1
       DB_MIGRATOR_SOCKET=/run/mysqld/mysqld.sock \
           DB_MIGRATOR_USERNAME=REPLACE_WITH_DB_ADMIN \
           DB_MIGRATOR_PASSWORD="$EMAILSQUIRE_MIGRATION_PASSWORD" \
           scripts/root-artisan migrate --database=migrator --force || exit 1
       DB_MIGRATOR_SOCKET=/run/mysqld/mysqld.sock \
           DB_MIGRATOR_USERNAME=REPLACE_WITH_DB_ADMIN \
           DB_MIGRATOR_PASSWORD="$EMAILSQUIRE_MIGRATION_PASSWORD" \
           scripts/root-artisan emailsquire:grants --database=migrator --apply
   )
   ```

   The shipped `migrator` connection has a Unix socket, database, username and password; it does not define TCP host/port settings, so this still needs a local socket account with the required administrator rights. Use the same procedure for later administrator operations, including IMA import. Do not export the credentials into the parent shell, write them into app configuration or run `config:cache` inside this subshell.

3. Build caches as the app user:

   ```sh
   cd /opt/emailsquire/current
   runuser -u emailsquire -- php artisan config:cache
   runuser -u emailsquire -- php artisan route:cache
   runuser -u emailsquire -- php artisan event:cache
   runuser -u emailsquire -- php artisan view:cache
   chmod -R go-rwx /var/lib/emailsquire/cache
   ```

   Rebuild config cache after changing `.env` and restart long-running PHP/queue processes. Run ordinary Artisan commands as `emailsquire`. Root is needed for socket-authenticated `migrator` operations, including IMA import below.

## 6. Configure Apache and PHP-FPM

`emailsquire-setup` does this section. The files are the same: it fills in the templates in `deploy/` with your names. Read on if you install by hand, or want to know why something is set as it is. The optional allowlist in step 6 is for every installation.

1. Use a dedicated FPM master, separate from Roundcube's mod_php. Its ini is the packaged one with EmailSquire's settings from `deploy/php/php.ini.append` at the end, where they override the values above them:

   ```sh
   cd /opt/emailsquire/current
   install -o root -g emailsquire -m 0640 /dev/null /etc/emailsquire/php.ini
   cat /etc/php/8.4/fpm/php.ini deploy/php/php.ini.append > /etc/emailsquire/php.ini
   ```

   Debian Apache workers run as `www-data`; check `/etc/apache2/envvars`. The socket below is `emailsquire:www-data 0660`. The FPM unit gives its master the supplementary group `www-data` so it can set that socket group. Do not add `www-data` to the `emailsquire` group or widen `.env` permissions. Do not enable Debian's global `php8.4-fpm` Apache configuration with `a2enconf`: the handler belongs only in this app's vhost, while Roundcube keeps mod_php.

2. What the added settings do: PHP cannot start programs (`disable_functions`), error messages contain no arguments, which can be secret (`zend.exception_ignore_args`), a request may have at most 64 KiB (`post_max_size`), and PHP does not look for changed code until FPM is restarted (`opcache.validate_timestamps`).

   This is FPM-only hardening. Do not disable CLI process functions globally: queue timeouts use CLI facilities. There is no tested list for `open_basedir`. If you set one, validate app requests, Dovecot/MariaDB sockets and catch-all detection under FPM. Keep `EMAILSQUIRE_FPM_PHP_INI` pointing at the ini actually loaded. Doctor reads that file; it does not prove FPM loaded it.

3. Install the pool, which has the socket and the number of workers:

   ```sh
   install -o root -g emailsquire -m 0640 deploy/php/php-fpm.conf /etc/emailsquire/php-fpm.conf
   ```

   `pm.max_children` is an example capacity limit; size it for your memory/load. The master already runs as `emailsquire`, so FPM may report that pool user/group directives are ignored. It still runs as the service user.

4. Install the service:

   ```sh
   install -o root -g root -m 0644 deploy/systemd/emailsquire-fpm.service /etc/systemd/system/
   ```

   It runs the master as `emailsquire`, with write access to the app's storage only. Like all of EmailSquire's units it does not start while `/var/lib/emailsquire/maintenance` exists, which upgrades use.

   Do not add `MemoryDenyWriteExecute=yes` with PHP's default PCRE JIT; the units intentionally omit it. An optional alternative is to disable PCRE JIT with `pcre.jit=0` in the ini loaded by the affected PHP process, then enable `MemoryDenyWriteExecute=yes`. Validate startup, regular-expression use, queue work and app requests on the host before keeping this combination; CLI workers and FPM can load different ini files.

5. Enable the modules this Apache 2.4 configuration uses. `a2enmod proxy_fcgi` also enables its `proxy` dependency; `headers` covers static assets, `rewrite` handles redirects/routing and `ssl` terminates TLS. No `setenvif` directive is needed here:

   ```sh
   a2enmod proxy_fcgi headers rewrite ssl
   ```

   Obtain a certificate for the new name before adding certificate paths to the vhost. With DNS pointing here and port 80 reachable, use certbot's Apache authenticator in certificate-only mode:

   ```sh
   apache2ctl configtest
   certbot certonly --apache --cert-name admin.example.org -d admin.example.org
   certbot certificates
   ```

   `certonly --apache` uses temporary challenge configuration and leaves certificate installation to you; do not select, edit or replace Roundcube's vhost or expand its certificate. Use the certificate paths reported by certbot below. Keep the existing certbot renewal timer and check renewal with `certbot renew --dry-run` after installation. See [certbot's Apache plugin](https://eff-certbot.readthedocs.io/en/stable/using.html#apache).

6. Create `/etc/apache2/sites-available/emailsquire.conf` from the template `deploy/apache/emailsquire.conf.in`. Replace the host name and the certificate paths in this command with yours:

   ```sh
   sed -e 's|@ADMIN_HOST@|admin.example.org|g' \
       -e 's|@CERT_FILE@|/etc/letsencrypt/live/admin.example.org/fullchain.pem|' \
       -e 's|@KEY_FILE@|/etc/letsencrypt/live/admin.example.org/privkey.pem|' \
       deploy/apache/emailsquire.conf.in > /etc/apache2/sites-available/emailsquire.conf
   ```

   The HTTP vhost redirects to the fixed console hostname, except for certbot's temporary HTTP-01 challenge alias during issuance/renewal. The HTTPS web root is only `public/`. Existing static files, including Vite's `public/build/` assets, are served directly; `/api/v1` and other non-file requests go to `public/index.php`, preserving the original request URI and query string. Laravel serves the React shell for client routes such as `/setup/...`, `/invite` and `/my/...`, JSON under `/api/v1` and health at `/up`. Do not rewrite `/api/v1` to static `index.html`, strip its prefix or expose the app directory as the web root. All routing lives in the vhost's `<Directory>` block; `AllowOverride None` ignores the shipped `.htaccess`. `Options FollowSymLinks` permits the root-controlled `current` release symlink and disables directory indexes and MultiViews.

   [`php_admin_flag engine off`](https://www.php.net/manual/en/configuration.changes.php) is the mod_php boolean directive; [`engine`](https://www.php.net/manual/en/apache.configuration.php) controls only Apache's PHP module, not FPM. Keep it in this vhost, with the explicit `proxy_fcgi` handler above. Do not disable mod_php globally or switch Apache's MPM: Roundcube still needs its current configuration. Only `index.php` is reachable as PHP; `/index.php/...` aliases and other PHP URLs are rejected. An unavailable FPM socket must produce a gateway failure, never execute PHP through mod_php or serve its source.

   Setup tokens are URL-path credentials. Apache has no `CustomLog off` directive: `CustomLog /dev/null combined` in both vhosts discards access records and overrides inherited `CustomLog`, including on HTTP redirects. It does not establish token-free logs: Apache error messages can contain request paths. Keep `/var/log/apache2/emailsquire-error.log` and its rotated copies root-controlled, accessible only to root and the designated log-reading group (for example `root:adm 0640`), and preserve those permissions in log rotation. Avoid debug/trace logging. Restrict FPM and application logs too. Redact `/setup/<token>` paths before exporting logs to monitoring, support tickets or other readers; check all effective Apache includes and proxy logs for re-enabled request logging. A global [`GlobalLog`](https://httpd.apache.org/docs/2.4/mod/mod_log_config.html#globallog) still applies even with a vhost `CustomLog`; exclude this hostname there if one is configured. Validate the policy with a disposable setup link before issuing a real one.

   Optionally restrict console API access to office or VPN addresses while keeping mailbox-owner sign-in and the portal public. Add these sections inside the HTTPS vhost in `/etc/apache2/sites-available/emailsquire.conf`, replacing the example networks and keeping this order. `emailsquire-setup` keeps the changed file:

   ```apache
   <Location /api/v1>
       AuthMerging Off
       Require ip 192.0.2.0/24 2001:db8::/64
   </Location>
   <Location /api/v1/auth/>
       AuthMerging Off
       Require all granted
   </Location>
   <Location /api/v1/portal/>
       AuthMerging Off
       Require all granted
   </Location>
   ```

   Apache merges matching [`<Location>` sections in file order](https://httpd.apache.org/docs/2.4/sections.html#merging), not by longest prefix. Put the broad restriction first and the longer-prefix exemptions after it; [`AuthMerging Off`](https://httpd.apache.org/docs/2.4/mod/mod_authz_core.html#authmerging) makes each later authorization rule replace the earlier one. Both console users and mailbox owners use authentication endpoints. The `<Directory>` rewrites run after authorization, so the original `/api/v1` URL is checked before the front-controller fallback. Keep that routing out of server-level rewrite rules, which run before authorization. Reject `/index.php/...` aliases so they cannot reach a console route outside the restricted prefix. Keep `/my/*`, the SPA shell and its assets reachable for the portal. Do not add a blanket vhost IP deny or later authorization sections that override these rules. Verify console denial from outside the allowlist, rejection of `/index.php/api/v1/me`, and portal sign-in from both sides; Apache's denial is outside the app's problem-JSON handler.

   `SecurityHeaders` middleware supplies a per-response Vite nonce in CSP, HSTS on secure requests, `nosniff`, `Referrer-Policy: no-referrer` and Permissions-Policy. Its CSP permits same-origin scripts/styles with the nonce, same-origin connections/fonts, `data:` images, no frames, no base URI and same-origin form actions. Do not add a second static CSP to PHP responses: it would not carry their nonce. The `/build/` headers cover Apache-served assets. Keep API responses uncached so session, CSRF and `Cache-Control: no-store` behavior survives.

   This example terminates HTTPS directly in Apache. `proxy_fcgi` passes the connection's real client address as `REMOTE_ADDR` and the TLS state as `HTTPS` to FPM; preserve these values instead of trusting client-supplied forwarding headers. There is no configured trusted-proxy chain in the app. A separate reverse proxy needs reviewed client-IP/HTTPS configuration before fail2ban, Dovecot penalties and same-origin checks can be trusted.

   If you terminate TLS with nginx instead (not the ISPmail default), the same public-root, FPM-only routing, static-asset, token-log, allowlist and security-header rules apply. Review client-IP/HTTPS forwarding and Apache's bindings before changing the TLS entry point; both servers cannot bind the same address/port.

7. Validate and start the services:

   ```sh
   runuser -u emailsquire -- /usr/sbin/php-fpm8.4 -t \
       --fpm-config /etc/emailsquire/php-fpm.conf -c /etc/emailsquire/php.ini
   systemctl daemon-reload
   systemctl enable --now emailsquire-fpm.service
   ls -l /run/php/emailsquire/fpm.sock
   runuser -u www-data -- test -w /run/php/emailsquire/fpm.sock
   runuser -u www-data -- test ! -r /etc/emailsquire/.env
   a2ensite emailsquire.conf
   apache2ctl configtest
   systemctl reload apache2
   curl -I https://admin.example.org/
   curl -i https://admin.example.org/api/v1/me
   ```

   Confirm the socket is `emailsquire:www-data 0660`, Apache can connect and `www-data` cannot read `.env`. Inspect HTTPS response headers and the FPM/application logs to confirm requests reach the app's FPM master. Check that Roundcube still works. A guest `/api/v1/me` request should return 401 problem JSON from an allowed address if you enabled console allowlisting; Apache returns 403 outside it. Check a real `/build/assets/...` URL from the release and that a missing `/build/...` asset returns 404. The SPA uses same-origin session cookies and obtains CSRF at `/api/v1/auth/csrf`; changing requests need that token. Use the browser for setup/sign-in, not a tokenless API POST.

## 7. Install the queue worker and scheduler

`emailsquire-setup` installs and starts these units. These are the steps by hand, and what the units do.

1. Copy the shipped units:

   ```sh
   cd /opt/emailsquire/current
   install -m 0644 deploy/systemd/emailsquire-queue.service /etc/systemd/system/
   install -m 0644 deploy/systemd/emailsquire-schedule.service /etc/systemd/system/
   install -m 0644 deploy/systemd/emailsquire-schedule.timer /etc/systemd/system/
   systemctl daemon-reload
   ```

   Leave the worker and scheduler stopped until the preflight checkpoint in section 10.

2. Check unit definitions now; check timers and logs after activation in section 10:

   ```sh
   systemctl cat emailsquire-queue.service emailsquire-schedule.service
   systemctl list-timers 'emailsquire-*'
   journalctl -u emailsquire-queue.service -u emailsquire-schedule.service
   ```

   The worker runs as `emailsquire`:

   ```text
   /usr/bin/php /opt/emailsquire/current/artisan queue:work --sleep=3 --max-time=3600
   ```

   It restarts automatically, can write only persistent storage, and has Unix/IPv4/IPv6 access for MariaDB, SMTP and DNS. It sends invitations, reset links, welcome mail and security notices, and runs DNS jobs. An empty queue does not prove it is alive.

   The scheduler runs as `emailsquire` every minute:

   ```text
   /usr/bin/php /opt/emailsquire/current/artisan schedule:run
   ```

   It refreshes usage every 15 minutes and queues DNS checks every six hours. `emailsquire:dns-checks` is the scheduled callback's name, not an Artisan command. Do not add a second cron scheduler. Restart the worker after every release; it keeps loaded code in memory.

## 8. Install the maildir and DKIM helpers

`emailsquire-setup` does this section for the default paths. These are the steps by hand, and what the helpers do.

1. Keep the mail root owned by `vmail` and confirm the mail filesystem is mounted. Create trash without recursively changing existing mailbox ownership:

   ```sh
   install -d -o vmail -g vmail -m 0700 /var/vmail/.emailsquire-trash
   ```

   Trash must be on the same filesystem as mail root: archiving uses `rename()`. Keep the default inside `/var/vmail`. Under systemd, use one `ReadWritePaths=/var/vmail`; adding trash as a second entry creates a separate bind mount and can cause `EXDEV` on the same disk. For trash elsewhere, both maildir services need one common parent as their writable path.

2. Copy the maildir units; leave their timers stopped until the preflight checkpoint in section 10:

   ```sh
   cd /opt/emailsquire/current
   install -m 0644 deploy/systemd/emailsquire-maildir.service /etc/systemd/system/
   install -m 0644 deploy/systemd/emailsquire-maildir.timer /etc/systemd/system/
   install -m 0644 deploy/systemd/emailsquire-maildir-purge.service /etc/systemd/system/
   install -m 0644 deploy/systemd/emailsquire-maildir-purge.timer /etc/systemd/system/
   systemctl daemon-reload
   ```

   Both services use `User=vmail`, `Group=vmail`, `UMask=0077` and Unix sockets only. Their commands are:

   ```text
   /usr/bin/php /opt/emailsquire/current/helpers/maildir.php run
   /usr/bin/php /opt/emailsquire/current/helpers/maildir.php purge
   ```

   `run` is due one minute after boot and every minute after activation; accuracy is one second. Purge runs daily and catches up after downtime. It removes archives older than 30 days using the UTC stamp in their name. Run/purge share `/var/vmail/.emailsquire-maildir.lock` and never overlap.

3. If paths, schema names or socket differ, use systemd overrides with the required options. For example, a manual run uses the following command; run it only after the preflight checkpoint in section 10:

   ```sh
   runuser -u vmail -- php /opt/emailsquire/current/helpers/maildir.php run \
       --mail-root=/var/vmail --trash-dir=/var/vmail/.emailsquire-trash \
       --guide-schema=mailserver --app-schema=emailsquire \
       --socket=/run/mysqld/mysqld.sock --retention-days=30
   ```

   `purge` takes the same options. Retention must be 1 to 99999 whole days; schema names allow only letters, digits and underscores. In a systemd drop-in, clear the old command with empty `ExecStart=`, then provide its replacement. Match `ReadWritePaths`. Helpers never read `.env`, including database or retention settings. There is no dry-run; the example processes tasks.

4. Prepare DKIM paths and copy its units, preserving the guide's existing keys:

   ```sh
   install -d -o _rspamd -g _rspamd -m 0750 /var/lib/rspamd/dkim
   install -d -o root -g _rspamd -m 0770 /etc/rspamd/emailsquire
   cd /opt/emailsquire/current
   install -m 0644 deploy/systemd/emailsquire-dkim.service /etc/systemd/system/
   install -m 0644 deploy/systemd/emailsquire-dkim.timer /etc/systemd/system/
   ```

   The key directory's `0750` mode above is a conservative choice for this example; the sources require its owner to be `_rspamd` but do not mandate a directory mode. Enable its timer only after the preflight checkpoint in section 10. Its command is:

   ```text
   /usr/bin/php /opt/emailsquire/current/helpers/dkim.php run
   ```

   It runs every minute as `_rspamd:_rspamd`, with `UMask=0077`, Unix sockets only and `ReadWritePaths=/var/lib/rspamd/dkim /etc/rspamd/emailsquire`. Its full option syntax is below; run it only after the preflight checkpoint in section 10:

   ```sh
   runuser -u _rspamd -- php /opt/emailsquire/current/helpers/dkim.php run \
       --dkim-dir=/var/lib/rspamd/dkim \
       --selector-map=/etc/rspamd/emailsquire/dkim_selectors.map \
       --guide-schema=mailserver --app-schema=emailsquire \
       --socket=/run/mysqld/mysqld.sock
   ```

   It supports only `run`; no purge or retention option. Match overrides with app paths and writable directories. PHP OpenSSL generates RSA 2048 keys written `0600`; `.emailsquire-dkim.lock` is in the key directory.

   Run helpers only as their directory's owner, never root or `emailsquire`. Both refuse any other effective user, including root. They reject unsafe paths/symlinks and recheck guide rows before acting. I/O failures retry with backoff and fail after five attempts; unsafe tasks fail immediately. Inspect logs/task errors even on exit code 0, since retrying work can return success. Exit code 1 means failed/refused work or a stopped run; 2 means usage/connection failure.

## 9. Add the Dovecot auth socket and doveadm API

`emailsquire-setup` does this section. Do it yourself if you install by hand, or if setup has refused because Dovecot logs to a file and you want to keep it that way. In that case do steps 1 to 4 and nothing else of this guide; setup does the rest.

1. Create the system user `emailsquire` if it does not exist. The file in the next step names it, and Dovecot does not start with a user that does not exist:

   ```sh
   getent passwd emailsquire >/dev/null || \
       useradd --system --user-group --no-create-home --shell /usr/sbin/nologin emailsquire
   ```

2. Choose the port for Dovecot's API, normally 8080. It must be free, so this must print only a heading:

   ```sh
   ss -ltnp 'sport = :8080'
   ```

   If it shows `dovecot` and `/etc/dovecot/conf.d/99-emailsquire.conf` is there already, that is EmailSquire's own listener: keep the port. If it shows `dovecot` without that file, another program probably uses Dovecot's API already: read the end of this step first. If it shows anything else, choose another port and use it instead of 8080 in all commands of this section. `DOVEADM_URL` in `/etc/emailsquire/.env` must have the same port. If that file does not exist yet, give setup the port with `--doveadm-port=`.

   Create `/etc/dovecot/conf.d/99-emailsquire.conf` from the template of the release that you are installing. The second command makes it readable only to root before the key is in it:

   ```sh
   cd /opt/emailsquire/releases/REPLACE_WITH_RELEASE_ID
   install -o root -g root -m 0600 /dev/null /etc/dovecot/conf.d/99-emailsquire.conf
   sed 's/@DOVEADM_PORT@/8080/' deploy/dovecot/99-emailsquire.conf.in > /etc/dovecot/conf.d/99-emailsquire.conf
   ```

   Then replace `@DOVEADM_API_KEY@` in it, in an editor, with the value of `DOVEADM_API_KEY` in `/etc/emailsquire/.env`. If that file does not exist yet, or has no key, use the output of `openssl rand -hex 32`.

   The command allowlist limits the shared key to quota reads, session kicks and user lookups, refusing mail-reading commands such as `fetch`. Keep `"quota get"` quoted and space-separated from `kick user`; a comma-separated list blocks quota reads.

   The relative listener creates `/run/dovecot/emailsquire-auth` on the guide layout. Preserve existing Postfix auth/LMTP listeners.

   **If another program uses Dovecot's API already,** there is only one key for both, and you have to install by hand. Remove the line `doveadm_api_key` and the whole block `service doveadm { … }` from the new file, or the other program loses its API. Put the existing key into `DOVEADM_API_KEY` and the existing port into `DOVEADM_URL` in `.env`. The existing API must answer plain HTTP on 127.0.0.1. Keep `doveadm_allowed_commands`: from then on, the other program can use only these three commands as well. If it needs more, the two cannot share a server, because EmailSquire's key must not open more than EmailSquire needs.

   If you have changed `.env` in this step, rebuild the caches as in [section 5](#5-migrate-and-apply-grants), step 3, and run `systemctl try-restart emailsquire-fpm.service emailsquire-queue.service`.

3. Validate Dovecot, reload it, and see whether it has taken the file:

   ```sh
   doveconf -n >/dev/null && doveadm reload
   sleep 2
   stat -c '%U %a %n' /run/dovecot/emailsquire-auth
   ss -ltnp 'sport = :8080'
   ```

   `stat` must print `emailsquire 600 /run/dovecot/emailsquire-auth`, and `ss` a line with `127.0.0.1:8080` and `"dovecot"`. (With another program's API, the address can be `0.0.0.0` or `*`, and there can be a second line with `[::]`.) The reload itself does not report a missing user or a port that is in use. **If anything else is printed, take the file away again before you do anything else.** Otherwise Dovecot goes on now, but does not start the next time, and there is no mail:

   ```sh
   mv /etc/dovecot/conf.d/99-emailsquire.conf /root/
   doveadm reload || systemctl start dovecot
   ```

   Dovecot's log says what was wrong. Do not widen the socket mode. Portal password checks use Dovecot's auth-client protocol with the real client IP so penalties/logging remain per client. HTTP `authTest` is unavailable; the API serves usage/session kicks only. Keep the port on loopback. Unreachable doveadm makes usage unavailable; unreachable auth refuses portal sign-in.

4. Only if setup had sent you here: run it again. It does not change your file. On a new installation it writes `/etc/emailsquire/.env` with a key of its own and stops at Dovecot with exit code 1, because your file still has the other key. Put the value of `DOVEADM_API_KEY` from `/etc/emailsquire/.env` into `/etc/dovecot/conf.d/99-emailsquire.conf`, run `doveadm reload`, and run setup once more. It then goes on to the end.

## 10. Point rspamd at the DKIM selector map

`emailsquire-setup` does this section, except for your existing DKIM keys: step 5 says how to read them into the console.

If setup has refused because rspamd reads its selectors from a place that it does not know, do steps 1 to 3 with your own list, then run setup again. Create the directory first, and in step 1 use your file instead of `/etc/rspamd/dkim_selectors.map`:

```sh
install -d -o root -g _rspamd -m 0770 /etc/rspamd/emailsquire
```

1. Copy existing selector-map contents to the helper's directory, keeping the original as backup. Copy only once; do not overwrite an EmailSquire-managed map:

   ```sh
   if [ -f /etc/rspamd/dkim_selectors.map ] && \
      [ ! -e /etc/rspamd/emailsquire/dkim_selectors.map ]; then
       install -o _rspamd -g _rspamd -m 0644 \
           /etc/rspamd/dkim_selectors.map /etc/rspamd/emailsquire/dkim_selectors.map
   fi
   ```

   The regular map file contains lines such as `example.org dkim`. The helper replaces it with a temporary file/rename in the same directory, so directory write access is required. `/etc/rspamd/emailsquire` must be `root:_rspamd 0770`. `/etc/rspamd`, `local.d`, `override.d` and their config files remain root-controlled and unwritable by `_rspamd`.

2. Edit `/etc/rspamd/local.d/dkim_signing.conf` as in the test host:

   ```sh
   sed -i 's|^selector_map = .*|selector_map = "/etc/rspamd/emailsquire/dkim_selectors.map";|' \
       /etc/rspamd/local.d/dkim_signing.conf
   ```

   If no matching line existed, add it by hand. Keep the guide's path and other settings:

   ```text
   path = "/var/lib/rspamd/dkim/$domain.$selector.key";
   selector_map = "/etc/rspamd/emailsquire/dkim_selectors.map";
   allow_username_mismatch = true;
   ```

   Inspect `override.d/dkim_signing.conf` too: it wins over `local.d`. Confirm the effective selector map points here. A missing map is acceptable if no old map needs preserving; first activation creates it. An existing `<domain>.dkim.key` can remain rspamd's fallback selector `dkim` with no map line for the domain.

3. Reload rspamd after checking its configuration:

   ```sh
   systemctl reload rspamd
   ```

4. Run doctor as a preflight checkpoint now that application and mail-service configuration is complete, before creating the first administrator, using the console or running helpers:

   ```sh
   cd /opt/emailsquire/current
   runuser -u emailsquire -- php artisan emailsquire:doctor --require-server
   runuser -u emailsquire -- php artisan emailsquire:doctor --require-server --json
   ```

   Resolve findings using section 13 and rerun before proceeding. In particular, check guide schema/data and unsafe rspamd configuration permissions. The default root-only sender-map check is the documented exception: `postfix.sender_login_maps` skips under the app user because maps are `root:postfix 0640`, and `--require-server` reports that as a failure. Preserve those permissions and inspect that check as root:

   ```sh
   scripts/root-artisan emailsquire:doctor --require-server
   ```

   Keep the app-user results for every other access check. Review warnings and skips, explicitly verify `fs.dkim_dir` and `fs.dkim_selector_map`, and resolve all other failures before activation; a root-only pass does not prove app access.

5. After preflight, activate the worker, scheduler and helper timers:

   ```sh
   systemctl daemon-reload
   systemctl enable --now emailsquire-queue.service emailsquire-schedule.timer \
       emailsquire-maildir.timer emailsquire-dkim.timer
   systemctl list-timers 'emailsquire-*'
   ```

   `emailsquire-maildir-purge.timer` is not among them. It deletes archives that are older than 30 days for good, and if it was off for a day or more, it can do so as soon as it is started. Look into `/var/vmail/.emailsquire-trash` first. If there is nothing that you want to keep, start it:

   ```sh
   ls -lR /var/vmail/.emailsquire-trash | head -n 50
   systemctl enable --now emailsquire-maildir-purge.timer
   ```

   After administrator setup in section 12, use a domain's DNS tab to “Read keys from the server” and inspect/import existing keys. Generate, publish the TXT record, check DNS, then activate once the latest check shows that exact key. A server admin can force activation, which is audited. Wait at least 15 minutes after activation before retiring an old key. Legacy selectors are displayed but not activated/retired by the `esYYYYMMDD` workflow. Later helper activations need no reload; rspamd rereads the renamed map.

   Domain deletion leaves its keys and map line on disk. Review/remove them manually when no longer needed; they are not purged automatically.

## 11. Configure fail2ban

`emailsquire-setup` does this section. These are the steps by hand, and what the jail counts.

1. Install the filter and jail, and the unit that makes the app's log each time before fail2ban starts:

   ```sh
   cd /opt/emailsquire/current
   install -m 0644 deploy/fail2ban/filter.d/emailsquire.conf /etc/fail2ban/filter.d/
   install -m 0644 deploy/fail2ban/jail.d/emailsquire.conf /etc/fail2ban/jail.d/
   install -m 0644 deploy/systemd/emailsquire-log.service /etc/systemd/system/
   systemctl daemon-reload
   systemctl enable --now emailsquire-log.service
   ```

   The unit matters: if a jail's log is missing, fail2ban does not start at all, and then your other jails are off as well. The app creates its log only with its first message, and a log that is rotated or removed later is missing again. `emailsquire-log.service` runs as `emailsquire`, makes the log if it is not there and changes nothing else. It is the only unit of EmailSquire that also runs while `/var/lib/emailsquire/maintenance` exists, because fail2ban must be able to start then as well.

   The jail watches `/var/lib/emailsquire/storage/logs/laravel.log`, uses `backend=auto` and counts 10 failures in 10 minutes. Console, mailbox and passkey failures match, as do older lines without `kind=`. Ban duration, action and port selection come from your fail2ban defaults; the shipped jail does not specify them. Review them for Apache's HTTP/HTTPS ports. This jail reads application authentication logs, not Apache access logs; keep the vhost's access logging disabled.

   Authentication failures use this warning-line format:

   ```text
   [2026-10-10 12:00:00] production.WARNING: emailsquire auth failure kind=console user=a@b.c ip=203.0.113.9
   ```

   `kind` is `console`, `mailbox` or `passkey`. `user` is the supplied address, sanitised to printable, space-free ASCII and truncated to 100 characters; `user=-` means no address is known, such as a passwordless passkey attempt with an unknown credential. `ip` is the client address seen by the app. Passwords are never included. Use this format when troubleshooting failures and verifying the filter against the actual log.

2. Validate and reload:

   ```sh
   fail2ban-client -t
   systemctl enable --now fail2ban
   fail2ban-client reload
   fail2ban-client status emailsquire
   ```

   Match the jail if you change log channel/path. Console typos on hosted domains also reach Dovecot, so its jail can count the same attempts. Offices behind NAT share penalties, the portal's 30-per-minute IP cap and jail counts. Adjust your local jail policy or `ignoreip` as appropriate. Do not trust client-IP headers from an unreviewed proxy.

## 12. Create the first server admin

`emailsquire-setup` shows the link of step 1 at the end, if it runs in a terminal. Steps 2 and 3 are for every installation.

1. Create a console account and print its setup link:

   ```sh
   cd /opt/emailsquire/current
   runuser -u emailsquire -- php artisan emailsquire:create-admin you@example.org --name="Your Name"
   ```

   There is no default password. The command prints a single-use `/setup/<token>?email=...` link expiring in 72 hours; it does not email it. Open it privately over HTTPS and set your password. For an existing account without a password it reissues a link; with a password it requires `--reset`. It can promote an existing console user to server admin.

2. On My profile, confirm TOTP or enrol a passkey before using the console. Save recovery codes securely. A usable passkey with required device verification satisfies 2FA, but passwordless sign-in requires a discoverable passkey. Registration only prefers discoverable credentials; other accepted passkeys still satisfy required 2FA after password sign-in and can be used for step-up, where the app supplies their credential IDs. Required 2FA blocks ordinary console routes until a second factor exists.

3. Check delivery through the queue before relying on emailed invitations/resets. Welcome mail contains client settings, never a mailbox password. Give new mailbox passwords to owners through your own secure channel.

## 13. Run doctor and resolve its findings

1. `emailsquire-setup` runs doctor before it starts anything and stops if a check fails that has to be right. Run it yourself after changes, and as the preflight of section 10 when you install by hand. Run it as the app user so access checks reflect the application:

   ```sh
   cd /opt/emailsquire/current
   runuser -u emailsquire -- php artisan emailsquire:doctor --require-server
   runuser -u emailsquire -- php artisan emailsquire:doctor --require-server --json
   ```

   Doctor returns exit code 1 for failed checks, including skipped server checks converted by `--require-server`. Warnings do not make it exit nonzero. Read each row and its items. It does not repair guide data; it also clears the catch-all capability cache while checking it.

2. Resolve findings using the JSON check ID:

   | Check ID | What you should do for fail, warn or skip |
   | --- | --- |
   | `database.connection` | Check MariaDB, socket/TCP settings, account host/password. If the account has another password than `DB_PASSWORD`, change it with `ALTER USER`; after a change in `.env`, rebuild the config cache. |
   | `guide.schema` | Confirm guide schema, table visibility and reported column types/lengths against Trixie. Do not migrate the guide schema with Laravel. Other guide checks skip until resolved. |
   | `guide.domain_unique_key` | Back up and merge duplicate domains and dependent rows deliberately; then add doctor's unique index (`ALTER TABLE mailserver.virtual_domains ADD UNIQUE KEY (name);`). A missing index without duplicates is a warning after some Bookworm restores. |
   | `guide.password_schemes` | Reset weak/unrecognised hashes. Legacy SHA-crypt is a warning, remains usable and upgrades on password change. Never copy hashes into logs/tickets. |
   | `guide.address_format` | Review uppercase/non-ASCII rows. Coordinate normalisation with aliases and actual Dovecot homes; DB spelling changes do not move mail. |
   | `guide.domain_mismatch` | Back up and correct wrong/missing `domain_id` references after verifying the intended domain. |
   | `guide.alias_shadows_mailbox` | Decide whether forwarding without a copy is intended. Enable keep-a-copy (`source → source`) if you want local mail too; do not remove deliberate forwarding automatically. |
   | `guide.duplicate_aliases` | Review/remove duplicate source/destination pairs while preserving intended targets. |
   | `app.migrated` | After a new release, upgrade as in section 16. By hand, run the migrations on `migrator` and apply the grants (section 5). The app needs read-only access to `migrations`. |
   | `app.orphans` | Review listed app references to domains/mailboxes changed outside EmailSquire. Correct/remove stale references under an administrator-controlled maintenance procedure. Usage refresh prunes stale usage snapshots. Check remaining DKIM files. No general repair command is supplied. |
   | `helper.maildir_queue` | Check timer, journal, socket grants, mounts, space and permissions. Inspect with `emailsquire:maildir-tasks`; fix the cause before retrying failed IDs. It flags failed tasks and pending tasks overdue by 10 minutes, but not every stuck running task. |
   | `postfix.alias_maps` | Make `main.cf` readable to the app and include an email-to-itself map in `virtual_alias_maps`. The guide uses `mysql:/etc/postfix/mariadb-email2email.cf` beside the alias map. Preserve extra maps, reload Postfix and rerun doctor. Catch-all remains unavailable until OK. |
   | `postfix.sender_login_maps` | Inspect active maps as root; replace `MAILSERVER-PASSWORD-HERE` with the guide map account's actual password. Empty maps warn that authenticated users can send as any address. A map querying aliases grants send-as; the installer normally ends with own-address-only email2email. Keep maps `root:postfix 0640`. |
   | `dovecot.doveadm_api` | Match API keys, check loopback listener/endpoint and reload Dovecot. The user lookup must return exit code 67 before doctor probes `fetch` using only `guid` and a random 32-hex mailbox search; `fetch` must answer `unAuthorized`. If the probe user exists, doctor fails without fetching: correct the static/legacy userdb mapping for `doctor-probe@invalid`. Transport, HTTP-auth and invalid-request failures retain their own diagnostics. Set `doveadm_allowed_commands = "quota get" kick user` if an answered probe permits the command. |
   | `dovecot.auth_socket` | Reload listener config; verify socket path, owner `emailsquire`, mode `0600` and directory traversal. Do not widen socket mode. |
   | `fs.mail_root` | Check mount, configured root and owner `vmail`. Put trash on the same filesystem with one common writable bind path. Do not blindly chown the entire mail tree. |
   | `fs.dkim_dir` | Create/check the key directory and owner `_rspamd`. It can skip even with `--require-server`; the helper still needs it. |
   | `fs.dkim_selector_map` | Create the dedicated writable map directory, reject symlinks/non-files and point effective rspamd config at the map. Remove `_rspamd` write access to config directories/files. Verify unreadable config yourself as root; the checker cannot confirm unseen settings. |
   | `runtime.debug` | Set production/false, rebuild caches and restart FPM/worker. Debug-on in production refuses web requests. |
   | `runtime.caches` | Build active release config/route caches as `emailsquire`. Do not ship a build-machine config cache. |
   | `runtime.fpm_ini` | Fix ini path/readability, all six process-function disables and `zend.exception_ignore_args=On`. Confirm FPM actually loads it and restart. |
   | `mail.queue_worker` | Start/restart worker; inspect logs/failed jobs. This checks overdue `jobs`, not systemd liveness or configured driver; a quiet queue can pass with no worker. |
   | `mail.smtp` | EmailSquire connects as it does when sending, with STARTTLS, and offers `EMAILSQUIRE_MAIL_FROM` as the sender, but sends no message. A failure shows the server's answer: check that Postfix runs, `MAIL_HOST`/`MAIL_PORT`, the sender address and Postfix's TLS certificate and key. It checks SMTP config even if `MAIL_MAILER` changes; this does not prove delivery. |
   | `mail.host` | Set a reachable full hostname on the mail TLS certificate, not a bare name or IP. |
   | `mail.webmail_url` | Use an HTTPS webmail URL in production, or empty. The check accepts HTTP too and does not establish TLS safety; invalid values are omitted from welcome mail and portal. |
   | `auth.require_two_factor` | Set `admins` or `everyone` and rebuild config. Treat unexpected values as mistakes although code falls back to admins. |
   | `runtime.test_environment` | Use production on the real server, rebuild caches/restart. `e2e`/`testing` are for isolated copies. |

3. The default guide layout has one expected limitation: `postfix.sender_login_maps` skips as the app user because credential maps are `root:postfix 0640`. With `--require-server` this becomes a failure. Keep those permissions; rerun as root to inspect that check:

   ```sh
   cd /opt/emailsquire/current
   scripts/root-artisan emailsquire:doctor --require-server
   ```

   Retain the app-user results for other access checks; root alone does not prove app access. `fs.dkim_dir` and `fs.dkim_selector_map` are not classified as server checks in current code, so `--require-server` does not turn their skips into failures. Check them explicitly. Doctor does not test TLS origin, actual delivery, every helper grant or systemd sandboxes.

## 14. Import from ISPmail Admin

1. Back up and stop old ISPmail Admin writes before switching operators. Domains, mailboxes and aliases already use the same tables; no migration is needed for them. Run doctor first and resolve anomalous rows.

2. Import blocked addresses, using the administrator connection to read the old table. The commands below use root's passwordless socket authentication. If you need an administrator password, put the `DB_MIGRATOR_*` variables in front of each import command, as in section 5:

   ```sh
   cd /opt/emailsquire/current
   scripts/root-artisan emailsquire:import-ima --database=migrator
   ```

   It copies `mailserver.blacklist_email` into `emailsquire.blocked_addresses`, decodes HTML entities once, trims values and limits reasons to 255 characters. Already-blocked addresses are skipped; invalid ones are listed as refused. The app account cannot normally see `blacklist_email`, so default-connection “No table visible” is not proof it is absent. Use `migrator`.

3. Review counts and resolve refused entries. After confirming import/backup, optionally drop the old table:

   ```sh
   scripts/root-artisan emailsquire:import-ima --database=migrator --drop
   ```

   `--drop` deletes only `blacklist_email` and refuses if any row was refused. There is no dry-run or guard against IMA writes between read/drop. Keep IMA unavailable for writes throughout. The command does not import console users or old permissions.

## 15. Optional receiving/send-only schema extension

1. Apply this only for “Stop receiving mail” and “Send-only” controls. The app detects the columns; it never adds them. Without them, other features work and API switch writes return `schema_extension_missing`. Back up both schemas and affected Postfix/Dovecot config. As the MariaDB administrator:

   ```sql
   ALTER TABLE mailserver.virtual_users
     ADD COLUMN enabled TINYINT(1) NOT NULL DEFAULT 1,
     ADD COLUMN sendonly TINYINT(1) NOT NULL DEFAULT 0;
   ```

   Existing mailboxes keep receiving and stay normal mailboxes. If a column exists, inspect its definition and add only the missing one. Existing grants cover new columns. Detection is cached for 10 minutes; wait for expiry, with no service restart needed. `SchemaExtension::flush()` clears only its two entries internally, but there is no dedicated Artisan command for it. Never run `cache:clear` on a running server: it removes used-TOTP markers, single-use passkey challenge markers and rate limits along with capabilities.

2. In `/etc/postfix/mariadb-virtual-mailbox-maps.cf`, preserve credentials/connection settings and change only the query:

   ```text
   query = SELECT 1 FROM virtual_users WHERE email='%s' AND enabled = 1 AND sendonly = 0
   ```

3. Leave `/etc/postfix/mariadb-email2email.cf` untouched. It serves aliases and sender-login ownership; gating it prevents send-only mailboxes sending as themselves. Make a receiving-only copy:

   ```sh
   install -o root -g postfix -m 0640 /etc/postfix/mariadb-email2email.cf \
       /etc/postfix/mariadb-email2email-receiving.cf
   ```

   Change only the copy's query:

   ```text
   query = SELECT email FROM virtual_users WHERE email='%s' AND enabled = 1 AND sendonly = 0
   ```

   For the installer's two-map layout:

   ```sh
   postconf -e 'virtual_alias_maps = mysql:/etc/postfix/mariadb-virtual-alias-maps.cf, mysql:/etc/postfix/mariadb-email2email-receiving.cf'
   systemctl reload postfix
   ```

   If you have extra maps, replace only the email2email entry. Keep `email2email` in the copy's filename for catch-all checks when unreadable by the app. `smtpd_sender_login_maps` keeps the original ungated map. Postfix rejects direct recipients with receiving off or sendonly on at RCPT with `550 5.1.1 ... User unknown in virtual mailbox table`, unless an alias/catch-all accepts them.

4. Gate Dovecot LMTP too so aliases/keep-a-copy cannot bypass the restriction. Find the existing `userdb sql` block; the test host calls its file `/etc/dovecot/conf.d/99-ispmail-sql.conf`, but your installer's filename may differ. Preserve your quota expression and other query settings; append only the protocol condition:

   ```text
   userdb sql {
     query = SELECT email as user, \
       IF(quota > 0, CONCAT(quota, 'B'), NULL) AS quota_storage_size \
       FROM virtual_users WHERE email='%{user}' \
       AND (enabled = 1 AND sendonly = 0 OR '%{protocol}' <> 'lmtp')
     iterate_query = SELECT email as user FROM virtual_users
   }
   ```

   Leave `passdb` and `iterate_query` unchanged. Validate/reload:

   ```sh
   doveconf -n >/dev/null
   doveadm reload
   ```

   `%{protocol}` is the Dovecot 2.4 variable used in mail-truth tests. The condition stops LMTP but preserves IMAP/submission. Until both server query changes are applied, switches only write columns and do not enforce intended delivery behavior.

5. Test with a disposable mailbox on your domain. Receiving-off/send-only mailboxes still read old mail and send as themselves. Direct mail is rejected at RCPT; accepted aliases to the mailbox bounce at LMTP with `550 5.1.1 ... User doesn't exist`. Forward-only rules from the address still forward; with keep-a-copy other targets receive and the local copy bounces. Catch-all expansion can still accept an otherwise-unknown address and follows its targets. Ordinary “Disable mailbox” instead prevents authentication while mail keeps arriving.

   To remove the extension, undo Postfix/Dovecot query changes first, then drop columns as administrator; otherwise queries fail. Wait up to 10 minutes for capability cache expiry; no restart is needed. Do not run `cache:clear` on a running server.

## 15a. Install and upgrade modules

Skip this section unless you run a module. A module is an add-on that adds API routes, database tables, background work and console screens to EmailSquire, without rebuilding the core. It is built and released separately from EmailSquire, as its own tarball, and lives beside the core releases: `/opt/emailsquire-modules/<name>/releases/<id>`, with a `current` link to the active one. A core upgrade leaves the module's files alone. `emailsquire-setup --upgrade` checks the listed modules before it stops anything, links them into the new release and runs their migrations; it refuses to go on if a module does not accept the new core.

**A loaded module is fully trusted.** Its PHP runs in the same process as the console, with the same database rights (and as root when you use `scripts/root-artisan`), and its JavaScript runs in the same browser origin as the console. The only boundary is that you list it and that root alone can change its files. Install only modules you trust.

EmailSquire loads only the directories you list in `EMAILSQUIRE_MODULES`; it never scans for modules. Before it runs any of a module's code it checks that:

- the directory lies below `EMAILSQUIRE_MODULES_ROOT` and no link inside it leads out of it;
- every file and directory in the module is owned by uid 0 and is not writable by its group or others, and the directory chain from the module up to `/` has the same ownership (a development checkout linked into the module directory is therefore refused);
- `emailsquire-module.json` is valid and its `core_api` constraint (`^1.0`, `^1.2`) accepts this core's API version: same major, and the core's minor at least the stated one.

A module that fails a check is refused, not loaded, and the console keeps running. `emailsquire:modules:check` and doctor's `modules.loaded` say why, with one of the codes in the backend plan's Modules section.

1. Extract the module tarball as root into a new release directory, give it to root and point `current` at it. Replace `NAME` and `ID` with the module's name and release id:

   ```sh
   install -d -o root -g root -m 0755 /opt/emailsquire-modules /opt/emailsquire-modules/NAME /opt/emailsquire-modules/NAME/releases/ID
   tar -xzf NAME-ID.tar.gz -C /opt/emailsquire-modules/NAME/releases/ID
   chown -R root:root /opt/emailsquire-modules/NAME/releases/ID
   ln -s /opt/emailsquire-modules/NAME/releases/ID /opt/emailsquire-modules/NAME/current.next
   mv -Tf /opt/emailsquire-modules/NAME/current.next /opt/emailsquire-modules/NAME/current
   ```

   A tarball that carries group- or world-writable modes is refused; find them with `find /opt/emailsquire-modules/NAME/releases/ID -perm /022 ! -type l` and fix them with `chmod go-w`. The files must stay readable by the `emailsquire` user, because FPM and the queue run as that user: root-owned and not group- or other-writable, but world-readable (`chmod -R go+rX` if the tarball's modes are tighter).

2. As root, add the path of the module's `current` link to `EMAILSQUIRE_MODULES` in `/etc/emailsquire/.env`; separate several modules with commas:

   ```dotenv
   EMAILSQUIRE_MODULES=/opt/emailsquire-modules/NAME/current
   ```

3. Check the module and apply it. Run these from the active core release:

   ```sh
   cd /opt/emailsquire/current
   scripts/root-artisan emailsquire:modules:check &&
       scripts/root-artisan emailsquire:modules:link &&
       scripts/root-artisan migrate --database=migrator --force &&
       scripts/root-artisan emailsquire:grants --database=migrator --apply
   ```

   Each command runs only if the one before it has worked. If `emailsquire:modules:check` exits 1, nothing else runs: fix or unlist the refused module and run the block again. It lists each module as `loaded` or `refused` with the reason, and exits 1 if any listed module was refused. `emailsquire:modules:link` links each loaded module's `public/` directory to `public/modules/<name>` in the release and removes links of modules that are no longer listed; it also exits 1 when a module was refused. `migrate` runs the module's migrations with the core's; module tables carry the module's table prefix and live in the app schema. Never run plain `php artisan` as root.

   The last command must come before you restart anything: module tables are new tables, and without their grants the app user is denied access to them. Section 5 shows how to read the SQL first.

4. Rebuild the caches as the app user, restart long-running processes and run doctor:

   ```sh
   runuser -u emailsquire -- php artisan config:cache
   runuser -u emailsquire -- php artisan route:cache
   chmod -R go-rwx /var/lib/emailsquire/cache
   systemctl restart emailsquire-fpm.service emailsquire-queue.service
   systemctl restart emailsquire-schedule.timer
   runuser -u emailsquire -- php artisan emailsquire:doctor --require-server
   ```

   Re-run `config:cache` and `route:cache` after every module install, upgrade or removal: the cached configuration and routes would otherwise still describe the old module. Doctor's `modules.loaded` check fails for a refused module, and when the ownership check is off outside testing, e2e and local. It warns when a module's asset link in `public/modules` is missing or points at another release; run `emailsquire:modules:link` again.

   A module that loaded but then fails (its routes, scheduled work, doctor checks, navigation or dashboard cards throw) is skipped for that part only, and the console, Artisan and doctor keep running. Each failure is a warning naming the module in the application log; doctor shows a module whose checks can't be listed as a failed `modules.<name>.checks`.

   Server admins also see a notice in the console naming any module whose browser bundle failed to load, took longer than 5 seconds, or was refused (for example because its screen path clashes with the console's or another module's).

To upgrade a module, extract the new release beside the old one and repeat steps 1, 3 and 4 (the `.env` entry stays the same when it names `current`). Keep the previous release until you have verified the module. To remove a module, delete its path from `EMAILSQUIRE_MODULES`, then run `scripts/root-artisan emailsquire:modules:link` as root and the cache and restart commands of step 4. Its tables stay in the app schema for you to drop, and its audit rows stay in the audit log.

## 16. Upgrade EmailSquire

Upgrade with `scripts/emailsquire-setup --upgrade` of the new release. This also works if the installed release is v0.2.0 or was installed by hand. Use [the manual steps](#upgrade-by-hand) only on a server that setup refuses.

1. Read the release notes, and [back up](#17-back-up-and-restore) the server. Setup copies only EmailSquire's own database, and to the same disk.

2. Get the new archive onto the server and extract it beside the installed release, as in steps 3 and 4 of the [quick install](#quick-install). Use a new directory for every release, and leave the installed one where it is: you need it if you want to go back. Do not use the `chmod` commands of older guides after that. They take away the script's permission to run.

3. Look at the plan. This changes nothing:

   ```sh
   "$dir/scripts/emailsquire-setup" --upgrade --dry-run
   ```

4. Upgrade:

   ```sh
   "$dir/scripts/emailsquire-setup" --upgrade
   ```

   It asks nothing. While the installed version still runs, it checks whether the new one fits: packages, PHP, your settings and your modules. Then it stops EmailSquire, copies its database, changes the tables and starts the new version. Mail goes on as before, but the console and the portal answer 503 meanwhile. If a background job is at work, setup waits up to five minutes for it.

5. Read "Please note:" at the end, if it is there, and try the console, the portal and an outgoing mail. Remove the old release's directory only when you are sure that the new version works.

An upgrade does not touch the certificate, the Apache site, Debian packages or administrators. If the new release needs another package, setup refuses and shows the `apt-get` command. If the console's certificate cannot be used, or if the new release would change the console's site, the upgrade goes on and says so at the end, with the command of the new release that changes it. Files that you have changed are kept, as in [Run it again](#run-it-again). Services that did not run before are not started, except those that are new in the release.

The exit codes are those of the [quick install](#when-setup-stops). After exit code 3, nothing that is in use was changed, but the new release's own directory may already have its links and caches. An upgrade that has nothing to do ends with 0.

### When an upgrade stops

Read the last lines: they say what runs now and which commands can follow.

- **Before the database was changed,** the installed version goes on running or is started again. Fix the cause and upgrade again. If setup could not do that itself, because the power failed or it was killed, EmailSquire can be off: run the same command again.
- **After that, EmailSquire stays off,** also when the server restarts, so that the old code never meets the new tables. Mail still goes on. Fix the cause and run the same command again, or go back.
- **When the new version has been started,** setup no longer goes back, because the new version may have written to the database by then. Fix the cause and run the same command again: only the services are left to start. A newer release can take over as well: its `--upgrade` begins an upgrade of its own there, with a new copy of the database, and its way back leads to the version that was started, not further.

To see the commands again, run the setup of the new release without any option. It refuses, changes nothing and shows them.

To go back, run the command that setup shows. If the old release has `scripts/emailsquire-setup`, that is its own `--upgrade`:

```sh
/opt/emailsquire/releases/REPLACE_WITH_OLD_RELEASE/scripts/emailsquire-setup --upgrade
```

v0.2.0 has no such script, so setup prints a block of commands instead. Paste the whole block as root, as it is. Its first command checks whether the block still fits and changes nothing if it does not; then it says what to do instead. This way back does not restore `/etc/emailsquire/php.ini` and `/etc/dovecot/conf.d/99-emailsquire.conf` if the upgrade replaced them. The old ones are then in `/var/backups/emailsquire/setup-<date-time>/`. Units that only the new release has stay in `/etc/systemd/system/`, not enabled, except `emailsquire-log.service`: it stays enabled, because it makes the log that v0.2.0's fail2ban jail reads as well.

While an upgrade is unfinished:

- Leave `/var/lib/emailsquire/maintenance` alone. This file keeps EmailSquire off, and setup removes it at the right moment. If somebody has removed it and it has to be put back, setup shows the command for it.
- Do not start EmailSquire's services yourself.
- To keep a unit off after the upgrade, use `systemctl disable`. One that you only `stop` is started again. `systemctl mask` does not work for these units, because their files are in `/etc/systemd/system/`: it fails, and the unit stays enabled. `emailsquire-fpm.service` is the exception, because there is no console without it: if it ran before the upgrade, setup starts it again although you have disabled it, and if it is masked, setup refuses.

The path of the installed release may only have letters, digits and `. _ - /` in it, because setup prints commands with it. Setup refuses another one and says how to change it.

### The copies of the database

Setup puts them into `/var/backups/emailsquire/upgrade-<version>/`, where `<version>` is the new release:

| File | What it is |
| --- | --- |
| `emailsquire.sql` | The database as it was before the upgrade. |
| `saved-<date-time>.sql` | The database as it was just before an older copy replaced it, on the way back or when an upgrade was tried again. |

The copies contain password hashes and encrypted secrets, so only root can read them. Treat them like a backup if you copy them elsewhere. Setup keeps the five newest `emailsquire.sql` and removes older ones together with the `saved-` files beside them. If you upgrade to the same version twice, the earlier directory gets a time at the end of its name.

An upgrade needs free space of twice the size of EmailSquire's database plus 16 MiB there. Trying again or going back can need the same once more, for the `saved-` file. If there is not enough, setup refuses until you make room.

Normally nothing is written between the copy and the moment when it is put back. If EmailSquire ran in between anyway, what it wrote is only in the `saved-` file. Every run that finishes or leaves an upgrade names these files, and so do the commands that setup prints for v0.2.0. A run that is killed cannot: look into the directory yourself then. Domains, mailboxes and forwarding are in the mail server's own database, which setup never puts back.

To look into such a file, load it into a database of another name. The file itself creates and selects `emailsquire`, so those two lines must go, or it would replace the live database:

```sh
cd /var/backups/emailsquire/upgrade-REPLACE_WITH_VERSION
sed -e '/^CREATE DATABASE /d' -e '/^USE /d' saved-REPLACE_WITH_TIME.sql > look.sql
grep -cE '^(CREATE DATABASE|USE) ' look.sql
```

The last command must print `0`. Only then go on, for example with what the activity log has since a certain time:

```sh
mariadb -e 'CREATE DATABASE emailsquire_saved'
mariadb emailsquire_saved < look.sql
mariadb emailsquire_saved -e "SELECT occurred_at, action, object_key FROM audit_log WHERE occurred_at > '2026-12-15 12:00:00'"
mariadb -e 'DROP DATABASE emailsquire_saved'
rm look.sql
```

There is no command that brings such rows back. Usually it is enough to see what is missing and to do it again in the console. Copying rows into the live database is manual work: their numbers can belong to other rows by now.

### Notes for older installations

Releases before December 2026 could not send EmailSquire's own mail (invitations, reset links, welcome mail and security notices) through a Postfix that requires TLS, which is how `ispmail.sh` sets it up. If yours is one, `runuser -u emailsquire -- php artisan queue:failed` lists the messages that were never sent. Do not run `queue:retry all` for them: reset links are valid for 30 minutes and invitations for 72 hours, so people would get links that no longer work. Resend the invitations from the console, send welcome mail again where it is still needed, and let people request a new reset link. Then remove the old entries with `queue:forget <id>`.

The app now uses STARTTLS when the mail server offers it, and checks the certificate unless the server is this machine. If `MAIL_HOST` names this server by its hostname or another server, that name must be on the certificate; for the local Postfix, use `127.0.0.1`. Doctor's `mail.smtp` shows the error otherwise.

`/etc/dovecot/conf.d/99-emailsquire.conf` must have `doveadm_allowed_commands = "quota get" kick user`, which confines the shared key to the three commands EmailSquire uses. Without it setup refuses the upgrade. Add the line, run `doveadm reload` and upgrade again.

Older installations have no `EMAILSQUIRE_API_TOKENS` in `.env`. Without it, server admins can create API tokens after the upgrade. If you do not want that, add `EMAILSQUIRE_API_TOKENS=off` before you upgrade ([section 4](#4-configure-env)). There is nothing else to do for API tokens: `emailsquire-setup --upgrade` makes their tables and grants.

### Upgrade by hand

1. Read the release notes and the notes above. Back up first. Build/verify a fresh archive and extract it into a new release directory as in section 3, step 3. Link existing `.env` and storage without copying over either. Move the new bootstrap cache into a separate protected `/var/lib/emailsquire/cache/<release>` directory; do not reuse old caches.

   After extraction, prepare only the new release's links:

   ```sh
   EMAILSQUIRE_VERSION=REPLACE_WITH_NEW_RELEASE_ID
   EMAILSQUIRE_RELEASE=/opt/emailsquire/releases/$EMAILSQUIRE_VERSION
   mv "$EMAILSQUIRE_RELEASE/storage" "$EMAILSQUIRE_RELEASE/storage.dist"
   ln -s /var/lib/emailsquire/storage "$EMAILSQUIRE_RELEASE/storage"
   mv "$EMAILSQUIRE_RELEASE/bootstrap/cache" "/var/lib/emailsquire/cache/$EMAILSQUIRE_VERSION"
   ln -s "/var/lib/emailsquire/cache/$EMAILSQUIRE_VERSION" "$EMAILSQUIRE_RELEASE/bootstrap/cache"
   ln -s /etc/emailsquire/.env "$EMAILSQUIRE_RELEASE/.env"
   chown -R emailsquire:emailsquire "/var/lib/emailsquire/cache/$EMAILSQUIRE_VERSION"
   chmod -R go-rwx "/var/lib/emailsquire/cache/$EMAILSQUIRE_VERSION"
   ```

2. Turn EmailSquire off before the migrations. This makes all its units wait for one file, so nothing starts between the old tables and the new ones, also if the server restarts. It does not matter if you run it twice:

   ```sh
   install -d /etc/systemd/system/emailsquire-.service.d /etc/systemd/system/emailsquire-.timer.d \
       /etc/systemd/system/emailsquire-log.service.d
   printf '[Unit]\nConditionPathExists=!/var/lib/emailsquire/maintenance\n' |
       tee /etc/systemd/system/emailsquire-.service.d/maintenance.conf \
           /etc/systemd/system/emailsquire-.timer.d/maintenance.conf
   printf '[Unit]\nConditionPathExists=\n' > /etc/systemd/system/emailsquire-log.service.d/maintenance.conf
   touch /var/lib/emailsquire/maintenance
   systemctl daemon-reload
   systemctl stop 'emailsquire-*'
   ```

   The third file takes the condition back for `emailsquire-log.service`, which makes the app's log before fail2ban starts ([section 11](#11-configure-fail2ban)): fail2ban must be able to start in the meantime as well. Its name is that of the other two, so it takes their place for this unit.

   The console answers 503 from here on. **If you give up before `migrate` in step 3,** go straight to step 6: `current` still leads to the old release, and that starts again.

   Postfix/Dovecot keep serving mail. Coordinate stopping helpers so you do not interrupt filesystem work unnecessarily. Their next run recovers running tasks; inspect errors after interruption.

3. From the new release, migrate before activation:

   ```sh
   cd /opt/emailsquire/releases/REPLACE_WITH_NEW_RELEASE_ID
   scripts/root-artisan emailsquire:modules:check &&
       scripts/root-artisan emailsquire:modules:link &&
       scripts/root-artisan migrate --database=migrator --force &&
       scripts/root-artisan emailsquire:grants --database=migrator --apply
   ```

   With modules listed in `EMAILSQUIRE_MODULES`, `emailsquire:modules:check` is the gate: exit 1 means a module does not accept the new core's API version (or fails another check), and nothing after it runs. Upgrade or unlist the module (section 15a), and do not activate the release before the whole block has worked. `emailsquire:modules:link` points the new release's `public/modules` at the modules' assets and also exits 1 when a module was refused. With no modules listed, both commands succeed and link nothing.

   Use root's socket authentication, or the command-scoped administrator procedure in section 5. Keep privileged credentials out of `.env` and the rebuilt runtime cache. Applied grants only add rights. Old releases gave the helpers `UPDATE` on the whole task table. Take that back, then apply the grants again, because `REVOKE` also removes the rights on single columns that the helpers need:

   ```sh
   cd /opt/emailsquire/releases/REPLACE_WITH_NEW_RELEASE_ID
   mariadb -e "REVOKE UPDATE ON emailsquire.helper_tasks FROM 'vmail'@'localhost'"
   mariadb -e "REVOKE UPDATE ON emailsquire.helper_tasks FROM '_rspamd'@'localhost'"
   scripts/root-artisan emailsquire:grants --database=migrator --apply
   ```

   If MariaDB answers “There is no such grant”, nothing was there to take back. Verify that `SHOW GRANTS` has `UPDATE (...)` with columns only, and no broader schema/global privilege overriding it.

   API tokens (December 2026) add the tables `api_tokens` and `api_token_domains` and two columns to `audit_log`. `migrate` and `emailsquire:grants` above cover them; without the grants, the app is denied access to the new tables.

   Older transitions: phase 2b added `admin_setup_tokens`; 2c added invitation fields; 2d added an audit index; phase 3 added `sessions.mailbox_address` and **must migrate before new code serves requests**, because every session writes it; phase 4 added DKIM/DNS tables and task result fields; passkeys added credential storage. Current migrations/grants are authoritative; do not hand-create app tables from old plans.

4. If the old release was installed before December 2026, its root commands may have left root-owned files in storage. Run `chown -R emailsquire:emailsquire /var/lib/emailsquire/storage` once; `root-artisan` no longer writes there. Add needed mail/portal/DNS settings to `.env`, with `APP_KEY` unchanged. Then build the new release's caches and switch `current` to it:

   ```sh
   cd /opt/emailsquire/releases/REPLACE_WITH_NEW_RELEASE_ID
   runuser -u emailsquire -- php artisan config:cache
   runuser -u emailsquire -- php artisan route:cache
   runuser -u emailsquire -- php artisan event:cache
   runuser -u emailsquire -- php artisan view:cache
   chmod -R go-rwx /var/lib/emailsquire/cache
   ln -sfn /opt/emailsquire/releases/REPLACE_WITH_NEW_RELEASE_ID /opt/emailsquire/current.next
   mv -Tf /opt/emailsquire/current.next /opt/emailsquire/current
   ```

5. Install the new release's files. These commands replace yours; if you have changed one, compare it with `diff` first and put your changes into the new one:

   ```sh
   cd /opt/emailsquire/current
   for file in deploy/systemd/*; do
       [ "$(readlink "/etc/systemd/system/${file##*/}")" = /dev/null ] || install -m 0644 "$file" /etc/systemd/system/
   done
   install -m 0644 deploy/fail2ban/filter.d/emailsquire.conf /etc/fail2ban/filter.d/
   install -m 0644 deploy/fail2ban/jail.d/emailsquire.conf /etc/fail2ban/jail.d/
   install -o root -g emailsquire -m 0640 deploy/php/php-fpm.conf /etc/emailsquire/php-fpm.conf
   cat /etc/php/8.4/fpm/php.ini deploy/php/php.ini.append > /etc/emailsquire/php.ini
   systemctl daemon-reload
   systemctl enable emailsquire-log.service
   fail2ban-client -t && systemctl restart fail2ban
   ```

   The loop leaves a unit alone that you have masked by a link to `/dev/null`: with its file back, it could be enabled again. `systemctl enable emailsquire-log.service` turns on the unit that makes the app's log before fail2ban starts; leave it out if you have disabled that unit on purpose. Before step 6, see which units are enabled, and disable those that are to stay off:

   ```sh
   systemctl list-unit-files 'emailsquire-*'
   ```

   `/etc/dovecot/conf.d/99-emailsquire.conf` must have the line `doveadm_allowed_commands` of `deploy/dovecot/99-emailsquire.conf.in`; run `doveadm reload` if you add it. When upgrading from before phase 4, also move rspamd's map as in section 10 and enable `emailsquire-dkim.timer`.

6. Start EmailSquire: all units that are enabled, except the timer that deletes old mail. Units that you have disabled stay off:

   ```sh
   rm /var/lib/emailsquire/maintenance
   systemctl list-unit-files 'emailsquire-*' --state=enabled --no-legend |
       awk '$1 != "emailsquire-maildir-purge.timer" {print $1}' | xargs systemctl start
   ```

   If `emailsquire-maildir-purge.timer` is enabled, look into `/var/vmail/.emailsquire-trash` now. The timer deletes archives older than 30 days for good, and can do so as soon as it starts, which it also does when the server restarts. Start it with `systemctl start emailsquire-maildir-purge.timer`, or `disable` it if you want to keep something.

   Enable units that are new in the release with `systemctl enable --now`. Run both doctor views from section 13, check timers/HTTPS, and test console/portal sign-in, outgoing mail and DKIM signing. Keep queue retry-after above 100 seconds.

   Retain the previous release/backup until verified. Code rollback can switch the symlink and restart, but schema rollback compatibility is not guaranteed by sources. Decide whether to restore schemas or run a reviewed rollback for the specific migration; do not blindly run `migrate:rollback` on a live server.

## 17. Back up and restore

1. Include both schemas together in your mail-server backup so app state, including disabled-mailbox hashes, stays consistent with guide rows. Example:

   ```sh
   umask 077
   mariadb-dump --single-transaction --databases emailsquire mailserver \
       > /root/emailsquire-mailserver-backup.sql
   ```

   Substitute actual schema names. This covers only the DB. Backup storage, retention, encryption and off-host transfer are not defined here. Quiesce app/IMA writes and coordinate a consistent mail/config snapshot with your backup process; DB transactions do not snapshot Maildirs or keys.

   The files in `/var/backups/emailsquire/`, which `emailsquire-setup` makes, do not replace a backup: they are on the same disk and have only what setup was about to change.

2. Back up `/etc/emailsquire/.env` securely with `APP_KEY` and any previous keys. Include persistent storage, `/var/vmail` including `.emailsquire-trash`, `/var/lib/rspamd/dkim`, the selector map, effective rspamd/Dovecot/Postfix config and Apache/FPM/systemd/fail2ban config. Retain release identifier/artifact and DB account/grant definitions; schema dumps do not recreate accounts.

3. Test restore on an isolated host. Restore schemas, key, mail homes, keys/map and config from the same backup set, apply reviewed grants, restore ownership/modes, deploy the matching release and rebuild caches. Run doctor before enabling writers/helpers. Inspect pending tasks before starting timers: restored queues can replay work. Never generate a replacement `APP_KEY` for restored data.

## 18. Troubleshoot and recover

1. If `emailsquire-setup` stopped, see [When setup stops](#when-setup-stops) or [When an upgrade stops](#when-an-upgrade-stops). Otherwise inspect logs/units first:

   ```sh
   systemctl status emailsquire-fpm.service emailsquire-queue.service
   systemctl list-timers 'emailsquire-*'
   journalctl -u emailsquire-fpm.service -u emailsquire-queue.service \
       -u emailsquire-schedule.service -u emailsquire-maildir.service \
       -u emailsquire-maildir-purge.service -u emailsquire-dkim.service
   tail -n 100 /var/lib/emailsquire/storage/logs/laravel.log
   ```

   If the console answers 503, or `systemctl status` names an unmet condition (`ConditionPathExists=!/var/lib/emailsquire/maintenance`), see whether that file exists. If it does, an upgrade has not finished. If it was one with `emailsquire-setup`, leave the file alone and go on with [When an upgrade stops](#when-an-upgrade-stops). If it was [by hand](#upgrade-by-hand), continue there.

   Use your host's configured Apache/Dovecot/Postfix/rspamd log paths (this vhost uses `/var/log/apache2/emailsquire-error.log`); the container's `/var/log/postfix.log` is test-only. Redact secrets before sharing logs.

2. For blank SPA, missing assets or PHP 500, check the build manifest, public root, FPM socket/group, storage/cache permissions and active caches. If code arrived before migrations, migrate under maintenance; do not give runtime DDL rights. Restart FPM after OPcache-cached deployments. A 413 means the 64 KiB request limit was exceeded.

3. For CSRF 419, cross-origin 403, cookies or passkey failures, check HTTPS, exact `APP_URL` scheme/host/port, host-only Secure cookie and same-origin API. Rebuild caches/restart after config changes. A hostname change affects old passkeys. `two_factor_required` sends you to My profile; `step_up_required` needs fresh password/code/passkey confirmation. TOTP codes are single-use per 30-second period; wait for the next code if just used.

4. For portal sign-in failures, check socket and Dovecot logs. Socket errors/timeouts fail closed. Repeated wrong attempts increase per-IP auth delay beyond the app's 10-second timeout. Check rate limits and both jails before assuming a bad password. If console/mail passwords coincide, choose mailbox sign-in. Forgotten mailbox passwords need a manager/admin reset, not emailed portal recovery.

5. For missing invitation/reset/security mail, check worker and local SMTP, then inspect failed jobs:

   ```sh
   cd /opt/emailsquire/current
   runuser -u emailsquire -- php artisan queue:failed
   ```

   Mail jobs try three times with 30-second and 120-second backoffs. After restoring Postfix, retry deliberately (this can send mail). If the mail failed longer ago, resend it as section 16 explains instead: reset links expire after 30 minutes and invitations after 72 hours.

   ```sh
   runuser -u emailsquire -- php artisan queue:retry all
   ```

6. Inspect archive/restore task errors and fix the cause before retry:

   ```sh
   runuser -u emailsquire -- php artisan emailsquire:maildir-tasks
   runuser -u emailsquire -- php artisan emailsquire:maildir-tasks --retry=REPLACE_WITH_FAILED_ID
   ```

   It lists pending/running/failed maildir work and retries only failed maildir tasks. Address reuse is blocked while archiving is unfinished. Check mount, space, grants and writable paths; `Invalid cross-device link` often means a separate systemd trash bind mount. Do not delete tasks to bypass the guard.

   Before re-creating the mailbox for restoration, coordinate quiescence of delivery and login for that mailbox: hold or temporarily defer its mail, block new logins and end existing sessions so neither LMTP nor Dovecot can create its home. Keep those controls in place while re-creating the mailbox and until the helper has completed restoration. Choose the controls for your Postfix/Dovecot setup; disabling app sign-in alone does not stop delivery. Confirm the target home is absent, then queue:

   ```sh
   runuser -u emailsquire -- php artisan emailsquire:restore-maildir anna@example.org
   # Or choose a UTC YYYYmmddHHMMSS archive stamp:
   runuser -u emailsquire -- php artisan emailsquire:restore-maildir anna@example.org --from=20261011120000
   ```

   The helper refuses a target home already present when it checks, and its rename can race with Dovecot creating the home afterward. If a home has appeared, keep delivery/login quiescent, preserve any newly delivered mail and the archive, and reconcile them under an operator-controlled recovery procedure before retrying. Do not delete or overwrite the new home to make the helper proceed. Confirm task completion and restored paths/ownership before resuming delivery and logins and releasing held mail. Legacy spelling matters: `Anna@Example.org` uses `Example.org/Anna`; re-creation through the app uses lowercase `anna@example.org`. Restoring that archive needs operator spelling reconciliation; no automatic rename procedure is supplied. Preserve the archive and validate paths/ownership before changing it.

7. For DKIM failure, inspect helper journal, DNS card and tasks with a read-only administrator query. Check socket auth, column grants, keys, map directory and effective rspamd config. `maildir-tasks --retry` does not retry DKIM, and no DKIM retry CLI is supplied. Transient failures retry automatically; after fixing a permanent failure, request a fresh operation in the console. Publish the exact TXT record, recheck and activate; do not retire active keys or bypass the 15-minute wait. Verify actual message signatures.

8. For stale usage/DNS, check scheduler and queue. A manual usage refresh writes snapshots:

   ```sh
   runuser -u emailsquire -- php artisan emailsquire:refresh-usage
   ```

   DNS uses the system resolver. Set actual mail host/public IPs, check records in the DNS tab and use its recheck. SPF relying only on `include:` can be amber even if your policy is intentional; the check looks for server coverage. MTA-STS/autoconfig are informational. Catch-all requires `postfix.alias_maps` OK; receiving/send-only needs all section 15 changes.

9. For a lost console password, issue a setup link:

   ```sh
   runuser -u emailsquire -- php artisan emailsquire:create-admin you@example.org --reset
   ```

   Existing second factors still require confirmation afterward. If every factor/recovery code is lost, reset them first:

   ```sh
   runuser -u emailsquire -- php artisan emailsquire:reset-two-factor you@example.org
   ```

   This deletes passkeys/recovery codes, revokes the user's API tokens, is audited and queues a security notice. Sign in with password or setup link and enrol again. It does not change mailbox passwords.

   The passkeys follow-ups leave real browser/device PIN and biometric verification open. Validate enrollment, sign-in and recovery with the browsers/devices your users will use; do not treat a virtual Chromium authenticator test as verification of every device.

10. For API tokens, look at the code of the answer. The same 401 `token_invalid` means that the token is missing, wrong, expired or revoked, that its user is deactivated, or that `EMAILSQUIRE_API_TOKENS` does not cover the user. 403 `two_factor_required` means that the user has to set up a second factor first. Failed tokens are not written to the log and do not count for fail2ban.

    Users revoke their own tokens on My profile. All tokens of a user are revoked when they change or reset their password, use a setup link or sign out everywhere, and when their two-factor is reset, they are deactivated or they gain or lose the server-admin role. Deleting the user deletes the tokens. There is no screen for another user's tokens: to stop somebody's at once, deactivate the user under Users. To stop everybody's, set `EMAILSQUIRE_API_TOKENS=off` in `.env`, rebuild the caches as in [section 5](#5-migrate-and-apply-grants), step 3, and run `systemctl try-restart emailsquire-fpm.service emailsquire-queue.service`. This stops the tokens but revokes none of them: before you allow tokens again after an incident, have the leaked ones revoked. Their users can still do that on My profile, and every way of revoking named above works too. Server admins find tokens created and revoked in the activity log, and changes made with a token have its name beside the user's.

11. Contributor tooling: `emailsquire:openapi [path]` exports `/api/v1`, default `resources/js/api/openapi.json`; with `--token` it exports the API token routes for the agent skill, default `clients/agent/emailsquire/reference/openapi.json`. It is not an install step; run it in a development checkout rather than root-owned deployment. Confirm commands/routes without operations:

    ```sh
    scripts/root-artisan list emailsquire
    scripts/root-artisan help emailsquire:doctor
    scripts/root-artisan route:list --path=api/v1 | head
    ```
