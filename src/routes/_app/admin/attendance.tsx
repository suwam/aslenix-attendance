import { createFileRoute } from "@tanstack/react-router";
import { useEffect, useMemo, useState } from "react";
import { supabase } from "@/integrations/supabase/client";
import { useAuth } from "@/lib/auth-context";
import { PageHeader } from "@/components/PageHeader";
import { GlassCard } from "@/components/GlassCard";
import { AttendanceLocationLinks } from "@/components/AttendanceLocationLinks";
import { BSDateInput, BSDateTimeInput } from "@/components/BSDateInput";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Textarea } from "@/components/ui/textarea";
import { formatWorkHours } from "@/lib/work-hours";
import { bsInputToAdDateString, formatBsInput, formatNepaliDate } from "@/lib/nepali-calendar";
import {
  CalendarClock,
  Clock3,
  FileText,
  History,
  Loader2,
  MapPin,
  Search,
  Edit3,
  ShieldCheck,
  UserRound,
  Timer,
  Users,
  Briefcase,
  AlertCircle,
  ArrowLeftRight,
} from "lucide-react";
import { format } from "date-fns";
import { isWeeklyOffDate } from "@/lib/weekly-off";
import { toast } from "sonner";
import { useAppResume } from "@/lib/use-app-resume";
import {
  Shift,
  fetchAllShifts,
  fetchAllEmployeeShiftMap,
  formatTime12Hour,
  getShiftExpectedHours,
  parseTimeString,
} from "@/lib/attendance-engine";

export const Route = createFileRoute("/_app/admin/attendance")({ component: AttendancePage });

const ATTENDANCE_STATUSES = ["present", "late", "absent", "leave", "half_day", "wfh"] as const;

type AttendanceRecord = {
  id: string;
  user_id: string;
  date: string;
  check_in_time: string | null;
  check_out_time: string | null;
  status: (typeof ATTENDANCE_STATUSES)[number];
  work_hours: number | null;
  work_location?: string | null;
  is_late: boolean;
  is_early_checkout: boolean;
  is_edited?: boolean;
  editor_role?: "hr" | "admin" | string;
  shift_id?: string | null;
  shift_name_snapshot?: string | null;
  scheduled_check_in?: string | null;
  scheduled_check_out?: string | null;
  late_minutes?: number | null;
  early_checkout_minutes?: number | null;
  total_working_minutes?: number | null;
  overtime_minutes?: number | null;
  check_in_latitude?: number | null;
  check_in_longitude?: number | null;
  check_in_accuracy_meters?: number | null;
  check_out_latitude?: number | null;
  check_out_longitude?: number | null;
  check_out_accuracy_meters?: number | null;
};

type EmployeeRow = {
  id: string;
  user_id: string;
  full_name: string;
  email: string;
  department: string | null;
  designation?: string | null;
  employee_id?: string | null;
  avatar_url: string | null;
  approval_status?: string | null;
  is_suspended?: boolean | null;
  attendance?: AttendanceRecord;
  assigned_shift?: Shift;
};

type AuditLog = {
  id: string;
  attendance_id: string;
  employee_name: string;
  original_value: Record<string, unknown>;
  updated_value: Record<string, unknown>;
  edited_by_name: string;
  reason: string;
  source: string;
  created_at: string;
};

type CorrectionRequest = {
  id: string;
  attendance_id: string;
  employee_name: string;
  requested_check_in_time: string | null;
  requested_check_out_time: string | null;
  requested_status: (typeof ATTENDANCE_STATUSES)[number] | null;
  requested_work_location: string | null;
  reason: string;
  status: string;
  created_at: string;
  attendance_date: string | null;
};

type EditForm = {
  checkIn: string;
  checkOut: string;
  status: (typeof ATTENDANCE_STATUSES)[number];
  workLocation: string;
  reason: string;
};

