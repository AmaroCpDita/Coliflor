-- ============================================================
-- Coliflor — Migration v037: Unlimited Streak Recoveries
-- ============================================================
-- Removes the 10-per-month cap in use_streak_recovery while keeping
-- all other protections (7-day window, own-photo rule, persistent
-- streak_start_date calculation, and monthly usage counter).
-- ============================================================

CREATE OR REPLACE FUNCTION public.use_streak_recovery(
  p_couple_id UUID,
  p_date DATE
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_today DATE := get_today_santiago();
  v_current_month DATE := date_trunc('month', v_today)::DATE;
  v_couple couples%ROWTYPE;
  v_last_day DATE;
  v_first_day DATE;
  v_day DATE;
  v_streak INT := 0;
BEGIN
  -- Lock the couple row
  SELECT * INTO v_couple
  FROM couples
  WHERE id = p_couple_id AND v_user_id IN (user1_id, user2_id)
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;

  IF p_date IS NULL OR p_date < v_today - 7 OR p_date >= v_today THEN
    RAISE EXCEPTION 'Can only recover a date from the last seven days';
  END IF;

  IF EXISTS (
    SELECT 1 FROM streak_recoveries
    WHERE couple_id = p_couple_id AND recovered_date = p_date
  ) THEN
    RAISE EXCEPTION 'Day already recovered';
  END IF;

  IF (
    SELECT count(DISTINCT user_id) FROM streak_photos
    WHERE couple_id = p_couple_id AND photo_date = p_date
  ) = 2 THEN
    RAISE EXCEPTION 'Day already complete';
  END IF;

  -- Reset monthly counter if month changed (tracked for stats only, no limit)
  IF v_couple.recoveries_reset_month IS NULL OR v_couple.recoveries_reset_month < v_current_month THEN
    v_couple.recoveries_used := 0;
  END IF;

  INSERT INTO streak_recoveries (couple_id, recovered_date, used_by)
  VALUES (p_couple_id, p_date, v_user_id);

  -- Determine the last day of the active streak
  v_last_day := v_today;
  IF NOT EXISTS (
    SELECT 1 FROM streak_recoveries
    WHERE couple_id = p_couple_id AND recovered_date = v_last_day
  ) AND (
    SELECT count(DISTINCT user_id) FROM streak_photos
    WHERE couple_id = p_couple_id AND photo_date = v_last_day
  ) < 2 THEN
    v_last_day := v_today - 1;
  END IF;

  -- Determine the earliest retained day with evidence
  SELECT min(day) INTO v_first_day FROM (
    SELECT min(photo_date) AS day FROM public.streak_photos WHERE couple_id = p_couple_id
    UNION ALL
    SELECT min(recovered_date) AS day FROM public.streak_recoveries WHERE couple_id = p_couple_id
  ) evidence;

  IF v_first_day IS NULL THEN
    v_first_day := v_last_day;
  END IF;

  -- Never check before streak_start_date if configured
  IF v_couple.streak_start_date IS NOT NULL AND v_couple.streak_start_date > v_first_day THEN
    v_first_day := v_couple.streak_start_date;
  END IF;

  -- Walk backwards through complete or recovered dates
  v_day := v_last_day;
  WHILE v_day >= v_first_day LOOP
    IF NOT EXISTS (
      SELECT 1 FROM streak_recoveries
      WHERE couple_id = p_couple_id AND recovered_date = v_day
    ) AND (
      SELECT count(DISTINCT user_id) FROM streak_photos
      WHERE couple_id = p_couple_id AND photo_date = v_day
    ) < 2 THEN
      EXIT;
    END IF;
    v_streak := v_streak + 1;
    v_day := v_day - 1;
  END LOOP;

  -- If continuous all the way to the earliest retained day (v_day < v_first_day)
  IF v_day < v_first_day THEN
    IF v_couple.streak_start_date IS NOT NULL AND v_couple.streak_start_date <= v_last_day THEN
      v_streak := (v_last_day - v_couple.streak_start_date + 1);
    ELSE
      v_streak := GREATEST(v_streak, v_couple.current_streak + 1, v_couple.max_streak);
    END IF;
  END IF;

  UPDATE couples
  SET recoveries_used = v_couple.recoveries_used + 1,
      recoveries_reset_month = v_current_month,
      current_streak = v_streak,
      max_streak = GREATEST(max_streak, v_streak),
      streak_start_date = COALESCE(streak_start_date, v_last_day - v_streak + 1)
  WHERE id = p_couple_id;

  RETURN jsonb_build_object(
    'success', true,
    'unlimited', true,
    'recoveries_used', v_couple.recoveries_used + 1,
    'recoveries_remaining', 999
  );
END;
$$;

REVOKE ALL ON FUNCTION public.use_streak_recovery(UUID, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.use_streak_recovery(UUID, DATE) TO authenticated;

-- Allow uploading OR replacing a photo on any past recovered/completed day
CREATE OR REPLACE FUNCTION public.register_recovery_photo(
  p_couple_id UUID,
  p_storage_path TEXT,
  p_photo_date DATE
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_today DATE := get_today_santiago();
  v_photo_id UUID;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM couples
    WHERE id = p_couple_id AND (user1_id = v_user_id OR user2_id = v_user_id)
  ) THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;

  IF p_photo_date >= v_today THEN
    RAISE EXCEPTION 'Cannot upload recovery photo for today or future dates';
  END IF;

  INSERT INTO streak_photos (couple_id, user_id, photo_date, storage_path)
  VALUES (p_couple_id, v_user_id, p_photo_date, p_storage_path)
  ON CONFLICT (couple_id, user_id, photo_date)
  DO UPDATE SET
    storage_path = EXCLUDED.storage_path,
    uploaded_at = NOW()
  RETURNING id INTO v_photo_id;

  RETURN jsonb_build_object(
    'photo_id', v_photo_id,
    'photo_date', p_photo_date
  );
END;
$$;

REVOKE ALL ON FUNCTION public.register_recovery_photo(UUID, TEXT, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.register_recovery_photo(UUID, TEXT, DATE) TO authenticated;

NOTIFY pgrst, 'reload schema';
