"use server";

// Data Sync settings — the encrypted multi-key LLM manager + circulation email
// connection. Secrets go through the Vault RPCs (save_llm_credential /
// save_email_config); plaintext keys are NEVER stored in app tables and NEVER
// returned to the browser. Only metadata + a 4-char hint is ever read back.

import { revalidatePath } from "next/cache";
import { unstable_rethrow } from "next/navigation";
import { getSupabaseAdminClient } from "@/lib/supabase/admin";
import { requireAdmin } from "@/lib/admin/require-admin";
import { PLATFORM_SETTINGS_KEY, type PlatformSettingsData } from "@/lib/app-settings";
import { getEmailRunTimes, getWatermark, setWatermark, type EmailRunTimes } from "@/lib/sync/state";
import { aiBudgetToday, type AiBudget } from "@/lib/sync/email/usage";
import { isSafeBaseUrl } from "@/lib/sync/guards";
import { LLM_MODEL_SUGGESTIONS, LLM_VENDORS, canonicalVendor, catalogueModel, modelChoiceRefusal, llmModelEndpoint, llmModelsEndpoint, llmProviderFamily, openAiCompatibleModelFound, type LlmProviderFamily } from "@/lib/sync/llm-provider";
import { logAudit } from "@/lib/admin/data-sync-audit";
import { activateKey, saveAndMaybeActivate, type ActivationResult, type KeyFlowDeps } from "@/lib/sync/llm-key-flows";
import { CRON_WAKE_HOUR_UTC, CRON_WAKE_TZ, describeSchedule, nextRunAt, specFromRow, type ScheduleSpec } from "@/lib/sync/email/schedule";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

type Result<T = undefined> =
  | ({ success: true } & ([T] extends [undefined] ? object : { data: T }))
  | { success: false; error: string };

// requireAdmin denies by redirect(), which throws. Re-throw it so the bounce
// happens instead of a toast reading "NEXT_REDIRECT".
const fail = (e: unknown, fallback: string): { success: false; error: string } => {
  unstable_rethrow(e);
  return { success: false, error: e instanceof Error ? e.message : fallback };
};

async function admin() {
  await requireAdmin({ section: "datasync", edit: true });
  return getSupabaseAdminClient();
}
// Mutations also need the actor's name for the audit trail.
async function adminCtx() {
  const u = await requireAdmin({ section: "datasync", edit: true });
  return { c: getSupabaseAdminClient(), who: { id: u.rowId, name: u.fullName } };
}

// ── LLM credential manager ──────────────────────────────────────────────────
export interface LlmCredentialMeta {
  id: string;
  label: string;
  vendor: string;
  model: string;
  base_url: string | null;
  key_hint: string | null;
  is_active: boolean;
  updated_at: string;
}

export async function listLlmCredentials(): Promise<Result<LlmCredentialMeta[]>> {
  try {
    const c = await admin();
    const { data, error } = await c
      .from("llm_credential")
      .select("id, label, vendor, model, base_url, key_hint, is_active, updated_at")
      .order("is_active", { ascending: false })
      .order("updated_at", { ascending: false });
    if (error) return { success: false, error: error.message };
    return { success: true, data: (data ?? []) as LlmCredentialMeta[] };
  } catch (e) {
    return fail(e, "Could not read keys.");
  }
}

export interface SaveLlmInput {
  id?: string;
  label: string;
  vendor: string;
  model: string;
  baseUrl?: string | null;
  secret?: string | null;   // omit/blank to keep the existing key
  makeActive?: boolean;
}

/** The real dependencies of the key flows (lib/sync/llm-key-flows.ts): save_llm_credential (every insert and
 * edit lands inactive, 20261029100000), the provider probe, and the version-bound switch. */
function keyFlowDeps(c: AdminDb, who: AdminWho): KeyFlowDeps {
  return {
    isActive: async (id) => {
      const { data, error } = await c.from("llm_credential").select("is_active").eq("id", id).maybeSingle();
      if (error) throw new Error(error.message);
      return data?.is_active === true;
    },
    save: async (input) => {
      const { data, error } = await c.rpc("save_llm_credential", {
        p_id: input.id ?? null, p_label: input.label, p_vendor: input.vendor, p_model: input.model,
        p_base_url: input.baseUrl, p_secret: input.secret,
        p_make_active: false,
      });
      if (error) throw new Error(error.message);
      return String(data);
    },
    probe: async (id) => {
      const r = await probeLlmCredential(c, who, id);
      return r.success ? { ok: true, data: { model: r.data.model, modelFound: r.data.modelFound, family: r.data.family, token: r.data.token } } : { ok: false, error: r.error };
    },
    activateIfUnchanged: async (id, token) => {
      const { data, error } = await c.rpc("set_active_llm_credential_if_unchanged", { p_id: id, p_expected_updated_at: token });
      if (error) throw new Error(error.message);
      return String(data);
    },
    audit: async (e) => { await logAudit(c, { actor: who, targetKind: "settings", ...e }); },
  };
}

