#!/usr/bin/env bash
# Classification / duplicate-control migration harness (24 Nov 2026).
#
#   scripts/classification-harness.sh [--db <database>] [--up-only]
#
# Runs the nine migrations of feat/sync-dedup-resolver through scripts/migration-harness.sh against an ISOLATED
# local database (default asb_classify): forward chain, the resolver smoke suite, the DOWN chain newest first,
# and the fingerprint comparison. Never the shared `postgres`, staging or production.
#
# The DOWN files refuse unless the caller sets their guard; the harness prepends it, exactly as a release
# operator would after exporting the data the DOWN discards.
#
# --up-only leaves the chain applied (no DOWNs, no fingerprint) so the result can be inspected.
#
# The two enum values added by 20261124110000 cannot be dropped by PostgreSQL, so the fingerprint is allowed to
# differ on exactly those two enum lines.
set -euo pipefail
cd "$(dirname "$0")/.."
DB=asb_classify; UP_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --db) DB="$2"; shift 2;;
    --up-only) UP_ONLY=1; shift;;
    *) echo "unknown argument: $1" >&2; exit 2;;
  esac
done
case "$DB" in postgres|"") echo "refusing to run against the shared database '$DB'" >&2; exit 2;; esac
export HARNESS_PSQL="docker exec -i supabase_db_arab-ship-broker psql -U postgres -d $DB"

M=supabase/migrations; R=supabase/rollback
CHAIN=("$M/20261124100000_sync_dedup_ledger_identity.sql" "$M/20261124110000_classification_enums.sql"
       "$M/20261124120000_classification_reference.sql" "$M/20261124130000_classification_resolver.sql"
       "$M/20261124140000_sync_broker_entities.sql" "$M/20261125100000_review_senders_commodities.sql"
       "$M/20261126100000_classification_rules_editor.sql" "$M/20261130100000_sync_schedule_auto_commit.sql"
       "$M/20261202100000_dq_grain_rule_follows_vault.sql")
SMOKES=(supabase/tests/classification/resolver_contract_smoke.sql supabase/tests/data_sync/dedup_broker_smoke.sql
        supabase/tests/data_sync/review_senders_commodities_smoke.sql supabase/tests/classification/rules_editor_smoke.sql
        supabase/tests/data_sync/auto_commit_smoke.sql supabase/tests/classification/dq_grain_rule_smoke.sql)

if [ "$UP_ONLY" = 1 ]; then
  for f in "${CHAIN[@]}"; do
    out=$($HARNESS_PSQL -v ON_ERROR_STOP=1 -q -1 -f - < "$f" 2>&1) || { echo " FAIL  $(basename "$f")"; echo "$out" | tail -8; exit 1; }
    echo "  ok   $(basename "$f")"; echo "$out" | grep -E "NOTICE" | sed 's/^/        /' || true
  done
  for s in "${SMOKES[@]}"; do
    out=$($HARNESS_PSQL -v ON_ERROR_STOP=1 -q -f - < "$s" 2>&1) || { echo " FAIL  $(basename "$s")"; echo "$out" | tail -8; exit 1; }
    echo "$out" | grep -q "ALL ASSERTIONS PASSED" || { echo " FAIL  $(basename "$s"): no marker"; echo "$out" | tail -8; exit 1; }
    echo "  ok   $(basename "$s")"
  done
  echo "UP-ONLY: OK (chain left applied on $DB)"; exit 0
fi

TMP="$(mktemp -d -t classdown.XXXXXX)"; trap 'rm -rf "$TMP"' EXIT
wrap() { # $1 down file  $2 guard statement
  local out="$TMP/$(basename "$1")"
  { printf '%s\n' "$2"; cat "$1"; } > "$out"
  printf '%s' "$out"
}
DOWNS=(
  "$(wrap "$R/20261202100000_dq_grain_rule_follows_vault_down.sql" "-- no guard (no data is lost)")"
  "$(wrap "$R/20261130100000_sync_schedule_auto_commit_down.sql" "set local asb.sync_auto_commit_down = 'confirmed:classification-harness';")"
  "$(wrap "$R/20261126100000_classification_rules_editor_down.sql" "set local asb.classification_rules_down = 'history-exported:classification-harness';")"
  "$(wrap "$R/20261125100000_review_senders_commodities_down.sql" "set local asb.review_functions_down = 'confirmed:classification-harness';")"
  "$(wrap "$R/20261124140000_sync_broker_entities_down.sql" "set local asb.sync_broker_down = 'brokers-exported:classification-harness';")"
  "$(wrap "$R/20261124130000_classification_resolver_down.sql" "set local asb.classification_resolver_down = 'confirmed:classification-harness';")"
  "$(wrap "$R/20261124120000_classification_reference_down.sql" "set local asb.classification_reference_down = 'rules-exported:classification-harness';")"
  "$(wrap "$R/20261124110000_classification_enums_down.sql" "-- no guard")"
  "$(wrap "$R/20261124100000_sync_dedup_ledger_identity_down.sql" "set local asb.sync_dedup_down = 'ledger-exported:classification-harness';")"
)
bash scripts/migration-harness.sh --chain "${CHAIN[@]}" --smokes "${SMOKES[@]}" --downs "${DOWNS[@]}" \
  --allow-residue '^enum (cargo_regime_enum|zone_enum) '
