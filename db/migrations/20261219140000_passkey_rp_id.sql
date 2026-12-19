-- migrate:up
SET lock_timeout = '5s';
SET statement_timeout = '60s';

-- The RP ID a passkey was made under, so a passkey from before WEBAUTHN_RP_ID changed can be told
-- apart (and verified against its own RP ID). NULL: made before this was recorded, so under
-- WEBAUTHN_LEGACY_RP_IDS if that is set and WEBAUTHN_RP_ID otherwise; the next sign-in fills it.
ALTER TABLE passkey ADD COLUMN rp_id text;

-- migrate:down
ALTER TABLE passkey DROP COLUMN rp_id;
