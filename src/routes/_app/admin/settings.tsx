import { createFileRoute } from "@tanstack/react-router";
import type React from "react";
import { useEffect, useMemo, useState } from "react";
import { supabase } from "@/integrations/supabase/client";
import { useAuth } from "@/lib/auth-context";
import { PageHeader } from "@/components/PageHeader";
import { GlassCard } from "@/components/GlassCard";
import { Input } from "@/components/ui/input";
import { GlassTimeInput } from "@/components/BSDateInput";
import { Label } from "@/components/ui/label";
import { Button } from "@/components/ui/button";
import {
  Building2,
  CalendarDays,
  Clock3,
  KeyRound,
  Loader2,
  MapPin,
  Navigation,
  Radar,
  RotateCcw,
  Save,
  ShieldCheck,
  TimerReset,
} from "lucide-react";
import { toast } from "sonner";
import { AdminPasswordManagement } from "@/components/AdminPasswordManagement";
import { cn } from "@/lib/utils";
import {
  ALL_DAYS_OF_WEEK,
  DEFAULT_WEEKLY_OFF_DAYS,
  getWeeklyOffDays,
  setWeeklyOffDays,
  getWeeklyOffSummary,
} from "@/lib/weekly-off";

export const Route = createFileRoute("/_app/admin/settings")({ component: SettingsPage });

