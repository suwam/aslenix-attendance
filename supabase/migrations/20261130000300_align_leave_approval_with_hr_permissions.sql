-- The HR portal is permission-based. Keep leave RPC authorization aligned with
-- the `leaves.approve` permission instead of requiring a second role-only
-- check that can reject a permitted HR user.
CREATE OR REPLACE FUNCTION public.approve_leave_request(p_leave_id UUID, p_admin_id UUID, p_comment TEXT)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_leave RECORD;
  v_date DATE;
  v_days_to_deduct NUMERIC := 0;
  v_default_quota NUMERIC := 24;
BEGIN
  IF p_admin_id IS DISTINCT FROM auth.uid() OR NOT public.has_permission('leaves.approve') THEN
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
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_leave RECORD;
BEGIN
  IF p_admin_id IS DISTINCT FROM auth.uid() OR NOT public.has_permission('leaves.approve') THEN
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

-- Keep the quick undo action on the same permission model.
CREATE OR REPLACE FUNCTION public.undo_leave_approval(p_leave_id UUID, p_actor_id UUID)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_leave RECORD; v_date DATE; v_days_to_restore NUMERIC := 0;
BEGIN
  IF p_actor_id IS DISTINCT FROM auth.uid() OR NOT public.has_permission('leaves.approve') THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  SELECT * INTO v_leave FROM public.leave_requests WHERE id = p_leave_id FOR UPDATE;
  IF v_leave IS NULL THEN RAISE EXCEPTION 'Leave request not found'; END IF;
  IF v_leave.status <> 'approved' THEN RAISE EXCEPTION 'Only approved leave requests can be undone'; END IF;
  IF EXISTS (SELECT 1 FROM public.leave_conflict_audit_logs WHERE leave_id = p_leave_id) THEN RAISE EXCEPTION 'Use Revert Action for a leave request with an attendance conflict'; END IF;
  FOR v_date IN SELECT generate_series(v_leave.start_date, v_leave.end_date, '1 day'::interval)::DATE LOOP
    IF EXTRACT(ISODOW FROM v_date) NOT IN (6, 7) AND NOT EXISTS (SELECT 1 FROM public.holidays WHERE date = v_date AND is_active = true) THEN
      v_days_to_restore := v_days_to_restore + CASE WHEN v_leave.is_half_day THEN 0.5 ELSE 1 END;
    END IF;
  END LOOP;
  IF v_days_to_restore > 0 THEN UPDATE public.leave_balances SET used = GREATEST(used - v_days_to_restore, 0) WHERE user_id = v_leave.user_id AND leave_type = v_leave.leave_type; END IF;
  DELETE FROM public.attendance WHERE user_id = v_leave.user_id AND date BETWEEN v_leave.start_date AND v_leave.end_date AND status IN ('leave', 'holiday', 'weekend', 'half_day') AND remarks = 'Approved Leave';
  UPDATE public.leave_requests SET status = 'pending', admin_comment = NULL, reviewed_by = NULL, updated_at = now() WHERE id = p_leave_id;
  INSERT INTO public.activity_logs (user_id, action, details) VALUES (auth.uid(), 'undo_leave_approval', jsonb_build_object('leave_id', p_leave_id, 'employee_id', v_leave.user_id));
END;
$$;

GRANT EXECUTE ON FUNCTION public.approve_leave_request(UUID, UUID, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.reject_leave_request(UUID, UUID, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.undo_leave_approval(UUID, UUID) TO authenticated;
NOTIFY pgrst, 'reload schema';