export async function saveLlmCredential(input: SaveLlmInput): Promise<Result<{ id: string; activated: boolean; activationUnknown?: boolean; notActivated?: string }>> {
  if (!input.label?.trim()) return { success: false, error: "Give the key a label." };
  if (!input.vendor?.trim() || !input.model?.trim()) return { success: false, error: "Vendor and model are required." };
  // one canonical vendor (C2O-186): casing and known aliases map onto a listed provider, anything else is refused,
  // and the canonical name is what gets stored — the browser's spelling is never trusted
  const vendor = canonicalVendor(input.vendor);
  if (!vendor) return { success: false, error: `Choose the provider from the list (${LLM_VENDORS.join(", ")}).` };
  // the model comes from the vendor's list (the form offers a dropdown only); a typed id is refused here too
  const choice = modelChoiceRefusal(vendor, input.model);
  if (choice) return { success: false, error: choice };
  if (input.id && !UUID_RE.test(input.id)) return { success: false, error: "Invalid key id." };
  if (!input.id && !input.secret?.trim()) return { success: false, error: "Paste the API key." };
  const safe = isSafeBaseUrl(input.baseUrl?.trim() || null);
  if (!safe.ok) return { success: false, error: `Base URL rejected — ${safe.reason}.` };
  // a custom gateway names its own host: its key is never sent to a default provider URL (C2O-188)
  if (vendor === "other" && !input.baseUrl?.trim()) return { success: false, error: "A custom gateway needs its base URL." };
  try {
    const { c, who } = await adminCtx();
    // every insert and edit is saved INACTIVE; activation only through the tested, version-bound path (C2O-178)
    const r = await saveAndMaybeActivate(keyFlowDeps(c, who), {
      id: input.id, label: input.label.trim(), vendor, model: input.model.trim(),
      baseUrl: input.baseUrl?.trim() || null, secret: input.secret?.trim() || null, makeActive: !!input.makeActive,
    });
    revalidatePath("/admin/data-sync");
    return { success: true, data: r };
  } catch (e) {
    return fail(e, "Could not save the key.");
  }
}

export async function activateLlmCredential(id: string): Promise<Result<ActivationResult>> {
  if (!UUID_RE.test(id)) return { success: false, error: "Invalid key id." };
  try {
    const { c, who } = await adminCtx();
    // never activate an untested or since-edited key: probe, provider-family rule, version-bound switch (C2O-178);
    // the outcome crosses the action boundary as structured state — activated | unknown | refused (C2O-184)
    const outcome = await activateKey(keyFlowDeps(c, who), id);
    revalidatePath("/admin/data-sync");
    return { success: true, data: outcome };
  } catch (e) {
    return fail(e, "Could not activate the key.");
  }
}

export async function deleteLlmCredential(id: string): Promise<Result> {
  if (!UUID_RE.test(id)) return { success: false, error: "Invalid key id." };
  try {
    const { c, who } = await adminCtx();
    const { error } = await c.rpc("delete_llm_credential", { p_id: id });
    if (error) return { success: false, error: error.message };
    await logAudit(c, { actor: who, action: "settings.llm.delete", targetKind: "settings", targetId: id, summary: "Deleted an LLM key (Vault secret destroyed)" });
    revalidatePath("/admin/data-sync");
    return { success: true };
  } catch (e) {
    return fail(e, "Could not delete the key.");
  }
}

// Read-only provider ping to confirm a stored key actually authenticates.
// The plaintext is decrypted server-side (get_llm_secret) and never leaves here.
/** Proves the stored key authenticates AND that the stored model id exists at the provider — a key that
 * auths with a model the provider does not serve fails every classification batch with a 404 (27 Oct 2026,
 * "model: claude-sonnet-4-5"), so "key OK" alone is not a usable answer. `modelFound` is null only when the
 * provider offers no way to check the id (an OpenAI-compatible gateway without a per-model endpoint or a
 * readable list); that case stays a success so a working custom gateway is not refused. */
export async function testLlmCredential(id: string): Promise<Result<ProbeResult>> {
  if (!UUID_RE.test(id)) return { success: false, error: "Invalid key id." };
  try {
    const { c, who } = await adminCtx();
    return await probeLlmCredential(c, who, id);
  } catch (e) {
    unstable_rethrow(e);
    const msg = e instanceof Error ? e.message : "Test failed.";
    return { success: false, error: `Could not reach the provider: ${msg}` };
  }
}

type AdminDb = Awaited<ReturnType<typeof adminCtx>>["c"];
type AdminWho = Awaited<ReturnType<typeof adminCtx>>["who"];

/** The one provider/model check behind Test, Activate and save-with-activate (C2O-177): a key becomes the
 * classifier key only after this succeeds (modelFound true, or null for a gateway that cannot confirm ids). */
