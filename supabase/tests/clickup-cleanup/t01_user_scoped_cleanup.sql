-- t01: cleanup_stale_timesheet_entries user scoping (migration 141), replaying
-- the 2026-12-01/02 ClickUp incident on synthetic data (shifted to 2027 so no
-- month is date-locked). No production data.
--
--   workspace 'cu' (ClickUp team), sync window 2027-11-17 .. 2027-12-31
--   cur1        current member, fetched in run R1
--   100639082   removed from the workspace (one of the five real ids)
--   fail1       current member whose fetch failed in R1
--   (NULL)      row without user_id
--   other ws    same dates, workspace 'ws'
\ir ../billing-lock/lib/assert.sql
\ir ../billing-lock/fixtures/scenario.sql

CREATE OR REPLACE FUNCTION t.cu_put(p_task TEXT, p_user TEXT, p_date DATE, p_minutes INTEGER, p_run UUID,
                                    p_ws TEXT DEFAULT 'cu')
RETURNS VOID LANGUAGE sql AS $$
    INSERT INTO timesheet_daily_rollups (clockify_workspace_id, work_date, project_id, project_name,
        user_id, user_name, task_id, task_name, total_minutes, client_id, client_name,
        rounded_minutes, sync_run_id, synced_at)
    VALUES (p_ws, p_date, 'extP1', 'Project extP1', p_user, COALESCE(p_user, 'nobody'), p_task, 'Task',
            p_minutes, 'cA', 'Client cA', p_minutes, p_run, NOW())
    ON CONFLICT (clockify_workspace_id, task_id) DO UPDATE SET
        total_minutes = EXCLUDED.total_minutes, rounded_minutes = EXCLUDED.rounded_minutes,
        sync_run_id = EXCLUDED.sync_run_id, synced_at = EXCLUDED.synced_at
$$;

CREATE OR REPLACE FUNCTION t.cu_tasks() RETURNS TEXT[]
LANGUAGE sql STABLE AS $$
    SELECT COALESCE(ARRAY_AGG(task_id ORDER BY task_id), '{}') FROM timesheet_daily_rollups
     WHERE clockify_workspace_id IN ('cu', 'ws') AND task_id LIKE 'cu-%'
$$;

-- Fixed run ids
CREATE TEMP TABLE runs AS SELECT gen_random_uuid() AS r0, gen_random_uuid() AS r1;

-- ---- State before run R1 (everything stamped by an earlier run R0) ----------
SELECT t.cu_put('cu-cur-keep',  'cur1',      '2027-11-20', 60, (SELECT r0 FROM runs));
SELECT t.cu_put('cu-cur-gone',  'cur1',      '2027-12-01', 30, (SELECT r0 FROM runs));  -- deleted in ClickUp
SELECT t.cu_put('cu-cur-old',   'cur1',      '2027-11-10', 45, (SELECT r0 FROM runs));  -- before window
SELECT t.cu_put('cu-rm-1',      '100639082', '2027-11-18', 240, (SELECT r0 FROM runs));
SELECT t.cu_put('cu-rm-2',      '100639082', '2027-12-01', 480, (SELECT r0 FROM runs));
SELECT t.cu_put('cu-rm-old',    '100639082', '2027-11-02', 300, (SELECT r0 FROM runs)); -- before window
SELECT t.cu_put('cu-fail-1',    'fail1',     '2027-11-25', 120, (SELECT r0 FROM runs));
SELECT t.cu_put('cu-null-1',    NULL,        '2027-11-26', 15, (SELECT r0 FROM runs));
SELECT t.cu_put('cu-otherws',   'cur1',      '2027-11-26', 15, (SELECT r0 FROM runs), 'ws');
SELECT t.clear_queue();

-- ---- Run R1: removed user NOT asked for (old member set), fail1 failed ------
-- Only cur1 was fetched successfully; ClickUp returned cu-cur-keep again.
SELECT t.cu_put('cu-cur-keep',  'cur1',      '2027-11-20', 60, (SELECT r1 FROM runs));

SELECT t.eq((SELECT deleted_count FROM cleanup_stale_timesheet_entries(
                 p_workspace_id => 'cu', p_range_start => '2027-11-17', p_range_end => '2027-12-31',
                 p_sync_run_id => (SELECT r1 FROM runs), p_user_ids => ARRAY['cur1'])),
            1::BIGINT, 'user-scoped cleanup deletes exactly the fetched user''s un-restamped row');
SELECT t.eq(t.cu_tasks(),
            ARRAY['cu-cur-keep', 'cu-cur-old', 'cu-fail-1', 'cu-null-1', 'cu-otherws', 'cu-rm-1', 'cu-rm-2', 'cu-rm-old'],
            'removed user (not in p_user_ids), failed user, NULL user, out-of-window and other-workspace rows survive');
SELECT t.eq(t.pending(), ARRAY['extP1:2027-12:sync_delete'],
            'the 136 DELETE trigger still queues the deleted row''s month (sync_delete)');
SELECT t.clear_queue();

