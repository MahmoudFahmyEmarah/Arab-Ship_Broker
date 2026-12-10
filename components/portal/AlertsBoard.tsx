"use client";

// My Alerts — the member's real notifications, from the same notification module the bell reads
// (list_my_notifications / mark_notifications_read). Standing alert triggers are not built yet, so the page
// does not pretend they exist; it shows what the platform actually sent.
import * as React from "react";
import Link from "next/link";
import { getSupabaseBrowserClient } from "@/lib/supabase/browser";
import { IconBell } from "./icons";
import { safeNotificationHref } from "./NotificationBell";

interface NotificationItem {
  id: string;
  kind: string;
  importance: "urgent" | "normal" | "info";
  title: string;
  body: string;
  href: string | null;
  read_at: string | null;
  is_expired: boolean;
  created_at: string;
}

const PAGE = 30;

function whenLabel(value: string): string {
  const d = new Date(value);
  return Number.isNaN(d.getTime())
    ? ""
    : d.toLocaleString("en-GB", { day: "2-digit", month: "short", hour: "2-digit", minute: "2-digit" });
}

export function AlertsBoard() {
  const client = React.useMemo(() => getSupabaseBrowserClient(), []);
  const [items, setItems] = React.useState<NotificationItem[]>([]);
  const [loading, setLoading] = React.useState(true);
  const [more, setMore] = React.useState(false);
  const [failed, setFailed] = React.useState(false);

  const load = React.useCallback(async (before?: NotificationItem) => {
    setLoading(true);
    const { data, error } = await client.rpc("list_my_notifications", {
      p_limit: PAGE,
      p_before: before ? before.created_at : null,
      p_before_id: before ? before.id : null,
    });
    setLoading(false);
    if (error) { setFailed(true); return; }
    setFailed(false);
    const rows = (data ?? []) as NotificationItem[];
    setItems((cur) => (before ? [...cur, ...rows] : rows));
    setMore(rows.length === PAGE);
  }, [client]);

  React.useEffect(() => { void load(); }, [load]);

  const markRead = async (ids: string[]) => {
    if (!ids.length) return;
    const { error } = await client.rpc("mark_notifications_read", { p_ids: ids });
    if (error) return;
    const at = new Date().toISOString();
    setItems((cur) => cur.map((i) => (ids.includes(i.id) ? { ...i, read_at: i.read_at ?? at } : i)));
  };
  const markAll = async () => {
    const { error } = await client.rpc("mark_all_my_notifications_read");
    if (error) return;
    const at = new Date().toISOString();
    setItems((cur) => cur.map((i) => ({ ...i, read_at: i.read_at ?? at })));
  };

  const unread = items.filter((i) => !i.read_at).length;

  return (
    <div style={{ display: "flex", flexDirection: "column", height: "100%" }}>
      <div style={{ padding: "10px 20px", borderBottom: "var(--bd)", background: "var(--asb-white)" }}>
        <div className="row-sb">
          <div>
            <h1 className="page-title">My Alerts</h1>
            <div className="eyebrow" style={{ marginTop: 2 }}>{unread ? `${unread} unread` : "Up to date"}</div>
          </div>
          <button className="asb-btn" type="button" disabled={!unread} onClick={() => void markAll()}>Mark all read</button>
        </div>
      </div>

      <div style={{ flex: 1, overflow: "auto", padding: 16 }}>
        <div className="eyebrow" style={{ marginBottom: 8 }}>Notifications</div>
        <div className="asb-panel">
          <div className="panel-body" style={{ padding: 0 }} aria-live="polite">
            {loading && !items.length && <p style={{ padding: 16, fontSize: 12 }}>Loading notifications…</p>}
            {failed && <p style={{ padding: 16, fontSize: 12 }}>Notifications are temporarily unavailable.</p>}
            {!loading && !failed && !items.length && <p style={{ padding: 16, fontSize: 12 }}>No notifications yet.</p>}
            {items.map((item) => {
              const href = safeNotificationHref(item.href);
              const body = (
                <>
                  <div className="dash-row__r1">
                    <IconBell size={13} color={item.importance === "urgent" ? "var(--asb-red)" : "var(--asb-blue)"} />
                    <span className="dash-row__name" style={{ fontWeight: item.read_at ? 400 : 600 }}>
                      <span className="sr-only">{item.read_at ? "Read: " : "Unread: "}</span>{item.title}
                    </span>
                  </div>
                  <div className="dash-row__r3"><span>{item.body}</span></div>
                  <span className="dash-row__badge" style={{ background: "transparent", color: "var(--asb-gray-500)", minWidth: 0 }}>
                    {whenLabel(item.created_at)}{item.is_expired ? " · expired" : ""}
                  </span>
                </>
              );
              return href ? (
                <Link key={item.id} href={href} className="dash-row" style={{ paddingRight: 110 }} onClick={() => void markRead([item.id])}>{body}</Link>
              ) : (
                <div key={item.id} className="dash-row" style={{ paddingRight: 110 }} onClick={() => void markRead([item.id])}>{body}</div>
              );
            })}
          </div>
        </div>
        {more && (
          <div style={{ marginTop: 10 }}>
            <button className="asb-btn" type="button" disabled={loading} onClick={() => void load(items[items.length - 1])}>
              {loading ? "Loading…" : "Show older"}
            </button>
          </div>
        )}
        <p style={{ marginTop: 14, fontSize: 11, color: "var(--asb-gray-500)" }}>
          Standing match-alert triggers are not available yet.
        </p>
      </div>
    </div>
  );
}