type ProbeResult = { status: number; model: string; modelFound: boolean | null; family: LlmProviderFamily; token: string };
async function probeLlmCredential(c: AdminDb, who: AdminWho, id: string): Promise<Result<ProbeResult>> {
  try {
    // updated_at is the version token: activation later succeeds only if the row is still exactly what was tested
    const { data: meta, error: mErr } = await c
      .from("llm_credential").select("vendor, model, base_url, updated_at").eq("id", id).maybeSingle();
    if (mErr) return { success: false, error: mErr.message };
    if (!meta) return { success: false, error: "Key not found." };

    const model = String(meta.model ?? "").trim();
    // "unset" is the placeholder a legacy import stores when the old settings had no model (B2O P3)
    if (!model || model === "unset") return { success: false, error: "This key has no model id. Edit the key and choose one." };
    // a stored row is held to the same rule as a save (C2O-186): a non-canonical provider or an id outside the
    // provider's list is never tested into service — the owner edits the key first
    const vendor = canonicalVendor(meta.vendor as string);
    if (!vendor) return { success: false, error: `This key's provider "${String(meta.vendor)}" is not one Data Sync supports. Edit the key and choose the provider from the list.` };
    const stale = modelChoiceRefusal(vendor, model);
    if (stale) return { success: false, error: `This key's model "${model}" is not offered any more. Edit the key: ${stale}` };
    const override = (meta.base_url as string | null)?.replace(/\/$/, "") || null;
    // The decrypted key goes in the request headers — never to a private host
    // or over plain http, even if a stored override says so.
    const safe = isSafeBaseUrl(override);
    if (!safe.ok) return { success: false, error: `Stored base URL rejected — ${safe.reason}. Edit the key and fix it.` };
    if (vendor === "other" && !override) return { success: false, error: "This custom gateway key has no base URL. Edit the key and enter the gateway's URL." };
    // decrypted only once the row passed every rule above (B2O P3: validate before decrypting, as the runtime does)
    const { data: secret, error: sErr } = await c.rpc("get_llm_secret", { p_id: id });
    if (sErr) return { success: false, error: sErr.message };
    if (!secret) return { success: false, error: "No key stored for this credential." };
    const family = llmProviderFamily(vendor);

    // Each provider gets a cheap, read-only models-list call to prove the key auths.
    const headers: Record<string, string> =
      family === "anthropic" ? { "x-api-key": secret as string, "anthropic-version": "2023-06-01" }
      : family === "google" ? { "x-goog-api-key": secret as string }
      : { Authorization: `Bearer ${secret as string}` };
    // redirect: "manual" — the key must never follow a 30x to another origin (a 3xx reads as a rejection)
    const res = await fetch(llmModelsEndpoint(vendor, override), { method: "GET", headers, redirect: "manual", signal: AbortSignal.timeout(12000) });
    if (!res.ok) {
      await logAudit(c, { actor: who, action: "settings.llm.test", targetKind: "settings", targetId: id, summary: `Tested an LLM key — provider rejected it (HTTP ${res.status})`, ok: false, detail: { status: res.status, vendor, model } });
      return { success: false, error: `Provider rejected the key (HTTP ${res.status}).` };
    }

    // Then the model itself: GET <models>/<id> is definitive for Anthropic and Google (200 / 404); an
    // OpenAI-compatible gateway may lack that route, so a 404 there falls back to the list we already hold.
    // A timeout or network error on this second call is "not verifiable", never a failed key.
    let modelFound: boolean | null = null;
    let modelStatus: number | null = null;
    try {
      const mRes = await fetch(llmModelEndpoint(vendor, model, override), { method: "GET", headers, redirect: "manual", signal: AbortSignal.timeout(12000) });
      modelStatus = mRes.status;
      if (mRes.ok) modelFound = true;
      else if (mRes.status === 404 && family !== "openai-compatible") modelFound = false;
      else if (mRes.status === 404) modelFound = openAiCompatibleModelFound(await res.json().catch(() => null), model);
    } catch {
      modelFound = null;
    }
    const summary = modelFound === true ? `Tested an LLM key — provider accepted it and serves ${model}`
      : modelFound === false ? `Tested an LLM key — provider accepted it but has no model ${model}`
      : `Tested an LLM key — provider accepted it; model ${model} not verifiable (HTTP ${modelStatus})`;
    await logAudit(c, { actor: who, action: "settings.llm.test", targetKind: "settings", targetId: id, summary, ok: modelFound !== false, detail: { status: res.status, modelStatus, vendor, model, modelFound } });
    if (modelFound === false) {
      const suggested = (LLM_MODEL_SUGGESTIONS[vendor] ?? []).join(", ");
      return { success: false, error: `Key accepted, but the provider has no model "${model}" (HTTP ${modelStatus}). Edit the key and pick an id the provider serves${suggested ? ` — for ${vendor}: ${suggested}` : ""}.` };
    }
    return { success: true, data: { status: res.status, model, modelFound, family, token: String(meta.updated_at) } };
  } catch (e) {
    unstable_rethrow(e);
    const msg = e instanceof Error ? e.message : "Test failed.";
    return { success: false, error: `Could not reach the provider: ${msg}` };
  }
}

