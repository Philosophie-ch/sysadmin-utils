-- Removes credentials from a copy of the production database before it is
-- handed to developers. Run by dump-dev-db.sh against a throwaway container,
-- never against production. Expects the psql variable pw_hash (a Devise bcrypt
-- hash of the shared dev password).

\set ON_ERROR_STOP on

BEGIN;

UPDATE alchemy_users SET
    encrypted_password = :'pw_hash',
    password_salt = '',
    reset_password_token = NULL,
    reset_password_sent_at = NULL,
    unlock_token = NULL,
    locked_at = NULL,
    failed_attempts = 0,
    remember_created_at = NULL;

UPDATE profiles SET confirmation_token = NULL WHERE confirmation_token IS NOT NULL;

TRUNCATE password_reset_tokens, altcha_solutions;

COMMIT;
