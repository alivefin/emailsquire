# A Debian server with systemd, set up as ispmail.sh leaves it and without EmailSquire. The install tests
# run in it: see tests/install/run.sh, which also has the docker options systemd needs.
# The build context is the repository root, because the ISPmail half is shared with docker/trixie-host.
FROM debian:trixie
ENV DEBIAN_FRONTEND=noninteractive
# No service may start while the image is built; setup.sh removes this again at the end.
RUN printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d && chmod +x /usr/sbin/policy-rc.d
# php8.4-fpm, php8.4-curl and fail2ban are missing on purpose: emailsquire-setup installs them.
RUN echo "postfix postfix/main_mailer_type select Internet Site" | debconf-set-selections \
 && echo "postfix postfix/mailname string mail.example.test" | debconf-set-selections \
 && apt-get update && apt-get install -y --no-install-recommends \
    systemd systemd-sysv dbus iproute2 procps openssl ca-certificates curl swaks libnet-ssleay-perl ssl-cert python3-dkim \
    mariadb-server postfix postfix-mysql dovecot-core dovecot-imapd dovecot-lmtpd dovecot-mysql rspamd \
    apache2 libapache2-mod-php certbot python3-certbot-apache php-mysql php-intl php-mbstring php-xml \
 && rm -rf /var/lib/apt/lists/*
COPY docker/trixie-host/ispmail.sh docker/install-host/setup.sh tests/fixtures/sql/trixie.sql /root/image/
RUN bash /root/image/ispmail.sh && bash /root/image/setup.sh && rm -r /root/image
# systemd shuts down cleanly on this signal, not on SIGTERM.
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