// ── legacy key migration (plaintext platform_settings.ai.apiKey → Vault) ─────
export async function hasLegacyAiKey(): Promise<boolean> {
  try {
    const c = await admin();
    const { data } = await c.from("app_settings").select("value").eq("key", PLATFORM_SETTINGS_KEY).maybeSingle();
    const ai = (data?.value as PlatformSettingsData | undefined)?.ai;
    return typeof ai?.apiKey === "string" && ai.apiKey.trim().length > 0;
  } catch {
    return false;
  }
}

export async function importLegacyAiKey(): Promise<Result<{ imported: boolean }>> {
  try {
    const { c, who } = await adminCtx();
    const { data, error } = await c
      .from("app_settings").select("value").eq("key", PLATFORM_SETTINGS_KEY).maybeSingle();
    if (error) return { success: false, error: error.message };
    const settings = (data?.value as PlatformSettingsData | undefined);
    const ai = settings?.ai;
    if (!ai?.apiKey?.trim()) return { success: true, data: { imported: false } };

    // every legacy key is imported INACTIVE (C2O-176): the owner checks the model, presses Test, then activates
    // it — an unverified id never becomes the classifier key. A retired Anthropic id maps to the default.
    // The shared parser carries the legacy page's exact `custom` -> `other` compatibility mapping, so both newly
    // imported and already stored custom-gateway rows behave identically (C2O-188/C2O-190).
    const importVendor = canonicalVendor(ai.vendor || "anthropic");
    if (!importVendor) return { success: false, error: `The old settings name the provider "${ai.vendor}", which Data Sync does not support. Add the key with "Add a key" instead.` };
    const importModel = catalogueModel(importVendor, ai.model);
    const { error: saveErr } = await c.rpc("save_llm_credential", {
      p_id: null,
      p_label: "Imported from platform settings — Test, then activate",
      p_vendor: importVendor,
      p_model: importModel || "unset",
      p_base_url: ai.baseUrl?.trim() || null,
      p_secret: ai.apiKey.trim(),
      p_make_active: false,
    });
    if (saveErr) return { success: false, error: saveErr.message };

    // Blank the plaintext key now that it lives (encrypted) in Vault.
    const scrubbed = { ...settings, ai: { ...ai, apiKey: "" } };
    const { error: upErr } = await c
      .from("app_settings")
      .update({ value: scrubbed, updated_at: new Date().toISOString() })
      .eq("key", PLATFORM_SETTINGS_KEY);
    if (upErr) return { success: false, error: upErr.message };

    await logAudit(c, { actor: who, action: "settings.llm.import", targetKind: "settings", summary: "Imported the legacy plaintext AI key into Vault and blanked it" });
    revalidatePath("/admin/data-sync");
    revalidatePath("/admin/settings");
    return { success: true, data: { imported: true } };
  } catch (e) {
    return fail(e, "Import failed.");
  }
}

// ── circulation email connection ────────────────────────────────────────────
export interface EmailConfigMeta {
  provider: string;
  imap_host: string | null;
  imap_port: number;
  username: string | null;
  folder: string;
  search_query: string | null;
  password_hint: string | null;
  is_enabled: boolean;
  updated_at: string | null;
  /** /api/cron/email-sync cadence (Connections → Schedule) */
  schedule_enabled: boolean;
  schedule_label: string;
  schedule: ScheduleSpec;
  next_run_at: string | null;
}

export async function getEmailConfig(): Promise<Result<EmailConfigMeta | null>> {
  try {
    const c = await admin();
    const { data, error } = await c
      .from("email_ingest_config")
      .select("provider, imap_host, imap_port, username, folder, search_query, password_hint, is_enabled, updated_at, schedule_enabled, schedule_label, schedule_kind, schedule_hour_utc, schedule_interval_days, schedule_weekday, schedule_tz, schedule_auto_commit, next_run_at")
      .maybeSingle();
    if (error) return { success: false, error: error.message };
    if (!data) return { success: true, data: null };
    const row = data as Record<string, unknown>;
    return { success: true, data: { ...(row as unknown as EmailConfigMeta), schedule: specFromRow(row as Parameters<typeof specFromRow>[0]), next_run_at: (row.next_run_at as string | null) ?? null } };
  } catch (e) {
    return fail(e, "Could not read email config.");
  }
}

export interface SaveEmailInput {
  provider: string;
  host: string;
  port: number;
  username: string;
  folder: string;
  query?: string | null;
  password?: string | null;   // blank to keep existing
  enabled: boolean;
}

