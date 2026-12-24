-- EmailSquire least-privilege grants. Order: 1. php artisan migrate --database=migrator
-- 2. php artisan emailsquire:grants --database=migrator  3. run this output as MariaDB root.
-- Replace CHANGE-ME first.

-- Web, queue and scheduler (put the password in .env)
-- If this account already exists, check SHOW GRANTS FOR 'emailsquire_app'@'localhost'; and revoke anything beyond the grants below.
CREATE USER IF NOT EXISTS 'emailsquire_app'@'localhost' IDENTIFIED BY 'CHANGE-ME';
GRANT SELECT, INSERT, UPDATE, DELETE ON `mailserver_test`.`virtual_domains` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `mailserver_test`.`virtual_users` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `mailserver_test`.`virtual_aliases` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`admin_setup_tokens` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`api_tokens` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`api_token_domains` TO 'emailsquire_app'@'localhost';
GRANT INSERT, SELECT ON `emailsquire_test`.`audit_log` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`blocked_addresses` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`cache` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`cache_locks` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`disabled_mailboxes` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`domain_dkim` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`domain_dns_checks` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`domain_grants` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`domain_settings` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`failed_jobs` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`helper_tasks` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`invitations` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`jobs` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`job_batches` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`mailbox_settings` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`mailbox_usage` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`passkeys` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`password_reset_tokens` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`pinned_domains` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`server_storage` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`sessions` TO 'emailsquire_app'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE ON `emailsquire_test`.`users` TO 'emailsquire_app'@'localhost';
GRANT SELECT ON `emailsquire_test`.`migrations` TO 'emailsquire_app'@'localhost';

-- Helpers: unix_socket auth, DB user name = OS user name, no password
-- If this account already exists, check SHOW GRANTS FOR 'vmail'@'localhost'; and revoke anything beyond the grants below.
CREATE USER IF NOT EXISTS 'vmail'@'localhost' IDENTIFIED VIA unix_socket;
GRANT SELECT (`email`) ON `mailserver_test`.`virtual_users` TO 'vmail'@'localhost';
GRANT SELECT, UPDATE (`status`, `attempts`, `last_error`, `note`, `result`, `run_after`, `updated_at`) ON `emailsquire_test`.`helper_tasks` TO 'vmail'@'localhost';
-- If this account already exists, check SHOW GRANTS FOR '_rspamd'@'localhost'; and revoke anything beyond the grants below.
CREATE USER IF NOT EXISTS '_rspamd'@'localhost' IDENTIFIED VIA unix_socket;
GRANT SELECT ON `mailserver_test`.`virtual_domains` TO '_rspamd'@'localhost';
GRANT SELECT, UPDATE (`status`, `attempts`, `last_error`, `note`, `result`, `run_after`, `updated_at`) ON `emailsquire_test`.`helper_tasks` TO '_rspamd'@'localhost';
