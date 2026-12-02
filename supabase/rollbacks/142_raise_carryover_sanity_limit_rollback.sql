-- ============================================================================
-- Rollback for migration 142: restore chk_carryover_reasonable at 744
-- ============================================================================
-- Restores the live pre-142 definition (pg_get_constraintdef on 2026-12-02:
-- CHECK ((carryover_hours <= (744)::numeric))).
--
-- Refuses to run while any carryover row exceeds 744 h (e.g. NeoCurrency's
-- 762.20 h after the restore): re-adding the 744 cap would fail validation
-- anyway, and removing such rows is a billing decision, not a rollback step.
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
DECLARE
    v_over TEXT;
BEGIN
    SELECT STRING_AGG(project_id || ' ' || source_month || '->' || carryover_month || ' = ' || carryover_hours, '; ')
      INTO v_over
      FROM public.project_carryover_hours
     WHERE carryover_hours > 744;
    IF v_over IS NOT NULL THEN
        RAISE EXCEPTION 'Cannot restore the 744 h carryover cap: rows above it exist: %', v_over;
    END IF;
END $$;

ALTER TABLE public.project_carryover_hours DROP CONSTRAINT IF EXISTS chk_carryover_reasonable;
ALTER TABLE public.project_carryover_hours
    ADD CONSTRAINT chk_carryover_reasonable CHECK (carryover_hours <= (744)::numeric);

COMMIT;
