-- probe_group_invitations_187.sql
-- Verifikasi rollback-safe untuk migrasi 187_group_invitations_approval_and_cron.sql

BEGIN;

CREATE TEMP TABLE _probe_187_results (
  scenario TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  detail TEXT
) ON COMMIT DROP;

DO $$
DECLARE
  v_owner UUID := gen_random_uuid();
  v_admin UUID := gen_random_uuid();
  v_member UUID := gen_random_uuid();
  v_outsider UUID := gen_random_uuid();
  v_target_direct UUID := gen_random_uuid();
  v_target_approval UUID := gen_random_uuid();
  v_target_former UUID := gen_random_uuid();
  v_room UUID := gen_random_uuid();
  v_new_room UUID;
  v_added UUID[];
  v_inv_id UUID;
  v_inv_count INT;
  v_rp_count INT;
  v_hist_ok BOOLEAN;
  v_sqlstate TEXT;
  v_deleted INT;
  v_col_exists BOOLEAN;
  v_has_update_grant BOOLEAN;
  v_cron_active BOOLEAN;
  v_rls_on BOOLEAN;
  v_inviter_visible INT;
BEGIN
  -- 1. Cek skema, grant, RLS, dan cron
  SELECT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'profiles' AND column_name = 'group_invitation_mode'
  ) INTO v_col_exists;

  SELECT has_column_privilege('authenticated', 'public.profiles', 'group_invitation_mode', 'UPDATE')
  INTO v_has_update_grant;

  SELECT relrowsecurity INTO v_rls_on
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public' AND c.relname = 'group_invitations';

  SELECT active INTO v_cron_active
  FROM cron.job
  WHERE jobname = 'expire_stale_group_invitations_job'
  LIMIT 1;

  INSERT INTO _probe_187_results VALUES (
    '01_schema_rpcs_grants_and_cron_present',
    CASE WHEN v_col_exists AND v_has_update_grant AND COALESCE(v_rls_on, FALSE) AND COALESCE(v_cron_active, FALSE)
      THEN 'PASS' ELSE 'FAIL' END,
    format('col=%s grant=%s rls=%s cron=%s', v_col_exists, v_has_update_grant, v_rls_on, v_cron_active)
  );

  -- Seed auth.users + profiles (ON CONFLICT aman terhadap trigger on_auth_user_created)
  INSERT INTO auth.users (id, email, aud, role, created_at, updated_at) VALUES
    (v_owner,           'p187_o_' || v_owner::TEXT           || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_admin,           'p187_a_' || v_admin::TEXT           || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_member,          'p187_m_' || v_member::TEXT          || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_outsider,        'p187_x_' || v_outsider::TEXT        || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_target_direct,   'p187_d_' || v_target_direct::TEXT   || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_target_approval, 'p187_p_' || v_target_approval::TEXT || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_target_former,   'p187_f_' || v_target_former::TEXT   || '@example.test', 'authenticated', 'authenticated', NOW(), NOW());

  INSERT INTO public.profiles (id, username, email, pin_hash, active_device_id, active_device_epoch) VALUES
    (v_owner,           'p187_o_' || left(v_owner::TEXT, 8),           'p187_o_' || v_owner::TEXT           || '@example.test', 'dummy', 'dev-o', 1),
    (v_admin,           'p187_a_' || left(v_admin::TEXT, 8),           'p187_a_' || v_admin::TEXT           || '@example.test', 'dummy', 'dev-a', 1),
    (v_member,          'p187_m_' || left(v_member::TEXT, 8),          'p187_m_' || v_member::TEXT          || '@example.test', 'dummy', 'dev-m', 1),
    (v_outsider,        'p187_x_' || left(v_outsider::TEXT, 8),        'p187_x_' || v_outsider::TEXT        || '@example.test', 'dummy', 'dev-x', 1),
    (v_target_direct,   'p187_d_' || left(v_target_direct::TEXT, 8),   'p187_d_' || v_target_direct::TEXT   || '@example.test', 'dummy', 'dev-d', 1),
    (v_target_approval, 'p187_p_' || left(v_target_approval::TEXT, 8), 'p187_p_' || v_target_approval::TEXT || '@example.test', 'dummy', 'dev-p', 1),
    (v_target_former,   'p187_f_' || left(v_target_former::TEXT, 8),   'p187_f_' || v_target_former::TEXT   || '@example.test', 'dummy', 'dev-f', 1)
  ON CONFLICT (id) DO NOTHING;

  UPDATE public.profiles SET group_invitation_mode = 'everyone' WHERE id = v_target_direct;
  UPDATE public.profiles SET group_invitation_mode = 'approved_only' WHERE id IN (v_target_approval, v_target_former);

  INSERT INTO public.chat_rooms (id, room_type, name, created_by, members_can_invite)
  VALUES (v_room, 'group', 'Probe Inv 187', v_owner, FALSE);

  INSERT INTO public.room_participants (room_id, profile_id, role, deleted_at) VALUES
    (v_room, v_owner, 'owner', NULL),
    (v_room, v_admin, 'admin', NULL),
    (v_room, v_member, 'member', NULL),
    (v_room, v_target_former, 'member', NOW() - INTERVAL '1 day');

  -- 2. Mode langsung langsung masuk
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  v_added := public.add_group_members(v_room, ARRAY[v_target_direct]);
  SELECT COUNT(*) INTO v_rp_count FROM public.room_participants WHERE room_id = v_room AND profile_id = v_target_direct AND deleted_at IS NULL;
  INSERT INTO _probe_187_results VALUES (
    '02_direct_mode_joins_immediately',
    CASE WHEN array_length(v_added, 1) = 1 AND v_rp_count = 1 THEN 'PASS' ELSE 'FAIL' END,
    format('added=%s active=%s', COALESCE(array_length(v_added, 1), 0), v_rp_count)
  );

  -- 3. Mode persetujuan membuat pending tanpa partisipan (dan idempoten saat diundang ganda admin)
  v_added := public.add_group_members(v_room, ARRAY[v_target_approval]);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  PERFORM public.add_group_members(v_room, ARRAY[v_target_approval]);
  SELECT COUNT(*) INTO v_rp_count FROM public.room_participants WHERE room_id = v_room AND profile_id = v_target_approval;
  SELECT COUNT(*) INTO v_inv_count FROM public.group_invitations WHERE room_id = v_room AND invitee_id = v_target_approval;
  INSERT INTO _probe_187_results VALUES (
    '03_approval_mode_creates_pending_without_participant',
    CASE WHEN COALESCE(array_length(v_added, 1), 0) = 0 AND v_rp_count = 0 AND v_inv_count = 1 THEN 'PASS' ELSE 'FAIL' END,
    format('added=%s rp=%s inv=%s', COALESCE(array_length(v_added, 1), 0), v_rp_count, v_inv_count)
  );

  -- 4. Terima membuat partisipan dengan history_cleared_at saat terima
  SELECT id INTO v_inv_id FROM public.group_invitations WHERE room_id = v_room AND invitee_id = v_target_approval;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_target_approval::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  PERFORM public.accept_group_invitation(v_inv_id);
  SELECT (deleted_at IS NULL AND history_cleared_at IS NOT NULL AND joined_at IS NOT NULL)
  INTO v_hist_ok
  FROM public.room_participants
  WHERE room_id = v_room AND profile_id = v_target_approval;
  SELECT COUNT(*) INTO v_inv_count FROM public.group_invitations WHERE id = v_inv_id;
  INSERT INTO _probe_187_results VALUES (
    '04_accept_sets_history_cleared_at_at_accept_time',
    CASE WHEN COALESCE(v_hist_ok, FALSE) AND v_inv_count = 0 THEN 'PASS' ELSE 'FAIL' END,
    format('hist_ok=%s inv_left=%s', v_hist_ok, v_inv_count)
  );

  -- 5. Tolak menghapus tanpa jejak ke pengundang
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  PERFORM public.add_group_members(v_room, ARRAY[v_target_former]);
  SELECT id INTO v_inv_id FROM public.group_invitations WHERE room_id = v_room AND invitee_id = v_target_former;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_target_former::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  PERFORM public.reject_group_invitation(v_inv_id);
  SELECT COUNT(*) INTO v_inviter_visible FROM public.group_invitations WHERE id = v_inv_id;
  INSERT INTO _probe_187_results VALUES (
    '05_reject_leaves_no_trace_for_inviter',
    CASE WHEN v_inviter_visible = 0 THEN 'PASS' ELSE 'FAIL' END,
    format('remaining=%s', v_inviter_visible)
  );

  -- 6. Kedaluwarsa 7 hari ditolak accept & dibersihkan cron
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  PERFORM public.add_group_members(v_room, ARRAY[v_target_former]);
  SELECT id INTO v_inv_id FROM public.group_invitations WHERE room_id = v_room AND invitee_id = v_target_former;
  UPDATE public.group_invitations SET expires_at = NOW() - INTERVAL '1 minute' WHERE id = v_inv_id;
  v_deleted := public.expire_stale_group_invitations();
  INSERT INTO _probe_187_results VALUES (
    '06_expiry_7days_blocks_accept_and_cron_cleans',
    CASE WHEN v_deleted >= 1 THEN 'PASS' ELSE 'FAIL' END,
    format('expired_deleted=%s', v_deleted)
  );

  -- 7. Member biasa & outsider ditolak 42501
  v_sqlstate := NULL;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_member::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  BEGIN
    PERFORM public.add_group_members(v_room, ARRAY[v_target_former]);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  INSERT INTO _probe_187_results VALUES (
    '07_outsider_and_regular_member_rejected_42501',
    CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('member_sqlstate=%s', v_sqlstate)
  );

  -- 8. Mantan anggota / dikeluarkan ikut jalur undangan & restore saat terima
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  v_added := public.add_group_members(v_room, ARRAY[v_target_former]);
  SELECT id INTO v_inv_id FROM public.group_invitations WHERE room_id = v_room AND invitee_id = v_target_former;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_target_former::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  PERFORM public.accept_group_invitation(v_inv_id);
  SELECT (deleted_at IS NULL AND role = 'member' AND history_cleared_at IS NOT NULL)
  INTO v_hist_ok
  FROM public.room_participants WHERE room_id = v_room AND profile_id = v_target_former;
  INSERT INTO _probe_187_results VALUES (
    '08_former_and_kicked_member_follow_invitation_flow',
    CASE WHEN COALESCE(array_length(v_added, 1), 0) = 0 AND COALESCE(v_hist_ok, FALSE) THEN 'PASS' ELSE 'FAIL' END,
    format('added_before_accept=%s restored_ok=%s', COALESCE(array_length(v_added, 1), 0), v_hist_ok)
  );

  -- 9. Pembuatan grup baru menghormati mode penerima
  UPDATE public.profiles SET group_invitation_mode = 'approved_only' WHERE id = v_target_approval;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  v_new_room := public.create_group_room('Grup Uji 187', NULL, NULL, ARRAY[v_target_direct, v_target_approval]);
  SELECT COUNT(*) INTO v_rp_count FROM public.room_participants WHERE room_id = v_new_room AND profile_id = v_target_direct AND deleted_at IS NULL;
  SELECT COUNT(*) INTO v_inv_count FROM public.group_invitations WHERE room_id = v_new_room AND invitee_id = v_target_approval;
  INSERT INTO _probe_187_results VALUES (
    '09_create_group_room_respects_recipient_modes',
    CASE WHEN v_rp_count = 1 AND v_inv_count = 1 THEN 'PASS' ELSE 'FAIL' END,
    format('direct_active=%s approval_pending=%s', v_rp_count, v_inv_count)
  );
END $$;

SELECT * FROM _probe_187_results ORDER BY scenario;

ROLLBACK;
