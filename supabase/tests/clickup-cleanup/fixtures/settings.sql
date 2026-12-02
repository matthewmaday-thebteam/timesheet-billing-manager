-- Rows that migration 134 seeded (DML, so absent from a schema-only template of
-- the current prod schema). Same values as 134; no production data.
INSERT INTO billing_settings (id, billing_closed_through, updated_by)
VALUES (TRUE, DATE '2026-09-01', 'test fixture (as migration 134)')
ON CONFLICT (id) DO NOTHING;