-- ---- Run R2: removed user IS fetched (new behaviour) ------------------------
-- ClickUp returns cu-rm-1 again but not cu-rm-2 (deleted at source) -> cu-rm-2 goes.
UPDATE runs SET r1 = gen_random_uuid();
SELECT t.cu_put('cu-cur-keep',  'cur1',      '2027-11-20', 60, (SELECT r1 FROM runs));
SELECT t.cu_put('cu-rm-1',      '100639082', '2027-11-18', 240, (SELECT r1 FROM runs));
SELECT t.eq((SELECT deleted_count FROM cleanup_stale_timesheet_entries(
                 'cu', '2027-11-17', '2027-12-31', (SELECT r1 FROM runs), ARRAY['cur1', '100639082'])),
            1::BIGINT, 'fetched removed user: only their un-restamped in-window row is deleted');
SELECT t.eq(t.cu_tasks(),
            ARRAY['cu-cur-keep', 'cu-cur-old', 'cu-fail-1', 'cu-null-1', 'cu-otherws', 'cu-rm-1', 'cu-rm-old'],
            'cu-rm-2 deleted; fail1 still kept');
SELECT t.clear_queue();

-- ---- NULL / empty user list deletes nothing --------------------------------
SELECT t.eq((SELECT deleted_count FROM cleanup_stale_timesheet_entries(
                 'cu', '2027-11-17', '2027-12-31', gen_random_uuid(), NULL::TEXT[])),
            0::BIGINT, 'NULL p_user_ids deletes nothing');
SELECT t.eq((SELECT deleted_count FROM cleanup_stale_timesheet_entries(
                 'cu', '2027-11-17', '2027-12-31', gen_random_uuid(), '{}'::TEXT[])),
            0::BIGINT, 'empty p_user_ids deletes nothing');
SELECT t.eq(CARDINALITY(t.cu_tasks()), 7, 'row count unchanged');

-- ---- Old 4-arg signature behaves exactly as before --------------------------
-- Deletes every in-window row of the workspace not stamped by the run,
-- regardless of user (incl. fail1 and the NULL-user row).
SELECT t.eq((SELECT deleted_count FROM cleanup_stale_timesheet_entries(
                 p_workspace_id => 'cu', p_range_start => '2027-11-17', p_range_end => '2027-12-31',
                 p_sync_run_id => (SELECT r1 FROM runs))),
            2::BIGINT, '4-arg cleanup (named args, PostgREST style) still deletes all un-stamped in-window rows');
SELECT t.eq(t.cu_tasks(),
            ARRAY['cu-cur-keep', 'cu-cur-old', 'cu-otherws', 'cu-rm-1', 'cu-rm-old'],
            '4-arg cleanup removed fail1 and the NULL-user row, kept out-of-window/other-ws/stamped rows');
SELECT t.eq(t.pending(), ARRAY['extP1:2027-11:sync_delete'], '4-arg delete queues recalculation as before');

-- ---- Definitions, security, grants -----------------------------------------
SELECT t.eq((SELECT COUNT(*)::INT FROM pg_proc WHERE proname = 'cleanup_stale_timesheet_entries'), 2,
            'both overloads exist');
SELECT t.ok((SELECT prosecdef AND proconfig = ARRAY['search_path=public']
               FROM pg_proc WHERE oid = 'public.cleanup_stale_timesheet_entries(text,date,date,uuid,text[])'::regprocedure),
            '5-arg: SECURITY DEFINER, search_path=public');
SELECT t.ok(has_function_privilege('service_role', 'public.cleanup_stale_timesheet_entries(text,date,date,uuid,text[])', 'EXECUTE'),
            '5-arg: service_role can execute');
SELECT t.ok(NOT has_function_privilege('anon', 'public.cleanup_stale_timesheet_entries(text,date,date,uuid,text[])', 'EXECUTE')
        AND NOT has_function_privilege('authenticated', 'public.cleanup_stale_timesheet_entries(text,date,date,uuid,text[])', 'EXECUTE'),
            '5-arg: anon/authenticated (and PUBLIC) cannot execute');
-- 4-arg: definition and ACL untouched by 141 (values as live on 2026-12-02)
SELECT t.ok((SELECT prosecdef AND proconfig = ARRAY['search_path=public']
                AND prosrc LIKE '%sync_run_id IS DISTINCT FROM p_sync_run_id%' AND prosrc NOT LIKE '%p_user_ids%'
               FROM pg_proc WHERE oid = 'public.cleanup_stale_timesheet_entries(text,date,date,uuid)'::regprocedure),
            '4-arg: body/security unchanged');
SELECT t.ok(has_function_privilege('anon', 'public.cleanup_stale_timesheet_entries(text,date,date,uuid)', 'EXECUTE')
        AND has_function_privilege('authenticated', 'public.cleanup_stale_timesheet_entries(text,date,date,uuid)', 'EXECUTE')
        AND has_function_privilege('service_role', 'public.cleanup_stale_timesheet_entries(text,date,date,uuid)', 'EXECUTE'),
            '4-arg: ACL unchanged (141 does not touch it)');

-- anon really is refused at call time
DO $$
BEGIN
    SET LOCAL ROLE anon;
    PERFORM * FROM public.cleanup_stale_timesheet_entries('cu', '2027-11-17', '2027-12-31', gen_random_uuid(), ARRAY['cur1']);
    RAISE EXCEPTION 'FAIL: anon was able to call the 5-arg cleanup';
EXCEPTION WHEN insufficient_privilege THEN
    RAISE WARNING 'ok - anon call to the 5-arg cleanup is refused (42501)';
END $$;
RESET ROLE;