function AttendancePage() {
  const { user, isAdmin, isHR, hasPermission } = useAuth();
  const canEditAttendance = isAdmin || isHR || hasPermission("attendance.edit");
  const [bsDate, setBsDate] = useState(formatBsInput());
  const date = bsInputToAdDateString(bsDate) ?? format(new Date(), "yyyy-MM-dd");
  const [rows, setRows] = useState<EmployeeRow[]>([]);
  const [shifts, setShifts] = useState<Shift[]>([]);
  const [shiftFilter, setShiftFilter] = useState("all");
  const [departmentFilter, setDepartmentFilter] = useState("all");
  const [statusFilter, setStatusFilter] = useState("all");
  const [loading, setLoading] = useState(true);
  const [search, setSearch] = useState("");
  const [editing, setEditing] = useState<EmployeeRow | null>(null);
  const [confirming, setConfirming] = useState(false);
  const [saving, setSaving] = useState(false);
  const [historyRow, setHistoryRow] = useState<EmployeeRow | null>(null);
  const [history, setHistory] = useState<AuditLog[]>([]);
  const [historyLoading, setHistoryLoading] = useState(false);
  const [correctionRequests, setCorrectionRequests] = useState<CorrectionRequest[]>([]);
  const [form, setForm] = useState<EditForm>({
    checkIn: "",
    checkOut: "",
    status: "present",
    workLocation: "Office",
    reason: "",
  });
  const isWeeklyOff = isWeeklyOffDate(date);
  const correctedTiming = useMemo(
    () => getCorrectedTiming(form, editing?.assigned_shift),
    [form, editing?.assigned_shift],
  );

  const load = async () => {
    setLoading(true);
    try {
      const [
        { data: att },
        { data: profs },
        { data: roleRows },
        correctionsResult,
        shiftsList,
        shiftMap,
      ] = await Promise.all([
        supabase.from("attendance").select("*").eq("date", date),
        supabase.from("profiles").select("*"),
        supabase
          .from("user_roles")
          .select("user_id, role")
          .in("role", ["admin", "super_admin", "hr_manager"]),
        supabase.rpc("get_admin_attendance_correction_requests"),
        fetchAllShifts(),
        fetchAllEmployeeShiftMap(date),
      ]);
      if (correctionsResult.error)
        toast.error(`Unable to load correction requests: ${correctionsResult.error.message}`);
      setShifts(shiftsList);
      const attendanceRecords = (att ?? []) as AttendanceRecord[];
      const adminUserIds = new Set((roleRows ?? []).map((row) => row.user_id));
      const hrUserIds = new Set((roleRows ?? []).filter((r: any) => r.role === "hr_manager").map((r: any) => r.user_id));
      const adminOnlyUserIds = new Set((roleRows ?? []).filter((r: any) => r.role === "admin" || r.role === "super_admin").map((r: any) => r.user_id));

      // Fetch latest audit logs for edited records to detect if edited by HR or Admin
      const editedAttIds = attendanceRecords.filter((a) => a.is_edited).map((a) => a.id);
      let editorRoleMap = new Map<string, "hr" | "admin">();
      if (editedAttIds.length > 0) {
        const { data: auditLogs } = await supabase
          .from("attendance_audit_logs")
          .select("attendance_id, edited_by, edited_by_name, created_at")
          .in("attendance_id", editedAttIds)
          .order("created_at", { ascending: false });

        (auditLogs ?? []).forEach((log: any) => {
          if (!editorRoleMap.has(log.attendance_id)) {
            if (hrUserIds.has(log.edited_by)) {
              editorRoleMap.set(log.attendance_id, "hr");
            } else if (adminOnlyUserIds.has(log.edited_by)) {
              editorRoleMap.set(log.attendance_id, "admin");
            } else {
              editorRoleMap.set(log.attendance_id, "admin");
            }
          }
        });
      }

      const employeeProfiles = buildHistoricalEmployeeRows(
        (profs ?? []) as EmployeeRow[],
        attendanceRecords,
        adminUserIds,
      );
      const map = new Map(attendanceRecords.map((a) => [a.user_id, a]));
      const merged = employeeProfiles.map((p) => {
        const attRec = map.get(p.user_id);
        if (attRec && attRec.is_edited) {
          attRec.editor_role = editorRoleMap.get(attRec.id) || "admin";
        }
        return {
          ...p,
          attendance: attRec,
          assigned_shift: shiftMap.get(p.user_id),
        };
      });
      setRows(merged);
      setCorrectionRequests(
        ((correctionsResult.data ?? []) as CorrectionRequest[]).filter(
          (request) => request.status === "pending" && request.attendance_date === date,
        ),
      );
    } catch (error) {
      console.error("Failed to load attendance data:", error);
      toast.error(error instanceof Error ? error.message : "Failed to load attendance data");
      setRows([]);
    } finally {
      setLoading(false);
    }
  };

  useEffect(() => {
    load();
  }, [date]);

  // Auto-reload on resume when opening device
  useAppResume(load, { pollIntervalMs: 25000 });

  const departments = useMemo(() => {
    const set = new Set<string>();
    rows.forEach((r) => {
      if (r.department) set.add(r.department);
    });
    return Array.from(set).sort();
  }, [rows]);

  const stats = useMemo(() => {
    const total = rows.length;
    const present = rows.filter(
      (r) => r.attendance && ["present", "wfh", "late"].includes(r.attendance.status),
    ).length;
    const late = rows.filter((r) => r.attendance?.is_late).length;
    const absent = rows.filter((r) => !r.attendance || r.attendance.status === "absent").length;
    const onLeave = rows.filter((r) => r.attendance?.status === "leave").length;
    const early = rows.filter((r) => r.attendance?.is_early_checkout).length;
    const workingNow = rows.filter(
      (r) => r.attendance?.check_in_time && !r.attendance?.check_out_time,
    ).length;
    return { total, present, late, absent, onLeave, early, workingNow };
  }, [rows]);

  const filtered = rows.filter((r) => {
    if (search) {
      const q = search.toLowerCase();
      const match =
        r.full_name?.toLowerCase().includes(q) ||
        r.email?.toLowerCase().includes(q) ||
        r.department?.toLowerCase().includes(q) ||
        (r.employee_id && r.employee_id.toLowerCase().includes(q));
      if (!match) return false;
    }
    if (shiftFilter !== "all" && r.assigned_shift?.id !== shiftFilter) {
      return false;
    }
    if (departmentFilter !== "all" && r.department !== departmentFilter) {
      return false;
    }
    if (statusFilter !== "all") {
      if (statusFilter === "present") {
        if (!r.attendance || r.attendance.status !== "present") return false;
      } else if (statusFilter === "late") {
        if (!r.attendance?.is_late) return false;
      } else if (statusFilter === "absent") {
        if (r.attendance && r.attendance.status !== "absent") return false;
      } else if (statusFilter === "early") {
        if (!r.attendance?.is_early_checkout) return false;
      } else if (statusFilter === "working") {
        if (!r.attendance?.check_in_time || r.attendance?.check_out_time) return false;
      } else if (statusFilter === "leave") {
        if (r.attendance?.status !== "leave") return false;
      }
    }
    return true;
  });

  const startEdit = (row: EmployeeRow, request?: CorrectionRequest) => {
    if (!row.attendance) return toast.error("No attendance record exists for this date");
    setEditing(row);
    setForm({
      checkIn: toDateTimeInput(request?.requested_check_in_time ?? row.attendance.check_in_time),
      checkOut: toDateTimeInput(request?.requested_check_out_time ?? row.attendance.check_out_time),
      status: request?.requested_status || row.attendance.status || "present",
      workLocation: request?.requested_work_location || row.attendance.work_location || "Office",
      reason: request ? `Employee correction request: ${request.reason}` : "",
    });
  };

  const startEditFromRequest = (request: CorrectionRequest) => {
    const row = rows.find((item) => item.attendance?.id === request.attendance_id);
    if (!row)
      return toast.error("Attendance record for this request is not visible on the selected date");
    startEdit(row, request);
  };

  const loadHistory = async (row: EmployeeRow) => {
    if (!row.attendance) return toast.info("No edit history for absent records");
    setHistoryRow(row);
    setHistoryLoading(true);
    const { data, error } = await supabase
      .from("attendance_audit_logs")
      .select("*")
      .eq("attendance_id", row.attendance.id)
      .order("created_at", { ascending: false });
    if (error) toast.error(error.message);
    setHistory(((data ?? []) as unknown as AuditLog[]).map(normalizeAuditLog));
    setHistoryLoading(false);
  };

  const requestSave = () => {
    if (!form.reason.trim()) return toast.error("Reason for change is required");
    if (!editing?.attendance) return toast.error("Select an attendance record first");
    setConfirming(true);
  };

  const saveEdit = async () => {
    if (!editing?.attendance || !user) return;
    setSaving(true);
    const isAbsentOrLeave = form.status === "absent" || form.status === "leave";
    const { error } = await supabase.rpc("apply_admin_attendance_edit", {
      _attendance_id: editing.attendance.id,
      _check_in_time: isAbsentOrLeave ? null : (fromDateTimeInput(form.checkIn) as any),
      _check_out_time: isAbsentOrLeave ? null : (fromDateTimeInput(form.checkOut) as any),
      _status: form.status,
      _work_location: form.workLocation,
      _reason: form.reason,
    });
    setSaving(false);
    setConfirming(false);
    if (error) return toast.error(error.message);
    toast.success(`Attendance updated for ${editing.full_name}`);
    setEditing(null);
    await load();
  };

  return (
    <>
      <PageHeader title="Attendance" subtitle="Daily attendance overview and correction history" />

      {/* 7 Summary Cards */}
      <div className="mb-6 grid grid-cols-2 gap-3 sm:grid-cols-4 lg:grid-cols-7">
        <StatCard label="Total Staff" value={stats.total} />
        <StatCard label="Present" value={stats.present} tone="text-success" />
        <StatCard label="Late" value={stats.late} tone="text-warning" />
        <StatCard label="Absent" value={stats.absent} tone="text-destructive" />
        <StatCard label="On Leave" value={stats.onLeave} tone="text-primary" />
        <StatCard label="Early Left" value={stats.early} tone="text-warning" />
        <StatCard label="Working Now" value={stats.workingNow} tone="text-cyan-400" />
      </div>

      {/* Filter and Search Controls */}
      <GlassCard className="mb-5 p-4">
        <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-5">
          <div>
            <BSDateInput value={bsDate} onChange={setBsDate} />
            <div className="mt-1 text-[10px] font-semibold uppercase tracking-wider text-muted-foreground">
              BS Date
            </div>
          </div>

          <div>
            <Select value={shiftFilter} onValueChange={setShiftFilter}>
              <SelectTrigger className="h-10">
                <SelectValue placeholder="All Shifts" />
              </SelectTrigger>
              <SelectContent>
                <SelectItem value="all">All Shifts</SelectItem>
                {shifts.map((s) => (
                  <SelectItem key={s.id} value={s.id}>
                    {s.name} ({formatTime12Hour(s.start_time)} – {formatTime12Hour(s.end_time)})
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
            <div className="mt-1 text-[10px] font-semibold uppercase tracking-wider text-muted-foreground">
              Filter by Shift
            </div>
          </div>

          <div>
            <Select value={departmentFilter} onValueChange={setDepartmentFilter}>
              <SelectTrigger className="h-10">
                <SelectValue placeholder="All Departments" />
              </SelectTrigger>
              <SelectContent>
                <SelectItem value="all">All Departments</SelectItem>
                {departments.map((d) => (
                  <SelectItem key={d} value={d}>
                    {d}
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
            <div className="mt-1 text-[10px] font-semibold uppercase tracking-wider text-muted-foreground">
              Department
            </div>
          </div>

          <div>
            <Select value={statusFilter} onValueChange={setStatusFilter}>
              <SelectTrigger className="h-10">
                <SelectValue placeholder="All Statuses" />
              </SelectTrigger>
              <SelectContent>
                <SelectItem value="all">All Statuses</SelectItem>
                <SelectItem value="present">Present (On-time)</SelectItem>
                <SelectItem value="late">Late Arrival</SelectItem>
                <SelectItem value="working">Currently Working</SelectItem>
                <SelectItem value="early">Early Checkout</SelectItem>
                <SelectItem value="leave">On Leave</SelectItem>
                <SelectItem value="absent">Absent</SelectItem>
              </SelectContent>
            </Select>
            <div className="mt-1 text-[10px] font-semibold uppercase tracking-wider text-muted-foreground">
              Status
            </div>
          </div>

          <div className="relative">
            <Search size={15} className="absolute left-3 top-3 text-muted-foreground" />
            <Input
              value={search}
              onChange={(e) => setSearch(e.target.value)}
              placeholder="Search employee..."
              className="h-10 pl-9"
            />
            <div className="mt-1 text-[10px] font-semibold uppercase tracking-wider text-muted-foreground">
              Search Staff ({filtered.length} matched)
            </div>
          </div>
        </div>
      </GlassCard>

      {correctionRequests.length > 0 && (
        <GlassCard className="mb-5">
          <div className="mb-4 flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
            <div>
              <div className="flex items-center gap-2 text-lg font-semibold text-foreground">
                <CalendarClock size={19} className="text-primary" />
                Pending correction requests
              </div>
              <div className="text-sm text-muted-foreground">
                Open a request to edit attendance with the employee reason already attached to the
                audit log.
              </div>
            </div>
            <Pill
              className="bg-warning/15 text-warning"
              label={`${correctionRequests.length} pending`}
            />
          </div>
          <div className="grid gap-3 lg:grid-cols-2">
            {correctionRequests.map((request) => (
              <div key={request.id} className="rounded-xl border border-border bg-card p-4">
                <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
                  <div>
                    <div className="font-semibold text-foreground">{request.employee_name}</div>
                    <div className="mt-1 text-xs text-muted-foreground">
                      Requested {format(new Date(request.created_at), "HH:mm")} · {request.reason}
                    </div>
                  </div>
                  <Button
                    size="sm"
                    onClick={() => startEditFromRequest(request)}
                    className="neon-button rounded-lg"
                  >
                    <Edit3 size={14} className="mr-1" />
                    Review edit
                  </Button>
                </div>
                <div className="mt-3 grid gap-2 text-xs sm:grid-cols-2">
                  <DiffRow
                    label="Requested check-in"
                    value={formatTime(request.requested_check_in_time)}
                  />
                  <DiffRow
                    label="Requested check-out"
                    value={formatTime(request.requested_check_out_time)}
                  />
                  <DiffRow
                    label="Requested status"
                    value={request.requested_status?.replace("_", " ") || "No change"}
                  />
                  <DiffRow
                    label="Requested location"
                    value={request.requested_work_location || "No change"}
                  />
                </div>
              </div>
            ))}
          </div>
        </GlassCard>
      )}

      <GlassCard className="overflow-hidden p-0">
        {loading ? (
          <div className="flex justify-center py-16">
            <Loader2 className="animate-spin text-primary" />
          </div>
        ) : (
          <>
            <div className="flex flex-col gap-3 border-b border-border/60 bg-gradient-to-r from-primary/[0.07] via-transparent to-accent/[0.06] px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
              <div className="flex min-w-0 items-center gap-3">
                <span className="flex size-9 shrink-0 items-center justify-center rounded-xl border border-primary/15 bg-primary/10 text-primary">
                  <Clock3 size={17} />
                </span>
                <div className="min-w-0">
                  <div className="flex flex-wrap items-center gap-2">
                    <span className="font-semibold text-foreground">Daily attendance details</span>
                    <span className="rounded-full border border-border/70 bg-background/70 px-2 py-0.5 text-[10px] font-medium tabular-nums text-muted-foreground">
                      {filtered.length} {filtered.length === 1 ? "employee" : "employees"}
                    </span>
                  </div>
                  <p className="mt-0.5 text-[11px] leading-relaxed text-muted-foreground">
                    Late status starts after grace; minutes count from the scheduled start.
                  </p>
                </div>
              </div>
              <span className="inline-flex w-fit shrink-0 items-center gap-1.5 rounded-full border border-border/70 bg-background/70 px-2.5 py-1.5 text-[11px] font-medium text-muted-foreground">
                <ArrowLeftRight size={13} className="text-primary" />
                Scroll to see all columns
              </span>
            </div>
            <div className="overflow-x-auto overscroll-x-contain">
              <table
                aria-label="Daily employee attendance"
                className="w-full min-w-[1450px] table-fixed text-sm"
              >
                <thead className="bg-card/95">
                  <tr className="border-b border-border text-left text-[11px] uppercase tracking-wider text-muted-foreground">
                    <th className="sticky left-0 z-20 w-[250px] border-r border-border/60 bg-card p-4">
                      Employee
                    </th>
                    <th className="w-[150px] p-4">Department</th>
                    <th className="w-[220px] p-4">Shift / Schedule</th>
                    <th className="w-[110px] p-4">Scheduled In</th>
                    <th className="w-[110px] p-4">Actual In</th>
                    <th className="w-[110px] p-4">Scheduled Out</th>
                    <th className="w-[110px] p-4">Actual Out</th>
                    <th className="w-[135px] p-4">Late / Early</th>
                    <th className="w-[90px] p-4">Hours</th>
                    <th className="w-[130px] p-4">Status</th>
                    <th className="w-[190px] p-4">Actions</th>
                  </tr>
                </thead>
                <tbody>
                  {filtered.map((r) => (
                    <tr
                      key={r.id}
                      className="group border-b border-border/40 transition-colors hover:bg-primary/[0.035]"
                    >
                      <td className="sticky left-0 z-10 border-r border-border/50 bg-background p-4 transition-colors group-hover:bg-muted/50">
                        <div className="flex items-center gap-3">
                          {r.avatar_url ? (
                            <img
                              src={r.avatar_url}
                              alt=""
                              className="h-10 w-10 shrink-0 rounded-full object-cover ring-2 ring-background"
                            />
                          ) : (
                            <div
                              className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full text-xs font-semibold text-foreground ring-2 ring-background"
                              style={{ background: "var(--gradient-brand)" }}
                            >
                              {initials(r.full_name)}
                            </div>
                          )}
                          <div className="min-w-0">
                            <div className="flex items-center gap-2 font-semibold text-foreground">
                              <span className="truncate">{r.full_name}</span>
                              {r.attendance?.is_edited && (
                                <EditedBadge editorRole={r.attendance?.editor_role} />
                              )}
                            </div>
                            <div className="flex items-center gap-2 text-xs text-muted-foreground">
                              {r.employee_id && (
                                <span className="shrink-0 rounded bg-muted/60 px-1.5 py-0.5 font-mono text-[10px]">
                                  {r.employee_id}
                                </span>
                              )}
                              <span className="truncate" title={r.email}>
                                {r.email}
                              </span>
                            </div>
                          </div>
                        </div>
                      </td>
                      <td className="p-4 text-sm text-muted-foreground">
                        <span className="line-clamp-2" title={r.department || undefined}>
                          {r.department || "—"}
                        </span>
                      </td>
                      <td className="p-4">
                        {r.assigned_shift ||
                        r.attendance?.shift_name_snapshot ||
                        r.attendance?.scheduled_check_in ? (
                          <div className="min-w-0">
                            <span
                              className="inline-flex max-w-full items-center gap-1.5 rounded-lg border border-primary/20 bg-primary/10 px-2.5 py-1 text-xs font-semibold text-primary"
                              title={
                                r.assigned_shift?.name ||
                                r.attendance?.shift_name_snapshot ||
                                "Recorded shift"
                              }
                            >
                              <Timer size={12} className="shrink-0" />
                              <span className="truncate">
                                {r.assigned_shift?.name ||
                                  r.attendance?.shift_name_snapshot ||
                                  "Recorded shift"}
                              </span>
                            </span>
                            <span className="mt-1.5 block whitespace-nowrap text-[11px] text-muted-foreground">
                              {formatTime12Hour(
                                r.assigned_shift?.start_time || r.attendance?.scheduled_check_in,
                              )}{" "}
                              –{" "}
                              {formatTime12Hour(
                                r.assigned_shift?.end_time || r.attendance?.scheduled_check_out,
                              )}
                            </span>
                            <span className="mt-0.5 block text-[10px] text-muted-foreground/80">
                              {r.assigned_shift
                                ? `${r.assigned_shift.grace_period_mins}m grace`
                                : "Schedule recorded at check-in"}
                            </span>
                          </div>
                        ) : (
                          <span className="text-muted-foreground text-xs">—</span>
                        )}
                      </td>
                      <td className="whitespace-nowrap p-4 text-xs tabular-nums text-muted-foreground">
                        {r.assigned_shift?.start_time || r.attendance?.scheduled_check_in
                          ? formatTime12Hour(
                              r.assigned_shift?.start_time || r.attendance?.scheduled_check_in,
                            )
                          : "—"}
                      </td>
                      <td className="whitespace-nowrap p-4 font-semibold tabular-nums text-foreground">
                        {formatTime(r.attendance?.check_in_time)}
                      </td>
                      <td className="whitespace-nowrap p-4 text-xs tabular-nums text-muted-foreground">
                        {r.assigned_shift?.end_time || r.attendance?.scheduled_check_out
                          ? formatTime12Hour(
                              r.assigned_shift?.end_time || r.attendance?.scheduled_check_out,
                            )
                          : "—"}
                      </td>
                      <td className="whitespace-nowrap p-4 font-semibold tabular-nums text-foreground">
                        {formatTime(r.attendance?.check_out_time)}
                      </td>
                      <td className="p-4 text-xs tabular-nums">
                        {r.attendance?.is_late && (
                          <div
                            className="font-semibold text-warning"
                            title="Lateness is measured from the scheduled shift start. The grace period only determines when the status becomes late."
                          >
                            {getDisplayedLateLabel(r.attendance, r.assigned_shift)}
                          </div>
                        )}
                        {r.attendance?.is_early_checkout && (
                          <div className="font-semibold text-warning">
                            {(r.attendance.early_checkout_minutes ?? 0) > 0
                              ? `-${r.attendance.early_checkout_minutes}m early`
                              : "Early checkout"}
                          </div>
                        )}
                        {!r.attendance?.is_late &&
                          !r.attendance?.is_early_checkout &&
                          r.attendance?.check_in_time && (
                            <div className="font-medium text-success">On schedule</div>
                          )}
                        {!r.attendance?.check_in_time && (
                          <span className="text-muted-foreground">—</span>
                        )}
                      </td>
                      <td className="whitespace-nowrap p-4 font-medium tabular-nums">
                        {r.attendance?.work_hours ? formatWorkHours(r.attendance.work_hours) : "-"}
                      </td>
                      <td className="p-4">
                        <StatusPill
                          status={r.attendance?.status}
                          late={r.attendance?.is_late}
                          earlyCheckout={r.attendance?.is_early_checkout}
                          weeklyOff={isWeeklyOff}
                        />
                      </td>
                      <td className="p-4">
                        <div className="flex items-center gap-2 whitespace-nowrap">
                          {canEditAttendance && (
                            <Button
                              size="icon"
                              disabled={!r.attendance}
                              onClick={() => startEdit(r)}
                              className="neon-button h-8 w-8 rounded-lg"
                              title="Edit attendance"
                              aria-label={`Edit attendance for ${r.full_name}`}
                            >
                              <Edit3 size={14} />
                            </Button>
                          )}
                          <Button
                            size="sm"
                            variant="outline"
                            disabled={!r.attendance}
                            onClick={() => loadHistory(r)}
                            className="h-8 px-2.5 text-xs"
                          >
                            <History size={13} className="mr-1" />
                            History
                          </Button>
                          {r.attendance && (
                            <AttendanceLocationLinks
                              checkInLatitude={r.attendance?.check_in_latitude}
                              checkInLongitude={r.attendance?.check_in_longitude}
                              checkInAccuracyMeters={r.attendance?.check_in_accuracy_meters}
                              checkOutLatitude={r.attendance?.check_out_latitude}
                              checkOutLongitude={r.attendance?.check_out_longitude}
                              checkOutAccuracyMeters={r.attendance?.check_out_accuracy_meters}
                            />
                          )}
                        </div>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </>
        )}
      </GlassCard>

      <Dialog open={Boolean(editing)} onOpenChange={(open) => !open && setEditing(null)}>
        <DialogContent className="max-h-[calc(100dvh-2rem)] w-[calc(100vw-2rem)] overflow-y-auto border-border bg-background/95 p-0 shadow-2xl sm:max-w-4xl">
          <div className="relative overflow-hidden rounded-t-xl border-b border-border bg-gradient-to-r from-primary/10 via-background to-secondary/10 p-5 sm:p-6">
            <DialogHeader>
              <div className="flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
                <div>
                  <div className="mb-2 inline-flex items-center gap-2 rounded-full border border-primary/25 bg-primary/10 px-3 py-1 text-[10px] font-semibold uppercase tracking-[0.2em] text-primary">
                    <ShieldCheck size={13} />
                    Audit protected edit
                  </div>
                  <DialogTitle className="text-2xl">Edit Attendance</DialogTitle>
                  <div className="mt-1 text-sm text-muted-foreground">
                    Review the original record, apply the correction, and preserve the reason in
                    history.
                  </div>
                </div>
                <div className="rounded-xl border border-border bg-card px-4 py-3 text-right">
                  <div className="text-xs uppercase tracking-[0.22em] text-muted-foreground">
                    Record date
                  </div>
                  <div className="mt-1 font-semibold text-foreground">
                    {formatNepaliDate(date, "ddd DD, MMMM YYYY")} BS
                  </div>
                </div>
              </div>
            </DialogHeader>
          </div>

          <div className="space-y-5 p-5 sm:p-6">
            <div className="grid gap-3 lg:grid-cols-[1.1fr_1.5fr]">
              <div className="rounded-xl border border-border bg-card p-4">
                <div className="flex items-center gap-3">
                  {editing?.avatar_url ? (
                    <img src={editing.avatar_url} className="h-12 w-12 rounded-full object-cover" />
                  ) : (
                    <div
                      className="flex h-12 w-12 items-center justify-center rounded-full text-sm font-semibold text-foreground"
                      style={{ background: "var(--gradient-brand)" }}
                    >
                      {initials(editing?.full_name)}
                    </div>
                  )}
                  <div className="min-w-0">
                    <div className="font-semibold text-foreground">{editing?.full_name}</div>
                    <div className="truncate text-xs text-muted-foreground">{editing?.email}</div>
                  </div>
                </div>

                {editing?.assigned_shift && (
                  <div className="mt-3 rounded-lg border border-primary/20 bg-primary/10 p-2.5 text-xs">
                    <div className="font-semibold text-primary flex items-center gap-1.5">
                      <Timer size={13} /> Assigned Shift: {editing.assigned_shift.name}
                    </div>
                    <div className="text-muted-foreground mt-0.5">
                      Schedule: {formatTime12Hour(editing.assigned_shift.start_time)} –{" "}
                      {formatTime12Hour(editing.assigned_shift.end_time)} · Grace:{" "}
                      {editing.assigned_shift.grace_period_mins}m
                    </div>
                  </div>
                )}

                <div className="mt-4 grid gap-2">
                  <EditSnapshot
                    icon={<Clock3 size={15} />}
                    label="Original check-in"
                    value={formatTime(editing?.attendance?.check_in_time)}
                  />
                  <EditSnapshot
                    icon={<Clock3 size={15} />}
                    label="Original check-out"
                    value={formatTime(editing?.attendance?.check_out_time)}
                  />
                  <EditSnapshot
                    icon={<MapPin size={15} />}
                    label="Original location"
                    value={editing?.attendance?.work_location || "-"}
                  />
                  <EditSnapshot
                    icon={<UserRound size={15} />}
                    label="Original status"
                    value={editing?.attendance?.status?.replace("_", " ") || "-"}
                  />
                </div>
              </div>

              <div className="rounded-xl border border-primary/20 bg-primary/[0.035] p-4 shadow-[inset_0_1px_0_rgba(255,255,255,0.08)]">
                <div className="mb-4 flex items-center justify-between gap-3">
                  <div>
                    <div className="text-sm font-semibold text-foreground">Corrected values</div>
                    <div className="text-xs text-muted-foreground">
                      These values will become the active attendance record.
                    </div>
                  </div>
                  <Pill className="bg-primary/15 text-primary" label="live edit" />
                </div>
                <div className="grid gap-4 sm:grid-cols-2">
                  <Field label="Check-in time">
                    <BSDateTimeInput
                      value={form.checkIn}
                      onChange={(value) => setForm({ ...form, checkIn: value })}
                    />
                  </Field>
                  <Field label="Check-out time">
                    <BSDateTimeInput
                      value={form.checkOut}
                      onChange={(value) => setForm({ ...form, checkOut: value })}
                    />
                  </Field>
                  <Field label="Work location">
                    <Input
                      value={form.workLocation}
                      onChange={(e) => setForm({ ...form, workLocation: e.target.value })}
                      placeholder="Office, WFH, Client site..."
                    />
                  </Field>
                  <Field label="Status">
                    <Select
                      value={form.status}
                      onValueChange={(value) =>
                        setForm({ ...form, status: value as EditForm["status"] })
                      }
                    >
                      <SelectTrigger>
                        <SelectValue />
                      </SelectTrigger>
                      <SelectContent>
                        {ATTENDANCE_STATUSES.map((status) => (
                          <SelectItem key={status} value={status}>
                            {status.replace("_", " ")}
                          </SelectItem>
                        ))}
                      </SelectContent>
                    </Select>
                  </Field>
                </div>
                <div className="mt-4 grid gap-2 sm:grid-cols-3">
                  {ATTENDANCE_STATUSES.map((status) => (
                    <button
                      key={status}
                      type="button"
                      onClick={() => setForm({ ...form, status })}
                      className={`rounded-xl border px-3 py-2 text-left text-xs font-semibold uppercase tracking-[0.12em] transition ${
                        form.status === status
                          ? "border-primary/40 bg-primary/15 text-foreground shadow-sm"
                          : "border-border bg-card text-muted-foreground hover:border-border hover:text-foreground"
                      }`}
                    >
                      {status.replace("_", " ")}
                    </button>
                  ))}
                </div>
                {correctedTiming &&
                  (correctedTiming.lateMinutes > 0 || correctedTiming.earlyMinutes > 0) && (
                    <div className="mt-4 space-y-2 rounded-xl border border-warning/30 bg-warning/10 p-3 text-xs">
                      <div className="flex items-center gap-2 font-semibold text-warning">
                        <AlertCircle size={15} />
                        Attendance indicators from this correction
                      </div>
                      {correctedTiming.lateMinutes > 0 && (
                        <div className="text-muted-foreground">
                          Late check-in:{" "}
                          <span className="font-semibold text-foreground">
                            {correctedTiming.lateMinutes} minutes
                          </span>{" "}
                          after the scheduled start.
                        </div>
                      )}
                      {correctedTiming.earlyMinutes > 0 && (
                        <div className="text-muted-foreground">
                          Early check-out:{" "}
                          <span className="font-semibold text-foreground">
                            {correctedTiming.earlyMinutes} minutes
                          </span>{" "}
                          before the scheduled end.
                        </div>
                      )}
                      <div className="text-muted-foreground">
                        These check-in and check-out indicators will be recalculated when you save.
                      </div>
                    </div>
                  )}
              </div>
            </div>

            <div className="rounded-xl border border-warning/20 bg-warning/[0.045] p-4">
              <div className="mb-3 flex items-center gap-2 text-sm font-semibold text-foreground">
                <FileText size={16} className="text-warning" />
                Reason for audit history
              </div>
              <Textarea
                value={form.reason}
                onChange={(e) => setForm({ ...form, reason: e.target.value })}
                placeholder="Explain why this record is being corrected"
                className="min-h-28 border-warning/20 bg-card"
              />
            </div>
          </div>

          <DialogFooter className="border-t border-border bg-card px-5 py-4 sm:px-6">
            <Button variant="outline" onClick={() => setEditing(null)}>
              Cancel
            </Button>
            <Button onClick={requestSave} className="neon-button rounded-xl">
              Review changes
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={confirming} onOpenChange={setConfirming}>
        <DialogContent className="w-[calc(100vw-2rem)] border-border bg-background/95 sm:max-w-md">
          <DialogHeader>
            <DialogTitle>Confirm attendance update</DialogTitle>
          </DialogHeader>
          <div className="space-y-3 text-sm">
            <div className="flex items-center gap-2 rounded-xl border border-warning/20 bg-warning/10 p-3 text-warning">
              <ShieldCheck size={18} />
              This update will write an audit log and mark the record as edited.
            </div>
            <DiffRow label="Check-in" value={form.checkIn || "-"} />
            <DiffRow label="Check-out" value={form.checkOut || "-"} />
            {correctedTiming?.earlyMinutes ? (
              <DiffRow label="Check-out result" value={`${correctedTiming.earlyMinutes}m early`} />
            ) : null}
            {correctedTiming?.lateMinutes ? (
              <DiffRow label="Check-in result" value={`${correctedTiming.lateMinutes}m late`} />
            ) : null}
            <DiffRow label="Status" value={form.status.replace("_", " ")} />
            <DiffRow label="Work location" value={form.workLocation || "-"} />
          </div>
          <DialogFooter>
            <Button variant="outline" onClick={() => setConfirming(false)}>
              Back
            </Button>
            <Button onClick={saveEdit} disabled={saving} className="neon-button rounded-xl">
              {saving && <Loader2 size={14} className="mr-2 animate-spin" />}
              Save changes
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={Boolean(historyRow)} onOpenChange={(open) => !open && setHistoryRow(null)}>
        <DialogContent className="max-h-[calc(100dvh-2rem)] w-[calc(100vw-2rem)] overflow-y-auto border-border bg-background/95 sm:max-w-3xl">
          <DialogHeader>
            <DialogTitle>Attendance History</DialogTitle>
          </DialogHeader>
          <div className="text-sm text-muted-foreground">
            {historyRow?.full_name} · {date}
          </div>
          {historyLoading ? (
            <div className="flex justify-center py-12">
              <Loader2 className="animate-spin text-primary" />
            </div>
          ) : history.length === 0 ? (
            <div className="rounded-xl border border-border bg-card p-6 text-center text-muted-foreground">
              No previous modifications.
            </div>
          ) : (
            <div className="space-y-3">
              {history.map((item) => (
                <div key={item.id} className="rounded-xl border border-border bg-card p-4">
                  <div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
                    <div className="font-semibold text-foreground">
                      {item.source === "employee_request"
                        ? "Correction request approved"
                        : "Admin edit"}
                    </div>
                    <div className="text-xs text-muted-foreground">
                      {format(new Date(item.created_at), "MMM d, yyyy HH:mm")}
                    </div>
                  </div>
                  <div className="mt-2 text-xs text-muted-foreground">
                    Edited by {item.edited_by_name}
                  </div>
                  <div className="mt-3 grid gap-3 sm:grid-cols-2">
                    <Snapshot title="Original" value={item.original_value} />
                    <Snapshot title="Updated" value={item.updated_value} />
                  </div>
                  <div className="mt-3 rounded-lg bg-card p-3 text-sm">
                    <span className="text-muted-foreground">Reason: </span>
                    {item.reason}
                  </div>
                </div>
              ))}
            </div>
          )}
        </DialogContent>
      </Dialog>
    </>
  );
}

function buildHistoricalEmployeeRows(
  profiles: EmployeeRow[],
  attendanceRecords: AttendanceRecord[],
  adminUserIds: Set<string>,
) {
  const attendanceUserIds = new Set(
    attendanceRecords.map((record) => record.user_id).filter(Boolean),
  );
  const profilesByUser = new Map(profiles.map((profile) => [profile.user_id, profile]));
  const includedUserIds = new Set<string>();
  const rows = profiles.filter((profile) => {
    const shouldInclude =
      !adminUserIds.has(profile.user_id) &&
      (profile.approval_status === "approved" || attendanceUserIds.has(profile.user_id));
    if (shouldInclude) includedUserIds.add(profile.user_id);
    return shouldInclude;
  });

  attendanceRecords.forEach((record) => {
    if (
      adminUserIds.has(record.user_id) ||
      profilesByUser.has(record.user_id) ||
      includedUserIds.has(record.user_id)
    )
      return;
    includedUserIds.add(record.user_id);
    rows.push({
      id: `attendance-${record.id}`,
      user_id: record.user_id,
      full_name: "Former employee",
      email: "",
      department: null,
      avatar_url: null,
      approval_status: "removed",
      is_suspended: true,
    });
  });

  return rows.sort((a, b) =>
    String(a.full_name || "").localeCompare(String(b.full_name || ""), undefined, {
      sensitivity: "base",
    }),
  );
}

function StatCard({ label, value, tone = "" }: { label: string; value: number; tone?: string }) {
  return (
    <GlassCard className="p-4">
      <div className="text-xs uppercase tracking-[0.24em] text-muted-foreground">{label}</div>
      <div className={`mt-3 text-3xl font-semibold ${tone}`}>{value}</div>
    </GlassCard>
  );
}

function Field({ label, children }: { label: string; children: React.ReactNode }) {
  return (
    <label className="block">
      <span className="mb-1.5 block text-xs uppercase tracking-wider text-muted-foreground">
        {label}
      </span>
      {children}
    </label>
  );
}

function EditedBadge({ editorRole }: { editorRole?: string }) {
  if (editorRole === "hr") {
    return (
      <span className="rounded-full border border-purple-500/35 bg-purple-500/15 px-2 py-0.5 text-[10px] font-bold tracking-wider text-purple-700 dark:text-purple-300">
        Done by HR
      </span>
    );
  }
  return (
    <span className="rounded-full border border-blue-500/35 bg-blue-500/15 px-2 py-0.5 text-[10px] font-bold tracking-wider text-blue-700 dark:text-blue-300">
      Done by Admin
    </span>
  );
}

function DiffRow({ label, value }: { label: string; value: string }) {
  return (
    <div className="flex items-center justify-between gap-3 rounded-lg bg-card px-3 py-2">
      <span className="text-muted-foreground">{label}</span>
      <span className="text-right font-medium text-foreground">{value}</span>
    </div>
  );
}

function EditSnapshot({
  icon,
  label,
  value,
}: {
  icon: React.ReactNode;
  label: string;
  value: string;
}) {
  return (
    <div className="flex items-center justify-between gap-3 rounded-lg border border-border bg-card px-3 py-2">
      <div className="flex min-w-0 items-center gap-2 text-xs text-muted-foreground">
        <span className="text-primary">{icon}</span>
        <span>{label}</span>
      </div>
      <span className="text-right text-sm font-semibold text-foreground">{value}</span>
    </div>
  );
}

function Snapshot({ title, value }: { title: string; value: Record<string, unknown> }) {
  return (
    <div className="rounded-lg bg-card p-3">
      <div className="mb-2 text-xs font-semibold uppercase tracking-wider text-muted-foreground">
        {title}
      </div>
      <div className="space-y-1 text-xs">
        {["check_in_time", "check_out_time", "status", "work_location", "work_hours"].map((key) => (
          <div key={key} className="flex justify-between gap-3">
            <span className="text-muted-foreground">{key.replaceAll("_", " ")}</span>
            <span className="text-right text-foreground">
              {formatSnapshotValue(key, value[key])}
            </span>
          </div>
        ))}
      </div>
    </div>
  );
}

function StatusPill({
  status,
  late,
  earlyCheckout,
  weeklyOff,
}: {
  status?: string;
  late?: boolean;
  earlyCheckout?: boolean;
  weeklyOff?: boolean;
}) {
  if (!status && weeklyOff) return <Pill className="bg-accent/15 text-accent" label="Weekly off" />;
  if (!status) return <Pill className="bg-destructive/15 text-destructive" label="Absent" />;
  if (earlyCheckout) return <Pill className="bg-warning/15 text-warning" label="Early checkout" />;
  const map: Record<string, string> = {
    present: "bg-success/15 text-success",
    late: "bg-warning/15 text-warning",
    leave: "bg-muted text-muted-foreground",
    half_day: "bg-warning/15 text-warning",
    wfh: "bg-accent/15 text-accent",
    absent: "bg-destructive/15 text-destructive",
  };
  return (
    <Pill
      className={map[late ? "late" : status] || "bg-muted"}
      label={late ? "Late" : status.replace("_", " ")}
    />
  );
}

function Pill({ className, label }: { className: string; label: string }) {
  return (
    <span
      className={`rounded-full px-2 py-1 text-[10px] font-medium uppercase tracking-wide ${className}`}
    >
      {label}
    </span>
  );
}

function toDateTimeInput(value?: string | null) {
  if (!value) return "";
  return format(new Date(value), "yyyy-MM-dd'T'HH:mm");
}

function fromDateTimeInput(value: string) {
  return value ? new Date(value).toISOString() : null;
}

function formatTime(value?: string | null) {
  return value ? format(new Date(value), "HH:mm") : "-";
}

function getCorrectedTiming(form: EditForm, shift?: Shift) {
  if (!shift || form.status === "absent" || form.status === "leave") return null;

  const checkInMinutes = timeInputToMinutes(form.checkIn);
  const checkOutMinutes = timeInputToMinutes(form.checkOut);
  const start = parseTimeString(shift.start_time);
  const end = parseTimeString(shift.end_time);
  const scheduledStart = start.hour * 60 + start.minute;
  const scheduledEnd = end.hour * 60 + end.minute;
  const lateThreshold = scheduledStart + (shift.grace_period_mins || 0);
  const earlyThreshold = scheduledEnd - (shift.checkout_grace_period_mins || 0);

  return {
    lateMinutes:
      checkInMinutes !== null && checkInMinutes > lateThreshold
        ? checkInMinutes - scheduledStart
        : 0,
    earlyMinutes:
      checkOutMinutes !== null && checkOutMinutes < earlyThreshold
        ? scheduledEnd - checkOutMinutes
        : 0,
  };
}

function timeInputToMinutes(value: string) {
  const time = value.split("T")[1];
  if (!time) return null;
  const [hour, minute] = time.split(":").map(Number);
  return Number.isFinite(hour) && Number.isFinite(minute) ? hour * 60 + minute : null;
}

const kathmanduClockFormatter = new Intl.DateTimeFormat("en-GB", {
  timeZone: "Asia/Kathmandu",
  hour: "2-digit",
  minute: "2-digit",
  hourCycle: "h23",
});

function getDisplayedLateLabel(attendance: AttendanceRecord, shift?: Shift) {
  const savedMinutes = attendance.late_minutes ?? 0;
  if (savedMinutes > 0) return `+${savedMinutes}m late`;

  const scheduledTime = attendance.scheduled_check_in || shift?.start_time;
  if (!attendance.check_in_time || !scheduledTime) return "Late";

  const checkInDate = new Date(attendance.check_in_time);
  if (Number.isNaN(checkInDate.getTime())) return "Late";

  const parts = kathmanduClockFormatter.formatToParts(checkInDate);
  const hour = Number(parts.find((part) => part.type === "hour")?.value);
  const minute = Number(parts.find((part) => part.type === "minute")?.value);
  if (!Number.isFinite(hour) || !Number.isFinite(minute)) return "Late";

  const scheduled = parseTimeString(scheduledTime);
  const minutesAfterStart = hour * 60 + minute - (scheduled.hour * 60 + scheduled.minute);
  return minutesAfterStart > 0 ? `+${minutesAfterStart}m late` : "Late";
}

function formatSnapshotValue(key: string, value: unknown) {
  if (!value) return "-";
  if (key.endsWith("_time")) return format(new Date(String(value)), "HH:mm");
  if (key === "work_hours") return formatWorkHours(Number(value));
  return String(value).replace("_", " ");
}

function normalizeAuditLog(value: AuditLog): AuditLog {
  return {
    ...value,
    original_value: value.original_value || {},
    updated_value: value.updated_value || {},
  };
}

function initials(name?: string) {
  return (name || "")
    .split(" ")
    .map((s) => s[0])
    .slice(0, 2)
    .join("")
    .toUpperCase();
}
