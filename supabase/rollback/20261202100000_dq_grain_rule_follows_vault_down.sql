-- DOWN for 20261202100000_dq_grain_rule_follows_vault: DQ-D05 returns to the grain-list test as it was (checks,
-- name, description, definition and version from classification_sync_audit 'dq-rules-20261202'), and the version
-- row the migration wrote is removed. updated_at is NOT restored: the rule's own trigger stamps now() on every
-- update, so — like the migration itself — this DOWN moves the rules version, and rows staged in an open sync
-- batch are gated again before they can be committed. Nothing else is touched; no data is lost, so there is no
-- guard. An edit made to DQ-D05 in Admin → Data Quality after the migration is overwritten.
--
-- ORDER: run this BEFORE the DOWN of 20261126100000 (newest first). While 20261126100000 is applied this brings
-- back the defect the migration fixed: the rules editor refuses edits of Corn, Soybeans, Lentils and the other
-- GRAIN commodities the name list misses.
set local lock_timeout = '5s';

do $$
declare a record;
begin
  for a in select key, before from public.classification_sync_audit where sync_label = 'dq-rules-20261202' and kind = 'dq_rule' loop
    update public.dq_rules
       set checks      = a.before->'checks',
           name        = a.before->>'name',
           description = a.before->>'description',
           definition  = a.before->>'definition',
           version     = (a.before->>'version')::integer
     where code = a.key;
  end loop;
  delete from public.dq_rule_versions where changed_by_name = 'Migration 20261202100000';
  delete from public.classification_sync_audit where sync_label = 'dq-rules-20261202';
end $$;
