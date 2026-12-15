-- ============================================================================
-- MEKAAR Migration 159: 7-Day Expiry for Chat Requests
-- ============================================================================
-- Semua permintaan obrolan berstatus 'pending' kedaluwarsa setelah 7 hari
-- sejak created_at agar permintaan sungguhan dan pending semu identik.

DO $$
DECLARE
  v_conname text;
BEGIN
  SELECT c.conname INTO v_conname
  FROM pg_constraint c
  JOIN pg_class t ON c.conrelid = t.oid
  JOIN pg_namespace n ON t.relnamespace = n.oid
  WHERE n.nspname = 'public'
    AND t.relname = 'chat_requests'
    AND c.contype = 'c'
    AND pg_get_constraintdef(c.oid) ILIKE '%status%';

  IF v_conname IS NOT NULL THEN
    EXECUTE format('ALTER TABLE public.chat_requests DROP CONSTRAINT %I', v_conname);
  END IF;
END $$;

ALTER TABLE public.chat_requests
  ADD CONSTRAINT chat_requests_status_check
  CHECK (status IN ('pending', 'accepted', 'rejected', 'blocked', 'expired'));

CREATE INDEX IF NOT EXISTS idx_chat_requests_status_created_at
  ON public.chat_requests (status, created_at);

CREATE OR REPLACE FUNCTION public.expire_stale_chat_requests()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_updated integer;
BEGIN
  UPDATE public.chat_requests
  SET status = 'expired',
      updated_at = NOW()
  WHERE status = 'pending'
    AND created_at <= NOW() - INTERVAL '7 days';

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated;
END;
$$;

REVOKE ALL ON FUNCTION public.expire_stale_chat_requests() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.expire_stale_chat_requests() TO service_role;
