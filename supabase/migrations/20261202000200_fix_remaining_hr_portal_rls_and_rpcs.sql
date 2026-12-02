-- Migration: Fix remaining HR portal RLS policies and leave conflict RPC authorization
-- Ensures HR Manager (and any user with leaves.approve) can resolve leave conflicts,
-- and aligns standup reports, weekly feedback, achievements, awards, and mood logs with is_admin_or_hr.

-- 1. Leave conflict resolution RPC aligned with is_admin_or_hr + leaves.approve
CREATE OR REPLACE FUNCTION public.resolve_leave_attendance_conflict(
  p_leave_id UUID,
  p_admin_id UUID,
  p_action TEXT,
  p_comment TEXT,
  p_reason TEXT
)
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
  v_days_to_deduct NUMERIC := 0;
  v_admin_name TEXT;
  v_employee_name TEXT;
  v_attendance_snapshots JSONB;
  v_default_quota NUMERIC := 24;
BEGIN
  IF p_admin_id IS DISTINCT FROM auth.uid()
     OR NOT (public.is_admin_or_hr(auth.uid()) OR public.has_permission('leaves.approve')) THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_leave FROM public.leave_requests WHERE id = p_leave_id FOR UPDATE;
  IF v_leave IS NULL THEN
    RAISE EXCEPTION 'Leave request not found';
  END IF;

  IF v_leave.status != 'pending' THEN
    RAISE EXCEPTION 'Leave request is not pending';
  END IF;

  SELECT full_name INTO v_admin_name FROM public.profiles WHERE user_id = auth.uid();
  SELECT full_name INTO v_employee_name FROM public.profiles WHERE user_id = v_leave.user_id;

  SELECT jsonb_agg(to_jsonb(a)) INTO v_attendance_snapshots
  FROM public.attendance a
  WHERE a.user_id = v_leave.user_id
    AND a.date >= v_leave.start_date
    AND a.date <= v_leave.end_date
    AND a.deleted_at IS NULL;

  v_default_quota := CASE WHEN v_leave.leave_type = 'vacation' THEN 50 ELSE 24 END;

  IF p_action = 'keep_attendance_reject_leave' THEN
    UPDATE public.leave_requests
    SET status = 'rejected',
        admin_comment = p_comment,
        reviewed_by = auth.uid(),
        updated_at = now()
    WHERE id = p_leave_id;

    INSERT INTO public.leave_conflict_audit_logs (
      leave_id, action_performed, performed_by, performed_by_name,
      previous_status, new_status, reason, attendance_details
    ) VALUES (
      p_leave_id, p_action, auth.uid(), COALESCE(v_admin_name, 'Admin'),
      'pending', 'rejected', p_reason, v_attendance_snapshots
    );

    INSERT INTO public.activity_logs (user_id, action, details)
    VALUES (auth.uid(), 'reject_leave_conflict', jsonb_build_object(
      'leave_id', p_leave_id,
      'employee_id', v_leave.user_id,
      'reason', p_reason
    ));

    INSERT INTO public.notifications (user_id, title, message, type)
    VALUES (v_leave.user_id, 'Leave Request Rejected', 'Your leave request was rejected due to existing attendance records.', 'info');

  ELSIF p_action = 'override_attendance_approve_leave' THEN
    FOR v_date IN
      SELECT generate_series(v_leave.start_date, v_leave.end_date, '1 day'::interval)::DATE
    LOOP
      SELECT EXISTS(SELECT 1 FROM public.holidays WHERE date = v_date AND is_active = true) INTO v_is_holiday;
      v_day_of_week := EXTRACT(ISODOW FROM v_date);
      v_is_weekend := v_day_of_week IN (6, 7);

      IF NOT v_is_holiday AND NOT v_is_weekend THEN
        v_days_to_deduct := v_days_to_deduct + (CASE WHEN v_leave.is_half_day THEN 0.5 ELSE 1 END);
      END IF;
    END LOOP;

    IF v_days_to_deduct > 0 THEN
      INSERT INTO public.leave_balances (user_id, leave_type, balance, used)
      VALUES (v_leave.user_id, v_leave.leave_type, v_default_quota, v_days_to_deduct)
      ON CONFLICT (user_id, leave_type) DO UPDATE
      SET balance = GREATEST(public.leave_balances.balance, v_default_quota),
          used = public.leave_balances.used + v_days_to_deduct;
    END IF;

    UPDATE public.attendance
    SET deleted_at = now()
    WHERE user_id = v_leave.user_id
      AND date >= v_leave.start_date
      AND date <= v_leave.end_date
      AND deleted_at IS NULL;

    DECLARE
      v_att_rec RECORD;
    BEGIN
      FOR v_att_rec IN
        SELECT * FROM public.attendance
        WHERE user_id = v_leave.user_id
          AND date >= v_leave.start_date
          AND date <= v_leave.end_date
          AND deleted_at IS NOT NULL
          AND deleted_at >= now() - interval '10 seconds'
      LOOP
        INSERT INTO public.attendance_audit_logs (
          attendance_id, employee_id, employee_name,
          original_value, updated_value, edited_by, edited_by_name, reason, source
        ) VALUES (
          v_att_rec.id, v_leave.user_id, COALESCE(v_employee_name, 'Employee'),
          jsonb_build_object('status', v_att_rec.status, 'deleted_at', null),
          jsonb_build_object('status', v_att_rec.status, 'deleted_at', v_att_rec.deleted_at),
          auth.uid(), COALESCE(v_admin_name, 'Admin'), p_reason, 'conflict_soft_delete'
        );
      END LOOP;
    END;

    UPDATE public.leave_requests
    SET status = 'approved',
        admin_comment = p_comment,
        reviewed_by = auth.uid(),
        updated_at = now()
    WHERE id = p_leave_id;

    FOR v_date IN
      SELECT generate_series(v_leave.start_date, v_leave.end_date, '1 day'::interval)::DATE
    LOOP
      SELECT EXISTS(SELECT 1 FROM public.holidays WHERE date = v_date AND is_active = true) INTO v_is_holiday;
      v_day_of_week := EXTRACT(ISODOW FROM v_date);
      v_is_weekend := v_day_of_week IN (6, 7);

      INSERT INTO public.attendance (user_id, date, status, remarks)
      VALUES (
        v_leave.user_id,
        v_date,
        CASE
          WHEN v_is_holiday THEN 'holiday'::public.attendance_status
          WHEN v_is_weekend THEN 'weekend'::public.attendance_status
          ELSE (CASE WHEN v_leave.is_half_day THEN 'half_day'::public.attendance_status ELSE 'leave'::public.attendance_status END)
        END,
        'Approved Leave (Overrode Attendance)'
      )
      ON CONFLICT (user_id, date) WHERE (deleted_at IS NULL) DO UPDATE SET
        status = CASE
          WHEN v_is_holiday THEN 'holiday'::public.attendance_status
          WHEN v_is_weekend THEN 'weekend'::public.attendance_status
          ELSE (CASE WHEN v_leave.is_half_day THEN 'half_day'::public.attendance_status ELSE 'leave'::public.attendance_status END)
        END,
        remarks = EXCLUDED.remarks;
    END LOOP;

    INSERT INTO public.leave_conflict_audit_logs (
      leave_id, action_performed, performed_by, performed_by_name,
      previous_status, new_status, reason, attendance_details
    ) VALUES (
      p_leave_id, p_action, auth.uid(), COALESCE(v_admin_name, 'Admin'),
      'pending', 'approved', p_reason, v_attendance_snapshots
    );

    INSERT INTO public.activity_logs (user_id, action, details)
    VALUES (auth.uid(), 'approve_leave_conflict', jsonb_build_object(
      'leave_id', p_leave_id,
      'employee_id', v_leave.user_id,
      'reason', p_reason
    ));

    INSERT INTO public.notifications (user_id, title, message, type)
    VALUES (v_leave.user_id, 'Leave Approved', 'Your ' || v_leave.leave_type || ' leave from ' || v_leave.start_date || ' to ' || v_leave.end_date || ' has been approved.', 'success');

  ELSIF p_action = 'convert_to_half_day' THEN
    v_days_to_deduct := 0;
    UPDATE public.leave_requests
    SET is_half_day = true,
        half_day_session = 'morning',
        status = 'approved',
        admin_comment = p_comment,
        reviewed_by = auth.uid(),
        updated_at = now()
    WHERE id = p_leave_id;

    FOR v_date IN
      SELECT generate_series(v_leave.start_date, v_leave.end_date, '1 day'::interval)::DATE
    LOOP
      SELECT EXISTS(SELECT 1 FROM public.holidays WHERE date = v_date AND is_active = true) INTO v_is_holiday;
      v_day_of_week := EXTRACT(ISODOW FROM v_date);
      v_is_weekend := v_day_of_week IN (6, 7);

      IF NOT v_is_holiday AND NOT v_is_weekend THEN
        v_days_to_deduct := v_days_to_deduct + 0.5;
      END IF;
    END LOOP;

    IF v_days_to_deduct > 0 THEN
      INSERT INTO public.leave_balances (user_id, leave_type, balance, used)
      VALUES (v_leave.user_id, v_leave.leave_type, v_default_quota, v_days_to_deduct)
      ON CONFLICT (user_id, leave_type) DO UPDATE
      SET balance = GREATEST(public.leave_balances.balance, v_default_quota),
          used = public.leave_balances.used + v_days_to_deduct;
    END IF;

    INSERT INTO public.leave_conflict_audit_logs (
      leave_id, action_performed, performed_by, performed_by_name,
      previous_status, new_status, reason, attendance_details
    ) VALUES (
      p_leave_id, p_action, auth.uid(), COALESCE(v_admin_name, 'Admin'),
      'pending', 'approved', p_reason, v_attendance_snapshots
    );

    INSERT INTO public.activity_logs (user_id, action, details)
    VALUES (auth.uid(), 'convert_leave_to_half_day_conflict', jsonb_build_object(
      'leave_id', p_leave_id,
      'employee_id', v_leave.user_id,
      'reason', p_reason,
      'attendance_details', v_attendance_snapshots
    ));

    INSERT INTO public.notifications (user_id, title, message, type)
    VALUES (v_leave.user_id, 'Leave Approved as Half-Day', 'Your ' || v_leave.leave_type || ' leave from ' || v_leave.start_date || ' to ' || v_leave.end_date || ' has been approved as a half-day leave.', 'success');

  ELSE
    RAISE EXCEPTION 'Invalid resolution action';
  END IF;
