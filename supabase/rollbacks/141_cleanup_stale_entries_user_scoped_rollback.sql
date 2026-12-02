-- ============================================================================
-- Rollback for migration 141: user-scoped cleanup_stale_timesheet_entries
-- ============================================================================
-- Drops only the 5-argument overload. The 4-argument function was never
-- changed by 141 and is left exactly as it is.
--
-- ORDER: FIRST pause the ClickUp sync cron job (`sync-clickup-timesheets`,
-- jobid 11): SELECT cron.alter_job(11, active := false);
-- With the new function still deployed but not running, nothing calls the
-- 5-arg overload; if it did run, its cleanup RPC would fail (cleanup_failed,
-- nothing deleted).
--
-- WARNING: NEVER run the old sync-clickup-timesheets (origin/main 6b5863c)
-- again once the removed users' rows are back. It fetches only current team
-- members and its 4-arg cleanup deletes every other in-window row, so its next
-- :30 run would delete the restored hours again.
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '5s';

DROP FUNCTION IF EXISTS public.cleanup_stale_timesheet_entries(TEXT, DATE, DATE, UUID, TEXT[]);

NOTIFY pgrst, 'reload schema';

COMMIT;
