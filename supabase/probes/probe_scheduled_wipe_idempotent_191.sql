-- probe_scheduled_wipe_idempotent_191.sql
-- Verifikasi rollback-safe untuk migrasi 191_harden_execute_room_scheduled_wipe_idempotent.sql

BEGIN;

CREATE TEMP TABLE _probe_191_results (
  scenario TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  detail TEXT
) ON COMMIT DROP;

DO $$
DECLARE
  v_user UUID := gen_random_uuid();
  v_hold_user UUID := gen_random_uuid();
  v_room_daily UUID := gen_random_uuid();
  v_room_oneshot UUID := gen_random_uuid();
  v_room_overdue UUID := gen_random_uuid();
  v_room_hold UUID := gen_random_uuid();
  v_target_1 TIMESTAMPTZ := now() - INTERVAL '5 minutes';
  v_target_overdue TIMESTAMPTZ := now() - INTERVAL '2 days 5 minutes';
  v_target_after_1 TIMESTAMPTZ;
  v_target_after_2 TIMESTAMPTZ;
  v_target_after_3 TIMESTAMPTZ;
  v_del_1 INT;
  v_del_2 INT;
  v_del_3 INT;
  v_new_msg_count INT;
  v_mode_after TEXT;
  v_err TEXT;
BEGIN
  -- Seed auth.users + profiles (ON CONFLICT aman terhadap trigger on_auth_user_created)
  INSERT INTO auth.users (id, email, aud, role, created_at, updated_at) VALUES
    (v_user,      'p191_u_' || v_user::TEXT      || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_hold_user, 'p191_h_' || v_hold_user::TEXT || '@example.test', 'authenticated', 'authenticated', NOW(), NOW());

  INSERT INTO public.profiles (id, username, email, pin_hash, active_device_id, active_device_epoch) VALUES
    (v_user,      'p191_u_' || left(v_user::TEXT, 8),      'p191_u_' || v_user::TEXT      || '@example.test', 'dummy', 'dev-u', 1),
    (v_hold_user, 'p191_h_' || left(v_hold_user::TEXT, 8), 'p191_h_' || v_hold_user::TEXT || '@example.test', 'dummy', 'dev-h', 1)
  ON CONFLICT (id) DO NOTHING;

  UPDATE public.profiles SET legal_hold_active = TRUE WHERE id = v_hold_user;

  -- Room daily normal
  INSERT INTO public.chat_rooms (id, room_type, name, created_by, scheduled_wipe_mode, scheduled_wipe_time, scheduled_wipe_target_at)
  VALUES (v_room_daily, 'normal', 'Probe Daily 191', v_user, 'daily', '17:00:00', v_target_1);
  INSERT INTO public.room_participants (room_id, profile_id, role) VALUES (v_room_daily, v_user, 'owner');
  INSERT INTO public.messages (room_id, sender_id, content, msg_type, created_at) VALUES
    (v_room_daily, v_user, 'Pesan lama', 'text', v_target_1 - INTERVAL '1 minute'),
    (v_room_daily, v_user, 'Pesan baru pasca target', 'text', v_target_1 + INTERVAL '1 minute');

  -- 1. Panggilan pertama saat due menghapus <= target, menjaga pesan baru, maju tepat +1 day
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_user::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  v_del_1 := public.execute_room_scheduled_wipe(v_room_daily);
  SELECT scheduled_wipe_target_at INTO v_target_after_1 FROM public.chat_rooms WHERE id = v_room_daily;
  SELECT COUNT(*) INTO v_new_msg_count FROM public.messages WHERE room_id = v_room_daily;
  INSERT INTO _probe_191_results VALUES (
    '01_first_due_call_wipes_before_cutoff_and_advances_1_day',
    CASE WHEN v_del_1 = 1 AND v_new_msg_count = 1 AND v_target_after_1 = v_target_1 + INTERVAL '1 day'
      THEN 'PASS' ELSE 'FAIL' END,
    format('del=%s left=%s target_ok=%s', v_del_1, v_new_msg_count, (v_target_after_1 = v_target_1 + INTERVAL '1 day'))
  );

  -- 2. Panggilan ke-2 & ke-3 segera sesudahnya (zero leapfrog)
  v_del_2 := public.execute_room_scheduled_wipe(v_room_daily);
  SELECT scheduled_wipe_target_at INTO v_target_after_2 FROM public.chat_rooms WHERE id = v_room_daily;
  v_del_3 := public.execute_room_scheduled_wipe(v_room_daily);
  SELECT scheduled_wipe_target_at INTO v_target_after_3 FROM public.chat_rooms WHERE id = v_room_daily;
  SELECT COUNT(*) INTO v_new_msg_count FROM public.messages WHERE room_id = v_room_daily;
  INSERT INTO _probe_191_results VALUES (
    '02_repeat_calls_no_leapfrog_and_preserve_new_messages',
    CASE WHEN v_del_2 = 0 AND v_del_3 = 0 AND v_target_after_2 = v_target_after_1 AND v_target_after_3 = v_target_after_1 AND v_new_msg_count = 1
      THEN 'PASS' ELSE 'FAIL' END,
    format('del2=%s del3=%s same_target=%s left=%s', v_del_2, v_del_3, (v_target_after_3 = v_target_after_1), v_new_msg_count)
  );

  -- 3. One-shot reset ke off & panggilan ulang jadi no-op
  INSERT INTO public.chat_rooms (id, room_type, name, created_by, scheduled_wipe_mode, scheduled_wipe_time, scheduled_wipe_target_at)
  VALUES (v_room_oneshot, 'normal', 'Probe OneShot 191', v_user, 'one_shot', '17:00:00', v_target_1);
  INSERT INTO public.room_participants (room_id, profile_id, role) VALUES (v_room_oneshot, v_user, 'owner');
  INSERT INTO public.messages (room_id, sender_id, content, msg_type, created_at) VALUES
    (v_room_oneshot, v_user, 'Pesan lama', 'text', v_target_1 - INTERVAL '1 minute');
  v_del_1 := public.execute_room_scheduled_wipe(v_room_oneshot);
  SELECT scheduled_wipe_mode INTO v_mode_after FROM public.chat_rooms WHERE id = v_room_oneshot;
  INSERT INTO public.messages (room_id, sender_id, content, msg_type, created_at) VALUES
    (v_room_oneshot, v_user, 'Pesan baru', 'text', now());
  v_del_2 := public.execute_room_scheduled_wipe(v_room_oneshot);
  SELECT COUNT(*) INTO v_new_msg_count FROM public.messages WHERE room_id = v_room_oneshot;
  INSERT INTO _probe_191_results VALUES (
    '03_one_shot_resets_to_off_and_repeat_call_is_noop',
    CASE WHEN v_del_1 = 1 AND v_mode_after = 'off' AND v_del_2 = 0 AND v_new_msg_count = 1
      THEN 'PASS' ELSE 'FAIL' END,
    format('del1=%s mode=%s del2=%s left=%s', v_del_1, v_mode_after, v_del_2, v_new_msg_count)
  );

  -- 4. Daily overdue > 2 hari melompat bersih ke target masa depan terdekat (<= 24 jam)
  INSERT INTO public.chat_rooms (id, room_type, name, created_by, scheduled_wipe_mode, scheduled_wipe_time, scheduled_wipe_target_at)
  VALUES (v_room_overdue, 'normal', 'Probe Overdue 191', v_user, 'daily', '17:00:00', v_target_overdue);
  INSERT INTO public.room_participants (room_id, profile_id, role) VALUES (v_room_overdue, v_user, 'owner');
  PERFORM public.execute_room_scheduled_wipe(v_room_overdue);
  SELECT scheduled_wipe_target_at INTO v_target_after_1 FROM public.chat_rooms WHERE id = v_room_overdue;
  INSERT INTO _probe_191_results VALUES (
    '04_daily_overdue_multi_day_jumps_to_nearest_future_cycle',
    CASE WHEN v_target_after_1 > now() AND v_target_after_1 <= now() + INTERVAL '24 hours'
      THEN 'PASS' ELSE 'FAIL' END,
    format('next_target=%s', v_target_after_1)
  );

  -- 5. Legal Hold tetap memblokir tanpa memajukan target
  INSERT INTO public.chat_rooms (id, room_type, name, created_by, scheduled_wipe_mode, scheduled_wipe_time, scheduled_wipe_target_at)
  VALUES (v_room_hold, 'normal', 'Probe Hold 191', v_hold_user, 'daily', '17:00:00', v_target_1);
  INSERT INTO public.room_participants (room_id, profile_id, role) VALUES (v_room_hold, v_hold_user, 'owner');
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_hold_user::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  BEGIN
    PERFORM public.execute_room_scheduled_wipe(v_room_hold);
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  SELECT scheduled_wipe_target_at INTO v_target_after_1 FROM public.chat_rooms WHERE id = v_room_hold;
  INSERT INTO _probe_191_results VALUES (
    '05_legal_hold_blocks_without_advancing_target',
    CASE WHEN COALESCE(v_err, '') LIKE '%LEGAL_HOLD_BLOCKED%' AND v_target_after_1 = v_target_1
      THEN 'PASS' ELSE 'FAIL' END,
    format('err_ok=%s same_target=%s', (COALESCE(v_err, '') LIKE '%LEGAL_HOLD_BLOCKED%'), (v_target_after_1 = v_target_1))
  );
END $$;

SELECT * FROM _probe_191_results ORDER BY scenario;

ROLLBACK;
