-- ============================================================================
-- Rollback for migration 141: user-scoped cleanup_stale_timesheet_entries
-- ============================================================================
-- Drops only the 5-argument overload. The 4-argument function was never
-- changed by 141 and is left exactly as it is.
--
-- ORDER: roll back (redeploy) sync-clickup-timesheets to the 4-arg version
-- FIRST. If the new function is still deployed when this runs, its cleanup RPC
-- fails (logged as cleanup_failed, nothing deleted) until it is rolled back.
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '5s';

DROP FUNCTION IF EXISTS public.cleanup_stale_timesheet_entries(TEXT, DATE, DATE, UUID, TEXT[]);

NOTIFY pgrst, 'reload schema';

COMMIT;
