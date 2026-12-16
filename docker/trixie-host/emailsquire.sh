#!/bin/bash
# What EmailSquire's install steps add to the server that ispmail.sh makes: not part of the guide, but the
# same content the app's install docs prescribe. Run after ispmail.sh.
set -euo pipefail
useradd --system --no-create-home --shell /usr/sbin/nologin emailsquire
cat > /etc/dovecot/conf.d/99-emailsquire.conf <<'C'
doveadm_api_key = test-api-key
doveadm_allowed_commands = "quota get" kick user
service doveadm {
  inet_listener http {
    listen = 127.0.0.1
    port = 8080
  }
}
service auth {
  unix_listener emailsquire-auth {
    mode = 0600
    user = emailsquire
  }
}
C
# The DKIM helper's selector map: a directory of its own that _rspamd may write (never /etc/rspamd
# itself), and the guide's dkim_signing.conf pointed at it (docs/backend-plan.md §9).
install -d -o root -g _rspamd -m 0770 /etc/rspamd/emailsquire
sed -i 's|^selector_map = .*|selector_map = "/etc/rspamd/emailsquire/dkim_selectors.map";|' /etc/rspamd/local.d/dkim_signing.conf
grep -q '^selector_map = "/etc/rspamd/emailsquire/dkim_selectors.map";$' /etc/rspamd/local.d/dkim_signing.conf
