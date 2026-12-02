-- ============================================================================
-- Migration 142: raise project_carryover_hours sanity limit 744 -> 10000
-- ============================================================================
-- Purpose:
--   chk_carryover_reasonable (migration 028) caps a carryover row at 744 h
--   (one month of 24x7). NeoCurrency's November carryover-out is 762.20 h once
--   the hours removed by the 2026-12-01/02 ClickUp cleanup are restored
--   (mass layoff, monthly cap reduced). The owner ruled (2026-12-02) that those
--   hours must be kept, so recalculate_project_month must be able to store it;
--   today it fails with 23514.
--
--   The constraint is re-added with a 10000 h ceiling: still a sanity check
--   against runaway values, no longer a business limit. Same name, so nothing
--   that references it by name changes. No other constraint or function caps
--   carryover at 744 (the billing-limit 744 caps were dropped in 055).
--
--   ADD CONSTRAINT validates existing rows under an ACCESS EXCLUSIVE lock on
--   project_carryover_hours (small table; every existing row is <= 744 and
--   therefore valid). lock_timeout makes a busy table fail fast.
--
-- APPLICATION NOTE: This project does NOT use `supabase db push`. Applied via the
-- Supabase Management API. Idempotent (DROP CONSTRAINT IF EXISTS / ADD).
-- Rollback: supabase/rollbacks/142_raise_carryover_sanity_limit_rollback.sql
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '2s';

ALTER TABLE public.project_carryover_hours DROP CONSTRAINT IF EXISTS chk_carryover_reasonable;
ALTER TABLE public.project_carryover_hours
    ADD CONSTRAINT chk_carryover_reasonable CHECK (carryover_hours <= 10000);

COMMIT;