function SettingsPage() {
  const { isAdmin } = useAuth();
  const [s, setS] = useState<any>(null);
  const [initial, setInitial] = useState<any>(null);
  const [saving, setSaving] = useState(false);
  const [supportsAutoCheckout, setSupportsAutoCheckout] = useState(true);

  const [activeTab, setActiveTab] = useState<"general" | "security">(() => {
    if (typeof window !== "undefined") {
      const params = new URLSearchParams(window.location.search);
      const tabParam = params.get("tab");
      if (tabParam === "security" || tabParam === "passwords" || tabParam === "password") {
        return "security";
      }
    }
    return "general";
  });

  const initialEmpId = typeof window !== "undefined"
    ? new URLSearchParams(window.location.search).get("employeeId") || undefined
    : undefined;

  useEffect(() => {
    supabase
      .from("settings")
      .select("*")
      .limit(1)
      .maybeSingle()
      .then(({ data }) => {
        const storedWeeklyOff = getWeeklyOffDays();
        const dbWeeklyOff =
          data && Array.isArray((data as any).weekly_off_days)
            ? (data as any).weekly_off_days
            : storedWeeklyOff;
        const next = {
          auto_checkout_time: "19:00",
          attendance_radius_meters: 20,
          weekly_off_days: dbWeeklyOff || DEFAULT_WEEKLY_OFF_DAYS,
          ...data,
        };
        setSupportsAutoCheckout(Boolean(data && "auto_checkout_time" in data));
        setS(next);
        setInitial(next);
        if (dbWeeklyOff) {
          setWeeklyOffDays(dbWeeklyOff);
        }
      });
  }, []);

  const save = async () => {
    if (!s) return;
    setSaving(true);
    const updates: Record<string, unknown> = {
      company_name: s.company_name,
      office_start_time: s.office_start_time,
      office_end_time: s.office_end_time,
      late_after_time: s.late_after_time,
      office_latitude: parseOptionalNumber(s.office_latitude),
      office_longitude: parseOptionalNumber(s.office_longitude),
      attendance_radius_meters: Number(s.attendance_radius_meters) || 20,
    };

    if (supportsAutoCheckout) {
      updates.auto_checkout_time = s.auto_checkout_time;
    }

    if (s.weekly_off_days) {
      updates.weekly_off_days = s.weekly_off_days;
      setWeeklyOffDays(s.weekly_off_days);
    }

    let { error } = await supabase.from("settings").update(updates as any).eq("id", s.id);

    // If weekly_off_days column is not yet migrated on remote database, save locally and update remaining fields
    if (error && error.message?.includes("weekly_off_days")) {
      delete updates.weekly_off_days;
      const retry = await supabase.from("settings").update(updates as any).eq("id", s.id);
      error = retry.error;
    }

    setSaving(false);
    if (error) return toast.error(error.message);
    setInitial(s);
    toast.success("Settings saved");
  };

  const isDirty = useMemo(() => JSON.stringify(s) !== JSON.stringify(initial), [s, initial]);

  if (!s) {
    return (
      <div className="flex justify-center py-20">
        <Loader2 className="animate-spin text-primary" />
      </div>
    );
  }

  const officeStart = s.office_start_time?.slice(0, 5) || "";
  const officeEnd = s.office_end_time?.slice(0, 5) || "";
  const lateAfter = s.late_after_time?.slice(0, 5) || "";
  const autoCheckout = s.auto_checkout_time?.slice(0, 5) || "";
  const hasLocation =
    s.office_latitude !== "" &&
    s.office_latitude != null &&
    s.office_longitude !== "" &&
    s.office_longitude != null;

  return (
    <>
      <PageHeader
        title="Settings"
        subtitle={
          activeTab === "general"
            ? "Company configuration, attendance windows, and office check-in rules"
            : "Reset employee passwords, update administrator credentials, and access logs"
        }
        actions={
          activeTab === "general" ? (
            <div className="flex flex-wrap gap-2">
              <Button
                variant="outline"
                className="h-11 rounded-xl"
                disabled={!isDirty || saving}
                onClick={() => setS(initial)}
              >
                <RotateCcw size={14} className="mr-1.5" />
                Reset
              </Button>
              <Button
                onClick={save}
                disabled={saving || !isDirty}
                className="h-11 rounded-xl neon-button"
              >
                {saving ? (
                  <Loader2 size={14} className="mr-2 animate-spin" />
                ) : (
                  <Save size={14} className="mr-2" />
                )}
                {saving ? "Saving..." : "Save changes"}
              </Button>
            </div>
          ) : null
        }
      />

      {/* Tabs Switcher */}
      <div className="mb-6 flex border-b border-border/80 pb-3 gap-2">
        <button
          type="button"
          onClick={() => {
            setActiveTab("general");
            const url = new URL(window.location.href);
            url.searchParams.set("tab", "general");
            window.history.replaceState({}, "", url.toString());
          }}
          className={`flex items-center gap-2 px-4 py-2.5 text-xs font-semibold rounded-xl transition ${
            activeTab === "general"
              ? "bg-gradient-to-r from-[#c4daff] via-[#d5d3ff] to-[#e5ccff] text-[#0f172a] font-bold shadow-sm"
              : "text-muted-foreground hover:text-foreground hover:bg-muted/50"
          }`}
        >
          <Building2 size={15} />
          Company & Attendance
        </button>
        {isAdmin && (
          <button
            type="button"
            onClick={() => {
              setActiveTab("security");
              const url = new URL(window.location.href);
              url.searchParams.set("tab", "security");
              window.history.replaceState({}, "", url.toString());
            }}
            className={`flex items-center gap-2 px-4 py-2.5 text-xs font-semibold rounded-xl transition ${
              activeTab === "security"
                ? "bg-gradient-to-r from-[#c4daff] via-[#d5d3ff] to-[#e5ccff] text-[#0f172a] font-bold shadow-sm"
                : "text-muted-foreground hover:text-foreground hover:bg-muted/50"
            }`}
          >
            <KeyRound size={15} />
            Passwords & Access Management
          </button>
        )}
      </div>

      {isAdmin && activeTab === "security" ? (
        <AdminPasswordManagement initialEmployeeId={initialEmpId} />
      ) : (
        <>
          <section className="mb-6 grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-5">
            <SettingMetric
              icon={Building2}
              label="Company"
              value={s.company_name || "Not set"}
              tone="red"
            />
            <SettingMetric
              icon={Clock3}
              label="Office hours"
              value={`${officeStart || "--:--"} - ${officeEnd || "--:--"}`}
              tone="blue"
            />
            <SettingMetric
              icon={TimerReset}
              label="Late after"
              value={lateAfter || "--:--"}
              tone="amber"
            />
            <SettingMetric
              icon={CalendarDays}
              label="Weekly off"
              value={getWeeklyOffSummary(s.weekly_off_days).summary}
              tone="blue"
            />
            <SettingMetric
              icon={Radar}
              label="Radius"
              value={`${s.attendance_radius_meters ?? 20}m`}
              tone="green"
            />
          </section>

      <div className="grid grid-cols-1 gap-5 xl:grid-cols-[minmax(0,1fr)_380px]">
        <div className="grid gap-5">
          <SettingsSection
            icon={Building2}
            title="Company Profile"
            subtitle="This name appears across the HRMS and employee-facing screens."
          >
            <Field label="Company name">
              <Input
                value={s.company_name || ""}
                onChange={(e) => setS({ ...s, company_name: e.target.value })}
                placeholder="ASLENIX"
                className="h-11"
              />
            </Field>
          </SettingsSection>

          <SettingsSection
            icon={Clock3}
            title="Working Hours"
            subtitle="Define the official attendance window and late threshold."
          >
            <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
              <Field label="Office start">
                <GlassTimeInput
                  value={officeStart}
                  onChange={(value) => setS({ ...s, office_start_time: value })}
                />
              </Field>
              <Field label="Office end">
                <GlassTimeInput
                  value={officeEnd}
                  onChange={(value) => setS({ ...s, office_end_time: value })}
                />
              </Field>
              <Field label="Late after">
                <GlassTimeInput
                  value={lateAfter}
                  onChange={(value) => setS({ ...s, late_after_time: value })}
                />
              </Field>
              <Field label="Auto checkout">
                <GlassTimeInput
                  value={autoCheckout}
                  onChange={(value) => setS({ ...s, auto_checkout_time: value })}
                  className={!supportsAutoCheckout ? "pointer-events-none opacity-60" : undefined}
                />
              </Field>
            </div>
            <div className="mt-4 rounded-xl border border-border bg-card p-3 text-xs leading-5 text-muted-foreground">
              {supportsAutoCheckout
                ? "Employees who forget to check out can be automatically checked out at the configured time."
                : "Auto checkout needs the pending database migration before it can be saved."}
            </div>
            <div className="mt-4 rounded-xl border border-amber-300/15 bg-amber-300/10 p-3 text-xs leading-5 text-foreground">
              Keep the radius tight, usually 20-50 meters. Employees outside this fence, or with
              weak GPS accuracy, will be blocked from checking in or checking out.
            </div>
          </SettingsSection>

          <SettingsSection
            icon={CalendarDays}
            title="Weekly Off Days"
            subtitle="Configure which days of the week are company weekly off days (e.g., Sunday and Saturday)."
          >
            <div className="space-y-4">
              <div className="flex items-center justify-between">
                <div>
                  <div className="text-xs font-bold text-foreground">
                    Select Weekly Off Days
                  </div>
                  <div className="text-[11px] text-muted-foreground mt-0.5">
                    Click any day to toggle between Weekly Off and Working Day
                  </div>
                </div>
                <div className="flex items-center gap-2">
                  <span className="rounded-md bg-primary/10 border border-primary/20 px-2 py-0.5 text-xs font-extrabold text-primary">
                    {s.weekly_off_days?.length || 0} Days Off
                  </span>
                  <span className="rounded-md bg-muted px-2 py-0.5 text-xs font-bold text-muted-foreground">
                    {7 - (s.weekly_off_days?.length || 0)} Working Days
                  </span>
                </div>
              </div>

              {/* Day selection grid */}
              <div className="grid grid-cols-2 sm:grid-cols-4 md:grid-cols-7 gap-2 pt-1">
                {ALL_DAYS_OF_WEEK.map((d) => {
                  const isOff = s.weekly_off_days?.includes(d.index);
                  return (
                    <button
                      type="button"
                      key={d.index}
                      onClick={() => {
                        const current: number[] = s.weekly_off_days || [];
                        const next = isOff
                          ? current.filter((x) => x !== d.index)
                          : [...current, d.index].sort((a, b) => a - b);
                        setS({ ...s, weekly_off_days: next });
                      }}
                      className={cn(
                        "flex flex-col items-center justify-center p-3 rounded-xl border text-xs font-bold transition-all duration-200 group cursor-pointer",
                        isOff
                          ? "border-transparent bg-gradient-to-r from-[#c4daff] via-[#d5d3ff] to-[#e5ccff] text-[#0f172a] font-black shadow-xs ring-1 ring-primary/30"
                          : "border-border/70 bg-white/70 dark:bg-card/70 text-muted-foreground hover:bg-white dark:hover:bg-card hover:border-border",
                      )}
                    >
                      <span className="text-sm font-extrabold">{d.shortName}</span>
                      <span className="text-[10px] font-medium opacity-80">{d.name}</span>
                      <span
                        className={cn(
                          "mt-1.5 rounded-full px-2 py-0.2 text-[9px] font-extrabold uppercase tracking-wider",
                          isOff
                            ? "bg-primary/20 text-[#0f172a]"
                            : "bg-muted text-muted-foreground",
                        )}
                      >
                        {isOff ? "Off Day" : "Working"}
                      </span>
                    </button>
                  );
                })}
              </div>

              {/* Status Banner & Presets */}
              <div className="rounded-xl border border-primary/25 bg-gradient-to-r from-primary/10 via-primary/5 to-transparent p-3.5 flex flex-col sm:flex-row sm:items-center justify-between gap-2.5">
                <div>
                  <div className="text-xs font-extrabold text-foreground flex items-center gap-1.5">
                    <CalendarDays size={14} className="text-primary" />
                    <span>Active Company Policy: {getWeeklyOffSummary(s.weekly_off_days).summary}</span>
                  </div>
                  <p className="text-[11px] text-muted-foreground mt-0.5">
                    This automatically adjusts attendance calculations, reports, dashboard calendar, and employee check-in rules.
                  </p>
                </div>
                <div className="flex items-center gap-2 shrink-0">
                  <button
                    type="button"
                    onClick={() => setS({ ...s, weekly_off_days: [0, 6] })}
                    className="rounded-lg border border-primary/30 bg-white/80 dark:bg-card/80 px-2.5 py-1 text-[11px] font-bold text-primary hover:bg-primary/10 transition-colors"
                  >
                    Set Sunday & Saturday (2 Days)
                  </button>
                  <button
                    type="button"
                    onClick={() => setS({ ...s, weekly_off_days: [6] })}
                    className="rounded-lg border border-border bg-white/80 dark:bg-card/80 px-2.5 py-1 text-[11px] font-semibold text-muted-foreground hover:bg-muted transition-colors"
                  >
                    Saturday Only
                  </button>
                </div>
              </div>
            </div>
          </SettingsSection>

          <SettingsSection
            icon={MapPin}
            title="Office Location"
            subtitle="Control the location fence used for check-in and check-out."
          >
            <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
              <Field label="Latitude">
                <Input
                  type="number"
                  step="any"
                  value={s.office_latitude ?? ""}
                  onChange={(e) => setS({ ...s, office_latitude: e.target.value })}
                  placeholder="27.7172"
                  className="h-11"
                />
              </Field>
              <Field label="Longitude">
                <Input
                  type="number"
                  step="any"
                  value={s.office_longitude ?? ""}
                  onChange={(e) => setS({ ...s, office_longitude: e.target.value })}
                  placeholder="85.3240"
                  className="h-11"
                />
              </Field>
              <div className="md:col-span-2">
                <Field label="Allowed radius (meters)">
                  <Input
                    type="number"
                    min={1}
                    value={s.attendance_radius_meters ?? 20}
                    onChange={(e) => setS({ ...s, attendance_radius_meters: e.target.value })}
                    className="h-11"
                  />
                </Field>
              </div>
            </div>
          </SettingsSection>
        </div>

        <div className="grid content-start gap-5">
          <GlassCard className="overflow-hidden border-border bg-card">
            <div className="mb-4 flex items-center gap-3">
              <div className="flex h-11 w-11 items-center justify-center rounded-xl border border-cyan-300/20 bg-cyan-300/10 text-foreground">
                <ShieldCheck size={18} />
              </div>
              <div>
                <h3 className="font-semibold text-foreground">Rule Summary</h3>
                <p className="text-xs text-muted-foreground">Current attendance enforcement</p>
              </div>
            </div>
            <div className="space-y-3">
              <SummaryRow
                label="Working window"
                value={`${officeStart || "--:--"} to ${officeEnd || "--:--"}`}
              />
              <SummaryRow label="Late threshold" value={lateAfter || "Not set"} />
              <SummaryRow
                label="Auto checkout"
                value={supportsAutoCheckout ? autoCheckout || "Not set" : "Unavailable"}
              />
              <SummaryRow
                label="Location fence"
                value={
                  hasLocation ? `${s.attendance_radius_meters ?? 20} meters` : "Not configured"
                }
              />
            </div>
          </GlassCard>

          <GlassCard className="overflow-hidden border-border bg-card">
            <div className="mb-4 flex items-center gap-3">
              <div className="flex h-11 w-11 items-center justify-center rounded-xl border border-blue-400/20 bg-blue-500/10 text-blue-600 ">
                <Navigation size={18} />
              </div>
              <div>
                <h3 className="font-semibold text-foreground">Location Preview</h3>
                <p className="text-xs text-muted-foreground">
                  Coordinates used by attendance checks
                </p>
              </div>
            </div>
            {hasLocation ? (
              <div className="rounded-xl border border-border bg-card p-4">
                <div className="text-xs font-semibold uppercase tracking-wider text-muted-foreground">
                  Pinned office
                </div>
                <div className="mt-2 break-all text-sm font-semibold text-foreground">
                  {s.office_latitude}, {s.office_longitude}
                </div>
                <a
                  href={`https://www.google.com/maps/search/?api=1&query=${s.office_latitude},${s.office_longitude}`}
                  target="_blank"
                  rel="noreferrer"
                  className="mt-4 inline-flex rounded-full border border-border bg-card px-3 py-1.5 text-xs font-semibold text-muted-foreground transition hover:border-border hover:bg-card hover:text-foreground"
                >
                  Open in Maps
                </a>
              </div>
            ) : (
              <div className="rounded-xl border border-dashed border-border bg-card p-4 text-sm text-muted-foreground">
                Add office latitude and longitude to enable location-aware attendance.
              </div>
            )}
          </GlassCard>
        </div>
      </div>
    </>
  )}
</>
);
}