END;
$$;
GRANT EXECUTE ON FUNCTION public.resolve_leave_attendance_conflict(UUID, UUID, TEXT, TEXT, TEXT) TO authenticated;

-- 2. Additional HR Hub / Dashboard supporting tables
DROP POLICY IF EXISTS "admins view all standups" ON public.standups;
CREATE POLICY "admins view all standups" ON public.standups
  FOR SELECT TO authenticated
  USING (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins manage standups" ON public.standups;
CREATE POLICY "admins manage standups" ON public.standups
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "Admins have full access to daily_standup_reports" ON public.daily_standup_reports;
CREATE POLICY "Admins have full access to daily_standup_reports" ON public.daily_standup_reports
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "Admins have full access to monthly_standup_reports" ON public.monthly_standup_reports;
CREATE POLICY "Admins have full access to monthly_standup_reports" ON public.monthly_standup_reports
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins manage weekly feedback" ON public.weekly_feedback;
CREATE POLICY "admins manage weekly feedback" ON public.weekly_feedback
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins manage employee month awards" ON public.employee_month_awards;
CREATE POLICY "admins manage employee month awards" ON public.employee_month_awards
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins manage employee achievements" ON public.employee_achievements;
CREATE POLICY "admins manage employee achievements" ON public.employee_achievements
  FOR ALL TO authenticated
  USING (public.is_admin_or_hr(auth.uid()))
  WITH CHECK (public.is_admin_or_hr(auth.uid()));

DROP POLICY IF EXISTS "admins view all mood logs" ON public.mood_logs;
CREATE POLICY "admins view all mood logs" ON public.mood_logs
  FOR SELECT TO authenticated
  USING (public.is_admin_or_hr(auth.uid()));

NOTIFY pgrst, 'reload schema';
