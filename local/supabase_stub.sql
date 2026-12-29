-- Tiruan minimal Supabase untuk uji lokal (TIDAK dijalankan di Supabase)
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END $$;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT NULLIF(NULLIF(current_setting('request.jwt.claims', true), '')::json->>'sub', '')::uuid $$;
GRANT USAGE ON SCHEMA auth TO authenticated;
GRANT EXECUTE ON FUNCTION auth.uid() TO authenticated;

CREATE TABLE public.positions (id uuid PRIMARY KEY, key text UNIQUE NOT NULL);
CREATE TABLE public.memberships (id uuid PRIMARY KEY, user_id uuid, full_name text, email text, position_id uuid REFERENCES public.positions(id),
  status text NOT NULL DEFAULT 'active', created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.pipeline_leads (id uuid PRIMARY KEY, lead_code text, account_name text, business_unit text, stage text,
  deal_value numeric, won_value numeric, won_at timestamptz, expected_close_date date);
GRANT SELECT ON public.memberships, public.positions TO authenticated;

INSERT INTO public.positions VALUES ('00000000-0000-0000-0000-0000000000c1','ceo'),('00000000-0000-0000-0000-0000000000c2','coo'),
  ('00000000-0000-0000-0000-0000000000c3','finance_staff'),('00000000-0000-0000-0000-0000000000c4','business_development_staff');
-- pengguna uji: u1 CEO, u2 COO, u3 finance, u4 staf (pemohon), u5 investor (viewer), u6 tanpa akses
INSERT INTO public.memberships(id, user_id, full_name, position_id) VALUES
 ('10000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000001','Uji CEO','00000000-0000-0000-0000-0000000000c1'),
 ('10000000-0000-0000-0000-000000000002','20000000-0000-0000-0000-000000000002','Uji COO','00000000-0000-0000-0000-0000000000c2'),
 ('10000000-0000-0000-0000-000000000003','20000000-0000-0000-0000-000000000003','Uji Finance','00000000-0000-0000-0000-0000000000c3'),
 ('10000000-0000-0000-0000-000000000004','20000000-0000-0000-0000-000000000004','Uji Pemohon','00000000-0000-0000-0000-0000000000c4'),
 ('10000000-0000-0000-0000-000000000005','20000000-0000-0000-0000-000000000005','Uji Investor','00000000-0000-0000-0000-0000000000c4'),
 ('10000000-0000-0000-0000-000000000006','20000000-0000-0000-0000-000000000006','Uji Tanpa Akses','00000000-0000-0000-0000-0000000000c4');
INSERT INTO public.pipeline_leads VALUES
 ('30000000-0000-0000-0000-000000000001','LD-TEST-01','PT Uji Klien','MICE (Meeting, Incentives, Conference, Exhibition)','Won',60000000,60000000,'2026-12-17',NULL),
 ('30000000-0000-0000-0000-000000000002','LD-TEST-02','Sekolah Uji','School/Campus System Development','Proposal',20000000,NULL,NULL,NULL);
CREATE SCHEMA IF NOT EXISTS finance_pilot_dev;
GRANT USAGE ON SCHEMA finance_pilot_dev TO authenticated;