function SettingsSection({
  icon: Icon,
  title,
  subtitle,
  children,
}: {
  icon: typeof Building2;
  title: string;
  subtitle: string;
  children: React.ReactNode;
}) {
  return (
    <GlassCard className="border-border bg-card">
      <div className="mb-5 flex items-start gap-3">
        <div className="flex h-11 w-11 shrink-0 items-center justify-center rounded-xl border border-primary/20 bg-primary/10 text-primary">
          <Icon size={18} />
        </div>
        <div>
          <h3 className="font-semibold text-foreground">{title}</h3>
          <p className="mt-1 text-xs leading-5 text-muted-foreground">{subtitle}</p>
        </div>
      </div>
      {children}
    </GlassCard>
  );
}

function Field({ label, children }: { label: string; children: React.ReactNode }) {
  return (
    <div>
      <Label className="mb-2 block text-xs font-semibold uppercase tracking-wider text-muted-foreground">
        {label}
      </Label>
      {children}
    </div>
  );
}

function SettingMetric({
  icon: Icon,
  label,
  value,
  tone,
}: {
  icon: typeof Building2;
  label: string;
  value: string;
  tone: "red" | "blue" | "amber" | "green";
}) {
  const colors = {
    red: "border-primary/20 bg-primary/10 text-primary",
    blue: "border-blue-400/20 bg-blue-500/10 text-blue-600 ",
    amber: "border-amber-300/20 bg-amber-300/10 text-amber-600 ",
    green: "border-success/20 bg-success/10 text-success",
  };

  return (
    <GlassCard className="border-border bg-card">
      <div className="flex items-start justify-between gap-3">
        <div className="min-w-0">
          <div className="text-xs font-semibold uppercase tracking-wider text-muted-foreground">
            {label}
          </div>
          <div className="mt-2 truncate text-lg font-bold text-foreground">{value}</div>
        </div>
        <div
          className={`flex h-10 w-10 shrink-0 items-center justify-center rounded-xl border ${colors[tone]}`}
        >
          <Icon size={17} />
        </div>
      </div>
    </GlassCard>
  );
}

function SummaryRow({ label, value }: { label: string; value: string }) {
  return (
    <div className="flex items-center justify-between gap-4 rounded-xl border border-border bg-card px-3 py-2">
      <span className="text-xs font-semibold text-muted-foreground">{label}</span>
      <span className="text-right text-sm font-semibold text-muted-foreground">{value}</span>
    </div>
  );
}

function parseOptionalNumber(value: unknown) {
  if (value === "" || value == null) return null;
  const parsed = Number(value);
  return Number.isFinite(parsed) ? parsed : null;
}