// ── incremental sync watermark ──────────────────────────────────────────────
// `email` is the inbox checkpoint: the newest mail read, not a run time; `emailRuns` says when the sync last ran.
export async function getSyncWatermarks(): Promise<Result<{ email: string | null; upload: string | null; emailRuns: EmailRunTimes }>> {
  try {
    const c = await admin();
    const [e, u, runs] = await Promise.all([getWatermark(c, "email"), getWatermark(c, "upload"), getEmailRunTimes(c)]);
    return { success: true, data: { email: e?.toISOString() ?? null, upload: u?.toISOString() ?? null, emailRuns: runs } };
  } catch (e) {
    return fail(e, "Could not read sync state.");
  }
}

// Override the email watermark. Pass an ISO string to set a specific start point,
// or null to reset it to "now" (next sync fetches only future mail).
export async function setEmailWatermark(iso: string | null): Promise<Result> {
  try {
    const { c, who } = await adminCtx();
    const at = iso === null ? new Date() : new Date(iso);
    if (Number.isNaN(at.getTime())) return { success: false, error: "Invalid date/time." };
    await setWatermark(c, "email", at);
    await logAudit(c, { actor: who, action: "settings.email.watermark", targetKind: "settings", summary: iso === null ? "Reset the inbox start point to now" : `Moved the inbox start point to ${at.toISOString().slice(0, 16).replace("T", " ")} UTC`, detail: { at: at.toISOString() } });
    revalidatePath("/admin/data-sync");
    return { success: true };
  } catch (e) {
    return fail(e, "Could not update the watermark.");
  }
}

// ── WhatsApp connection ─────────────────────────────────────────────────────
export interface WhatsappConfigMeta {
  provider: "meta" | "unofficial";
  phone_number_id: string | null;
  business_id: string | null;
  has_token: boolean;
  has_app_secret: boolean;
  has_verify: boolean;
  is_enabled: boolean;
  auto_reply: boolean;
  reply_template: string;
  platform_url: string;
}

export async function getWhatsappConfig(): Promise<Result<WhatsappConfigMeta | null>> {
  try {
    const c = await admin();
    const { data, error } = await c
      .from("whatsapp_config")
      .select("provider, phone_number_id, business_id, token_secret_id, app_secret_id, verify_secret_id, is_enabled, auto_reply, reply_template, platform_url")
      .maybeSingle();
    if (error) return { success: false, error: error.message };
    if (!data) return { success: true, data: null };
    return {
      success: true,
      data: {
        provider: data.provider, phone_number_id: data.phone_number_id, business_id: data.business_id,
        has_token: !!data.token_secret_id, has_app_secret: !!data.app_secret_id, has_verify: !!data.verify_secret_id,
        is_enabled: data.is_enabled, auto_reply: data.auto_reply,
        reply_template: data.reply_template, platform_url: data.platform_url,
      },
    };
  } catch (e) {
    return fail(e, "Could not read WhatsApp config.");
  }
}

export interface SaveWhatsappInput {
  provider: "meta" | "unofficial";
  phoneNumberId?: string | null;
  businessId?: string | null;
  token?: string | null;        // blank keeps the stored one
  appSecret?: string | null;
  verifyToken?: string | null;
  enabled: boolean;
  autoReply: boolean;
  replyTemplate?: string | null;
  platformUrl?: string | null;
}

export async function saveWhatsappConfig(input: SaveWhatsappInput): Promise<Result> {
  if (input.provider !== "meta" && input.provider !== "unofficial")
    return { success: false, error: "Choose a provider." };
  if (input.provider === "meta" && input.enabled && !input.phoneNumberId?.trim()) {
    return { success: false, error: "Meta provider needs the phone-number ID." };
  }
  try {
    const { c, who } = await adminCtx();
    const { error } = await c.rpc("save_whatsapp_config", {
      p_provider: input.provider,
      p_phone_number_id: input.phoneNumberId?.trim() || null,
      p_business_id: input.businessId?.trim() || null,
      p_token: input.token?.trim() || null,
      p_app_secret: input.appSecret?.trim() || null,
      p_verify_token: input.verifyToken?.trim() || null,
      p_enabled: input.enabled,
      p_auto_reply: input.autoReply,
      p_reply_template: input.replyTemplate ?? null,
      p_platform_url: input.platformUrl ?? null,
    });
    if (error) return { success: false, error: error.message };
    await logAudit(c, { actor: who, action: "settings.whatsapp.save", targetKind: "settings", summary: `Saved WhatsApp connection — ${input.provider} · ${input.enabled ? "enabled" : "disabled"} · auto-reply ${input.autoReply ? "on" : "off"}`, detail: { provider: input.provider, enabled: input.enabled, autoReply: input.autoReply, tokenChanged: !!input.token?.trim(), appSecretChanged: !!input.appSecret?.trim(), verifyChanged: !!input.verifyToken?.trim() } });
    revalidatePath("/admin/data-sync");
    return { success: true };
  } catch (e) {
    return fail(e, "Could not save WhatsApp config.");
  }
}

