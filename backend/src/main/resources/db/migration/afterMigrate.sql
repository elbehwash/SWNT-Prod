-- Flyway callback: runs after every migrate, as the schema owner.
-- Gives the runtime role (swntq_app, created by the database operator on Kubernetes) only what the app needs.
-- Where that role does not exist (laptops, tests) this does nothing.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'swntq_app') THEN
        EXECUTE format('GRANT CONNECT ON DATABASE %I TO swntq_app', current_database());
        GRANT USAGE ON SCHEMA public TO swntq_app;
        GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO swntq_app;
        GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO swntq_app;
        -- The ledger is append-only (the triggers in V1 say so too): the app may add entries, never change them.
        REVOKE UPDATE, DELETE ON journal_entry, posting FROM swntq_app;
        -- The app may read the migration history (to wait for a release's migrations), not write it.
        REVOKE INSERT, UPDATE, DELETE ON flyway_schema_history FROM swntq_app;
    END IF;
END
$$;
