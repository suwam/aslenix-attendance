-- Leave approval creates an attendance row with status = 'leave'.  That row is
-- an administrative record, not a GPS check-in, so it must not be validated as
-- a physical attendance event.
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
  IF public.is_admin(auth.uid()) THEN
    RETURN NEW;
  END IF;

  -- Status-only records (approved leave, holidays, weekends, etc.) do not
  -- represent an employee marking attendance and therefore need no location.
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
