-- =====================================================================
-- Ruang Kawan Finance — 01 core: tabel, akses, RLS
-- Schema dev: finance_pilot_dev (terpisah dari tabel finance produksi).
-- Semua tabel baru berawalan fin_. Tidak ada tabel lama yang diubah.
--
-- Aturan pembukuan:
--   * pendapatan diakui pada tanggal invoice
--   * PPh final 0,5% dicatat sebagai beban (6920) saat invoice terbit
--   * rugi bulan lalu ditutup dulu sebelum alokasi 70/30
--   * buku rapi mulai 1 Jan 2026; sebelumnya saldo awal apa adanya
--   * satu pintu: semua angka masuk lewat jurnal (fin_journal_*)
-- =====================================================================
SET search_path = finance_pilot_dev, public;

-- ---------------------------------------------------------------------
-- Data induk
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS fin_settings (
  key   text PRIMARY KEY,
  value text,
  note  text
);

CREATE TABLE IF NOT EXISTS fin_accounts (
  code            text PRIMARY KEY CHECK (code ~ '^[0-9]{4}$'),
  name            text NOT NULL,
  account_type    text NOT NULL,
  normal_balance  text NOT NULL CHECK (normal_balance IN ('Debit','Credit')),
  report_group    text,
  dashboard_class text,
  needs_id_tagihan boolean NOT NULL DEFAULT false,  -- akun kontrol: wajib ID tagihan
  active          boolean NOT NULL DEFAULT true
);

CREATE TABLE IF NOT EXISTS fin_report_map (
  account_code        text PRIMARY KEY REFERENCES fin_accounts(code) ON UPDATE CASCADE,
  statement           text NOT NULL CHECK (statement IN ('BS','PL')),
  section             text NOT NULL,
  line_key            text NOT NULL,
  line_label          text NOT NULL,
  line_order          int  NOT NULL,
  category            text NOT NULL CHECK (category IN ('operasi','investasi','pendanaan','pajak','perlu_klasifikasi','clearing','posisi')),
  is_contra           boolean NOT NULL DEFAULT false,
  pph_final_base      boolean NOT NULL DEFAULT false,
  lampiran_1d_code    text,
  lampiran_1d_label   text,
  lampiran_1d_status  text NOT NULL DEFAULT 'belum_ada' CHECK (lampiran_1d_status IN ('belum_ada','draf','terverifikasi')),
  note                text
);

CREATE TABLE IF NOT EXISTS fin_service_lines (
  key             text PRIMARY KEY,
  label           text NOT NULL,
  revenue_account text NOT NULL REFERENCES fin_accounts(code),
  hpp_account     text NOT NULL REFERENCES fin_accounts(code),
  bu_keywords     text[] NOT NULL DEFAULT '{}'   -- kata kunci business_unit pipeline
);

CREATE TABLE IF NOT EXISTS fin_parties (
  id            serial PRIMARY KEY,
  name          text NOT NULL,
  kind          text NOT NULL CHECK (kind IN ('client','vendor','team','investor','owner','government','other')),
  legal_name    text,
  npwp          text,
  contact_name  text,
  email         text,
  phone         text,
  membership_id uuid,          -- bila pihak adalah anggota tim Ruang Kawan
  rk_vendor_id  uuid,          -- public.vendors.id bila ada
  active        boolean NOT NULL DEFAULT true,
  note          text,
  UNIQUE (name, kind)
);

-- ---------------------------------------------------------------------
-- Akses: CEO & COO penuh; selain itu hanya lewat pemberian akses
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS fin_access_grants (
  membership_id uuid PRIMARY KEY,
  role          text NOT NULL CHECK (role IN ('finance','requester','viewer')),
  granted_by    uuid NOT NULL,
  granted_at    timestamptz NOT NULL DEFAULT now(),
  revoked_by    uuid,
  revoked_at    timestamptz,
  note          text
);

