# EmailSquire

EmailSquire is a Laravel 13 / PHP 8.4 admin console with a React SPA for an existing mail server built with the workaround.org ISPmail guide, Debian Trixie edition: Postfix, Dovecot 2.4, MariaDB and rspamd.

You can manage domains, mailboxes, passwords, quotas, forwarding, aliases, catch-all forwarding and blocked addresses. The console also manages domain access, invitations, DKIM keys and DNS checks, and records changes in an audit log. Mailbox owners can change their password and manage forwarding and aliases when their domain allows it. Console accounts support TOTP and passkeys. Server admins, and other console users if the server's settings allow it, can create limited API tokens for scripts and AI agents; [clients/agent](clients/agent/README.md) has a skill for Claude Code and Codex with a small command-line client.

Run EmailSquire on the mail server itself. You need PHP 8.4 with FPM, CLI, MySQL, intl, mbstring, XML and curl support, its own Apache HTTPS virtual host, and systemd. The ISPmail server already runs Apache with certbot; EmailSquire uses a dedicated FPM master while Roundcube keeps mod_php. Builds use Composer 2 and Node.js 22.12 or later in the 22 series with npm; production uses built assets and production PHP dependencies.

On a server set up with the ISPmail guide's installer, `scripts/emailsquire-setup` in the release installs EmailSquire and upgrades it later: start with the [quick install](docs/install.md#quick-install). The [installation and operator guide](docs/install.md) also has every step by hand. Operators can add separately released modules (routes, tables and console screens) without rebuilding the core; see section 15a there.

For contributor tests, use a development checkout with `composer install` and `npm ci`. Read [CLAUDE.md](CLAUDE.md) first. Run these commands on a development machine; database fixtures and browser tests reset their test schemas.

```sh
docker compose up -d mariadb
vendor/bin/pest
npm run lint
npm run typecheck
npm test
```

The PHP tests use MariaDB, never SQLite. They do not require a frontend build. To test real mail services in the disposable Trixie container:

```sh
docker compose --profile mailtruth up -d --build --wait trixie-host
docker compose exec -T trixie-host vendor/bin/pest --group=mailtruth
```

For browser smoke tests and PHP quality checks:

```sh
npx playwright install chromium
docker compose up -d mariadb
npm run test:e2e
vendor/bin/pint --test
vendor/bin/phpstan analyse
vendor/bin/psalm --taint-analysis --no-cache
```

To test `scripts/emailsquire-setup`, which installs real release archives in disposable Trixie containers with systemd (Docker, slow):

```sh
tests/install/run.sh            # every scenario
tests/install/run.sh fresh      # one of tests/install/scenarios/
```

`npm run test:e2e` builds the SPA itself. Production assets are built with `npm ci && npm run build`.

License: GNU Affero General Public License v3.0 or later (AGPL-3.0-or-later); see [LICENSE](LICENSE).
