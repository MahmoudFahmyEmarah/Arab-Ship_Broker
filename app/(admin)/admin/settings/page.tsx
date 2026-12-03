import { requireAdmin } from "@/lib/admin/require-admin";
import { AdminPageHeader } from "@/components/admin/AdminPageHeader";
import { getPlatformMode, getComingSoonDesign, getPlatformSettings, getMarketVisibility } from "@/lib/app-settings";
import { canAccess } from "@/lib/admin/sections";
import { PlatformSettings } from "@/components/admin/settings/PlatformSettings";

export const dynamic = "force-dynamic";

export const metadata = { title: "Platform settings · Admin" };

export default async function AdminSettingsPage() {
  const admin = await requireAdmin({ section: "settings" });
  const canEdit = canAccess("settings", admin.tier, admin.perms) === "edit";

  const [mode, design, settings, visibility] = await Promise.all([
    getPlatformMode(),
    getComingSoonDesign(),
    getPlatformSettings(),
    getMarketVisibility(),
  ]);

  return (
    <div className="adm-page">
      <AdminPageHeader
        title="Administration"
        subtitle="Global application settings, AI provider, and marketplace defaults."
        warn="Changes here affect the live platform for all users."
      />

      <PlatformSettings
        initialMode={mode}
        initialDesign={design}
        // the legacy plaintext key never reaches the browser: keys live in Vault (Data Sync → Connections)
        initialSettings={{ ...settings, ai: { ...settings.ai, apiKey: "" } }}
        initialVisibility={visibility}
        canEdit={canEdit}
      />
    </div>
  );
}