export interface WhatsappRuntimeView {
  state: "offline" | "pairing" | "connected";
  qr: string | null;
  linked_as: string | null;
  worker_seen: string | null;
  worker_alive: boolean;
}

export async function getWhatsappRuntime(): Promise<Result<WhatsappRuntimeView>> {
  try {
    const c = await admin();
    const { data, error } = await c
      .from("whatsapp_runtime")
      .select("state, qr, linked_as, worker_seen")
      .maybeSingle();
    if (error) return { success: false, error: error.message };
    const seen = data?.worker_seen ? new Date(data.worker_seen).getTime() : 0;
    const alive = Date.now() - seen < 90_000;
    return {
      success: true,
      data: {
        state: alive ? ((data?.state as WhatsappRuntimeView["state"]) ?? "offline") : "offline",
        qr: alive ? (data?.qr ?? null) : null,
        linked_as: data?.linked_as ?? null,
        worker_seen: data?.worker_seen ?? null,
        worker_alive: alive,
      },
    };
  } catch (e) {
    return fail(e, "Could not read WhatsApp runtime.");
  }
}

// ── worker lifecycle: the admin runs the companion worker from the app ──────
// The Next server spawns the worker as a detached child process (it must run on
// a persistent host — which the unofficial provider requires anyway). Output
// goes to .wa-worker.log; the Stop button flips a cooperative kill switch the
// worker polls, plus a best-effort SIGTERM on the recorded pid.

export async function startWhatsappWorker(): Promise<Result<{ pid: number }>> {
  try {
    const { c, who } = await adminCtx();
    // Phase 6: the QR-linked worker is a long-running local process; a
    // serverless function cannot host it.
    if (process.env.VERCEL) {
      return { success: false, error: "The QR-linked worker is a local process and cannot run on Vercel. Start it on a machine that stays on: `npx tsx scripts/whatsapp-worker.ts`. The Meta Cloud API path needs no worker." };
    }
    const { data: rt } = await c.from("whatsapp_runtime").select("worker_seen").maybeSingle();
    const seen = rt?.worker_seen ? new Date(rt.worker_seen).getTime() : 0;
    if (Date.now() - seen < 90_000) return { success: false, error: "The worker is already running." };

    const { spawn } = await import("node:child_process");
    const { openSync } = await import("node:fs");
    const { join } = await import("node:path");

    // clear a stale stop request so the fresh worker doesn't instantly exit
    await c.from("whatsapp_runtime").update({ stop_requested: false }).eq("only_one", true);

    const cwd = process.cwd();
    const log = openSync(join(cwd, ".wa-worker.log"), "a");
    const child = spawn(process.execPath, ["--import", "tsx", "scripts/whatsapp-worker.ts"], {
      cwd, env: process.env, detached: true, windowsHide: true, stdio: ["ignore", log, log],
    });

    // catch startup failures (missing tsx, import crashes, …) — module loading
    // can take a few seconds, so watch long enough to catch an import-time crash
    const outcome = await new Promise<{ ok: boolean; error?: string }>((resolve) => {
      const t = setTimeout(() => resolve({ ok: true }), 6000);
      child.once("error", (e) => { clearTimeout(t); resolve({ ok: false, error: e.message }); });
      child.once("exit", (code) => { clearTimeout(t); resolve({ ok: false, error: `worker exited on startup (code ${code}) — see .wa-worker.log on the server` }); });
    });
    if (!outcome.ok || !child.pid) return { success: false, error: outcome.error ?? "Could not start the worker." };

    child.unref(); // let it outlive this request
    await logAudit(c, { actor: who, action: "whatsapp.worker.start", targetKind: "settings", summary: `Started the WhatsApp companion worker (pid ${child.pid})`, detail: { pid: child.pid } });
    return { success: true, data: { pid: child.pid } };
  } catch (e) {
    return fail(e, "Could not start the worker.");
  }
}

export async function stopWhatsappWorker(): Promise<Result> {
  try {
    const { c, who } = await adminCtx();
    const { data: rt } = await c.from("whatsapp_runtime").select("worker_pid").maybeSingle();
    // cooperative switch — the worker polls this every few seconds
    const { error } = await c.from("whatsapp_runtime")
      .update({ stop_requested: true }).eq("only_one", true);
    if (error) return { success: false, error: error.message };
    await logAudit(c, { actor: who, action: "whatsapp.worker.stop", targetKind: "settings", summary: "Requested the WhatsApp companion worker to stop", detail: { pid: rt?.worker_pid ?? null } });
    // best-effort direct signal too (same host)
    if (rt?.worker_pid) {
      try { process.kill(rt.worker_pid, "SIGTERM"); } catch { /* already gone / other host */ }
    }
    return { success: true };
  } catch (e) {
    return fail(e, "Could not stop the worker.");
  }
}

