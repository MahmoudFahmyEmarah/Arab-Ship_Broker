import { requireAdmin } from "@/lib/admin/require-admin";
import { canAccess } from "@/lib/admin/sections";
import { getSupabaseAdminClient } from "@/lib/supabase/admin";
import { AdminPageHeader } from "@/components/admin/AdminPageHeader";
import { CommoditiesConsole } from "@/components/admin/commodities/CommoditiesConsole";
import type { AdminCommodityRow } from "@/lib/admin/types";

// Admin → Commodities — the classification rules editor (owner rulings, 25 Nov 2026). The page reads the
// catalogue on the service role after the admin gate; every change goes through rules-actions.ts.
export const metadata = { title: "Commodities · Admin" };

export default async function AdminCommoditiesPage() {
  const admin = await requireAdmin({ section: "commodities" });
  const supabase = getSupabaseAdminClient();

  const [cat, fam, pack, pending, version] = await Promise.all([
    supabase.from("commodities").select("*").order("canonical_name", { ascending: true }).limit(5000),
    supabase.from("classification_families").select("name").order("sort_order"),
    supabase.from("packing_forms").select("name").order("sort_order"),
    supabase.from("classification_proposals").select("id", { count: "exact", head: true }).eq("status", "pending"),
    supabase.from("classification_ref_versions").select("version, created_at").order("version", { ascending: false }).limit(1).maybeSingle(),
  ]);

  const rows = (cat.data ?? []) as AdminCommodityRow[];
  const inUse = rows.filter((c) => c.is_active && !c.merged_into).length;
  const v = version.data as { version?: number; created_at?: string } | null;
  const loadError = cat.error ?? fam.error ?? pack.error;

  return (
    <div className="adm-page">
      <AdminPageHeader
        title="Commodities"
        subtitle={`${inUse} in use · ${rows.length - inUse} retired or merged${v?.version ? ` · reference version ${v.version}` : ""}`}
        warn={loadError ? `The catalogue could not be read in full (${loadError.message}).` : undefined}
      />
      <CommoditiesConsole
        rows={rows}
        families={((fam.data ?? []) as { name: string }[]).map((r) => r.name)}
        packing={((pack.data ?? []) as { name: string }[]).map((r) => r.name)}
        pendingProposals={pending.count ?? 0}
        canEditRules={admin.tier === "super"}
        canEditDetails={canAccess("commodities", admin.tier, admin.perms) === "edit"}
      />
    </div>
  );
}
