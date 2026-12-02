-- Migration: Comprehensive HR Portal RLS & RPC Alignment
-- Fixes RLS violations and authorization errors across HR Hub features
-- (Canteen Attendance, Attendance Corrections, Attendance Edits/Audit Logs,
--  Card Reader, Shifts, Calendar & Holidays, Meetings, Settings, Leave Management,
--  Tasks & Work Items, Profiles, and Chat/Messages)
-- while keeping Super Admin RBAC tables (user_permissions, admin_activity_logs,
-- role management, password resets) strictly Admin / Super Admin only.

-- 1. Shared helper for Admin + Super Admin + HR Manager
CREATE OR REPLACE FUNCTION public.is_admin_or_hr(_user_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.user_roles
    WHERE user_id = _user_id
      AND role IN ('super_admin', 'admin', 'hr_manager')
  );
$$;

REVOKE ALL ON FUNCTION public.is_admin_or_hr(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_admin_or_hr(uuid) TO authenticated, anon;

-- ============================================================================
-- 2. CANTEEN ATTENDANCE SYSTEM (fixes canteen_attendance RLS errors for HR)
-- ============================================================================
DROP POLICY IF EXISTS "canteen_periods_admin_all" ON public.canteen_periods;
CREATE POLICY "canteen_periods_admin_all" ON public.canteen_periods
  FOR ALL
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "canteen_employees_admin_all" ON public.canteen_employees;
CREATE POLICY "canteen_employees_admin_all" ON public.canteen_employees
  FOR ALL
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "canteen_holidays_admin_all" ON public.canteen_holidays;
CREATE POLICY "canteen_holidays_admin_all" ON public.canteen_holidays
  FOR ALL
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "canteen_attendance_admin_all" ON public.canteen_attendance;
CREATE POLICY "canteen_attendance_admin_all" ON public.canteen_attendance
  FOR ALL
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "canteen_attendance_employee_insert" ON public.canteen_attendance;
CREATE POLICY "canteen_attendance_employee_insert" ON public.canteen_attendance
  FOR INSERT WITH CHECK (
    auth.uid() IS NOT NULL
    AND (
      public.is_admin_or_hr(auth.uid())
      OR (
        EXISTS (
          SELECT 1 FROM public.canteen_employees ce
          WHERE ce.id = employee_id
            AND (
              ce.user_id = auth.uid()
              OR trim(lower(ce.name)) = trim(lower((SELECT full_name FROM public.profiles WHERE user_id = auth.uid())))
            )
        )
        AND date = (now() AT TIME ZONE 'Asia/Kathmandu')::date
        AND EXISTS (
          SELECT 1 FROM public.canteen_periods cp
          WHERE cp.id = period_id AND cp.is_locked = false
        )
      )
    )
  );

DROP POLICY IF EXISTS "canteen_attendance_employee_update" ON public.canteen_attendance;
CREATE POLICY "canteen_attendance_employee_update" ON public.canteen_attendance
  FOR UPDATE USING (
    auth.uid() IS NOT NULL
    AND public.is_admin_or_hr(auth.uid())
  )
  WITH CHECK (
    auth.uid() IS NOT NULL
    AND public.is_admin_or_hr(auth.uid())
  );

DROP POLICY IF EXISTS "canteen_attendance_employee_delete" ON public.canteen_attendance;
CREATE POLICY "canteen_attendance_employee_delete" ON public.canteen_attendance
  FOR DELETE USING (
    auth.uid() IS NOT NULL
    AND public.is_admin_or_hr(auth.uid())
  );

-- ============================================================================
-- 3. ATTENDANCE, CORRECTIONS, AUDIT LOGS & TRIGGERS
-- ============================================================================
DROP POLICY IF EXISTS "hr manager view attendance" ON public.attendance;
CREATE POLICY "hr manager view attendance" ON public.attendance
  FOR SELECT TO authenticated
  USING (public.is_admin_or_hr(auth.uid()) AND deleted_at IS NULL);

DROP POLICY IF EXISTS "hr manager manage attendance" ON public.attendance;
CREATE POLICY "hr manager manage attendance" ON public.attendance
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins view attendance audit logs" ON public.attendance_audit_logs;
CREATE POLICY "admins view attendance audit logs" ON public.attendance_audit_logs
  FOR SELECT TO authenticated
  USING (public.is_admin_or_hr(auth.uid()) OR public.has_permission('attendance.view'));

DROP POLICY IF EXISTS "admins view correction requests" ON public.attendance_correction_requests;
CREATE POLICY "admins view correction requests" ON public.attendance_correction_requests
  FOR SELECT TO authenticated
  USING (public.is_admin_or_hr(auth.uid()) OR public.has_permission('attendance.approve') OR public.has_permission('attendance.view'));

DROP POLICY IF EXISTS "admins update correction requests" ON public.attendance_correction_requests;
CREATE POLICY "admins update correction requests" ON public.attendance_correction_requests
  FOR UPDATE TO authenticated
  USING (public.is_admin_or_hr(auth.uid()) OR public.has_permission('attendance.approve'))
  WITH CHECK (public.is_admin_or_hr(auth.uid()) OR public.has_permission('attendance.approve'));

CREATE OR REPLACE FUNCTION public.get_admin_attendance_correction_requests()
RETURNS TABLE (
  id UUID,
  attendance_id UUID,
  user_id UUID,
  employee_name TEXT,
  requested_check_in_time TIMESTAMPTZ,
  requested_check_out_time TIMESTAMPTZ,
  requested_status public.attendance_status,
  requested_work_location TEXT,
  reason TEXT,
  status TEXT,
  admin_comment TEXT,
  reviewed_by UUID,
  reviewed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ,
  updated_at TIMESTAMPTZ,
  attendance_date DATE,
  attendance_check_in_time TIMESTAMPTZ,
  attendance_check_out_time TIMESTAMPTZ,
  attendance_status public.attendance_status,
  attendance_work_location TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT (public.is_admin_or_hr(auth.uid()) OR public.has_permission('attendance.approve') OR public.has_permission('attendance.view')) THEN
    RAISE EXCEPTION 'Only admins and HR can view attendance correction requests';
  END IF;

  RETURN QUERY
  SELECT
    request.id,
    request.attendance_id,
    request.user_id,
    request.employee_name,
    request.requested_check_in_time,
    request.requested_check_out_time,
    request.requested_status,
    request.requested_work_location,
    request.reason,
    request.status::TEXT,
    request.admin_comment,
    request.reviewed_by,
    request.reviewed_at,
    request.created_at,
    request.updated_at,
    attendance.date,
    attendance.check_in_time,
    attendance.check_out_time,
    attendance.status,
    attendance.work_location
  FROM public.attendance_correction_requests request
  LEFT JOIN public.attendance attendance ON attendance.id = request.attendance_id
  ORDER BY
    CASE WHEN request.status = 'pending' THEN 0 ELSE 1 END,
    request.created_at DESC;
END;
$$;
GRANT EXECUTE ON FUNCTION public.get_admin_attendance_correction_requests() TO authenticated;

CREATE OR REPLACE FUNCTION public.approve_attendance_correction_request(
  _request_id UUID,
  _admin_comment TEXT DEFAULT NULL
)
RETURNS public.attendance
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_request public.attendance_correction_requests;
  v_old public.attendance;
  v_new public.attendance;
  v_editor_name TEXT;
  v_office_end TIME;
  v_check_in TIMESTAMPTZ;
  v_check_out TIMESTAMPTZ;
  v_status public.attendance_status;
BEGIN
  IF NOT (public.is_admin_or_hr(auth.uid()) OR public.has_permission('attendance.approve')) THEN
    RAISE EXCEPTION 'Only admins and HR can approve attendance corrections';
  END IF;

  SELECT * INTO v_request
  FROM public.attendance_correction_requests
  WHERE id = _request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Correction request not found';
  END IF;

  IF v_request.status <> 'pending' THEN
    RAISE EXCEPTION 'This correction request has already been reviewed';
  END IF;

  SELECT * INTO v_old
  FROM public.attendance
  WHERE id = v_request.attendance_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Attendance record not found';
  END IF;

  v_check_in := COALESCE(v_request.requested_check_in_time, v_old.check_in_time);
  v_check_out := COALESCE(v_request.requested_check_out_time, v_old.check_out_time);
  v_status := COALESCE(v_request.requested_status, v_old.status);

  SELECT full_name INTO v_editor_name
  FROM public.profiles
  WHERE user_id = auth.uid()
  LIMIT 1;

  SELECT office_end_time::time INTO v_office_end
  FROM public.settings
  LIMIT 1;

  PERFORM set_config('attendance.audit_context', 'employee_request', true);

  UPDATE public.attendance
  SET
    check_in_time = v_check_in,
    check_out_time = v_check_out,
    status = v_status,
    work_location = COALESCE(NULLIF(BTRIM(v_request.requested_work_location), ''), v_old.work_location, 'Office'),
    work_hours = public.calculate_attendance_work_hours(v_check_in, v_check_out),
    is_late = v_status = 'late',
    is_early_checkout = CASE
      WHEN v_status = 'present' THEN false
      WHEN v_check_out IS NULL THEN false
      WHEN v_status = 'half_day' THEN false
      ELSE (v_check_out::time < COALESCE(v_office_end, '18:00'::time))
    END,
    is_edited = true,
    updated_at = now()
  WHERE id = v_old.id
  RETURNING * INTO v_new;

  INSERT INTO public.attendance_audit_logs (
    attendance_id,
    employee_id,
    employee_name,
    original_value,
    updated_value,
    edited_by,
    edited_by_name,
    reason,
    source
  )
  VALUES (
    v_new.id,
    v_new.user_id,
    v_request.employee_name,
    public.attendance_edit_snapshot(v_old),
    public.attendance_edit_snapshot(v_new),
    auth.uid(),
    COALESCE(v_editor_name, 'Administrator'),
    v_request.reason,
    'employee_request'
  );

  UPDATE public.attendance_correction_requests
  SET
    status = 'approved',
    reviewed_by = auth.uid(),
    reviewed_at = now(),
    admin_comment = _admin_comment,
    updated_at = now()
  WHERE id = v_request.id;

  INSERT INTO public.notifications (user_id, title, message, type)
  VALUES (
    v_request.user_id,
    'Attendance correction approved',
    'Your attendance correction request has been approved and applied.',
    'success'
  );

  RETURN v_new;
END;
$$;
GRANT EXECUTE ON FUNCTION public.approve_attendance_correction_request(UUID, TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.reject_attendance_correction_request(
  _request_id UUID,
  _admin_comment TEXT DEFAULT NULL
)
RETURNS public.attendance_correction_requests
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_request public.attendance_correction_requests;
BEGIN
  IF NOT (public.is_admin_or_hr(auth.uid()) OR public.has_permission('attendance.approve')) THEN
    RAISE EXCEPTION 'Only admins and HR can reject correction requests';
  END IF;

  UPDATE public.attendance_correction_requests
  SET
    status = 'rejected',
    reviewed_by = auth.uid(),
    reviewed_at = now(),
    admin_comment = _admin_comment,
    updated_at = now()
  WHERE id = _request_id
    AND status = 'pending'
  RETURNING * INTO v_request;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pending correction request not found';
  END IF;

  INSERT INTO public.notifications (user_id, title, message, type)
  VALUES (
    v_request.user_id,
    'Attendance correction rejected',
    COALESCE(NULLIF(BTRIM(_admin_comment), ''), 'Your attendance correction request was rejected.'),
    'warning'
  );

  RETURN v_request;
END;
$$;
GRANT EXECUTE ON FUNCTION public.reject_attendance_correction_request(UUID, TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.apply_admin_attendance_edit(
  _attendance_id UUID,
  _check_in_time TIMESTAMPTZ,
  _check_out_time TIMESTAMPTZ,
  _status public.attendance_status,
  _work_location TEXT,
  _reason TEXT
)
RETURNS public.attendance
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_old public.attendance;
  v_new public.attendance;
  v_employee_name TEXT;
  v_editor_name TEXT;
  v_shift RECORD;
  v_status public.attendance_status;
  v_is_late BOOLEAN := false;
  v_late_mins INT := 0;
  v_is_early BOOLEAN := false;
  v_early_mins INT := 0;
  v_work_mins INT := 0;
  v_work_hours NUMERIC := 0;
  v_overtime_mins INT := 0;
  v_check_in_local TIME;
  v_check_out_local TIME;
  v_late_threshold TIME;
  v_early_threshold TIME;
  v_effective_check_in TIMESTAMPTZ;
  v_effective_check_out TIMESTAMPTZ;
BEGIN
  IF NOT (public.is_admin_or_hr(auth.uid()) OR public.has_permission('attendance.edit')) THEN
    RAISE EXCEPTION 'Only admins and HR can edit attendance';
  END IF;

  IF COALESCE(BTRIM(_reason), '') = '' THEN
    RAISE EXCEPTION 'Reason for change is required';
  END IF;

  SELECT * INTO v_old
  FROM public.attendance
  WHERE id = _attendance_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Attendance record not found';
  END IF;

  SELECT full_name INTO v_employee_name
  FROM public.profiles
  WHERE user_id = v_old.user_id
  LIMIT 1;

  SELECT full_name INTO v_editor_name
  FROM public.profiles
  WHERE user_id = auth.uid()
  LIMIT 1;

  SELECT * INTO v_shift
  FROM public.get_employee_shift_for_date(v_old.user_id, v_old.date)
  LIMIT 1;

  IF _status IS NOT NULL THEN
    v_status := _status;
  ELSIF v_old.status IS NOT NULL THEN
    v_status := v_old.status;
  ELSE
    v_status := 'present'::public.attendance_status;
  END IF;

  IF v_status IN ('absent', 'leave') THEN
    v_effective_check_in := NULL;
    v_effective_check_out := NULL;
    v_is_late := false;
    v_late_mins := 0;
    v_is_early := false;
    v_early_mins := 0;
    v_work_mins := 0;
    v_work_hours := 0;
    v_overtime_mins := 0;
  ELSE
    v_effective_check_in := _check_in_time;
    v_effective_check_out := _check_out_time;

    IF v_effective_check_in IS NOT NULL AND v_shift.start_time IS NOT NULL THEN
      v_check_in_local := (v_effective_check_in AT TIME ZONE 'Asia/Kathmandu')::time;
      v_late_threshold := (v_shift.start_time + (v_shift.grace_period_mins || ' minutes')::interval)::time;
      IF v_check_in_local > v_late_threshold THEN
        v_is_late := true;
        v_late_mins := GREATEST(0, ROUND(EXTRACT(EPOCH FROM (v_check_in_local - v_shift.start_time)) / 60));
      ELSE
        v_is_late := false;
        v_late_mins := 0;
      END IF;
    END IF;

    IF v_effective_check_out IS NOT NULL AND v_shift.end_time IS NOT NULL THEN
      v_check_out_local := (v_effective_check_out AT TIME ZONE 'Asia/Kathmandu')::time;
      v_early_threshold := (v_shift.end_time - (COALESCE(v_shift.checkout_grace_period_mins, 0) || ' minutes')::interval)::time;
      IF v_check_out_local < v_early_threshold THEN
        v_is_early := true;
        v_early_mins := GREATEST(0, ROUND(EXTRACT(EPOCH FROM (v_shift.end_time - v_check_out_local)) / 60));
      ELSE
        v_is_early := false;
        v_early_mins := 0;
        IF v_check_out_local > v_shift.end_time THEN
          v_overtime_mins := GREATEST(0, ROUND(EXTRACT(EPOCH FROM (v_check_out_local - v_shift.end_time)) / 60));
        END IF;
      END IF;
    END IF;

    IF v_effective_check_in IS NOT NULL AND v_effective_check_out IS NOT NULL AND v_effective_check_out > v_effective_check_in THEN
      v_work_mins := GREATEST(0, ROUND(EXTRACT(EPOCH FROM (v_effective_check_out - v_effective_check_in)) / 60));
      v_work_hours := ROUND((v_work_mins::numeric / 60.0), 2);
    ELSE
      v_work_mins := 0;
      v_work_hours := 0;
    END IF;

    IF _status IS NULL THEN
      IF v_is_late THEN
        v_status := 'late'::public.attendance_status;
      ELSE
        v_status := 'present'::public.attendance_status;
      END IF;
    ELSIF v_status = 'present' THEN
      v_is_late := false;
      v_late_mins := 0;
    ELSIF v_status = 'late' THEN
      v_is_late := true;
    END IF;
  END IF;

  PERFORM set_config('attendance.audit_context', 'admin_edit', true);

  UPDATE public.attendance
  SET
    check_in_time = v_effective_check_in,
    check_out_time = v_effective_check_out,
    status = v_status,
    work_location = COALESCE(NULLIF(BTRIM(_work_location), ''), 'Office'),
    work_hours = v_work_hours,
    is_late = v_is_late,
    is_early_checkout = CASE
      WHEN v_status IN ('absent', 'leave') THEN false
      WHEN v_status IN ('present', 'half_day') AND v_effective_check_out IS NULL THEN false
      WHEN v_status = 'present' AND NOT v_is_early THEN false
      ELSE v_is_early
    END,
    shift_id = COALESCE(shift_id, v_shift.shift_id),
    shift_name_snapshot = COALESCE(shift_name_snapshot, v_shift.shift_name),
    scheduled_check_in = COALESCE(scheduled_check_in, v_shift.start_time),
    scheduled_check_out = COALESCE(scheduled_check_out, v_shift.end_time),
    late_minutes = v_late_mins,
    early_checkout_minutes = v_early_mins,
    total_working_minutes = v_work_mins,
    overtime_minutes = v_overtime_mins,
    is_edited = true,
    updated_at = now()
  WHERE id = _attendance_id
  RETURNING * INTO v_new;

  INSERT INTO public.attendance_audit_logs (
    attendance_id,
    employee_id,
    employee_name,
    original_value,
    updated_value,
    edited_by,
    edited_by_name,
    reason,
    source
  )
  VALUES (
    v_new.id,
    v_new.user_id,
    COALESCE(v_employee_name, 'Unknown employee'),
    public.attendance_edit_snapshot(v_old),
    public.attendance_edit_snapshot(v_new),
    auth.uid(),
    COALESCE(v_editor_name, 'Administrator'),
    BTRIM(_reason),
    'admin_edit'
  );

  UPDATE public.attendance_correction_requests
  SET
    status = 'approved',
    reviewed_by = auth.uid(),
    reviewed_at = now(),
    admin_comment = 'Applied automatically via Admin edit: ' || BTRIM(_reason),
    updated_at = now()
  WHERE attendance_id = _attendance_id
    AND status = 'pending';

  RETURN v_new;
END;
$$;
GRANT EXECUTE ON FUNCTION public.apply_admin_attendance_edit(UUID, TIMESTAMPTZ, TIMESTAMPTZ, public.attendance_status, TEXT, TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.restrict_employee_attendance_direct_edits()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN NEW;
  END IF;

  IF public.is_admin_or_hr(auth.uid()) THEN
    IF current_setting('attendance.audit_context', true) IS NULL
      AND public.attendance_edit_snapshot(OLD) IS DISTINCT FROM public.attendance_edit_snapshot(NEW) THEN
      RAISE EXCEPTION 'Use the audited attendance edit workflow';
    END IF;
    RETURN NEW;
  END IF;

  IF auth.uid() <> OLD.user_id THEN
    RAISE EXCEPTION 'Attendance updates are not allowed';
  END IF;

  IF OLD.check_out_time IS NOT NULL THEN
    RAISE EXCEPTION 'Submit a correction request to change completed attendance';
  END IF;

  IF NEW.user_id <> OLD.user_id
    OR NEW.date <> OLD.date
    OR NEW.check_in_time IS DISTINCT FROM OLD.check_in_time
    OR NEW.status IS DISTINCT FROM OLD.status
    OR NEW.work_location IS DISTINCT FROM OLD.work_location
    OR NEW.remarks IS DISTINCT FROM OLD.remarks
    OR NEW.is_late IS DISTINCT FROM OLD.is_late
    OR NEW.is_edited IS DISTINCT FROM OLD.is_edited THEN
    RAISE EXCEPTION 'Submit a correction request to edit attendance';
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_attendance_office_location()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_settings public.settings%ROWTYPE;
  v_lat DOUBLE PRECISION;
  v_lon DOUBLE PRECISION;
  v_distance DOUBLE PRECISION;
BEGIN
  IF public.is_admin_or_hr(auth.uid()) THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' AND NEW.check_in_time IS NULL AND NEW.check_out_time IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT *
  INTO v_settings
  FROM public.settings
  ORDER BY updated_at DESC
  LIMIT 1;

  IF v_settings.office_latitude IS NULL OR v_settings.office_longitude IS NULL THEN
    RAISE EXCEPTION 'Office location is not configured';
  END IF;

  IF TG_OP = 'INSERT' OR NEW.check_in_time IS DISTINCT FROM OLD.check_in_time THEN
    v_lat := NEW.check_in_latitude;
    v_lon := NEW.check_in_longitude;
  ELSIF NEW.check_out_time IS NOT NULL AND NEW.check_out_time IS DISTINCT FROM OLD.check_out_time THEN
    v_lat := NEW.check_out_latitude;
    v_lon := NEW.check_out_longitude;
  ELSE
    RETURN NEW;
  END IF;

  IF v_lat IS NULL OR v_lon IS NULL THEN
    RAISE EXCEPTION 'Location is required to mark attendance';
  END IF;

  v_distance := public.distance_meters(
    v_settings.office_latitude,
    v_settings.office_longitude,
    v_lat,
    v_lon
  );

  IF v_distance > v_settings.attendance_radius_meters THEN
    RAISE EXCEPTION 'You must be within % meters of the office to mark attendance',
      v_settings.attendance_radius_meters;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_attendance_checkin_cutoff()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.check_in_time IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.check_in_time IS DISTINCT FROM OLD.check_in_time)
     AND COALESCE(current_setting('attendance.audit_context', true), '') NOT IN ('admin_edit', 'employee_request')
     AND (CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Kathmandu')::time >= TIME '14:00' THEN
    RAISE EXCEPTION 'Attendance check-in is closed after 2:00 PM Nepal time';
  END IF;

  RETURN NEW;
END;
$$;

-- ============================================================================
-- 4. CARD READER ATTENDANCE (RLS + RPCs for HR & Admin)
-- ============================================================================
DROP POLICY IF EXISTS "admins manage card readers" ON public.card_readers;
CREATE POLICY "admins manage card readers"
ON public.card_readers FOR ALL
USING (public.is_admin_or_hr(auth.uid()))
WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins manage employee cards" ON public.employee_cards;
CREATE POLICY "admins manage employee cards"
ON public.employee_cards FOR ALL
USING (public.is_admin_or_hr(auth.uid()))
WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins view card reader attendance events" ON public.card_reader_attendance_events;
CREATE POLICY "admins view card reader attendance events"
ON public.card_reader_attendance_events FOR SELECT
USING (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins create card reader attendance events" ON public.card_reader_attendance_events;
CREATE POLICY "admins create card reader attendance events"
ON public.card_reader_attendance_events FOR INSERT
WITH CHECK (public.is_admin_or_hr(auth.uid()));

CREATE OR REPLACE FUNCTION public.admin_card_reader_status(
  _reader_id TEXT,
  _reader_name TEXT DEFAULT 'Admin RFID/NFC Reader'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_reader public.card_readers;
BEGIN
  IF NOT public.is_admin_or_hr(auth.uid()) THEN
    RAISE EXCEPTION 'Only authorized admins or HR users can access card reader attendance';
  END IF;

  IF COALESCE(BTRIM(_reader_id), '') = '' THEN
    RAISE EXCEPTION 'Reader ID is required';
  END IF;

  INSERT INTO public.card_readers (id, name, status, last_seen_at, updated_at)
  VALUES (BTRIM(_reader_id), COALESCE(NULLIF(BTRIM(_reader_name), ''), 'Admin RFID/NFC Reader'), 'connected', now(), now())
  ON CONFLICT (id) DO UPDATE
  SET name = EXCLUDED.name,
      status = 'connected',
      last_seen_at = now(),
      updated_at = now()
  RETURNING * INTO v_reader;

  RETURN jsonb_build_object(
    'connected', true,
    'reader_id', v_reader.id,
    'reader_name', v_reader.name,
    'status', v_reader.status,
    'last_seen_at', v_reader.last_seen_at,
    'last_card_uid', CASE WHEN v_reader.last_card_uid_last4 IS NULL THEN NULL ELSE '****' || v_reader.last_card_uid_last4 END
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_card_reader_scan(
  _card_uid TEXT,
  _reader_id TEXT,
  _reader_name TEXT DEFAULT 'Admin RFID/NFC Reader'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_hash TEXT := public.card_uid_hash(_card_uid);
  v_last4 TEXT := public.card_uid_last4(_card_uid);
  v_employee public.profiles;
  v_attendance public.attendance;
BEGIN
  IF NOT public.is_admin_or_hr(auth.uid()) THEN
    RAISE EXCEPTION 'Only authorized admins or HR users can scan employee cards';
  END IF;

  IF COALESCE(BTRIM(_card_uid), '') = '' THEN
    RAISE EXCEPTION 'Card UID is required';
  END IF;

  PERFORM public.admin_card_reader_status(_reader_id, _reader_name);

  UPDATE public.card_readers
  SET last_card_uid_hash = v_hash,
      last_card_uid_last4 = v_last4,
      last_seen_at = now(),
      updated_at = now()
  WHERE id = BTRIM(_reader_id);

  SELECT p.* INTO v_employee
  FROM public.employee_cards c
  JOIN public.profiles p ON p.user_id = c.employee_id
  WHERE c.card_uid_hash = v_hash
    AND c.status = 'active'
    AND p.approval_status = 'approved'
    AND p.is_suspended = false
  LIMIT 1;

  IF NOT FOUND THEN
    INSERT INTO public.card_reader_attendance_events (
      employee_id, admin_id, action, card_uid_hash, card_uid_last4, reader_id, reader_name, reason
    )
    VALUES (
      NULL, auth.uid(), 'unknown_card', v_hash, v_last4, BTRIM(_reader_id), COALESCE(NULLIF(BTRIM(_reader_name), ''), 'Admin RFID/NFC Reader'), 'Card not registered'
    );

    RETURN jsonb_build_object(
      'status', 'unknown_card',
      'message', 'Card not registered.',
      'card_uid', public.mask_card_uid(_card_uid),
      'reader_id', BTRIM(_reader_id),
      'reader_name', COALESCE(NULLIF(BTRIM(_reader_name), ''), 'Admin RFID/NFC Reader')
    );
  END IF;

  SELECT * INTO v_attendance
  FROM public.attendance
  WHERE user_id = v_employee.user_id
    AND date = CURRENT_DATE
    AND deleted_at IS NULL
  LIMIT 1;

  INSERT INTO public.card_reader_attendance_events (
    attendance_id, employee_id, admin_id, action, card_uid_hash, card_uid_last4, reader_id, reader_name, reason
  )
  VALUES (
    v_attendance.id, v_employee.user_id, auth.uid(), 'scan', v_hash, v_last4, BTRIM(_reader_id), COALESCE(NULLIF(BTRIM(_reader_name), ''), 'Admin RFID/NFC Reader'), 'Card scanned'
  );

  RETURN jsonb_build_object(
    'status', CASE
      WHEN v_attendance.id IS NOT NULL AND v_attendance.check_in_time IS NOT NULL AND v_attendance.check_out_time IS NOT NULL THEN 'completed'
      ELSE 'employee_found'
    END,
    'message', CASE
      WHEN v_attendance.id IS NOT NULL AND v_attendance.check_in_time IS NOT NULL AND v_attendance.check_out_time IS NOT NULL THEN 'Attendance already completed for today.'
      ELSE 'Employee found'
    END,
    'card_uid', public.mask_card_uid(_card_uid),
    'reader_id', BTRIM(_reader_id),
    'reader_name', COALESCE(NULLIF(BTRIM(_reader_name), ''), 'Admin RFID/NFC Reader'),
    'employee', jsonb_build_object(
      'user_id', v_employee.user_id,
      'employee_code', v_employee.employee_code,
      'full_name', v_employee.full_name,
      'department', v_employee.department,
      'position', v_employee.position,
      'avatar_url', v_employee.avatar_url
    ),
    'attendance', CASE WHEN v_attendance.id IS NULL THEN NULL ELSE jsonb_build_object(
      'id', v_attendance.id,
      'date', v_attendance.date,
      'status', v_attendance.status,
      'check_in_time', v_attendance.check_in_time,
      'check_out_time', v_attendance.check_out_time,
      'work_hours', v_attendance.work_hours
    ) END,
    'available_action', CASE
      WHEN v_attendance.id IS NULL OR v_attendance.check_in_time IS NULL THEN 'check_in'
      WHEN v_attendance.check_out_time IS NULL THEN 'check_out'
      ELSE 'completed'
    END
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.register_employee_card(
  _employee_id UUID,
  _card_uid TEXT,
  _reader_id TEXT DEFAULT NULL,
  _reason TEXT DEFAULT 'Registered from Admin Card Reader Attendance'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_hash TEXT := public.card_uid_hash(_card_uid);
  v_last4 TEXT := public.card_uid_last4(_card_uid);
  v_employee public.profiles;
  v_existing public.employee_cards;
  v_card public.employee_cards;
BEGIN
  IF NOT public.is_admin_or_hr(auth.uid()) THEN
    RAISE EXCEPTION 'Only authorized admins or HR users can register cards';
  END IF;

  IF COALESCE(BTRIM(_card_uid), '') = '' THEN
    RAISE EXCEPTION 'Card UID is required';
  END IF;

  SELECT * INTO v_employee
  FROM public.profiles
  WHERE user_id = _employee_id
    AND approval_status = 'approved'
    AND is_suspended = false
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Employee not found or not active';
  END IF;

  SELECT * INTO v_existing
  FROM public.employee_cards
  WHERE card_uid_hash = v_hash
    AND status = 'active'
  LIMIT 1;

  IF FOUND AND v_existing.employee_id <> _employee_id THEN
    RAISE EXCEPTION 'This card is already assigned to another active employee';
  END IF;

  UPDATE public.employee_cards
  SET status = 'inactive',
      deactivated_at = now(),
      notes = COALESCE(notes, '') || E'\nReplaced by new active card registration.'
  WHERE employee_id = _employee_id
    AND status = 'active'
    AND card_uid_hash <> v_hash;

  INSERT INTO public.employee_cards (
    employee_id, card_uid_hash, card_uid_last4, status, registered_by, notes
  )
  VALUES (
    _employee_id, v_hash, v_last4, 'active', auth.uid(), NULLIF(BTRIM(_reason), '')
  )
  ON CONFLICT (card_uid_hash) WHERE status = 'active' DO UPDATE
  SET employee_id = EXCLUDED.employee_id,
      registered_by = auth.uid(),
      registered_at = now(),
      card_uid_last4 = EXCLUDED.card_uid_last4,
      notes = EXCLUDED.notes
  RETURNING * INTO v_card;

  INSERT INTO public.card_reader_attendance_events (
    employee_id, admin_id, action, card_uid_hash, card_uid_last4, reader_id, reason
  )
  VALUES (
    _employee_id, auth.uid(), 'register_card', v_hash, v_last4, NULLIF(BTRIM(_reader_id), ''), COALESCE(NULLIF(BTRIM(_reason), ''), 'Registered employee card')
  );

  INSERT INTO public.activity_logs (user_id, action, details)
  VALUES (
    auth.uid(),
    'register_employee_card',
    jsonb_build_object('employee_id', _employee_id, 'card_uid', '****' || v_last4, 'reader_id', _reader_id)
  );

  RETURN jsonb_build_object(
    'status', 'registered',
    'employee_id', _employee_id,
    'employee_name', v_employee.full_name,
    'card_uid', '****' || v_last4,
    'card_id', v_card.id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_card_reader_record_attendance(
  _employee_id UUID,
  _card_uid TEXT,
  _reader_id TEXT,
  _action TEXT,
  _reason TEXT DEFAULT 'Employee missed normal attendance'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_hash TEXT := public.card_uid_hash(_card_uid);
  v_last4 TEXT := public.card_uid_last4(_card_uid);
  v_employee public.profiles;
  v_attendance public.attendance;
  v_old_snapshot JSONB;
  v_new public.attendance;
  v_admin_name TEXT;
  v_late_time TIME;
  v_office_end TIME;
  v_now TIMESTAMPTZ := now();
  v_status public.attendance_status;
  v_work_hours NUMERIC;
BEGIN
  IF NOT public.is_admin_or_hr(auth.uid()) THEN
    RAISE EXCEPTION 'Only authorized admins or HR users can record card reader attendance';
  END IF;

  IF _action NOT IN ('check_in', 'check_out') THEN
    RAISE EXCEPTION 'Invalid attendance action';
  END IF;

  IF COALESCE(BTRIM(_reason), '') = '' THEN
    RAISE EXCEPTION 'Reason is required';
  END IF;

  SELECT p.* INTO v_employee
  FROM public.employee_cards c
  JOIN public.profiles p ON p.user_id = c.employee_id
  WHERE c.employee_id = _employee_id
    AND c.card_uid_hash = v_hash
    AND c.status = 'active'
    AND p.approval_status = 'approved'
    AND p.is_suspended = false
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Registered active card not found for this employee';
  END IF;

  SELECT full_name INTO v_admin_name FROM public.profiles WHERE user_id = auth.uid() LIMIT 1;
  SELECT late_after_time::time, office_end_time::time
  INTO v_late_time, v_office_end
  FROM public.settings
  LIMIT 1;

  SELECT * INTO v_attendance
  FROM public.attendance
  WHERE user_id = _employee_id
    AND date = CURRENT_DATE
    AND deleted_at IS NULL
  FOR UPDATE;

  IF _action = 'check_in' THEN
    IF FOUND AND v_attendance.check_in_time IS NOT NULL THEN
      INSERT INTO public.card_reader_attendance_events (
        attendance_id, employee_id, admin_id, action, card_uid_hash, card_uid_last4, reader_id, reason
      )
      VALUES (v_attendance.id, _employee_id, auth.uid(), 'duplicate', v_hash, v_last4, BTRIM(_reader_id), 'Duplicate check-in prevented');
      RAISE EXCEPTION 'Employee already checked in today';
    END IF;

    v_status := CASE WHEN v_now::time > COALESCE(v_late_time, '09:15'::time) THEN 'late' ELSE 'present' END;

    IF FOUND THEN
      v_old_snapshot := public.attendance_edit_snapshot(v_attendance);

      UPDATE public.attendance
      SET check_in_time = v_now,
          status = v_status,
          is_late = v_status = 'late',
          work_location = COALESCE(NULLIF(work_location, ''), 'Office'),
          remarks = COALESCE(NULLIF(remarks, ''), BTRIM(_reason)),
          attendance_method = 'ADMIN_CARD_READER',
          card_uid_hash = v_hash,
          card_uid_last4 = v_last4,
          reader_id = BTRIM(_reader_id),
          created_by_admin_id = auth.uid(),
          admin_attendance_reason = BTRIM(_reason),
          is_edited = true,
          updated_at = now()
      WHERE id = v_attendance.id
      RETURNING * INTO v_new;
    ELSE
      INSERT INTO public.attendance (
        user_id,
        date,
        check_in_time,
        status,
        is_late,
        work_location,
        remarks,
        attendance_method,
        card_uid_hash,
        card_uid_last4,
        reader_id,
        created_by_admin_id,
        admin_attendance_reason,
        is_edited
      )
      VALUES (
        _employee_id,
        CURRENT_DATE,
        v_now,
        v_status,
        v_status = 'late',
        'Office',
        BTRIM(_reason),
        'ADMIN_CARD_READER',
        v_hash,
        v_last4,
        BTRIM(_reader_id),
        auth.uid(),
        BTRIM(_reason),
        true
      )
      RETURNING * INTO v_new;

      v_old_snapshot := '{}'::jsonb;
    END IF;
  ELSE
    IF NOT FOUND OR v_attendance.check_in_time IS NULL THEN
      RAISE EXCEPTION 'Employee has not checked in today';
    END IF;
    IF v_attendance.check_out_time IS NOT NULL THEN
      INSERT INTO public.card_reader_attendance_events (
        attendance_id, employee_id, admin_id, action, card_uid_hash, card_uid_last4, reader_id, reason
      )
      VALUES (v_attendance.id, _employee_id, auth.uid(), 'duplicate', v_hash, v_last4, BTRIM(_reader_id), 'Duplicate check-out prevented');
      RAISE EXCEPTION 'Attendance already completed for today';
    END IF;

    v_old_snapshot := public.attendance_edit_snapshot(v_attendance);
    v_work_hours := public.calculate_attendance_work_hours(v_attendance.check_in_time, v_now);

    UPDATE public.attendance
    SET check_out_time = v_now,
        work_hours = v_work_hours,
        is_early_checkout = v_now::time < COALESCE(v_office_end, '18:00'::time),
        attendance_method = 'ADMIN_CARD_READER',
        card_uid_hash = v_hash,
        card_uid_last4 = v_last4,
        reader_id = BTRIM(_reader_id),
        created_by_admin_id = auth.uid(),
        admin_attendance_reason = BTRIM(_reason),
        remarks = COALESCE(NULLIF(remarks, ''), BTRIM(_reason)),
        is_edited = true,
        updated_at = now()
    WHERE id = v_attendance.id
    RETURNING * INTO v_new;
  END IF;

  INSERT INTO public.attendance_audit_logs (
    attendance_id,
    employee_id,
    employee_name,
    original_value,
    updated_value,
    edited_by,
    edited_by_name,
    reason,
    source
  )
  VALUES (
    v_new.id,
    _employee_id,
    COALESCE(v_employee.full_name, 'Unknown employee'),
    v_old_snapshot,
    public.attendance_edit_snapshot(v_new) || jsonb_build_object(
      'attendance_method', 'ADMIN_CARD_READER',
      'card_uid', '****' || v_last4,
      'reader_id', BTRIM(_reader_id),
      'action', _action
    ),
    auth.uid(),
    COALESCE(v_admin_name, 'Administrator'),
    BTRIM(_reason),
    'admin_card_reader'
  );

  INSERT INTO public.card_reader_attendance_events (
    attendance_id, employee_id, admin_id, action, card_uid_hash, card_uid_last4, reader_id, reason
  )
  VALUES (
    v_new.id, _employee_id, auth.uid(), _action, v_hash, v_last4, BTRIM(_reader_id), BTRIM(_reason)
  );

  INSERT INTO public.activity_logs (user_id, action, details)
  VALUES (
    auth.uid(),
    'admin_card_reader_attendance',
    jsonb_build_object(
      'employee_id', _employee_id,
      'attendance_id', v_new.id,
      'action', _action,
      'reader_id', BTRIM(_reader_id),
      'card_uid', '****' || v_last4,
      'reason', BTRIM(_reason)
    )
  );

  RETURN jsonb_build_object(
    'status', 'success',
    'action', _action,
    'attendance', jsonb_build_object(
      'id', v_new.id,
      'date', v_new.date,
      'status', v_new.status,
      'check_in_time', v_new.check_in_time,
      'check_out_time', v_new.check_out_time,
      'work_hours', v_new.work_hours
    ),
    'employee', jsonb_build_object(
      'user_id', v_employee.user_id,
      'employee_code', v_employee.employee_code,
      'full_name', v_employee.full_name,
      'department', v_employee.department,
      'position', v_employee.position,
      'avatar_url', v_employee.avatar_url
    )
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_card_reader_audit_history()
RETURNS TABLE (
  id UUID,
  attendance_id UUID,
  employee_id UUID,
  employee_code TEXT,
  employee_name TEXT,
  admin_id UUID,
  admin_name TEXT,
  action TEXT,
  attendance_method TEXT,
  card_uid TEXT,
  reader_id TEXT,
  reader_name TEXT,
  reason TEXT,
  created_at TIMESTAMPTZ
)
LANGUAGE SQL
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    e.id,
    e.attendance_id,
    e.employee_id,
    employee.employee_code,
    COALESCE(employee.full_name, 'Unknown employee') AS employee_name,
    e.admin_id,
    COALESCE(admin.full_name, 'Administrator') AS admin_name,
    e.action,
    e.attendance_method,
    '****' || e.card_uid_last4 AS card_uid,
    e.reader_id,
    e.reader_name,
    e.reason,
    e.created_at
  FROM public.card_reader_attendance_events e
  LEFT JOIN public.profiles employee ON employee.user_id = e.employee_id
  LEFT JOIN public.profiles admin ON admin.user_id = e.admin_id
  WHERE public.is_admin_or_hr(auth.uid())
    AND e.action IN ('check_in', 'check_out', 'register_card', 'unknown_card', 'duplicate')
  ORDER BY e.created_at DESC
  LIMIT 50;
$$;

GRANT EXECUTE ON FUNCTION public.admin_card_reader_status(TEXT, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_card_reader_scan(TEXT, TEXT, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.register_employee_card(UUID, TEXT, TEXT, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_card_reader_record_attendance(UUID, TEXT, TEXT, TEXT, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_card_reader_audit_history() TO authenticated;

-- ============================================================================
-- 5. SHIFTS, CALENDAR EVENTS, HOLIDAYS, MEETINGS, SETTINGS, PROFILES & ROLES
-- ============================================================================
DROP POLICY IF EXISTS "shifts_admin_all" ON public.shifts;
CREATE POLICY "shifts_admin_all" ON public.shifts
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "employee_shifts_select" ON public.employee_shift_assignments;
CREATE POLICY "employee_shifts_select" ON public.employee_shift_assignments
  FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "employee_shifts_admin_all" ON public.employee_shift_assignments;
CREATE POLICY "employee_shifts_admin_all" ON public.employee_shift_assignments
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins manage calendar events" ON public.calendar_events;
CREATE POLICY "admins manage calendar events" ON public.calendar_events
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins manage holidays" ON public.holidays;
CREATE POLICY "admins manage holidays" ON public.holidays
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins manage meetings" ON public.meetings;
CREATE POLICY "admins manage meetings" ON public.meetings
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins update settings" ON public.settings;
CREATE POLICY "admins update settings" ON public.settings
  FOR UPDATE TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins manage notifications" ON public.notifications;
CREATE POLICY "admins manage notifications" ON public.notifications
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins view logs" ON public.activity_logs;
CREATE POLICY "admins view logs" ON public.activity_logs
  FOR SELECT TO authenticated
  USING (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "hr manager view all profiles" ON public.profiles;
CREATE POLICY "hr manager view all profiles" ON public.profiles
  FOR SELECT TO authenticated
  USING (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "hr manager update profiles" ON public.profiles;
CREATE POLICY "hr manager update profiles" ON public.profiles
  FOR UPDATE TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "hr manager view roles" ON public.user_roles;
CREATE POLICY "hr manager view roles" ON public.user_roles
  FOR SELECT TO authenticated
  USING (public.is_admin_or_hr(auth.uid()));

-- ============================================================================
-- 6. LEAVE REQUESTS, BALANCES, CONFLICTS, MODIFY & UNDO RPCs
-- ============================================================================
DROP POLICY IF EXISTS "hr manager view leave requests" ON public.leave_requests;
CREATE POLICY "hr manager view leave requests" ON public.leave_requests
  FOR SELECT TO authenticated
  USING (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "hr manager update leave requests" ON public.leave_requests;
CREATE POLICY "hr manager update leave requests" ON public.leave_requests
  FOR UPDATE TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins view all leave balances" ON public.leave_balances;
CREATE POLICY "admins view all leave balances" ON public.leave_balances
  FOR SELECT TO authenticated
  USING (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins manage leave balances" ON public.leave_balances;
CREATE POLICY "admins manage leave balances" ON public.leave_balances
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins view all leave conflict logs" ON public.leave_conflict_audit_logs;
CREATE POLICY "admins view all leave conflict logs" ON public.leave_conflict_audit_logs
  FOR SELECT TO authenticated
  USING (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins manage leave conflict logs" ON public.leave_conflict_audit_logs;
CREATE POLICY "admins manage leave conflict logs" ON public.leave_conflict_audit_logs
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

CREATE OR REPLACE FUNCTION public.approve_leave_request(p_leave_id UUID, p_admin_id UUID, p_comment TEXT)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_leave RECORD;
  v_date DATE;
  v_days_to_deduct NUMERIC := 0;
  v_default_quota NUMERIC := 24;
BEGIN
  IF p_admin_id IS DISTINCT FROM auth.uid()
     OR NOT (public.is_admin_or_hr(auth.uid()) OR public.has_permission('leaves.approve')) THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_leave FROM public.leave_requests WHERE id = p_leave_id FOR UPDATE;
  IF v_leave IS NULL THEN RAISE EXCEPTION 'Leave request not found'; END IF;
  IF v_leave.status <> 'pending' THEN RAISE EXCEPTION 'Leave request is not pending'; END IF;

  FOR v_date IN SELECT generate_series(v_leave.start_date, v_leave.end_date, '1 day'::interval)::DATE LOOP
    IF EXTRACT(ISODOW FROM v_date) NOT IN (6, 7)
      AND NOT EXISTS (SELECT 1 FROM public.holidays WHERE date = v_date AND is_active = true) THEN
      v_days_to_deduct := v_days_to_deduct + CASE WHEN v_leave.is_half_day THEN 0.5 ELSE 1 END;
    END IF;
  END LOOP;

  IF v_days_to_deduct > 0 THEN
    v_default_quota := CASE WHEN v_leave.leave_type = 'vacation' THEN 50 ELSE 24 END;
    INSERT INTO public.leave_balances (user_id, leave_type, balance, used)
    VALUES (v_leave.user_id, v_leave.leave_type, v_default_quota, v_days_to_deduct)
    ON CONFLICT (user_id, leave_type) DO UPDATE
    SET balance = GREATEST(public.leave_balances.balance, v_default_quota),
        used = public.leave_balances.used + v_days_to_deduct;
  END IF;

  UPDATE public.leave_requests
  SET status = 'approved', admin_comment = p_comment, reviewed_by = auth.uid(), updated_at = now()
  WHERE id = p_leave_id;

  FOR v_date IN SELECT generate_series(v_leave.start_date, v_leave.end_date, '1 day'::interval)::DATE LOOP
    INSERT INTO public.attendance (user_id, date, status, remarks)
    VALUES (
      v_leave.user_id, v_date,
      CASE
        WHEN EXISTS (SELECT 1 FROM public.holidays WHERE date = v_date AND is_active = true) THEN 'holiday'::public.attendance_status
        WHEN EXTRACT(ISODOW FROM v_date) IN (6, 7) THEN 'weekend'::public.attendance_status
        WHEN v_leave.is_half_day THEN 'half_day'::public.attendance_status
        ELSE 'leave'::public.attendance_status
      END,
      'Approved Leave'
    )
    ON CONFLICT (user_id, date) WHERE (deleted_at IS NULL) DO UPDATE SET
      status = EXCLUDED.status,
      remarks = EXCLUDED.remarks;
  END LOOP;

  INSERT INTO public.activity_logs (user_id, action, details)
  VALUES (auth.uid(), 'approve_leave', jsonb_build_object('leave_id', p_leave_id, 'employee_id', v_leave.user_id, 'start_date', v_leave.start_date, 'end_date', v_leave.end_date));
  INSERT INTO public.notifications (user_id, title, message, type)
  VALUES (v_leave.user_id, 'Leave Approved', 'Your ' || v_leave.leave_type || ' leave from ' || v_leave.start_date || ' to ' || v_leave.end_date || ' has been approved.', 'success');
END;
$$;

CREATE OR REPLACE FUNCTION public.reject_leave_request(p_leave_id UUID, p_admin_id UUID, p_comment TEXT)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_leave RECORD;
BEGIN
  IF p_admin_id IS DISTINCT FROM auth.uid()
     OR NOT (public.is_admin_or_hr(auth.uid()) OR public.has_permission('leaves.approve')) THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_leave FROM public.leave_requests WHERE id = p_leave_id FOR UPDATE;
  IF v_leave IS NULL THEN RAISE EXCEPTION 'Leave request not found'; END IF;
  IF v_leave.status <> 'pending' THEN RAISE EXCEPTION 'Leave request is not pending'; END IF;

  UPDATE public.leave_requests
  SET status = 'rejected', admin_comment = p_comment, reviewed_by = auth.uid(), updated_at = now()
  WHERE id = p_leave_id;

  INSERT INTO public.activity_logs (user_id, action, details)
  VALUES (auth.uid(), 'reject_leave', jsonb_build_object('leave_id', p_leave_id, 'employee_id', v_leave.user_id, 'comment', p_comment));
  INSERT INTO public.notifications (user_id, title, message, type)
  VALUES (v_leave.user_id, 'Leave Rejected', 'Your ' || v_leave.leave_type || ' leave from ' || v_leave.start_date || ' to ' || v_leave.end_date || ' has been rejected.', 'warning');
END;
$$;

CREATE OR REPLACE FUNCTION public.undo_leave_approval(p_leave_id UUID, p_actor_id UUID)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_leave RECORD; v_date DATE; v_days_to_restore NUMERIC := 0;
BEGIN
  IF p_actor_id IS DISTINCT FROM auth.uid()
     OR NOT (public.is_admin_or_hr(auth.uid()) OR public.has_permission('leaves.approve')) THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_leave FROM public.leave_requests WHERE id = p_leave_id FOR UPDATE;
  IF v_leave IS NULL THEN RAISE EXCEPTION 'Leave request not found'; END IF;
  IF v_leave.status <> 'approved' THEN RAISE EXCEPTION 'Only approved leave requests can be undone'; END IF;
  IF EXISTS (SELECT 1 FROM public.leave_conflict_audit_logs WHERE leave_id = p_leave_id) THEN
    RAISE EXCEPTION 'Use Revert Action for a leave request with an attendance conflict';
  END IF;

  FOR v_date IN SELECT generate_series(v_leave.start_date, v_leave.end_date, '1 day'::interval)::DATE LOOP
    IF EXTRACT(ISODOW FROM v_date) NOT IN (6, 7)
       AND NOT EXISTS (SELECT 1 FROM public.holidays WHERE date = v_date AND is_active = true) THEN
      v_days_to_restore := v_days_to_restore + CASE WHEN v_leave.is_half_day THEN 0.5 ELSE 1 END;
    END IF;
  END LOOP;

  IF v_days_to_restore > 0 THEN
    UPDATE public.leave_balances
    SET used = GREATEST(used - v_days_to_restore, 0)
    WHERE user_id = v_leave.user_id AND leave_type = v_leave.leave_type;
  END IF;

  DELETE FROM public.attendance
  WHERE user_id = v_leave.user_id
    AND date BETWEEN v_leave.start_date AND v_leave.end_date
    AND status IN ('leave', 'holiday', 'weekend', 'half_day')
    AND remarks = 'Approved Leave';

  UPDATE public.leave_requests
  SET status = 'pending', admin_comment = NULL, reviewed_by = NULL, updated_at = now()
  WHERE id = p_leave_id;

  INSERT INTO public.activity_logs (user_id, action, details)
  VALUES (auth.uid(), 'undo_leave_approval', jsonb_build_object('leave_id', p_leave_id, 'employee_id', v_leave.user_id));
END;
$$;

CREATE OR REPLACE FUNCTION public.cancel_leave_request(p_leave_id UUID, p_user_id UUID, p_comment TEXT)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_leave RECORD;
  v_date DATE;
  v_day_of_week INT;
  v_is_holiday BOOLEAN;
  v_is_weekend BOOLEAN;
  v_days_to_restore NUMERIC := 0;
BEGIN
  SELECT * INTO v_leave FROM public.leave_requests WHERE id = p_leave_id FOR UPDATE;
  IF v_leave IS NULL THEN
    RAISE EXCEPTION 'Leave request not found';
  END IF;

  IF v_leave.user_id != auth.uid()
     AND NOT (public.is_admin_or_hr(auth.uid()) OR public.has_permission('leaves.edit') OR public.has_permission('leaves.approve')) THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  IF v_leave.status != 'approved' THEN
    RAISE EXCEPTION 'Only approved leaves can be cancelled to restore balance';
  END IF;

  FOR v_date IN
    SELECT generate_series(v_leave.start_date, v_leave.end_date, '1 day'::interval)::DATE
  LOOP
    SELECT EXISTS(SELECT 1 FROM public.holidays WHERE date = v_date AND is_active = true) INTO v_is_holiday;
    v_day_of_week := EXTRACT(ISODOW FROM v_date);
    v_is_weekend := v_day_of_week IN (6, 7);

    IF NOT v_is_holiday AND NOT v_is_weekend THEN
      v_days_to_restore := v_days_to_restore + (CASE WHEN v_leave.is_half_day THEN 0.5 ELSE 1 END);
    END IF;
  END LOOP;

  IF v_days_to_restore > 0 THEN
    UPDATE public.leave_balances
    SET used = GREATEST(used - v_days_to_restore, 0)
    WHERE user_id = v_leave.user_id AND leave_type = v_leave.leave_type;
  END IF;

  UPDATE public.leave_requests
  SET status = 'cancelled',
      admin_comment = COALESCE(admin_comment, '') || E'\nCancelled: ' || p_comment
  WHERE id = p_leave_id;

  DELETE FROM public.attendance
  WHERE user_id = v_leave.user_id
    AND date >= v_leave.start_date
    AND date <= v_leave.end_date
    AND status IN ('leave', 'half_day', 'holiday', 'weekend');

  INSERT INTO public.activity_logs (user_id, action, details)
  VALUES (auth.uid(), 'cancel_leave', jsonb_build_object('leave_id', p_leave_id, 'employee_id', v_leave.user_id, 'restored', v_days_to_restore));
END;
$$;

CREATE OR REPLACE FUNCTION public.revert_leave_conflict_resolution(
  p_leave_id UUID,
  p_admin_id UUID
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_leave RECORD;
  v_log RECORD;
  v_date DATE;
  v_day_of_week INT;
  v_is_holiday BOOLEAN;
  v_is_weekend BOOLEAN;
  v_days_to_restore NUMERIC := 0;
BEGIN
  IF p_admin_id IS DISTINCT FROM auth.uid()
     OR NOT (public.is_admin_or_hr(auth.uid()) OR public.has_permission('leaves.approve')) THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_leave FROM public.leave_requests WHERE id = p_leave_id FOR UPDATE;
  IF v_leave IS NULL THEN
    RAISE EXCEPTION 'Leave request not found';
  END IF;

  SELECT * INTO v_log FROM public.leave_conflict_audit_logs WHERE leave_id = p_leave_id ORDER BY created_at DESC LIMIT 1;
  IF v_log IS NULL THEN
    RAISE EXCEPTION 'No conflict resolution log found for this leave request';
  END IF;

  UPDATE public.leave_requests
  SET status = 'pending',
      admin_comment = NULL,
      reviewed_by = NULL,
      updated_at = now()
  WHERE id = p_leave_id;

  IF v_log.new_status = 'approved' THEN
    FOR v_date IN
      SELECT generate_series(v_leave.start_date, v_leave.end_date, '1 day'::interval)::DATE
    LOOP
      SELECT EXISTS(SELECT 1 FROM public.holidays WHERE date = v_date AND is_active = true) INTO v_is_holiday;
      v_day_of_week := EXTRACT(ISODOW FROM v_date);
      v_is_weekend := v_day_of_week IN (6, 7);

      IF NOT v_is_holiday AND NOT v_is_weekend THEN
        v_days_to_restore := v_days_to_restore + (CASE WHEN v_leave.is_half_day THEN 0.5 ELSE 1 END);
      END IF;
    END LOOP;
  ELSIF v_log.new_status = 'half_day_approved' THEN
    FOR v_date IN
      SELECT generate_series(v_leave.start_date, v_leave.end_date, '1 day'::interval)::DATE
    LOOP
      SELECT EXISTS(SELECT 1 FROM public.holidays WHERE date = v_date AND is_active = true) INTO v_is_holiday;
      v_day_of_week := EXTRACT(ISODOW FROM v_date);
      v_is_weekend := v_day_of_week IN (6, 7);

      IF NOT v_is_holiday AND NOT v_is_weekend THEN
        v_days_to_restore := v_days_to_restore + 0.5;
      END IF;
    END LOOP;
  END IF;

  IF v_days_to_restore > 0 THEN
    UPDATE public.leave_balances
    SET used = GREATEST(used - v_days_to_restore, 0)
    WHERE user_id = v_leave.user_id AND leave_type = v_leave.leave_type;
  END IF;

  IF v_log.action_performed IN ('delete_attendance_approve_leave', 'override_attendance_approve_leave') THEN
    UPDATE public.attendance
    SET deleted_at = NULL
    WHERE user_id = v_leave.user_id
      AND date >= v_leave.start_date
      AND date <= v_leave.end_date
      AND deleted_at IS NOT NULL;

    DELETE FROM public.attendance
    WHERE user_id = v_leave.user_id
      AND date >= v_leave.start_date
      AND date <= v_leave.end_date
      AND status = 'leave'
      AND deleted_at IS NULL;

  ELSIF v_log.action_performed IN ('convert_to_half_day_leave', 'convert_to_half_day') THEN
    DECLARE
      v_att_item JSONB;
    BEGIN
      FOR v_att_item IN SELECT * FROM jsonb_array_elements(v_log.attendance_details)
      LOOP
        UPDATE public.attendance
        SET status = (v_att_item->>'status')::public.attendance_status,
            remarks = 'Reverted from Half-Day'
        WHERE id = (v_att_item->>'id')::UUID;
      END LOOP;
    END;
  END IF;

  DELETE FROM public.leave_conflict_audit_logs WHERE id = v_log.id;

  INSERT INTO public.activity_logs (user_id, action, details)
  VALUES (auth.uid(), 'revert_leave_conflict_resolution', jsonb_build_object(
    'leave_id', p_leave_id,
    'employee_id', v_leave.user_id,
    'reverted_action', v_log.action_performed
  ));
END;
$$;

GRANT EXECUTE ON FUNCTION public.approve_leave_request(UUID, UUID, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.reject_leave_request(UUID, UUID, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.undo_leave_approval(UUID, UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_leave_request(UUID, UUID, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.revert_leave_conflict_resolution(UUID, UUID) TO authenticated;

-- ============================================================================
-- 7. TASKS, WORK ITEMS, COMMENTS, PROGRESS & STANDUPS
-- ============================================================================
DROP POLICY IF EXISTS "admins view all tasks" ON public.tasks;
CREATE POLICY "admins view all tasks" ON public.tasks
  FOR SELECT USING (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins manage tasks" ON public.tasks;
CREATE POLICY "admins manage tasks" ON public.tasks
  FOR ALL USING (public.is_admin_or_hr(auth.uid())) WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "assigned users update tasks via task_assignees" ON public.tasks;
CREATE POLICY "assigned users update tasks via task_assignees" ON public.tasks
  FOR UPDATE USING (
    public.is_admin_or_hr(auth.uid())
    OR EXISTS (
      SELECT 1 FROM public.task_assignees ta
      WHERE ta.task_id = tasks.id AND ta.user_id = auth.uid()
    )
    OR auth.uid() = created_by
  );

DROP POLICY IF EXISTS "admins manage task assignees" ON public.task_assignees;
CREATE POLICY "admins manage task assignees" ON public.task_assignees
  FOR ALL USING (public.is_admin_or_hr(auth.uid())) WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "users view own task assignments" ON public.task_assignees;
CREATE POLICY "users view own task assignments" ON public.task_assignees
  FOR SELECT USING (auth.uid() = user_id OR public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "view comments on accessible tasks" ON public.task_comments;
CREATE POLICY "view comments on accessible tasks" ON public.task_comments
  FOR SELECT USING (
    public.is_admin_or_hr(auth.uid()) OR EXISTS (
      SELECT 1 FROM public.tasks t WHERE t.id = task_id
        AND (t.assigned_to = auth.uid() OR t.created_by = auth.uid())
    )
  );

DROP POLICY IF EXISTS "admins insert task comments" ON public.task_comments;
CREATE POLICY "admins insert task comments" ON public.task_comments
  FOR INSERT WITH CHECK (public.is_admin_or_hr(auth.uid()) AND auth.uid() = user_id);

DROP POLICY IF EXISTS "delete own comments or admin" ON public.task_comments;
CREATE POLICY "delete own comments or admin" ON public.task_comments
  FOR DELETE USING (auth.uid() = user_id OR public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "view attachments on accessible tasks" ON public.task_attachments;
CREATE POLICY "view attachments on accessible tasks" ON public.task_attachments
  FOR SELECT USING (
    public.is_admin_or_hr(auth.uid()) OR EXISTS (
      SELECT 1 FROM public.tasks t WHERE t.id = task_id
        AND (t.assigned_to = auth.uid() OR t.created_by = auth.uid())
    )
  );

DROP POLICY IF EXISTS "delete own attachments or admin" ON public.task_attachments;
CREATE POLICY "delete own attachments or admin" ON public.task_attachments
  FOR DELETE USING (auth.uid() = user_id OR public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "view progress updates on accessible tasks" ON public.task_progress_updates;
CREATE POLICY "view progress updates on accessible tasks" ON public.task_progress_updates
  FOR SELECT USING (
    public.is_admin_or_hr(auth.uid()) OR EXISTS (
      SELECT 1 FROM public.tasks t WHERE t.id = task_id
        AND (t.assigned_to = auth.uid() OR t.created_by = auth.uid())
    ) OR EXISTS (
      SELECT 1 FROM public.task_assignees ta
      WHERE ta.task_id = task_progress_updates.task_id AND ta.user_id = auth.uid()
    )
  );

DROP POLICY IF EXISTS "insert own progress updates on accessible tasks" ON public.task_progress_updates;
CREATE POLICY "insert own progress updates on accessible tasks" ON public.task_progress_updates
  FOR INSERT WITH CHECK (
    auth.uid() = user_id AND (
      public.is_admin_or_hr(auth.uid()) OR EXISTS (
        SELECT 1 FROM public.tasks t WHERE t.id = task_id
          AND (t.assigned_to = auth.uid() OR t.created_by = auth.uid())
      ) OR EXISTS (
        SELECT 1 FROM public.task_assignees ta
        WHERE ta.task_id = task_progress_updates.task_id AND ta.user_id = auth.uid()
      )
    )
  );

DROP POLICY IF EXISTS "Admins manage work item assignees" ON public.work_item_assignees;
CREATE POLICY "Admins manage work item assignees" ON public.work_item_assignees
  FOR ALL USING (public.is_admin_or_hr(auth.uid())) WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "Users view own work item assignments" ON public.work_item_assignees;
CREATE POLICY "Users view own work item assignments" ON public.work_item_assignees
  FOR SELECT USING (auth.uid() = user_id OR public.is_admin_or_hr(auth.uid()));

CREATE OR REPLACE FUNCTION public.prevent_employee_task_field_edits()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF public.is_admin_or_hr(auth.uid()) OR public.is_task_team_lead(OLD.id, auth.uid()) THEN
    RETURN NEW;
  END IF;

  IF NEW.title IS DISTINCT FROM OLD.title
    OR NEW.description IS DISTINCT FROM OLD.description
    OR NEW.deadline IS DISTINCT FROM OLD.deadline
    OR NEW.priority IS DISTINCT FROM OLD.priority
    OR NEW.assigned_to IS DISTINCT FROM OLD.assigned_to
    OR NEW.tags IS DISTINCT FROM OLD.tags
    OR NEW.created_by IS DISTINCT FROM OLD.created_by
    OR NEW.task_complexity IS DISTINCT FROM OLD.task_complexity
  THEN
    RAISE EXCEPTION 'Employees can only update task progress';
  END IF;

  IF NEW.progress = 0 AND NEW.status IS DISTINCT FROM 'todo'::public.task_status THEN
    RAISE EXCEPTION 'To Do tasks must have 0%% progress';
  ELSIF NEW.progress BETWEEN 1 AND 99 AND NEW.status IS DISTINCT FROM 'in_progress'::public.task_status THEN
    RAISE EXCEPTION 'In Progress tasks must have 1%% to 99%% progress';
  ELSIF NEW.progress = 100 AND NEW.status IS DISTINCT FROM 'review'::public.task_status THEN
    RAISE EXCEPTION '100%% progress tasks must be pending review';
  END IF;

  IF NEW.status = 'completed'::public.task_status AND NEW.completed_at IS NULL THEN
    RAISE EXCEPTION 'Completed tasks require a completion timestamp';
  ELSIF NEW.status <> 'completed'::public.task_status AND NEW.completed_at IS NOT NULL THEN
    RAISE EXCEPTION 'Only completed tasks can have a completion timestamp';
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.prevent_employee_task_delete()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.is_admin_or_hr(auth.uid()) THEN
    RAISE EXCEPTION 'Only admins can delete tasks';
  END IF;

  RETURN OLD;
END;
$$;

-- ============================================================================
-- 8. MESSAGES / CHAT SYSTEM
-- ============================================================================
DROP POLICY IF EXISTS "chat participants view conversations" ON public.chat_conversations;
CREATE POLICY "chat participants view conversations" ON public.chat_conversations
  FOR SELECT USING (public.is_admin_or_hr(auth.uid()) OR employee_id = auth.uid());

DROP POLICY IF EXISTS "chat participants start conversations" ON public.chat_conversations;
CREATE POLICY "chat participants start conversations" ON public.chat_conversations
  FOR INSERT WITH CHECK (
    (public.is_admin_or_hr(auth.uid()) AND NOT public.is_admin_or_hr(employee_id))
    OR employee_id = auth.uid()
  );

DROP POLICY IF EXISTS "chat participants view messages" ON public.chat_messages;
CREATE POLICY "chat participants view messages" ON public.chat_messages
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM public.chat_conversations c
      WHERE c.id = conversation_id
        AND (public.is_admin_or_hr(auth.uid()) OR c.employee_id = auth.uid())
    )
  );

DROP POLICY IF EXISTS "chat participants send messages" ON public.chat_messages;
CREATE POLICY "chat participants send messages" ON public.chat_messages
  FOR INSERT WITH CHECK (
    sender_id = auth.uid()
    AND sender_is_admin = public.is_admin_or_hr(auth.uid())
    AND EXISTS (
      SELECT 1 FROM public.chat_conversations c
      WHERE c.id = conversation_id
        AND (
          (public.is_admin_or_hr(auth.uid()) AND recipient_id = c.employee_id)
          OR (c.employee_id = auth.uid() AND (recipient_id IS NULL OR public.is_admin_or_hr(recipient_id)))
        )
    )
  );

DROP POLICY IF EXISTS "chat participants update reactions" ON public.chat_messages;
CREATE POLICY "chat participants update reactions" ON public.chat_messages
  FOR UPDATE TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.chat_conversations c
      WHERE c.id = conversation_id
        AND (public.is_admin_or_hr(auth.uid()) OR c.employee_id = auth.uid())
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.chat_conversations c
      WHERE c.id = conversation_id
        AND (public.is_admin_or_hr(auth.uid()) OR c.employee_id = auth.uid())
    )
  );

DROP POLICY IF EXISTS "users view relevant chat presence" ON public.chat_presence;
CREATE POLICY "users view relevant chat presence" ON public.chat_presence
  FOR SELECT USING (
    public.is_admin_or_hr(auth.uid())
    OR user_id = auth.uid()
    OR public.is_admin_or_hr(user_id)
  );

DROP POLICY IF EXISTS "employees view admin profiles for chat" ON public.profiles;
CREATE POLICY "employees view admin profiles for chat" ON public.profiles
  FOR SELECT USING (public.is_admin_or_hr(user_id));

DROP POLICY IF EXISTS "chat participants upload attachments" ON storage.objects;
CREATE POLICY "chat participants upload attachments" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'chat-attachments'
    AND (storage.foldername(name))[2] = auth.uid()::text
    AND EXISTS (
      SELECT 1 FROM public.chat_conversations c
      WHERE c.id::text = (storage.foldername(name))[1]
        AND (public.is_admin_or_hr(auth.uid()) OR c.employee_id = auth.uid())
    )
  );

DROP POLICY IF EXISTS "chat participants view attachments" ON storage.objects;
CREATE POLICY "chat participants view attachments" ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id = 'chat-attachments'
    AND EXISTS (
      SELECT 1 FROM public.chat_conversations c
      WHERE c.id::text = (storage.foldername(name))[1]
        AND (public.is_admin_or_hr(auth.uid()) OR c.employee_id = auth.uid())
    )
  );

CREATE OR REPLACE FUNCTION public.mark_chat_messages_read(_conversation_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _employee_id UUID;
BEGIN
  SELECT employee_id INTO _employee_id
  FROM public.chat_conversations
  WHERE id = _conversation_id;

  IF _employee_id IS NULL
     OR (NOT public.is_admin_or_hr(auth.uid()) AND _employee_id <> auth.uid()) THEN
    RAISE EXCEPTION 'Not authorized for this conversation';
  END IF;

  UPDATE public.chat_messages
  SET read_at = now()
  WHERE conversation_id = _conversation_id
    AND read_at IS NULL
    AND (
      (public.is_admin_or_hr(auth.uid()) AND sender_is_admin = false)
      OR (_employee_id = auth.uid() AND sender_is_admin = true)
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.set_chat_conversation_flags(
  _conversation_id UUID,
  _pinned BOOLEAN DEFAULT NULL,
  _archived BOOLEAN DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.is_admin_or_hr(auth.uid()) THEN
    RAISE EXCEPTION 'Admin access required';
  END IF;

  UPDATE public.chat_conversations
  SET pinned_by_admin = coalesce(_pinned, pinned_by_admin),
      archived_by_admin = coalesce(_archived, archived_by_admin)
  WHERE id = _conversation_id;
END;
$$;

GRANT EXECUTE ON FUNCTION public.mark_chat_messages_read(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_chat_conversation_flags(UUID, BOOLEAN, BOOLEAN) TO authenticated;

NOTIFY pgrst, 'reload schema';