export async function saveEmailConfig(input: SaveEmailInput): Promise<Result> {
  if (!input.host?.trim() || !input.username?.trim()) return { success: false, error: "Host and username are required." };
  const port = Number.parseInt(String(input.port), 10);
  if (!Number.isFinite(port) || port < 1 || port > 65535) return { success: false, error: "Enter a valid IMAP port." };
  try {
    const { c, who } = await adminCtx();
    const { error } = await c.rpc("save_email_config", {
      p_provider: input.provider?.trim() || "gmail",
      p_host: input.host.trim(),
      p_port: port,
      p_username: input.username.trim(),
      p_folder: input.folder?.trim() || "INBOX",
      p_query: input.query?.trim() || null,
      p_password: input.password?.trim() || null,
      p_enabled: input.enabled,
    });
    if (error) return { success: false, error: error.message };
    await logAudit(c, { actor: who, action: "settings.email.save", targetKind: "settings", summary: `Saved inbox connection — ${input.username.trim()} @ ${input.host.trim()}:${port} · ${input.enabled ? "enabled" : "disabled"}${input.password?.trim() ? " — password rotated" : ""}`, detail: { provider: input.provider, host: input.host.trim(), port, username: input.username.trim(), folder: input.folder, enabled: input.enabled, passwordChanged: !!input.password?.trim() } });
    revalidatePath("/admin/data-sync");
    return { success: true };
  } catch (e) {
    return fail(e, "Could not save email config.");
  }
}

// ── inbox schedule — daily / every N days / weekly, at an hour of the owner's
// choosing. /api/cron/email-sync wakes once a day (21:00 UTC, midnight in Riyadh) and runs when next_run_at has
// passed (lib/sync/email/schedule.ts is the one computation, shared with the
// editor's preview).
export async function setEmailSchedule(spec: ScheduleSpec): Promise<Result<{ nextRunAt: string | null; label: string }>> {
  const kinds = ["daily", "every_n_days", "weekly"];
  if (!kinds.includes(spec?.kind)) return { success: false, error: "Choose a cadence." };
  // The scheduler wakes once a day at CRON_WAKE_HOUR_UTC (midnight in Riyadh — owner ruling, 30 Nov 2026): a slot
  // can only run at that wake, so that is the hour stored, whatever a caller sends.
  const hour = CRON_WAKE_HOUR_UTC;
  const every = Math.trunc(Number(spec.intervalDays));
  if (spec.kind === "every_n_days" && (every < 2 || every > 30)) return { success: false, error: "Every N days must be between 2 and 30." };
  const wd = Math.trunc(Number(spec.weekday));
  if (spec.kind === "weekly" && (wd < 0 || wd > 6)) return { success: false, error: "Pick a weekday." };
  const tz = CRON_WAKE_TZ;
  try {
    const { c, who } = await adminCtx();
    const { data: cur } = await c.from("email_ingest_config").select("last_scheduled_run_at, next_run_at, schedule_enabled, schedule_kind, schedule_interval_days, schedule_weekday").eq("only_one", true).maybeSingle();
    const clean: ScheduleSpec = { enabled: !!spec.enabled, kind: spec.kind, hourUtc: hour, intervalDays: every || 2, weekday: wd || 0, tz, autoCommit: spec.autoCommit !== false };
    const was = cur as { last_scheduled_run_at?: string | null; next_run_at?: string | null; schedule_enabled?: boolean; schedule_kind?: string; schedule_interval_days?: number; schedule_weekday?: number } | null;
    const anchor = was?.last_scheduled_run_at;
    // A run that is already due — the scheduler wakes at 21:00 UTC and may fire up to an hour later, and a failed
    // run's retry waits for the second wake — is not dropped by saving the same cadence (flipping the publish
    // switch, say): "the first run strictly after now" would be tomorrow.
    const sameCadence = !!was?.schedule_enabled && clean.enabled && was.schedule_kind === clean.kind
      && (clean.kind !== "every_n_days" || was.schedule_interval_days === clean.intervalDays) && (clean.kind !== "weekly" || was.schedule_weekday === clean.weekday);
    const stillDue = sameCadence && !!was?.next_run_at && new Date(was.next_run_at).getTime() <= Date.now();
    const next = stillDue ? new Date(was!.next_run_at!) : nextRunAt(clean, new Date(), anchor ? new Date(anchor) : null);
    const label = describeSchedule(clean);
    const { error } = await c
      .from("email_ingest_config")
      .update({
        schedule_enabled: clean.enabled, schedule_kind: clean.kind, schedule_hour_utc: clean.hourUtc,
        schedule_interval_days: clean.intervalDays, schedule_weekday: clean.weekday, schedule_tz: clean.tz,
        schedule_auto_commit: clean.autoCommit,
        schedule_label: label, next_run_at: next ? next.toISOString() : null, updated_at: new Date().toISOString(),
      })
      .eq("only_one", true);
    if (error) return { success: false, error: error.message };
    await logAudit(c, { actor: who, action: "settings.email.schedule", targetKind: "settings", summary: clean.enabled ? `Set the inbox schedule — ${label}; next run ${next?.toISOString().slice(0, 16).replace("T", " ")} UTC` : "Switched the inbox schedule off", detail: { ...clean, nextRunAt: next?.toISOString() ?? null } });
    revalidatePath("/admin/data-sync");
    return { success: true, data: { nextRunAt: next ? next.toISOString() : null, label } };
  } catch (e) {
    return fail(e, "Could not update the schedule.");
  }
}

