-- ============================================================================
-- Migration 141: user-scoped cleanup_stale_timesheet_entries
-- ============================================================================
-- Purpose:
--   Incident 2026-12-01/02: cleanup_stale_timesheet_entries(text, date, date,
--   uuid) deletes EVERY row in the window not stamped by the current sync run.
--   When people were removed from the ClickUp workspace they were no longer
--   fetched, and the cleanup deleted their real worked time. The same happens
--   to any member whose individual fetch fails.
--
--   Adds an overload with a 5th parameter p_user_ids TEXT[]: only rows whose
--   user_id is in p_user_ids (the users fetched successfully in this run) can
--   be deleted. Rows of any other user, and rows with a NULL user_id, are kept.
--   NULL or empty p_user_ids deletes nothing.
--
--   The 4-argument function is NOT changed (body, ACL, comment): the deployed
--   sync-clickup-timesheets and sync-clockify-timesheets keep calling it until
--   the new ClickUp function is deployed, and Clockify keeps calling it after.
--   p_user_ids has no default, so PostgREST resolves a 4-named-arg call to the
--   old function and a 5-named-arg call to this one, unambiguously.
--
--   Deletes still go through the statement-level DELETE trigger from 136
--   (trg_enqueue_recalc_on_rollup_delete), which queues recalculation for the
--   deleted rows' project-months exactly as for the 4-arg function.
--
--   Security: SECURITY DEFINER + search_path=public like the 4-arg function.
--   EXECUTE for service_role only (the sync always uses the service-role
--   client); revoked from PUBLIC/anon/authenticated, following 138.
--
-- APPLICATION NOTE: This project does NOT use `supabase db push`. Applied via the
-- Supabase Management API. Idempotent (CREATE OR REPLACE / REVOKE / GRANT).
-- Rollback: supabase/rollbacks/141_cleanup_stale_entries_user_scoped_rollback.sql
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.cleanup_stale_timesheet_entries(
    p_workspace_id TEXT,
    p_range_start DATE,
    p_range_end DATE,
    p_sync_run_id UUID,
    p_user_ids TEXT[]
)
RETURNS TABLE (deleted_count BIGINT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
    IF p_user_ids IS NULL OR cardinality(p_user_ids) = 0 THEN
        RETURN QUERY SELECT 0::BIGINT;
        RETURN;
    END IF;

    RETURN QUERY
    WITH deleted AS (
        DELETE FROM public.timesheet_daily_rollups
        WHERE clockify_workspace_id = p_workspace_id
          AND work_date BETWEEN p_range_start AND p_range_end
          AND user_id = ANY (p_user_ids)
          AND (sync_run_id IS DISTINCT FROM p_sync_run_id)
        RETURNING 1
    )
    SELECT COUNT(*)::BIGINT FROM deleted;
END;
$function$;

REVOKE ALL ON FUNCTION public.cleanup_stale_timesheet_entries(TEXT, DATE, DATE, UUID, TEXT[])
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cleanup_stale_timesheet_entries(TEXT, DATE, DATE, UUID, TEXT[])
    TO service_role;

COMMENT ON FUNCTION public.cleanup_stale_timesheet_entries(TEXT, DATE, DATE, UUID, TEXT[]) IS
    'Deletes rows in the window not touched by the current sync run, limited to the given user_ids '
    '(users fetched successfully in this run). Other users'' rows are never deleted. Migration 141.';

NOTIFY pgrst, 'reload schema';

COMMIT;
