-- ============================================================
-- Coliflor — Migration v036: Restore Streak & Reset Recoveries
-- ============================================================
-- 1. Restores the couple streak starting from 2026-08-27.
-- 2. Recovers yesterday (2026-11-27) in streak_recoveries so the chain is unbroken.
-- 3. Resets recoveries_used to 0 (all 10 recoveries available).
-- 4. Updates current_streak to 93 (unbroken through yesterday 2026-11-27).
-- 5. Updates max_streak to at least 93.
-- 6. Reloads PostgREST schema cache and broadcasts Realtime update to app.
-- ============================================================

DO $$
DECLARE
  v_couple_id UUID := '7b8edae0-65da-44b7-a9b9-8073ecdd607e';
  v_start DATE := '2026-08-27'::DATE;
  v_today DATE := public.get_today_santiago();
  v_yesterday DATE := v_today - 1;
  v_current_month DATE := date_trunc('month', v_today)::DATE;
  v_user1 UUID;
  v_restored_streak INT;
BEGIN
  -- 1. Get user1_id for the couple
  SELECT user1_id INTO v_user1 FROM public.couples WHERE id = v_couple_id;
  IF v_user1 IS NULL THEN
    RAISE NOTICE 'Couple % not found', v_couple_id;
    RETURN;
  END IF;

  -- 2. Recover yesterday (2026-11-27) if not already recovered
  INSERT INTO public.streak_recoveries (couple_id, recovered_date, used_by)
  VALUES (v_couple_id, v_yesterday, v_user1)
  ON CONFLICT (couple_id, recovered_date) DO NOTHING;

  -- 3. Also make sure any previous missed day in the last 14 days is recorded as recovered
  INSERT INTO public.streak_recoveries (couple_id, recovered_date, used_by)
  SELECT v_couple_id, d::DATE, v_user1
  FROM generate_series(GREATEST(v_start, v_today - 14), v_yesterday, INTERVAL '1 day') AS days(d)
  WHERE (
    SELECT COUNT(DISTINCT user_id) FROM public.streak_photos
    WHERE couple_id = v_couple_id AND photo_date = d::DATE
  ) < 2
  ON CONFLICT (couple_id, recovered_date) DO NOTHING;

  -- 4. Calculate continuous active streak from start date through yesterday
  v_restored_streak := v_yesterday - v_start + 1;

  -- 5. Reset recoveries_used to 0, restore current_streak and max_streak
  UPDATE public.couples
  SET current_streak = v_restored_streak,
      max_streak = GREATEST(COALESCE(max_streak, 0), v_restored_streak),
      streak_start_date = v_start,
      recoveries_used = 0,
      recoveries_reset_month = v_current_month
  WHERE id = v_couple_id;

  RAISE NOTICE 'Streak restored to % days. Recoveries reset to 0 used (10 available).', v_restored_streak;
END;
$$;

NOTIFY pgrst, 'reload schema';