-- ---------------------------------------------------------------------
-- Proyek & RAB
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS fin_projects (
  id               serial PRIMARY KEY,
  code             text UNIQUE,
  name             text NOT NULL,
  client_party_id  int REFERENCES fin_parties(id),
  service_line     text REFERENCES fin_service_lines(key),
  contract_value   numeric(18,2) NOT NULL DEFAULT 0 CHECK (contract_value >= 0),
  start_date       date,
  end_date         date,
  status           text NOT NULL DEFAULT 'aktif' CHECK (status IN ('aktif','selesai','batal')),
  pipeline_lead_id uuid UNIQUE,        -- public.pipeline_leads.id (deal Won)
  rk_project_id    uuid,               -- public.projects.id
  legacy_names     text[] NOT NULL DEFAULT '{}',  -- nama proyek di spreadsheet
  rab_status       text NOT NULL DEFAULT 'draft' CHECK (rab_status IN ('draft','disetujui')),
  rab_approved_by  uuid,
  rab_approved_at  timestamptz,
  created_at       timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS fin_rab_lines (
  id             serial PRIMARY KEY,
  project_id     int NOT NULL REFERENCES fin_projects(id) ON DELETE CASCADE,
  line_no        int NOT NULL,
  category       text NOT NULL CHECK (category IN ('hpp','fee','overhead')),
  description    text NOT NULL,
  qty            numeric(14,2) NOT NULL DEFAULT 1 CHECK (qty > 0),
  unit           text,
  unit_price     numeric(18,2) NOT NULL CHECK (unit_price >= 0),
  amount         numeric(18,2) GENERATED ALWAYS AS (round(qty * unit_price, 2)) STORED,
  account_code   text REFERENCES fin_accounts(code),
  vendor_party_id int REFERENCES fin_parties(id),
  UNIQUE (project_id, line_no)
);

-- ---------------------------------------------------------------------
-- Jurnal: satu-satunya sumber angka laporan
-- ---------------------------------------------------------------------
CREATE SEQUENCE IF NOT EXISTS fin_entry_seq;

CREATE TABLE IF NOT EXISTS fin_journal_entries (
  id           bigserial PRIMARY KEY,
  entry_no     text NOT NULL UNIQUE,
  entry_date   date NOT NULL,
  description  text NOT NULL,
  status       text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','posted','reversed')),
  source_type  text NOT NULL CHECK (source_type IN ('manual','invoice','transaction','request_payment',
                 'realization','refund','depreciation','import','reversal','opening')),
  source_id    text,
  is_opening   boolean NOT NULL DEFAULT false,
  reversal_of  bigint REFERENCES fin_journal_entries(id),
  created_by   uuid,
  created_at   timestamptz NOT NULL DEFAULT now(),
  posted_by    uuid,
  posted_at    timestamptz
);
CREATE INDEX IF NOT EXISTS ix_fje_date   ON fin_journal_entries(entry_date);
CREATE INDEX IF NOT EXISTS ix_fje_source ON fin_journal_entries(source_type, source_id);

CREATE TABLE IF NOT EXISTS fin_journal_lines (
  id             bigserial PRIMARY KEY,
  entry_id       bigint NOT NULL REFERENCES fin_journal_entries(id) ON DELETE CASCADE,
  line_no        int NOT NULL,
  account_code   text NOT NULL REFERENCES fin_accounts(code),
  debit          numeric(18,2) NOT NULL DEFAULT 0 CHECK (debit  >= 0),
  credit         numeric(18,2) NOT NULL DEFAULT 0 CHECK (credit >= 0),
  description    text,
  project_id     int REFERENCES fin_projects(id),
  party_id       int REFERENCES fin_parties(id),
  obligation_key text,           -- ID tagihan, mis. 1130|INV-2026-012
  bank_ref       text,           -- ID mutasi bank (fin_bank_lines.id)
  project_ref    text,           -- nama proyek lama dari spreadsheet
  fund_source    text,           -- Bank / Kas Kecil / Nonkas / Akrual
  UNIQUE (entry_id, line_no),
  CHECK (debit = 0 OR credit = 0),
  CHECK (debit + credit > 0)
);
CREATE INDEX IF NOT EXISTS ix_fjl_account ON fin_journal_lines(account_code);
CREATE INDEX IF NOT EXISTS ix_fjl_oblig   ON fin_journal_lines(obligation_key);
CREATE INDEX IF NOT EXISTS ix_fjl_project ON fin_journal_lines(project_id);

-- ID tagihan: daftar piutang/utang yang harus ditagih/dibayar
CREATE TABLE IF NOT EXISTS fin_obligations (
  key          text PRIMARY KEY CHECK (key ~ '^[0-9]{4}\|.+'),
  kind         text NOT NULL CHECK (kind IN ('piutang','utang_vendor','utang_pajak','uang_muka','utang_tim','utang_lain','lainnya')),
  account_code text NOT NULL REFERENCES fin_accounts(code),
  party_id     int REFERENCES fin_parties(id),
  project_id   int REFERENCES fin_projects(id),
  due_date     date,
  source_type  text,
  source_id    text,
  note         text,
  created_at   timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- Invoice keluar
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS fin_invoices (
  id               serial PRIMARY KEY,
  invoice_no       text NOT NULL UNIQUE,
  invoice_date     date NOT NULL,
  due_date         date,
  party_id         int NOT NULL REFERENCES fin_parties(id),
  project_id       int REFERENCES fin_projects(id),
  term_label       text,                 -- mis. "Termin 1 dari 2 (50%)"
  amount           numeric(18,2) NOT NULL CHECK (amount > 0),
  revenue_account  text NOT NULL REFERENCES fin_accounts(code),
  pph_final        numeric(18,2) NOT NULL DEFAULT 0,
  description      text,
  status           text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','terbit','batal')),
  journal_entry_id bigint REFERENCES fin_journal_entries(id),
  created_by       uuid,
  created_at       timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- Input transaksi (pintu input finance; diposting menjadi jurnal)
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS fin_transactions (
  id               serial PRIMARY KEY,
  txn_date         date NOT NULL,
  description      text NOT NULL,
  amount           numeric(18,2) NOT NULL CHECK (amount > 0),
  debit_account    text NOT NULL REFERENCES fin_accounts(code),
  credit_account   text NOT NULL REFERENCES fin_accounts(code),
  debit_key        text,               -- ID tagihan sisi debit (bila akun kontrol)
  credit_key       text,               -- ID tagihan sisi kredit
  project_id       int REFERENCES fin_projects(id),
  party_id         int REFERENCES fin_parties(id),
  fund_source      text CHECK (fund_source IN ('Bank','Kas Kecil','Nonkas','Akrual')),
  bank_line_id     text,
  chat_input_id    int,
  status           text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','posted','batal')),
  journal_entry_id bigint REFERENCES fin_journal_entries(id),
  created_by       uuid,
  created_at       timestamptz NOT NULL DEFAULT now(),
  CHECK (debit_account <> credit_account)
);

-- ---------------------------------------------------------------------
-- Rekening koran, parser & input chat
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS fin_bank_imports (
  id            serial PRIMARY KEY,
  account_code  text NOT NULL DEFAULT '1110' REFERENCES fin_accounts(code),
  bank          text NOT NULL DEFAULT 'Mandiri',
  file_name     text NOT NULL,
  sha256        text NOT NULL UNIQUE,     -- file yang sama tidak bisa diimpor dua kali
  parser        text NOT NULL,            -- csv_mandiri, xlsx_generic, sheet, chat
  period_start  date,
  period_end    date,
  row_count     int NOT NULL DEFAULT 0,
  rows_new      int NOT NULL DEFAULT 0,
  rows_duplicate int NOT NULL DEFAULT 0,
  imported_by   uuid,
  imported_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS fin_bank_lines (
  id              text PRIMARY KEY,          -- MDR26-… (impor lama) atau BL-<import>-<n>
  bank_import_id  int REFERENCES fin_bank_imports(id),
  account_code    text NOT NULL DEFAULT '1110' REFERENCES fin_accounts(code),
  line_date       date NOT NULL,
  memo            text,
  amount_in       numeric(18,2) NOT NULL DEFAULT 0 CHECK (amount_in >= 0),
  amount_out      numeric(18,2) NOT NULL DEFAULT 0 CHECK (amount_out >= 0),
  running_balance numeric(18,2),
  fingerprint     text NOT NULL UNIQUE,      -- tanggal|masuk|keluar|saldo|memo → cegah dobel
  match_status    text NOT NULL DEFAULT 'baru' CHECK (match_status IN ('baru','disarankan','cocok','diabaikan','historis')),
  suggestion      jsonb,                     -- saran pasangan dari mesin pencocok
  matched_entry_id bigint REFERENCES fin_journal_entries(id),
  matched_by      uuid,
  matched_at      timestamptz,
  legacy_classification text,
  CHECK (amount_in = 0 OR amount_out = 0)
);
CREATE INDEX IF NOT EXISTS ix_fbl_date ON fin_bank_lines(line_date);

CREATE TABLE IF NOT EXISTS fin_match_rules (
  id           serial PRIMARY KEY,
  pattern      text NOT NULL,             -- regex, tidak peka huruf besar
  direction    text NOT NULL CHECK (direction IN ('in','out','any')),
  account_code text NOT NULL REFERENCES fin_accounts(code),
  description  text NOT NULL,
  priority     int NOT NULL DEFAULT 100
);

CREATE TABLE IF NOT EXISTS fin_chat_inputs (
  id            serial PRIMARY KEY,
  raw_text      text NOT NULL,
  parsed        jsonb NOT NULL,
  confidence    numeric(4,2),
  parser        text NOT NULL DEFAULT 'rules',
  status        text NOT NULL DEFAULT 'diusulkan' CHECK (status IN ('diusulkan','dibuat','ditolak')),
  transaction_id int REFERENCES fin_transactions(id),
  created_by    uuid,
  created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS fin_attachments (
  id           serial PRIMARY KEY,
  entity_type  text NOT NULL,   -- transaction, invoice, request, realization, bank_import, journal
  entity_id    text NOT NULL,
  storage      text NOT NULL CHECK (storage IN ('supabase','link')),
  path_or_url  text NOT NULL,
  file_name    text,
  sha256       text,
  uploaded_by  uuid,
  uploaded_at  timestamptz NOT NULL DEFAULT now(),
  UNIQUE (entity_type, entity_id, path_or_url)
);

-- ---------------------------------------------------------------------
-- Biaya: anggaran, pengajuan, persetujuan, realisasi
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS fin_opex_budget (
  period       date NOT NULL CHECK (period = date_trunc('month', period)::date),
  account_code text NOT NULL REFERENCES fin_accounts(code),
  amount       numeric(18,2) NOT NULL CHECK (amount >= 0),
  PRIMARY KEY (period, account_code)
);

CREATE TABLE IF NOT EXISTS fin_requests (
  id             serial PRIMARY KEY,
  request_no     text NOT NULL UNIQUE,
  kind           text NOT NULL CHECK (kind IN ('uang_muka','reimburse')),
  requested_by   uuid NOT NULL,            -- membership pemohon
  payee_party_id int REFERENCES fin_parties(id),
  project_id     int REFERENCES fin_projects(id),
  account_code   text REFERENCES fin_accounts(code),   -- pos biaya/HPP yang direncanakan
  amount         numeric(18,2) NOT NULL CHECK (amount > 0),
  purpose        text NOT NULL,
  needed_by      date,
  status         text NOT NULL DEFAULT 'diajukan' CHECK (status IN
                   ('diajukan','disetujui','ditolak','dibayar','direalisasi','selesai','batal')),
  approvals_needed int NOT NULL DEFAULT 1,
  paid_entry_id  bigint REFERENCES fin_journal_entries(id),
  paid_amount    numeric(18,2) NOT NULL DEFAULT 0,
  realized_entry_id bigint REFERENCES fin_journal_entries(id),
  realized_amount numeric(18,2) NOT NULL DEFAULT 0,
  settled_entry_id bigint REFERENCES fin_journal_entries(id),
  created_at     timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS fin_approvals (
  id          serial PRIMARY KEY,
  entity_type text NOT NULL,            -- request, rab, period_reopen
  entity_id   text NOT NULL,
  decision    text NOT NULL CHECK (decision IN ('setuju','tolak')),
  decided_by  uuid NOT NULL,
  decided_at  timestamptz NOT NULL DEFAULT now(),
  note        text,
  UNIQUE (entity_type, entity_id, decided_by)
);

CREATE TABLE IF NOT EXISTS fin_realizations (
  id            serial PRIMARY KEY,
  request_id    int NOT NULL REFERENCES fin_requests(id) ON DELETE CASCADE,
  line_no       int NOT NULL,
  real_date     date NOT NULL,
  description   text NOT NULL,
  account_code  text NOT NULL REFERENCES fin_accounts(code),
  project_id    int REFERENCES fin_projects(id),
  amount        numeric(18,2) NOT NULL CHECK (amount > 0),
  receipt_attachment_id int REFERENCES fin_attachments(id),
  UNIQUE (request_id, line_no)
);

-- ---------------------------------------------------------------------
-- Aset, periode, alokasi, audit
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS fin_fixed_assets (
  id                  serial PRIMARY KEY,
  name                text NOT NULL,
  asset_account       text NOT NULL DEFAULT '1210' REFERENCES fin_accounts(code),
  accum_account       text NOT NULL DEFAULT '1220' REFERENCES fin_accounts(code),
  expense_account     text NOT NULL DEFAULT '6710' REFERENCES fin_accounts(code),
  acquired_on         date NOT NULL,
  cost                numeric(18,2) NOT NULL CHECK (cost > 0),
  residual_value      numeric(18,2) NOT NULL DEFAULT 0 CHECK (residual_value >= 0),
  useful_life_months  int CHECK (useful_life_months > 0),
  depreciation_start  date,
  method              text NOT NULL DEFAULT 'garis_lurus' CHECK (method = 'garis_lurus'),
  disposed_on         date,
  acquisition_entry_no text,
  note                text,
  CHECK (residual_value < cost)
);

CREATE TABLE IF NOT EXISTS fin_periods (
  period      date PRIMARY KEY CHECK (period = date_trunc('month', period)::date),
  status      text NOT NULL DEFAULT 'open' CHECK (status IN ('open','closed')),
  checks      jsonb,
  forced_note text,                    -- diisi bila ditutup walau ada cek gagal
  closed_by   uuid,
  closed_at   timestamptz,
  reopened_by uuid,
  reopened_at timestamptz
);

CREATE TABLE IF NOT EXISTS fin_allocations (
  period          date PRIMARY KEY REFERENCES fin_periods(period),
  net_profit      numeric(18,2) NOT NULL,
  carry_in_loss   numeric(18,2) NOT NULL,   -- ≤ 0, rugi bulan lalu yang belum tertutup
  base            numeric(18,2) NOT NULL,   -- net_profit + carry_in_loss
  retained        numeric(18,2) NOT NULL,   -- 70%
  emergency       numeric(18,2) NOT NULL,   -- 30%
  carry_out_loss  numeric(18,2) NOT NULL,   -- ≤ 0, dibawa ke bulan depan
  computed_at     timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS fin_audit_log (
  id          bigserial PRIMARY KEY,
  at          timestamptz NOT NULL DEFAULT now(),
  actor       text NOT NULL,
  table_name  text NOT NULL,
  action      text NOT NULL,
  row_key     text,
  before_data jsonb,
  after_data  jsonb
);

-- =====================================================================
-- Fungsi akses
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_current_membership() RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
  SELECT m.id FROM public.memberships m
  WHERE m.user_id = auth.uid() AND m.status = 'active'
  ORDER BY m.created_at LIMIT 1
$$;

-- 'exec' (CEO/COO) | 'finance' | 'requester' | 'viewer' | 'system' | NULL
CREATE OR REPLACE FUNCTION fin_role() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
  SELECT CASE
    WHEN auth.uid() IS NULL AND session_user IN ('postgres','supabase_admin','service_role') THEN 'system'
    WHEN EXISTS (SELECT 1 FROM public.memberships m JOIN public.positions p ON p.id = m.position_id
                 WHERE m.user_id = auth.uid() AND m.status = 'active' AND p.key IN ('ceo','coo')) THEN 'exec'
    ELSE (SELECT g.role FROM fin_access_grants g
          WHERE g.membership_id = fin_current_membership() AND g.revoked_at IS NULL)
  END
$$;

CREATE OR REPLACE FUNCTION fin_actor() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
  SELECT COALESCE(fin_current_membership()::text, NULLIF(current_setting('app.actor', true), ''), session_user::text)
$$;

-- p_need: read | input | request | approve | admin
CREATE OR REPLACE FUNCTION fin_can(p_need text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
  SELECT CASE fin_role()
    WHEN 'system'    THEN true
    WHEN 'exec'      THEN true
    WHEN 'finance'   THEN p_need IN ('read','input','request')
    WHEN 'viewer'    THEN p_need = 'read'
    WHEN 'requester' THEN p_need = 'request'
    ELSE false END
$$;

CREATE OR REPLACE FUNCTION fin_require(p_need text) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
BEGIN
  IF NOT fin_can(p_need) THEN
    RAISE EXCEPTION 'Akses ditolak: peran % tidak boleh %', COALESCE(fin_role(), 'tanpa akses'), p_need
      USING ERRCODE = '42501';
  END IF;
END $$;

-- =====================================================================
-- Audit: setiap perubahan tercatat, log tidak bisa diubah
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_audit_trg() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE k text;
BEGIN
  k := COALESCE(to_jsonb(NEW)->>'id', to_jsonb(OLD)->>'id', to_jsonb(NEW)->>'key', to_jsonb(OLD)->>'key',
                to_jsonb(NEW)->>'code', to_jsonb(NEW)->>'period', to_jsonb(NEW)->>'membership_id');
  INSERT INTO fin_audit_log(actor, table_name, action, row_key, before_data, after_data)
  VALUES (fin_actor(), TG_TABLE_NAME, TG_OP, k,
          CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) END,
          CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END);
  RETURN COALESCE(NEW, OLD);
END $$;

CREATE OR REPLACE FUNCTION fin_audit_immutable() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION 'fin_audit_log hanya bisa ditambah, tidak bisa diubah/dihapus'; END $$;

DROP TRIGGER IF EXISTS trg_fin_audit_immutable ON fin_audit_log;
CREATE TRIGGER trg_fin_audit_immutable BEFORE UPDATE OR DELETE ON fin_audit_log
  FOR EACH ROW EXECUTE FUNCTION fin_audit_immutable();

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['fin_settings','fin_accounts','fin_report_map','fin_parties','fin_access_grants',
    'fin_projects','fin_rab_lines','fin_journal_entries','fin_obligations','fin_invoices','fin_transactions',
    'fin_bank_imports','fin_attachments','fin_opex_budget','fin_requests','fin_approvals','fin_realizations',
    'fin_fixed_assets','fin_periods','fin_allocations','fin_match_rules','fin_service_lines']
  LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS trg_audit ON %I', t);
    EXECUTE format('CREATE TRIGGER trg_audit AFTER INSERT OR UPDATE OR DELETE ON %I FOR EACH ROW EXECUTE FUNCTION fin_audit_trg()', t);
  END LOOP;
END $$;

-- =====================================================================
-- RLS: baca sesuai peran; tulis hanya lewat fungsi RPC (SECURITY DEFINER)
-- =====================================================================
DO $$
DECLARE t text;
BEGIN
  FOR t IN SELECT tablename FROM pg_tables WHERE schemaname = 'finance_pilot_dev' AND tablename LIKE 'fin\_%'
  LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('DROP POLICY IF EXISTS fin_read ON %I', t);
    IF t = 'fin_requests' THEN
      EXECUTE format($p$CREATE POLICY fin_read ON %I FOR SELECT TO authenticated
                     USING (fin_can('read') OR requested_by = fin_current_membership())$p$, t);
    ELSIF t = 'fin_realizations' THEN
      EXECUTE format($p$CREATE POLICY fin_read ON %I FOR SELECT TO authenticated
                     USING (fin_can('read') OR EXISTS (SELECT 1 FROM fin_requests r
                            WHERE r.id = request_id AND r.requested_by = fin_current_membership()))$p$, t);
    ELSIF t IN ('fin_access_grants','fin_audit_log') THEN
      EXECUTE format($p$CREATE POLICY fin_read ON %I FOR SELECT TO authenticated USING (fin_can('admin'))$p$, t);
    ELSE
      EXECUTE format($p$CREATE POLICY fin_read ON %I FOR SELECT TO authenticated USING (fin_can('read'))$p$, t);
    END IF;
    EXECUTE format('REVOKE ALL ON %I FROM anon', t);
    EXECUTE format('GRANT SELECT ON %I TO authenticated', t);
  END LOOP;
END $$;