// ── Intake health — one gated round trip for the whole tile row ─────────────
// (Four separate actions each ran requireAdmin(); the tiles now cost one.)
export interface JobRunView {
  id: number; job: string; status: string; started_at: string; finished_at: string | null;
  rows: number | null; error: string | null; trigger: string | null;
}
export interface IntakeHealth {
  /** mailReadUpTo is the checkpoint (newest mail read); lastSuccessAt is when a run last succeeded (job_runs) */
  inbox: { enabled: boolean; scheduleEnabled: boolean; scheduleLabel: string; nextRunAt: string | null; mailReadUpTo: string | null; lastSuccessAt: string | null; lastWake: { at: string; reason: string } | null } | null;
  llm: LlmCredentialMeta | null;
  budget: AiBudget;
  whatsapp: WhatsappRuntimeView;
  jobs: { failed7d: number; lastFailed: JobRunView | null; recent: JobRunView[] };
}

export async function getIntakeHealth(): Promise<Result<IntakeHealth>> {
  try {
    const c = await admin();
    const since = new Date(Date.now() - 7 * 86_400_000).toISOString();
    const [cfg, mark, runs, keys, rt, budget, failed, recent, wake] = await Promise.all([
      c.from("email_ingest_config").select("is_enabled, schedule_enabled, schedule_kind, schedule_hour_utc, schedule_interval_days, schedule_weekday, schedule_tz, next_run_at").maybeSingle(),
      getWatermark(c, "email"),
      getEmailRunTimes(c),
      c.from("llm_credential").select("id, label, vendor, model, base_url, key_hint, is_active, updated_at").eq("is_active", true).maybeSingle(),
      c.from("whatsapp_runtime").select("state, qr, linked_as, worker_seen").maybeSingle(),
      aiBudgetToday(c),
      c.from("job_runs").select("id, job, status, started_at, finished_at, rows, error, trigger")
        .in("job", ["email-sync", "whatsapp-webhook", "whatsapp-sweep"]).eq("status", "failed").gte("started_at", since)
        .order("started_at", { ascending: false }).limit(50),
      c.from("job_runs").select("id, job, status, started_at, finished_at, rows, error, trigger")
        .in("job", ["email-sync", "whatsapp-webhook", "whatsapp-sweep"]).order("started_at", { ascending: false }).limit(8),
      // the newest scheduled wake that did nothing, with why (no row at all = the platform never called the endpoint)
      c.from("job_runs").select("started_at, meta").eq("job", "email-sync-wake").order("started_at", { ascending: false }).limit(1).maybeSingle(),
    ]);
    const seen = rt.data?.worker_seen ? new Date(rt.data.worker_seen).getTime() : 0;
    const alive = Date.now() - seen < 90_000;
    const e = cfg.data as ({ is_enabled?: boolean; next_run_at?: string | null } & Parameters<typeof specFromRow>[0]) | null;
    const spec = specFromRow(e);
    const failedRows = (failed.data ?? []) as JobRunView[];
    return {
      success: true,
      data: {
        inbox: e ? { enabled: !!e.is_enabled, scheduleEnabled: spec.enabled, scheduleLabel: describeSchedule(spec), nextRunAt: e.next_run_at ?? null, mailReadUpTo: mark?.toISOString() ?? null, lastSuccessAt: runs.lastSuccessAt, lastWake: wake.data ? { at: String(wake.data.started_at), reason: String((wake.data.meta as { skipped?: string } | null)?.skipped ?? "skipped") } : null } : null,
        llm: (keys.data as LlmCredentialMeta | null) ?? null,
        budget,
        whatsapp: {
          state: alive ? ((rt.data?.state as WhatsappRuntimeView["state"]) ?? "offline") : "offline",
          qr: null, linked_as: rt.data?.linked_as ?? null, worker_seen: rt.data?.worker_seen ?? null, worker_alive: alive,
        },
        jobs: { failed7d: failedRows.length, lastFailed: failedRows[0] ?? null, recent: (recent.data ?? []) as JobRunView[] },
      },
    };
  } catch (e) {
    return fail(e, "Could not read intake health.");
  }
}
