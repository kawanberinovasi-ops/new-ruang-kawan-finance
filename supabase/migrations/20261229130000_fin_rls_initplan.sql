-- =====================================================================
-- Ruang Kawan Finance — RLS cepat: cek peran sekali per query, bukan per baris
-- ---------------------------------------------------------------------
-- Masalah (29 Des 2026, setelah impor 350 jurnal): fin_cek_kontrol dan
-- fin_export kena statement timeout (8 dtk) untuk pengguna login, karena
-- policy USING (fin_can('read')) dievaluasi ulang di setiap baris dan
-- setiap panggilannya membaca memberships. Dengan (SELECT fin_can(...))
-- Postgres menghitungnya sekali (InitPlan). Aturan akses tidak berubah.
-- =====================================================================
SET search_path = finance_pilot_dev, public;

DO $$
DECLARE t text;
BEGIN
  FOR t IN SELECT tablename FROM pg_tables WHERE schemaname = 'finance_pilot_dev' AND tablename LIKE 'fin\_%'
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS fin_read ON %I', t);
    IF t = 'fin_requests' THEN
      EXECUTE format($p$CREATE POLICY fin_read ON %I FOR SELECT TO authenticated
                     USING ((SELECT fin_can('read')) OR requested_by = (SELECT fin_current_membership()))$p$, t);
    ELSIF t = 'fin_realizations' THEN
      EXECUTE format($p$CREATE POLICY fin_read ON %I FOR SELECT TO authenticated
                     USING ((SELECT fin_can('read')) OR EXISTS (SELECT 1 FROM fin_requests r
                            WHERE r.id = request_id AND r.requested_by = (SELECT fin_current_membership())))$p$, t);
    ELSIF t IN ('fin_access_grants','fin_audit_log') THEN
      EXECUTE format($p$CREATE POLICY fin_read ON %I FOR SELECT TO authenticated USING ((SELECT fin_can('admin')))$p$, t);
    ELSE
      EXECUTE format($p$CREATE POLICY fin_read ON %I FOR SELECT TO authenticated USING ((SELECT fin_can('read')))$p$, t);
    END IF;
  END LOOP;
END $$;
