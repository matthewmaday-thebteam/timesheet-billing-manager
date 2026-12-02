# ClickUp removed-members fix (migrations 141–142 + sync-clickup-timesheets): deploy runbook

Production billing system. Apply by hand through the Supabase Management API / SQL editor as `postgres`
(this project does not use `supabase db push`). One migration per request.

## 0. Before you start
- Window away from the hourly syncs (Clockify `:00`, ClickUp `:30`) and the 04:20 reconcile: start at about `:10` or `:40`.
- Local suite green: `SCHEMA_TEMPLATE=bl_schema supabase/tests/clickup-cleanup/run.sh` and
  `deno test --no-lock supabase/functions/sync-clickup-timesheets/userFetch.test.ts`.

## 1. Migration 141 (user-scoped cleanup overload)
Adds `cleanup_stale_timesheet_entries(text, date, date, uuid, text[])`. The 4-arg function is untouched, so the
currently deployed ClickUp and Clockify functions behave exactly as before.
```sql
SELECT oid::regprocedure, proacl FROM pg_proc WHERE proname = 'cleanup_stale_timesheet_entries';
-- expect 2 rows; 5-arg ACL = {postgres=X/postgres,service_role=X/postgres}; 4-arg ACL unchanged
```

## 2. Migration 142 (carryover ceiling 744 -> 10000)
Must be live before the function restores the removed hours, otherwise NeoCurrency 2026-11 recalculation fails
on `chk_carryover_reasonable` (recalc_failed alert, summary stays stale).
```sql
SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'chk_carryover_reasonable';
-- CHECK ((carryover_hours <= (10000)::numeric))
```

## 3. Deploy sync-clickup-timesheets
Deploy `index.ts` + `userFetch.ts` (the test file is not needed at runtime). After the next `:30` run:
```sql
SELECT summary->'fetch'->>'current_members', summary->'fetch'->>'former_members_added',
       summary->'fetch'->>'users_fetched', summary->'cleanup'
  FROM sync_runs WHERE sync_type = 'clickup_timesheets' ORDER BY started_at DESC LIMIT 1;
-- former_members_added >= 5; cleanup.action = cleanup_executed with scoped_user_count
SELECT user_id, COUNT(*), SUM(total_minutes) / 60.0 AS hours FROM timesheet_daily_rollups
 WHERE clockify_workspace_id = '90151498763' AND work_date >= '2026-11-17'
   AND user_id IN ('100639082','100639076','230631040','100639078','100639081') GROUP BY 1;
SELECT reason, outcome, COUNT(*) FROM recalculation_queue WHERE processed_at > NOW() - INTERVAL '2 hours' GROUP BY 1, 2;
```

## 4. Rollback (function first, then 142 -> 141)
1. Redeploy the previous `sync-clickup-timesheets` (origin/main 6b5863c).
2. `rollbacks/142_raise_carryover_sanity_limit_rollback.sql`: refuses while any carryover row exceeds 744 h
   (NeoCurrency will, once restored). That is deliberate: removing those hours is a billing decision.
3. `rollbacks/141_cleanup_stale_entries_user_scoped_rollback.sql`: drops only the 5-arg overload. If the new
   function is still deployed, its cleanup fails (`cleanup_failed`, nothing deleted) until step 1 is done.
