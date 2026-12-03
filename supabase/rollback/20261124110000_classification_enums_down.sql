-- DOWN for 20261124110000_classification_enums: nothing to undo.
--
-- PostgreSQL has no ALTER TYPE … DROP VALUE. The two values this migration added ('MULTI-PARCEL' on
-- cargo_regime_enum, 'WCSA' on zone_enum) stay in the type; after the DOWNs of 20261124130000 and 20261124120000
-- have run no row stores either of them, and an unused enum value changes no behaviour. This file exists so the
-- release tooling finds a DOWN for every migration, and it fails loudly if a value is still in use.
set local lock_timeout = '5s';

do $$
declare n bigint;
begin
  select count(*) into n from public.commodities where regime::text = 'MULTI-PARCEL';
  if n > 0 then
    raise exception 'CLASSIFICATION_ENUMS_DOWN: % commodity row(s) still use MULTI-PARCEL — run the DOWN of 20261124120000 first', n using errcode = '55000';
  end if;
  select count(*) into n from public.ports where zone::text = 'WCSA';
  if n > 0 then
    raise exception 'CLASSIFICATION_ENUMS_DOWN: % port(s) still use zone WCSA — move them first', n using errcode = '55000';
  end if;
end $$;
