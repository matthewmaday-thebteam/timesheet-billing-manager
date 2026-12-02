-- t02: chk_carryover_reasonable raised to 10000 h (migration 142).
-- NeoCurrency-shaped project (base.sql synthetic 'ext-neo', real uuid) on
-- 2027 months so nothing is date-locked. No production data.
\ir ../billing-lock/lib/assert.sql
\ir ../billing-lock/fixtures/scenario.sql

SELECT t.eq((SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'chk_carryover_reasonable'),
            'CHECK ((carryover_hours <= (10000)::numeric))', 'constraint is carryover_hours <= 10000');

-- Direct insert of the incident value: 762.20 h (was rejected at 744).
INSERT INTO project_carryover_hours (project_id, carryover_month, source_month, carryover_hours, actual_hours_worked, maximum_applied)
VALUES ('a93b6d26-89b3-4a04-b13e-dd07b838928c', '2027-12-01', '2027-11-01', 762.20, 1922.20, 1160);
SELECT t.eq((SELECT carryover_hours FROM project_carryover_hours
              WHERE project_id = 'a93b6d26-89b3-4a04-b13e-dd07b838928c' AND source_month = '2027-11-01'),
            762.20::NUMERIC(10,2), 'carryover of 762.20 h inserts');

-- The ceiling itself is allowed; anything above still fails with 23514.
UPDATE project_carryover_hours SET carryover_hours = 10000
 WHERE project_id = 'a93b6d26-89b3-4a04-b13e-dd07b838928c' AND source_month = '2027-11-01';
SELECT t.ok(TRUE, 'carryover of exactly 10000 h is allowed');
DO $$
BEGIN
    UPDATE project_carryover_hours SET carryover_hours = 10000.01
     WHERE project_id = 'a93b6d26-89b3-4a04-b13e-dd07b838928c' AND source_month = '2027-11-01';
    RAISE EXCEPTION 'FAIL: 10000.01 h carryover was accepted';
EXCEPTION WHEN check_violation THEN
    RAISE WARNING 'ok - carryover above 10000 h still fails (23514)';
END $$;
DELETE FROM project_carryover_hours WHERE project_id = 'a93b6d26-89b3-4a04-b13e-dd07b838928c';
SELECT t.clear_queue();

-- Through the real recalculation path: max 10 h, carryover enabled,
-- 770 h worked in Nov -> 760 h carried into Dec (> 744: failed before 142).
INSERT INTO project_monthly_billing_limits (project_id, limits_month, minimum_hours, maximum_hours, carryover_enabled)
VALUES ('a93b6d26-89b3-4a04-b13e-dd07b838928c', '2027-11-01', 10, 10, TRUE);
SELECT t.upsert('neo-nov', 'ext-neo', '2027-11-10', 770 * 60, 'c-neo');
SELECT drain_recalculation_queue();
SELECT t.eq((SELECT carryover_hours FROM project_carryover_hours
              WHERE project_id = 'a93b6d26-89b3-4a04-b13e-dd07b838928c' AND source_month = '2027-11-01'),
            760.00::NUMERIC(10,2), 'recalculate_project_month stores a 760 h carryover');
SELECT t.eq((SELECT COUNT(*)::INT FROM recalculation_queue WHERE outcome = 'failed'), 0, 'no failed recalculations');
SELECT t.eq(t.alerts('recalc_failed'), 0, 'no recalc_failed alert');

-- Above the ceiling the recalculation still fails loudly (item failed + alert).
SELECT t.upsert('neo-nov', 'ext-neo', '2027-11-10', 10020 * 60, 'c-neo');  -- carry 10010 h
SELECT drain_recalculation_queue();
SELECT t.ok((SELECT COUNT(*) FROM recalculation_queue
              WHERE project_id = 'a93b6d26-89b3-4a04-b13e-dd07b838928c' AND outcome = 'failed'
                AND error LIKE '%chk_carryover_reasonable%') >= 1,
            'carryover above 10000 h: recalculation item fails on chk_carryover_reasonable');
SELECT t.ok(t.alerts('recalc_failed') >= 1, 'carryover above 10000 h raises recalc_failed');
SELECT t.eq((SELECT carryover_hours FROM project_carryover_hours
              WHERE project_id = 'a93b6d26-89b3-4a04-b13e-dd07b838928c' AND source_month = '2027-11-01'),
            760.00::NUMERIC(10,2), 'failed recalculation left the previous carryover row intact');
