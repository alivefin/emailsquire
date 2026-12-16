FROM debian:trixie
ENV DEBIAN_FRONTEND=noninteractive
RUN echo "postfix postfix/main_mailer_type select Internet Site" | debconf-set-selections \
 && echo "postfix postfix/mailname string mail.example.test" | debconf-set-selections \
 && apt-get update && apt-get install -y --no-install-recommends \
    mariadb-server postfix postfix-mysql dovecot-core dovecot-imapd dovecot-lmtpd dovecot-mysql rspamd \
    swaks libnet-ssleay-perl ssl-cert ca-certificates curl jq procps \
    php8.4-cli php8.4-mysql php8.4-intl php8.4-mbstring php8.4-xml php8.4-curl \
 && rm -rf /var/lib/apt/lists/*
COPY ispmail.sh emailsquire.sh entrypoint.sh /usr/local/sbin/
RUN chmod +x /usr/local/sbin/*.sh && /usr/local/sbin/ispmail.sh && /usr/local/sbin/emailsquire.sh
HEALTHCHECK CMD test -S /run/dovecot/emailsquire-auth && postfix status && curl -sf http://127.0.0.1:11334/ping
ENTRYPOINT ["/usr/local/sbin/entrypoint.sh"]
