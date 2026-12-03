"use server";

// Alert thresholds for the console dashboard — one jsonb row in
// app_settings (key admin_alert_thresholds). Owner-only, like every other
// platform setting; the write bypasses RLS through the service-role key.
import { revalidatePath } from "next/cache";
import { headers } from "next/headers";
import { requireAdmin } from "@/lib/admin/require-admin";
import { getSupabaseAdminClient } from "@/lib/supabase/admin";
import { normalizeThresholds } from "@/lib/admin/dashboard/model";
import type { Thresholds } from "@/lib/admin/dashboard/types";

// The dashboard's "Run now" on a cron chip. A browser GET carries no Authorization header, so the scheduled
// endpoints answered 401. The admin gate runs here and the call is made server-side with the secret.
const RUN_NOW_JOBS = ["refresh-matches", "market-insights"] as const;

export async function runDashboardJob(job: string): Promise<{ success: boolean; message: string }> {
  await requireAdmin({ section: "settings", edit: true });
  if (!(RUN_NOW_JOBS as readonly string[]).includes(job)) return { success: false, message: "Unknown job." };
  const h = await headers();
  const host = h.get("x-forwarded-host") ?? h.get("host");
  if (!host) return { success: false, message: "Could not work out this site's address." };
  const proto = h.get("x-forwarded-proto") ?? (host.startsWith("localhost") || host.startsWith("127.") ? "http" : "https");
  try {
    const res = await fetch(`${proto}://${host}/api/cron/${job}`, {
      headers: process.env.CRON_SECRET ? { authorization: `Bearer ${process.env.CRON_SECRET}` } : {},
      cache: "no-store",
    });
    const body = (await res.json().catch(() => null)) as { ok?: boolean; error?: string } | null;
    if (!res.ok || body?.ok === false) return { success: false, message: body?.error ?? `The job answered ${res.status}.` };
    revalidatePath("/admin/dashboard");
    return { success: true, message: "Job finished." };
  } catch (e) {
    return { success: false, message: e instanceof Error ? e.message : "The job could not be started." };
  }
}

export async function saveAlertThresholds(input: Thresholds): Promise<{ success: boolean; error?: string }> {
  await requireAdmin({ section: "settings", edit: true });
  const value = normalizeThresholds(input);
  const { error } = await getSupabaseAdminClient()
    .from("app_settings")
    .upsert({ key: "admin_alert_thresholds", value, updated_at: new Date().toISOString() }, { onConflict: "key" });
  if (error) return { success: false, error: error.message };
  revalidatePath("/admin/dashboard");
  return { success: true };
}
