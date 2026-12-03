-- ════════════════════════════════════════════════════════════════════════
-- Classification contract · the two enum values the reference needs (24 Nov 2026)
--
--   cargo_regime_enum  + 'MULTI-PARCEL'   the contract's fourth regime. Until now a multi-parcel name was stored
--                                         as IMSBC (commodities) or UNMAPPED with a note (market_names).
--   zone_enum          + 'WCSA'           West Coast South America: one of the vault's 19 zones, missing here.
--
-- Its own migration because PostgreSQL does not let a new enum value be USED in the transaction that adds it,
-- and the release tooling applies one file per transaction. The reference sync that uses 'MULTI-PARCEL' is
-- 20261124120000.
--
-- Additive and idempotent. Plain SQL.
-- DOWN: supabase/rollback/20261124110000_classification_enums_down.sql (a documented no-op: PostgreSQL cannot
-- drop an enum value; once the later DOWNs have run, nothing stores either value).
-- ════════════════════════════════════════════════════════════════════════
set local lock_timeout = '5s';

alter type public.cargo_regime_enum add value if not exists 'MULTI-PARCEL';
alter type public.zone_enum add value if not exists 'WCSA';
