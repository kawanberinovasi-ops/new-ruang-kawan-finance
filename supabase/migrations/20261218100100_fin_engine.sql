-- =====================================================================
-- Ruang Kawan Finance — 02 engine: jurnal, rumus otomatis, RPC
-- Semua tulis lewat fungsi di file ini. Setiap fungsi input mengembalikan
-- jsonb { ok, ..., next_steps: [ {siapa, langkah} ] } supaya layar bisa
-- langsung menampilkan "langkah berikutnya".
-- =====================================================================
SET search_path = finance_pilot_dev, public;

CREATE OR REPLACE FUNCTION fin_setting(p_key text) RETURNS text
LANGUAGE sql STABLE AS $$ SELECT value FROM fin_settings WHERE key = p_key $$;

CREATE OR REPLACE FUNCTION fin_rp(p numeric) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN p < 0 THEN '−' ELSE '' END || 'Rp' ||
         replace(to_char(abs(round(p)), 'FM999,999,999,999,990'), ',', '.')
$$;

CREATE OR REPLACE FUNCTION fin_step(p_who text, p_text text) RETURNS jsonb
LANGUAGE sql IMMUTABLE AS $$ SELECT jsonb_build_object('siapa', p_who, 'langkah', p_text) $$;

-- =====================================================================
-- 1. Jurnal: buat, posting, batalkan (jurnal balik)
-- =====================================================================
-- Baris jurnal hanya boleh diubah selagi entri masih draft
CREATE OR REPLACE FUNCTION fin_lines_guard() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE st text;
BEGIN
  SELECT status INTO st FROM fin_journal_entries WHERE id = COALESCE(NEW.entry_id, OLD.entry_id);
  IF st IS DISTINCT FROM 'draft' AND st IS NOT NULL THEN
    RAISE EXCEPTION 'Jurnal sudah diposting; koreksi lewat jurnal balik, bukan mengubah baris';
  END IF;
  RETURN COALESCE(NEW, OLD);
END $$;
DROP TRIGGER IF EXISTS trg_fin_lines_guard ON fin_journal_lines;
CREATE TRIGGER trg_fin_lines_guard BEFORE INSERT OR UPDATE OR DELETE ON fin_journal_lines
  FOR EACH ROW EXECUTE FUNCTION fin_lines_guard();

CREATE OR REPLACE FUNCTION fin_entries_guard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.status <> 'draft' THEN RAISE EXCEPTION 'Jurnal posted tidak bisa dihapus'; END IF;
    RETURN OLD;
  END IF;
  IF OLD.status = 'posted' AND NOT (NEW.status = 'reversed' AND
       (NEW.entry_date, NEW.description, NEW.source_type) IS NOT DISTINCT FROM (OLD.entry_date, OLD.description, OLD.source_type)) THEN
    RAISE EXCEPTION 'Jurnal posted hanya bisa berubah status menjadi reversed';
  END IF;
  IF OLD.status = 'reversed' THEN RAISE EXCEPTION 'Jurnal yang sudah dibalik tidak bisa diubah'; END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_fin_entries_guard ON fin_journal_entries;
CREATE TRIGGER trg_fin_entries_guard BEFORE UPDATE OR DELETE ON fin_journal_entries
  FOR EACH ROW EXECUTE FUNCTION fin_entries_guard();

CREATE OR REPLACE FUNCTION fin_period_is_closed(p_date date) RETURNS boolean
LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM fin_periods WHERE period = date_trunc('month', p_date)::date AND status = 'closed')
$$;

CREATE OR REPLACE FUNCTION fin_next_entry_no(p_source text, p_date date) RETURNS text
LANGUAGE sql VOLATILE AS $$
  SELECT CASE p_source WHEN 'invoice' THEN 'INVJ' WHEN 'transaction' THEN 'TRX' WHEN 'request_payment' THEN 'PAY'
                       WHEN 'realization' THEN 'REAL' WHEN 'refund' THEN 'RFD' WHEN 'depreciation' THEN 'DEP'
                       WHEN 'reversal' THEN 'REV' ELSE 'JU' END
         || to_char(p_date, 'YY') || '-' || lpad(nextval('fin_entry_seq')::text, 5, '0')
$$;

-- p_lines: [{account, debit, credit, description, project_id, party_id, key, bank_ref, fund}]
CREATE OR REPLACE FUNCTION fin_create_entry(p_date date, p_description text, p_source text, p_source_id text,
                                            p_lines jsonb, p_post boolean DEFAULT true, p_entry_no text DEFAULT NULL,
                                            p_opening boolean DEFAULT false)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE v_id bigint; v_line jsonb; n int := 0;
BEGIN
  INSERT INTO fin_journal_entries(entry_no, entry_date, description, source_type, source_id, created_by, is_opening)
  VALUES (COALESCE(p_entry_no, fin_next_entry_no(p_source, p_date)), p_date, p_description, p_source, p_source_id,
          fin_current_membership(), p_opening)
  RETURNING id INTO v_id;
  FOR v_line IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
    IF COALESCE((v_line->>'debit')::numeric,0) = 0 AND COALESCE((v_line->>'credit')::numeric,0) = 0 THEN CONTINUE; END IF;
    n := n + 1;
    INSERT INTO fin_journal_lines(entry_id, line_no, account_code, debit, credit, description, project_id, party_id,
                                  obligation_key, bank_ref, project_ref, fund_source)
    VALUES (v_id, n, v_line->>'account', COALESCE((v_line->>'debit')::numeric,0), COALESCE((v_line->>'credit')::numeric,0),
            COALESCE(v_line->>'description', p_description), (v_line->>'project_id')::int, (v_line->>'party_id')::int,
            NULLIF(v_line->>'key',''), NULLIF(v_line->>'bank_ref',''), NULLIF(v_line->>'project_ref',''), NULLIF(v_line->>'fund',''));
  END LOOP;
  IF p_post THEN PERFORM fin_post_entry(v_id); END IF;
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION fin_post_entry(p_entry_id bigint) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE e record; d numeric; c numeric; n int; bad text;
BEGIN
  SELECT * INTO e FROM fin_journal_entries WHERE id = p_entry_id FOR UPDATE;
  IF e.status <> 'draft' THEN RAISE EXCEPTION 'Jurnal % sudah %', e.entry_no, e.status; END IF;
  SELECT COALESCE(sum(debit),0), COALESCE(sum(credit),0), count(*) INTO d, c, n FROM fin_journal_lines WHERE entry_id = p_entry_id;
  IF n < 2 THEN RAISE EXCEPTION 'Jurnal % minimal 2 baris', e.entry_no; END IF;
  IF d <> c THEN RAISE EXCEPTION 'Jurnal % tidak seimbang: debit % ≠ kredit %', e.entry_no, d, c; END IF;
  IF fin_period_is_closed(e.entry_date) THEN
    RAISE EXCEPTION 'Periode % sudah ditutup; buka kembali dulu atau catat di periode berjalan', to_char(e.entry_date,'YYYY-MM');
  END IF;
  SELECT string_agg(DISTINCT l.account_code, ', ') INTO bad FROM fin_journal_lines l
    LEFT JOIN fin_report_map m ON m.account_code = l.account_code
    WHERE l.entry_id = p_entry_id AND m.account_code IS NULL;
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'Akun % belum dipetakan ke laporan', bad; END IF;
  -- akun kontrol wajib punya ID tagihan (kecuali saldo awal & impor lama)
  IF e.source_type NOT IN ('import','opening') THEN
    SELECT string_agg(DISTINCT l.account_code, ', ') INTO bad FROM fin_journal_lines l
      JOIN fin_accounts a ON a.code = l.account_code
      WHERE l.entry_id = p_entry_id AND a.needs_id_tagihan AND l.obligation_key IS NULL;
    IF bad IS NOT NULL THEN RAISE EXCEPTION 'Akun % wajib diisi ID tagihan (piutang/utang)', bad; END IF;
  END IF;
  UPDATE fin_journal_entries SET status = 'posted', posted_by = fin_current_membership(), posted_at = now()
  WHERE id = p_entry_id;
END $$;

CREATE OR REPLACE FUNCTION fin_reverse_entry(p_entry_id bigint, p_reason text, p_date date DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE e record; v_new bigint; v_date date;
BEGIN
  PERFORM fin_require('input');
  SELECT * INTO e FROM fin_journal_entries WHERE id = p_entry_id;
  IF e.status <> 'posted' THEN RAISE EXCEPTION 'Hanya jurnal posted yang bisa dibalik'; END IF;
  v_date := COALESCE(p_date, CASE WHEN fin_period_is_closed(e.entry_date) THEN current_date ELSE e.entry_date END);
  v_new := fin_create_entry(v_date, 'Pembalikan ' || e.entry_no || ': ' || p_reason, 'reversal', e.id::text,
    (SELECT jsonb_agg(jsonb_build_object('account', account_code, 'debit', credit, 'credit', debit,
            'description', description, 'project_id', project_id, 'party_id', party_id, 'key', obligation_key,
            'bank_ref', bank_ref, 'project_ref', project_ref, 'fund', fund_source) ORDER BY line_no)
     FROM fin_journal_lines WHERE entry_id = e.id), false);
  UPDATE fin_journal_entries SET reversal_of = e.id WHERE id = v_new;
  PERFORM fin_post_entry(v_new);
  UPDATE fin_journal_entries SET status = 'reversed' WHERE id = e.id;
  RETURN jsonb_build_object('ok', true, 'reversal_entry_id', v_new,
    'next_steps', jsonb_build_array(fin_step('finance', 'Catat ulang transaksi yang benar bila diperlukan')));
END $$;

-- Ledger: satu-satunya pintu baca laporan
CREATE OR REPLACE VIEW fin_v_ledger WITH (security_invoker = true) AS
SELECT e.entry_no AS txn_id, l.line_no, e.entry_date AS txn_date, to_char(e.entry_date,'YYYY-MM') AS period,
       l.account_code, l.debit, l.credit, (l.debit - l.credit) AS net_debit,
       l.bank_ref, COALESCE(p.name, l.project_ref) AS project_ref, l.obligation_key AS invoice_ref,
       l.description, e.is_opening, e.id AS entry_id, e.source_type, l.project_id, l.party_id
FROM fin_journal_lines l
JOIN fin_journal_entries e ON e.id = l.entry_id
LEFT JOIN fin_projects p ON p.id = l.project_id
WHERE e.status IN ('posted','reversed');

-- Saldo per ID tagihan
CREATE OR REPLACE VIEW fin_v_obligations WITH (security_invoker = true) AS
SELECT l.invoice_ref AS key, split_part(l.invoice_ref,'|',1) AS account_code,
       o.kind, o.party_id, pa.name AS party, o.project_id, o.due_date,
       min(l.txn_date) AS first_date, max(l.txn_date) AS last_date,
       sum(l.debit) AS total_debit, sum(l.credit) AS total_credit,
       CASE WHEN a.normal_balance = 'Debit' THEN sum(l.net_debit) ELSE -sum(l.net_debit) END AS outstanding,
       CASE WHEN o.due_date IS NOT NULL AND o.due_date < current_date
                 AND (CASE WHEN a.normal_balance = 'Debit' THEN sum(l.net_debit) ELSE -sum(l.net_debit) END) <> 0
            THEN current_date - o.due_date END AS days_overdue
FROM fin_v_ledger l
JOIN fin_accounts a ON a.code = split_part(l.invoice_ref,'|',1)
LEFT JOIN fin_obligations o ON o.key = l.invoice_ref
LEFT JOIN fin_parties pa ON pa.id = o.party_id
WHERE l.invoice_ref IS NOT NULL
GROUP BY l.invoice_ref, o.kind, o.party_id, pa.name, o.project_id, o.due_date, a.normal_balance;

CREATE OR REPLACE FUNCTION fin_ensure_obligation(p_key text, p_kind text, p_party int, p_project int,
                                                 p_due date, p_source text, p_source_id text, p_note text DEFAULT NULL)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
  INSERT INTO fin_obligations(key, kind, account_code, party_id, project_id, due_date, source_type, source_id, note)
  VALUES (p_key, p_kind, split_part(p_key,'|',1), p_party, p_project, p_due, p_source, p_source_id, p_note)
  ON CONFLICT (key) DO UPDATE SET due_date = COALESCE(EXCLUDED.due_date, fin_obligations.due_date),
                                  party_id = COALESCE(fin_obligations.party_id, EXCLUDED.party_id),
                                  project_id = COALESCE(fin_obligations.project_id, EXCLUDED.project_id)
$$;

-- =====================================================================
-- 2. Akses: CEO/COO memberi & mencabut akses
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_grant_access(p_membership uuid, p_role text, p_note text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
BEGIN
  PERFORM fin_require('admin');
  IF p_role NOT IN ('finance','requester','viewer') THEN RAISE EXCEPTION 'Peran % tidak dikenal', p_role; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.memberships WHERE id = p_membership AND status = 'active') THEN
    RAISE EXCEPTION 'Anggota tidak aktif / tidak ditemukan';
  END IF;
  INSERT INTO fin_access_grants(membership_id, role, granted_by, note)
  VALUES (p_membership, p_role, COALESCE(fin_current_membership(), '00000000-0000-0000-0000-000000000000'), p_note)
  ON CONFLICT (membership_id) DO UPDATE SET role = EXCLUDED.role, granted_by = EXCLUDED.granted_by,
    granted_at = now(), revoked_at = NULL, revoked_by = NULL, note = EXCLUDED.note;
  RETURN jsonb_build_object('ok', true, 'role', p_role);
END $$;

CREATE OR REPLACE FUNCTION fin_revoke_access(p_membership uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
BEGIN
  PERFORM fin_require('admin');
  UPDATE fin_access_grants SET revoked_at = now(), revoked_by = fin_current_membership()
  WHERE membership_id = p_membership AND revoked_at IS NULL;
  RETURN jsonb_build_object('ok', FOUND);
END $$;

CREATE OR REPLACE FUNCTION fin_whoami() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
  SELECT jsonb_build_object('membership_id', fin_current_membership(), 'role', fin_role(),
    'can', jsonb_build_object('read', fin_can('read'), 'input', fin_can('input'), 'request', fin_can('request'),
                              'approve', fin_can('approve'), 'admin', fin_can('admin')))
$$;

-- =====================================================================
-- 3. Pihak, proyek dari deal, RAB
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_upsert_party(p_name text, p_kind text) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE v int;
BEGIN
  SELECT id INTO v FROM fin_parties WHERE lower(name) = lower(trim(p_name)) AND kind = p_kind;
  IF v IS NULL THEN
    INSERT INTO fin_parties(name, kind) VALUES (trim(p_name), p_kind) RETURNING id INTO v;
  END IF;
  RETURN v;
END $$;

CREATE OR REPLACE FUNCTION fin_guess_service_line(p_bu text) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT s.key FROM fin_service_lines s, unnest(s.bu_keywords) kw
  WHERE p_bu ILIKE '%' || kw || '%' ORDER BY length(kw) DESC LIMIT 1
$$;

-- Deal Won di pipeline Ruang Kawan → proyek keuangan (otomatis)
CREATE OR REPLACE FUNCTION fin_project_from_deal(p_lead_id uuid, p_service_line text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE d record; v_party int; v_id int; v_sl text; steps jsonb := '[]';
BEGIN
  PERFORM fin_require('input');
  SELECT * INTO d FROM fin_src_deals WHERE id = p_lead_id;
  IF d.id IS NULL THEN RAISE EXCEPTION 'Deal tidak ditemukan'; END IF;
  IF d.stage <> 'Won' THEN RAISE EXCEPTION 'Deal belum Won (tahap: %)', d.stage; END IF;
  SELECT id INTO v_id FROM fin_projects WHERE pipeline_lead_id = p_lead_id;
  IF v_id IS NOT NULL THEN
    RETURN jsonb_build_object('ok', true, 'project_id', v_id, 'sudah_ada', true);
  END IF;
  v_party := fin_upsert_party(d.account_name, 'client');
  v_sl := COALESCE(p_service_line, fin_guess_service_line(d.business_unit));
  INSERT INTO fin_projects(code, name, client_party_id, service_line, contract_value, start_date, pipeline_lead_id)
  VALUES (d.lead_code, d.account_name || COALESCE(' — ' || d.business_unit, ''), v_party, v_sl,
          COALESCE(d.won_value, d.deal_value, 0), COALESCE(d.won_at::date, current_date), p_lead_id)
  RETURNING id INTO v_id;
  steps := steps || fin_step('project lead', 'Isi RAB: HPP per vendor, fee, dan overhead sebelum ada pengeluaran');
  IF v_sl IS NULL THEN steps := steps || fin_step('finance', 'Pilih lini layanan proyek agar akun pendapatan & HPP benar'); END IF;
  IF COALESCE(d.won_value, d.deal_value, 0) = 0 THEN steps := steps || fin_step('BD', 'Isi nilai kontrak Won di pipeline'); END IF;
  RETURN jsonb_build_object('ok', true, 'project_id', v_id, 'next_steps', steps);
END $$;

-- Ganti seluruh baris RAB proyek (selama RAB masih draft)
-- p_lines: [{category, description, qty, unit, unit_price, account, vendor}]
CREATE OR REPLACE FUNCTION fin_set_rab(p_project_id int, p_lines jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE pr record; v jsonb; n int := 0; s record; steps jsonb := '[]'; target numeric;
BEGIN
  PERFORM fin_require('input');
  SELECT p.*, sl.hpp_account INTO pr FROM fin_projects p LEFT JOIN fin_service_lines sl ON sl.key = p.service_line
  WHERE p.id = p_project_id;
  IF pr.id IS NULL THEN RAISE EXCEPTION 'Proyek tidak ditemukan'; END IF;
  IF pr.rab_status = 'disetujui' THEN RAISE EXCEPTION 'RAB sudah disetujui; minta CEO/COO membuka kembali'; END IF;
  DELETE FROM fin_rab_lines WHERE project_id = p_project_id;
  FOR v IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
    n := n + 1;
    INSERT INTO fin_rab_lines(project_id, line_no, category, description, qty, unit, unit_price, account_code, vendor_party_id)
    VALUES (p_project_id, n, v->>'category', v->>'description', COALESCE((v->>'qty')::numeric,1), v->>'unit',
            (v->>'unit_price')::numeric,
            COALESCE(v->>'account', CASE WHEN v->>'category' = 'hpp' THEN pr.hpp_account END),
            CASE WHEN v->>'vendor' IS NOT NULL THEN fin_upsert_party(v->>'vendor','vendor') END);
  END LOOP;
  SELECT * INTO s FROM fin_v_project_control WHERE project_id = p_project_id;
  target := COALESCE(fin_setting('target_gross_margin')::numeric, 0.25);
  steps := steps || fin_step('CEO/COO', 'Setujui RAB agar pengajuan biaya proyek bisa dibandingkan dengan RAB');
  IF s.rab_margin_pct < target THEN
    steps := steps || fin_step('CEO/COO', format('Margin RAB %s%% di bawah target %s%% — cek harga vendor atau nilai kontrak',
                                round(s.rab_margin_pct*100,1), round(target*100)));
  END IF;
  steps := steps || fin_step('finance', 'Terbitkan invoice sesuai termin pembayaran klien');
  RETURN jsonb_build_object('ok', true, 'lines', n, 'rab_hpp', s.rab_hpp, 'rab_margin', s.rab_margin,
                            'rab_margin_pct', s.rab_margin_pct, 'next_steps', steps);
END $$;

CREATE OR REPLACE FUNCTION fin_approve_rab(p_project_id int) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
BEGIN
  PERFORM fin_require('approve');
  IF NOT EXISTS (SELECT 1 FROM fin_rab_lines WHERE project_id = p_project_id) THEN RAISE EXCEPTION 'RAB masih kosong'; END IF;
  UPDATE fin_projects SET rab_status = 'disetujui', rab_approved_by = fin_current_membership(), rab_approved_at = now()
  WHERE id = p_project_id;
  INSERT INTO fin_approvals(entity_type, entity_id, decision, decided_by)
  VALUES ('rab', p_project_id::text, 'setuju', COALESCE(fin_current_membership(), '00000000-0000-0000-0000-000000000000'))
  ON CONFLICT DO NOTHING;
  RETURN jsonb_build_object('ok', true, 'next_steps', jsonb_build_array(
    fin_step('pemohon', 'Ajukan uang muka biaya proyek mengacu pada baris RAB'),
    fin_step('finance', 'Terbitkan invoice termin pertama bila belum')));
END $$;

-- =====================================================================
-- 4. Invoice → piutang + pendapatan + PPh final (otomatis)
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_issue_invoice(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE pr record; v_party int; v_no text; v_rev text; v_amt numeric; v_pph numeric; v_date date; v_due date;
        v_id int; v_entry bigint; k_ar text; k_pph text; pph_due date;
BEGIN
  PERFORM fin_require('input');
  v_date := (p->>'invoice_date')::date;
  v_amt  := (p->>'amount')::numeric;
  SELECT pj.*, sl.revenue_account INTO pr FROM fin_projects pj LEFT JOIN fin_service_lines sl ON sl.key = pj.service_line
  WHERE pj.id = (p->>'project_id')::int;
  v_party := COALESCE((p->>'party_id')::int, pr.client_party_id);
  IF v_party IS NULL THEN RAISE EXCEPTION 'Klien invoice wajib diisi'; END IF;
  v_rev := COALESCE(p->>'revenue_account', pr.revenue_account);
  IF v_rev IS NULL THEN RAISE EXCEPTION 'Akun pendapatan belum jelas: pilih lini layanan proyek'; END IF;
  v_no := COALESCE(p->>'invoice_no', 'INV/CI/' || to_char(v_date,'YYYY/MM') || '/' ||
           lpad((SELECT count(*)+1 FROM fin_invoices WHERE date_trunc('month', invoice_date) = date_trunc('month', v_date))::text, 3, '0'));
  v_due := COALESCE((p->>'due_date')::date, v_date + COALESCE(fin_setting('invoice_terms_days')::int, 14));
  v_pph := round(v_amt * fin_setting('pph_final_rate')::numeric, 0);
  k_ar  := '1130|' || v_no;
  k_pph := fin_setting('pph_final_payment_ref') || '-' || to_char(v_date,'YYYYMM');
  pph_due := (date_trunc('month', v_date) + interval '1 month')::date + (fin_setting('pph_final_due_day')::int - 1);

  INSERT INTO fin_invoices(invoice_no, invoice_date, due_date, party_id, project_id, term_label, amount,
                           revenue_account, pph_final, description, status, created_by)
  VALUES (v_no, v_date, v_due, v_party, pr.id, p->>'term_label', v_amt, v_rev, v_pph, p->>'description', 'terbit',
          fin_current_membership())
  RETURNING id INTO v_id;

  PERFORM fin_ensure_obligation(k_ar, 'piutang', v_party, pr.id, v_due, 'invoice', v_id::text);
  PERFORM fin_ensure_obligation(k_pph, 'utang_pajak', NULL, NULL, pph_due, 'pph_final', to_char(v_date,'YYYY-MM'),
                                'PPh final 0,5% masa ' || to_char(v_date,'MM/YYYY'));
  v_entry := fin_create_entry(v_date, 'Invoice ' || v_no || COALESCE(' — ' || pr.name, ''), 'invoice', v_id::text,
    jsonb_build_array(
      jsonb_build_object('account','1130','debit',v_amt,'key',k_ar,'party_id',v_party,'project_id',pr.id,'fund','Akrual'),
      jsonb_build_object('account',v_rev,'credit',v_amt,'party_id',v_party,'project_id',pr.id,'fund','Akrual'),
      jsonb_build_object('account',fin_setting('pph_final_expense_acct'),'debit',v_pph,'project_id',pr.id,
                         'description','PPh final 0,5% atas ' || v_no,'fund','Akrual'),
      jsonb_build_object('account',fin_setting('pph_final_payable_acct'),'credit',v_pph,'key',k_pph,
                         'description','PPh final 0,5% atas ' || v_no,'fund','Akrual')));
  UPDATE fin_invoices SET journal_entry_id = v_entry WHERE id = v_id;

  RETURN jsonb_build_object('ok', true, 'invoice_id', v_id, 'invoice_no', v_no, 'journal_entry_id', v_entry,
    'piutang', v_amt, 'pph_final', v_pph,
    'next_steps', jsonb_build_array(
      fin_step('finance', 'Kirim invoice ke klien dan lampirkan PDF-nya di sini'),
      fin_step('finance', format('Pantau pembayaran %s; jatuh tempo %s', fin_rp(v_amt), to_char(v_due,'DD Mon YYYY'))),
      fin_step('finance', format('PPh final %s masuk utang pajak; setor paling lambat %s', fin_rp(v_pph), to_char(pph_due,'DD Mon YYYY')))));
END $$;

CREATE OR REPLACE FUNCTION fin_void_invoice(p_invoice_id int, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE i record; r jsonb;
BEGIN
  PERFORM fin_require('approve');
  SELECT * INTO i FROM fin_invoices WHERE id = p_invoice_id;
  IF i.status <> 'terbit' THEN RAISE EXCEPTION 'Invoice tidak dalam status terbit'; END IF;
  IF EXISTS (SELECT 1 FROM fin_v_obligations WHERE key = '1130|' || i.invoice_no AND total_credit > 0) THEN
    RAISE EXCEPTION 'Invoice sudah ada pembayaran; catat retur/pengurang, bukan batal';
  END IF;
  r := fin_reverse_entry(i.journal_entry_id, 'Invoice dibatalkan: ' || p_reason);
  UPDATE fin_invoices SET status = 'batal' WHERE id = p_invoice_id;
  RETURN r;
END $$;

-- =====================================================================
-- 5. Input transaksi finance (draft → posting → jurnal)
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_save_transaction(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE v_id int; t record; steps jsonb := '[]'; da record; ca record;
BEGIN
  PERFORM fin_require('input');
  v_id := (p->>'id')::int;
  IF v_id IS NULL THEN
    INSERT INTO fin_transactions(txn_date, description, amount, debit_account, credit_account, debit_key, credit_key,
                                 project_id, party_id, fund_source, bank_line_id, chat_input_id, created_by)
    VALUES ((p->>'txn_date')::date, p->>'description', (p->>'amount')::numeric, p->>'debit_account', p->>'credit_account',
            NULLIF(p->>'debit_key',''), NULLIF(p->>'credit_key',''), (p->>'project_id')::int, (p->>'party_id')::int,
            COALESCE(p->>'fund_source','Bank'), NULLIF(p->>'bank_line_id',''), (p->>'chat_input_id')::int, fin_current_membership())
    RETURNING id INTO v_id;
  ELSE
    UPDATE fin_transactions SET
      txn_date = COALESCE((p->>'txn_date')::date, txn_date), description = COALESCE(p->>'description', description),
      amount = COALESCE((p->>'amount')::numeric, amount), debit_account = COALESCE(p->>'debit_account', debit_account),
      credit_account = COALESCE(p->>'credit_account', credit_account),
      debit_key = CASE WHEN p ? 'debit_key' THEN NULLIF(p->>'debit_key','') ELSE debit_key END,
      credit_key = CASE WHEN p ? 'credit_key' THEN NULLIF(p->>'credit_key','') ELSE credit_key END,
      project_id = CASE WHEN p ? 'project_id' THEN (p->>'project_id')::int ELSE project_id END,
      party_id = CASE WHEN p ? 'party_id' THEN (p->>'party_id')::int ELSE party_id END,
      fund_source = COALESCE(p->>'fund_source', fund_source),
      bank_line_id = CASE WHEN p ? 'bank_line_id' THEN NULLIF(p->>'bank_line_id','') ELSE bank_line_id END
    WHERE id = v_id AND status = 'draft';
    IF NOT FOUND THEN RAISE EXCEPTION 'Transaksi % tidak ada atau sudah diposting', v_id; END IF;
  END IF;
  SELECT * INTO t FROM fin_transactions WHERE id = v_id;
  SELECT * INTO da FROM fin_accounts WHERE code = t.debit_account;
  SELECT * INTO ca FROM fin_accounts WHERE code = t.credit_account;
  IF da.needs_id_tagihan AND t.debit_key IS NULL THEN
    steps := steps || fin_step('finance', format('Isi ID tagihan untuk akun %s %s', da.code, da.name));
  END IF;
  IF ca.needs_id_tagihan AND t.credit_key IS NULL THEN
    steps := steps || fin_step('finance', format('Isi ID tagihan untuk akun %s %s', ca.code, ca.name));
  END IF;
  IF left(t.debit_account,1) = '5' AND t.project_id IS NULL THEN
    steps := steps || fin_step('finance', 'Biaya HPP wajib dikaitkan ke proyek');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM fin_attachments WHERE entity_type = 'transaction' AND entity_id = v_id::text) THEN
    steps := steps || fin_step('finance', 'Unggah bukti (nota/transfer)');
  END IF;
  steps := steps || fin_step('finance', 'Periksa lalu posting transaksi');
  RETURN jsonb_build_object('ok', true, 'transaction_id', v_id, 'next_steps', steps);
END $$;

CREATE OR REPLACE FUNCTION fin_post_transaction(p_id int) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE t record; v_entry bigint; steps jsonb := '[]';
BEGIN
  PERFORM fin_require('input');
  SELECT * INTO t FROM fin_transactions WHERE id = p_id FOR UPDATE;
  IF t.status <> 'draft' THEN RAISE EXCEPTION 'Transaksi sudah %', t.status; END IF;
  IF t.debit_key IS NOT NULL THEN
    PERFORM fin_ensure_obligation(t.debit_key, fin_kind_for(t.debit_account), t.party_id, t.project_id, NULL, 'transaction', p_id::text);
  END IF;
  IF t.credit_key IS NOT NULL THEN
    PERFORM fin_ensure_obligation(t.credit_key, fin_kind_for(t.credit_account), t.party_id, t.project_id, NULL, 'transaction', p_id::text);
  END IF;
  v_entry := fin_create_entry(t.txn_date, t.description, 'transaction', p_id::text, jsonb_build_array(
    jsonb_build_object('account', t.debit_account, 'debit', t.amount, 'key', t.debit_key, 'project_id', t.project_id,
                       'party_id', t.party_id, 'bank_ref', t.bank_line_id, 'fund', t.fund_source),
    jsonb_build_object('account', t.credit_account, 'credit', t.amount, 'key', t.credit_key, 'project_id', t.project_id,
                       'party_id', t.party_id, 'bank_ref', t.bank_line_id, 'fund', t.fund_source)));
  UPDATE fin_transactions SET status = 'posted', journal_entry_id = v_entry WHERE id = p_id;
  IF t.bank_line_id IS NOT NULL THEN
    UPDATE fin_bank_lines SET match_status = 'cocok', matched_entry_id = v_entry, matched_by = fin_current_membership(),
           matched_at = now() WHERE id = t.bank_line_id;
  ELSIF t.fund_source = 'Bank' THEN
    steps := steps || fin_step('finance', 'Cocokkan dengan mutasi bank saat rekening koran diunggah');
  END IF;
  IF t.credit_key LIKE '1130|%' THEN
    steps := steps || fin_step('finance', 'Kirim kuitansi pelunasan ke klien');
  END IF;
  IF t.debit_key LIKE fin_setting('pph_final_payment_ref') || '%' THEN
    steps := steps || fin_step('finance', 'Simpan bukti penerimaan negara (BPN) setoran PPh final');
  END IF;
  RETURN jsonb_build_object('ok', true, 'journal_entry_id', v_entry, 'next_steps', steps);
END $$;

CREATE OR REPLACE FUNCTION fin_kind_for(p_account text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE p_account WHEN '1130' THEN 'piutang' WHEN '2120' THEN 'piutang' WHEN '2110' THEN 'utang_vendor'
                        WHEN '2140' THEN 'utang_pajak' WHEN '1140' THEN 'uang_muka' WHEN '2150' THEN 'utang_tim'
                        WHEN '2190' THEN 'utang_lain' ELSE 'lainnya' END
$$;

-- Pelunasan invoice (jalan pintas dari layar Invoice/Mutasi Bank)
CREATE OR REPLACE FUNCTION fin_receive_payment(p_invoice_id int, p_date date, p_amount numeric,
                                               p_bank_line_id text DEFAULT NULL, p_fund text DEFAULT 'Bank')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE i record; v_t jsonb; ob numeric;
BEGIN
  PERFORM fin_require('input');
  SELECT * INTO i FROM fin_invoices WHERE id = p_invoice_id AND status = 'terbit';
  IF i.id IS NULL THEN RAISE EXCEPTION 'Invoice tidak ditemukan / tidak terbit'; END IF;
  SELECT outstanding INTO ob FROM fin_v_obligations WHERE key = '1130|' || i.invoice_no;
  IF p_amount > ob THEN RAISE EXCEPTION 'Pembayaran % melebihi sisa piutang %', fin_rp(p_amount), fin_rp(ob); END IF;
  v_t := fin_save_transaction(jsonb_build_object('txn_date', p_date, 'description', 'Pelunasan ' || i.invoice_no,
          'amount', p_amount, 'debit_account', CASE WHEN p_fund = 'Kas Kecil' THEN '1120' ELSE '1110' END,
          'credit_account', '1130', 'credit_key', '1130|' || i.invoice_no, 'party_id', i.party_id,
          'project_id', i.project_id, 'fund_source', p_fund, 'bank_line_id', p_bank_line_id));
  RETURN fin_post_transaction((v_t->>'transaction_id')::int)
         || jsonb_build_object('sisa_piutang', ob - p_amount);
END $$;

-- =====================================================================
-- 6. Rekening koran: impor, saran pasangan, konfirmasi
-- =====================================================================
-- p: {file_name, sha256, parser, account_code, lines:[{date, memo, amount_in, amount_out, balance}]}
CREATE OR REPLACE FUNCTION fin_import_bank(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE v_imp int; v jsonb; n int := 0; dup int := 0; fp text; v_acc text; v_id text; sug int; unk int;
BEGIN
  PERFORM fin_require('input');
  IF EXISTS (SELECT 1 FROM fin_bank_imports WHERE sha256 = p->>'sha256') THEN
    RAISE EXCEPTION 'File rekening koran ini sudah pernah diimpor';
  END IF;
  v_acc := COALESCE(p->>'account_code', '1110');
  INSERT INTO fin_bank_imports(account_code, bank, file_name, sha256, parser, imported_by)
  VALUES (v_acc, COALESCE(p->>'bank','Mandiri'), p->>'file_name', p->>'sha256', p->>'parser', fin_current_membership())
  RETURNING id INTO v_imp;
  FOR v IN SELECT * FROM jsonb_array_elements(p->'lines') LOOP
    fp := v_acc || '|' || (v->>'date') || '|' || COALESCE((v->>'amount_in')::numeric,0) || '|' ||
          COALESCE((v->>'amount_out')::numeric,0) || '|' || COALESCE(v->>'balance','') || '|' || COALESCE(upper(v->>'memo'),'');
    IF EXISTS (SELECT 1 FROM fin_bank_lines WHERE fingerprint = md5(fp)) THEN dup := dup + 1; CONTINUE; END IF;
    n := n + 1;
    v_id := 'BL' || v_imp || '-' || lpad(n::text, 4, '0');
    INSERT INTO fin_bank_lines(id, bank_import_id, account_code, line_date, memo, amount_in, amount_out, running_balance, fingerprint)
    VALUES (v_id, v_imp, v_acc, (v->>'date')::date, v->>'memo', COALESCE((v->>'amount_in')::numeric,0),
            COALESCE((v->>'amount_out')::numeric,0), (v->>'balance')::numeric, md5(fp));
    PERFORM fin_suggest_match(v_id);
  END LOOP;
  UPDATE fin_bank_imports SET row_count = n + dup, rows_new = n, rows_duplicate = dup,
    period_start = (SELECT min(line_date) FROM fin_bank_lines WHERE bank_import_id = v_imp),
    period_end = (SELECT max(line_date) FROM fin_bank_lines WHERE bank_import_id = v_imp)
  WHERE id = v_imp;
  SELECT count(*) FILTER (WHERE match_status IN ('disarankan','cocok')), count(*) FILTER (WHERE match_status = 'baru')
    INTO sug, unk FROM fin_bank_lines WHERE bank_import_id = v_imp;
  RETURN jsonb_build_object('ok', true, 'bank_import_id', v_imp, 'baru', n, 'duplikat', dup, 'disarankan', sug, 'belum_dikenali', unk,
    'next_steps', jsonb_build_array(
      fin_step('finance', format('Periksa %s baris yang punya saran pasangan, lalu setujui', sug)),
      fin_step('finance', format('Isi akun untuk %s baris yang belum dikenali (atau ketik lewat chat)', unk)),
      fin_step('finance', 'Setelah semua cocok, cek "Bank cocok" di Tutup Buku harus 0')));
END $$;

-- Mesin pencocok: urutan aturan dari yang paling pasti
CREATE OR REPLACE FUNCTION fin_suggest_match(p_line_id text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE b record; s jsonb; o record; t record; r record; q record;
BEGIN
  SELECT * INTO b FROM fin_bank_lines WHERE id = p_line_id;
  -- a. transaksi bank yang sudah diposting, nominal sama, ±3 hari, belum terpasang
  SELECT e.id, e.entry_no, e.description INTO t
  FROM fin_journal_entries e JOIN fin_journal_lines l ON l.entry_id = e.id
  WHERE e.status = 'posted' AND l.account_code = b.account_code AND l.bank_ref IS NULL
    AND ((b.amount_in > 0 AND l.debit = b.amount_in) OR (b.amount_out > 0 AND l.credit = b.amount_out))
    AND abs(e.entry_date - b.line_date) <= 3
    AND NOT EXISTS (SELECT 1 FROM fin_bank_lines x WHERE x.matched_entry_id = e.id)
  ORDER BY abs(e.entry_date - b.line_date) LIMIT 1;
  IF t.id IS NOT NULL THEN
    s := jsonb_build_object('type','link_entry','entry_id',t.id,'entry_no',t.entry_no,'reason','Jurnal bank dengan nominal & tanggal berdekatan: '||t.description,'confidence',0.9);
  END IF;
  -- b. uang masuk = sisa piutang invoice
  IF s IS NULL AND b.amount_in > 0 THEN
    SELECT key, party INTO o FROM fin_v_obligations WHERE account_code = '1130' AND outstanding = b.amount_in
    ORDER BY (upper(b.memo) LIKE '%' || upper(split_part(COALESCE(party,''),' ',1)) || '%') DESC, due_date LIMIT 1;
    IF o.key IS NOT NULL THEN
      s := jsonb_build_object('type','new_transaction','debit_account',b.account_code,'credit_account','1130','credit_key',o.key,
           'description','Pelunasan '||split_part(o.key,'|',2)||COALESCE(' — '||o.party,''),'reason','Nominal sama dengan sisa piutang','confidence',0.8);
    END IF;
  END IF;
  -- c. uang keluar = pengajuan disetujui yang belum dibayar
  IF s IS NULL AND b.amount_out > 0 THEN
    SELECT id, request_no, purpose INTO q FROM fin_requests WHERE status = 'disetujui' AND amount = b.amount_out
    ORDER BY abs(COALESCE(needed_by, b.line_date) - b.line_date) LIMIT 1;
    IF q.id IS NOT NULL THEN
      s := jsonb_build_object('type','pay_request','request_id',q.id,'request_no',q.request_no,
           'reason','Nominal sama dengan pengajuan disetujui: '||q.purpose,'confidence',0.8);
    END IF;
  END IF;
  -- d. uang keluar = utang (vendor, pajak, tim) yang terbuka
  IF s IS NULL AND b.amount_out > 0 THEN
    SELECT key, party INTO o FROM fin_v_obligations WHERE account_code IN ('2110','2140','2150','2190') AND outstanding = b.amount_out
    ORDER BY due_date NULLS LAST LIMIT 1;
    IF o.key IS NOT NULL THEN
      s := jsonb_build_object('type','new_transaction','debit_account',split_part(o.key,'|',1),'debit_key',o.key,
           'credit_account',b.account_code,'description','Pembayaran '||split_part(o.key,'|',2),
           'reason','Nominal sama dengan utang terbuka','confidence',0.7);
    END IF;
  END IF;
  -- e. aturan kata kunci (biaya admin, bunga, pajak bunga, dll.)
  IF s IS NULL THEN
    SELECT * INTO r FROM fin_match_rules
    WHERE b.memo ~* pattern AND (direction = 'any' OR (direction = 'in' AND b.amount_in > 0) OR (direction = 'out' AND b.amount_out > 0))
    ORDER BY priority LIMIT 1;
    IF r.id IS NOT NULL THEN
      s := jsonb_build_object('type','new_transaction',
           'debit_account', CASE WHEN b.amount_in > 0 THEN b.account_code ELSE r.account_code END,
           'credit_account', CASE WHEN b.amount_in > 0 THEN r.account_code ELSE b.account_code END,
           'description', r.description, 'reason','Aturan: '||r.description,'confidence',0.6);
    END IF;
  END IF;
  UPDATE fin_bank_lines SET suggestion = s, match_status = CASE WHEN s IS NULL THEN 'baru' ELSE 'disarankan' END
  WHERE id = p_line_id AND match_status IN ('baru','disarankan');
  RETURN s;
END $$;

-- Konfirmasi satu baris mutasi: terima saran atau isi sendiri (p_override = isi transaksi)
CREATE OR REPLACE FUNCTION fin_confirm_bank_line(p_line_id text, p_override jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE b record; s jsonb; v_t jsonb; r jsonb;
BEGIN
  PERFORM fin_require('input');
  SELECT * INTO b FROM fin_bank_lines WHERE id = p_line_id FOR UPDATE;
  IF b.match_status IN ('cocok','historis') THEN RAISE EXCEPTION 'Baris % sudah %', p_line_id, b.match_status; END IF;
  s := COALESCE(p_override, b.suggestion);
  IF s IS NULL THEN RAISE EXCEPTION 'Belum ada saran; isi akun lawan dulu'; END IF;
  IF s->>'type' = 'ignore' THEN
    UPDATE fin_bank_lines SET match_status = 'diabaikan', matched_by = fin_current_membership(), matched_at = now() WHERE id = p_line_id;
    RETURN jsonb_build_object('ok', true);
  ELSIF s->>'type' = 'link_entry' THEN
    UPDATE fin_bank_lines SET match_status = 'cocok', matched_entry_id = (s->>'entry_id')::bigint,
           matched_by = fin_current_membership(), matched_at = now() WHERE id = p_line_id;
    RETURN jsonb_build_object('ok', true, 'journal_entry_id', (s->>'entry_id')::bigint);
  ELSIF s->>'type' = 'pay_request' THEN
    RETURN fin_pay_request((s->>'request_id')::int, b.line_date, CASE WHEN b.account_code = '1120' THEN 'Kas Kecil' ELSE 'Bank' END, p_line_id);
  ELSE
    v_t := fin_save_transaction(jsonb_build_object(
      'txn_date', b.line_date, 'description', COALESCE(s->>'description', b.memo),
      'amount', b.amount_in + b.amount_out,
      'debit_account', COALESCE(s->>'debit_account', CASE WHEN b.amount_in > 0 THEN b.account_code END),
      'credit_account', COALESCE(s->>'credit_account', CASE WHEN b.amount_out > 0 THEN b.account_code END),
      'debit_key', s->>'debit_key', 'credit_key', s->>'credit_key',
      'project_id', s->>'project_id', 'party_id', s->>'party_id',
      'fund_source', 'Bank', 'bank_line_id', p_line_id));
    r := fin_post_transaction((v_t->>'transaction_id')::int);
    RETURN r || jsonb_build_object('transaction_id', (v_t->>'transaction_id')::int);
  END IF;
END $$;

-- Usulan dari chat / parser AI disimpan dulu, dibuat transaksi setelah dikonfirmasi
CREATE OR REPLACE FUNCTION fin_chat_propose(p_text text, p_parsed jsonb, p_confidence numeric, p_parser text DEFAULT 'rules')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE v_id int; miss jsonb := '[]';
BEGIN
  PERFORM fin_require('input');
  INSERT INTO fin_chat_inputs(raw_text, parsed, confidence, parser, created_by)
  VALUES (p_text, p_parsed, p_confidence, p_parser, fin_current_membership()) RETURNING id INTO v_id;
  IF p_parsed->>'amount' IS NULL THEN miss := miss || fin_step('finance','Sebutkan nominalnya'); END IF;
  IF p_parsed->>'debit_account' IS NULL OR p_parsed->>'credit_account' IS NULL THEN
    miss := miss || fin_step('finance','Pilih akun biaya/pendapatan dan sumber dana (bank/kas kecil)');
  END IF;
  RETURN jsonb_build_object('ok', true, 'chat_input_id', v_id, 'usulan', p_parsed,
    'next_steps', miss || fin_step('finance','Periksa usulan lalu tekan Buat transaksi'));
END $$;

CREATE OR REPLACE FUNCTION fin_chat_confirm(p_chat_id int, p_edits jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE c record; r jsonb;
BEGIN
  PERFORM fin_require('input');
  SELECT * INTO c FROM fin_chat_inputs WHERE id = p_chat_id AND status = 'diusulkan';
  IF c.id IS NULL THEN RAISE EXCEPTION 'Usulan chat tidak ditemukan / sudah diproses'; END IF;
  r := fin_save_transaction((c.parsed - 'confidence' - 'notes') || p_edits || jsonb_build_object('chat_input_id', p_chat_id));
  UPDATE fin_chat_inputs SET status = 'dibuat', transaction_id = (r->>'transaction_id')::int WHERE id = p_chat_id;
  RETURN r;
END $$;

-- =====================================================================
-- 7. Pengajuan → persetujuan → pembayaran → REALISASI
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_submit_request(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE v_id int; v_no text; v_amt numeric; v_need int; thr numeric; v_me uuid; rab numeric; used numeric; steps jsonb := '[]';
BEGIN
  PERFORM fin_require('request');
  v_me := COALESCE(fin_current_membership(), (p->>'requested_by')::uuid);
  IF v_me IS NULL THEN RAISE EXCEPTION 'Pemohon tidak dikenali'; END IF;
  v_amt := (p->>'amount')::numeric;
  thr := NULLIF(fin_setting('approval_threshold'),'')::numeric;
  v_need := CASE WHEN thr IS NOT NULL AND v_amt >= thr THEN 2 ELSE 1 END;
  v_no := 'PJ-' || to_char(current_date,'YYMM') || '-' ||
          lpad((SELECT count(*)+1 FROM fin_requests WHERE date_trunc('month', created_at) = date_trunc('month', now()))::text, 3, '0');
  INSERT INTO fin_requests(request_no, kind, requested_by, payee_party_id, project_id, account_code, amount, purpose,
                           needed_by, approvals_needed)
  VALUES (v_no, COALESCE(p->>'kind','uang_muka'), v_me,
          COALESCE((p->>'payee_party_id')::int, CASE WHEN p->>'payee' IS NOT NULL THEN fin_upsert_party(p->>'payee','team') END),
          (p->>'project_id')::int, p->>'account_code', v_amt, p->>'purpose', (p->>'needed_by')::date, v_need)
  RETURNING id INTO v_id;
  IF (p->>'project_id') IS NOT NULL THEN
    SELECT rab_hpp, actual_hpp + committed + v_amt INTO rab, used FROM fin_v_project_control WHERE project_id = (p->>'project_id')::int;
    IF rab IS NOT NULL AND used > rab THEN
      steps := steps || fin_step('CEO/COO', format('Total biaya proyek + pengajuan ini %s melebihi RAB %s', fin_rp(used), fin_rp(rab)));
    END IF;
  END IF;
  steps := steps || fin_step('CEO/COO', CASE WHEN v_need = 2
             THEN format('Nominal ≥ %s: perlu persetujuan CEO dan COO', fin_rp(thr))
             ELSE 'Perlu satu persetujuan CEO atau COO (bukan pemohon)' END);
  RETURN jsonb_build_object('ok', true, 'request_id', v_id, 'request_no', v_no, 'approvals_needed', v_need, 'next_steps', steps);
END $$;

CREATE OR REPLACE FUNCTION fin_decide_request(p_request_id int, p_decision text, p_note text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE q record; v_me uuid; n int;
BEGIN
  PERFORM fin_require('approve');
  v_me := COALESCE(fin_current_membership(), NULLIF(current_setting('app.actor_membership', true),'')::uuid);
  SELECT * INTO q FROM fin_requests WHERE id = p_request_id FOR UPDATE;
  IF q.status <> 'diajukan' THEN RAISE EXCEPTION 'Pengajuan % sudah %', q.request_no, q.status; END IF;
  IF v_me = q.requested_by THEN RAISE EXCEPTION 'Pemohon tidak boleh menyetujui pengajuannya sendiri'; END IF;
  INSERT INTO fin_approvals(entity_type, entity_id, decision, decided_by, note)
  VALUES ('request', p_request_id::text, p_decision, v_me, p_note);
  IF p_decision = 'tolak' THEN
    UPDATE fin_requests SET status = 'ditolak' WHERE id = p_request_id;
    RETURN jsonb_build_object('ok', true, 'status', 'ditolak',
      'next_steps', jsonb_build_array(fin_step('pemohon', 'Baca catatan penolakan; ajukan ulang bila perlu')));
  END IF;
  SELECT count(*) INTO n FROM fin_approvals WHERE entity_type = 'request' AND entity_id = p_request_id::text AND decision = 'setuju';
  IF n >= q.approvals_needed THEN
    UPDATE fin_requests SET status = 'disetujui' WHERE id = p_request_id;
    RETURN jsonb_build_object('ok', true, 'status', 'disetujui', 'next_steps', jsonb_build_array(
      fin_step('finance', format('Transfer %s ke penerima lalu catat pembayaran (atau cocokkan dari mutasi bank)', fin_rp(q.amount)))));
  END IF;
  RETURN jsonb_build_object('ok', true, 'status', 'diajukan', 'persetujuan', n || '/' || q.approvals_needed,
    'next_steps', jsonb_build_array(fin_step('CEO/COO', 'Menunggu persetujuan kedua')));
END $$;

-- Bayar: uang muka → 1140 (bukan biaya); reimburse → melunasi 2150
CREATE OR REPLACE FUNCTION fin_pay_request(p_request_id int, p_date date, p_fund text DEFAULT 'Bank', p_bank_line_id text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE q record; v_entry bigint; k text; cash text; amt numeric;
BEGIN
  PERFORM fin_require('input');
  SELECT * INTO q FROM fin_requests WHERE id = p_request_id FOR UPDATE;
  cash := CASE WHEN p_fund = 'Kas Kecil' THEN '1120' ELSE '1110' END;
  IF q.kind = 'uang_muka' THEN
    IF q.status <> 'disetujui' THEN RAISE EXCEPTION 'Pengajuan % belum disetujui (status %)', q.request_no, q.status; END IF;
    k := '1140|' || q.request_no; amt := q.amount;
    PERFORM fin_ensure_obligation(k, 'uang_muka', q.payee_party_id, q.project_id, NULL, 'request', q.id::text, q.purpose);
    v_entry := fin_create_entry(p_date, 'Uang muka ' || q.request_no || ': ' || q.purpose, 'request_payment', q.id::text,
      jsonb_build_array(
        jsonb_build_object('account','1140','debit',amt,'key',k,'party_id',q.payee_party_id,'project_id',q.project_id,'fund',p_fund,'bank_ref',p_bank_line_id),
        jsonb_build_object('account',cash,'credit',amt,'party_id',q.payee_party_id,'project_id',q.project_id,'fund',p_fund,'bank_ref',p_bank_line_id)));
    UPDATE fin_requests SET status = 'dibayar', paid_entry_id = v_entry, paid_amount = amt WHERE id = q.id;
  ELSE  -- reimburse: dibayar setelah realisasi
    IF q.status <> 'direalisasi' THEN RAISE EXCEPTION 'Reimburse dibayar setelah nota direalisasi'; END IF;
    k := '2150|' || q.request_no;
    SELECT outstanding INTO amt FROM fin_v_obligations WHERE key = k;
    v_entry := fin_create_entry(p_date, 'Bayar reimburse ' || q.request_no, 'request_payment', q.id::text,
      jsonb_build_array(
        jsonb_build_object('account','2150','debit',amt,'key',k,'party_id',q.payee_party_id,'fund',p_fund,'bank_ref',p_bank_line_id),
        jsonb_build_object('account',cash,'credit',amt,'party_id',q.payee_party_id,'fund',p_fund,'bank_ref',p_bank_line_id)));
    UPDATE fin_requests SET status = 'selesai', paid_entry_id = v_entry, paid_amount = amt WHERE id = q.id;
  END IF;
  IF p_bank_line_id IS NOT NULL THEN
    UPDATE fin_bank_lines SET match_status = 'cocok', matched_entry_id = v_entry, matched_by = fin_current_membership(),
           matched_at = now() WHERE id = p_bank_line_id;
  END IF;
  RETURN jsonb_build_object('ok', true, 'journal_entry_id', v_entry, 'next_steps',
    CASE WHEN q.kind = 'uang_muka' THEN jsonb_build_array(
      fin_step('finance','Unggah bukti transfer'),
      fin_step('pemohon', format('Unggah nota realisasi paling lambat %s hari setelah kegiatan; sampai itu %s tercatat sebagai uang muka (1140), belum biaya',
                                  COALESCE(fin_setting('realization_days'),'7'), fin_rp(amt))))
    ELSE jsonb_build_array(fin_step('finance','Unggah bukti transfer reimburse')) END);
END $$;

-- Realisasi: baris nota dicatat sebagai beban/HPP; uang muka ditutup; sisa/kurang jadi tugas
-- p_lines: [{date, description, account, project_id, amount, attachment_id}]
CREATE OR REPLACE FUNCTION fin_submit_realization(p_request_id int, p_lines jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE q record; v jsonb; n int := 0; tot numeric; paid numeric; lines jsonb := '[]'; v_entry bigint;
        k_adv text; k_rb text; diff numeric; steps jsonb := '[]'; v_me uuid; v_date date;
BEGIN
  SELECT * INTO q FROM fin_requests WHERE id = p_request_id FOR UPDATE;
  v_me := fin_current_membership();
  IF NOT (fin_can('input') OR (fin_can('request') AND q.requested_by = v_me)) THEN
    RAISE EXCEPTION 'Akses ditolak: hanya pemohon atau finance' USING ERRCODE = '42501';
  END IF;
  IF NOT ((q.kind = 'uang_muka' AND q.status = 'dibayar') OR (q.kind = 'reimburse' AND q.status = 'disetujui')) THEN
    RAISE EXCEPTION 'Pengajuan % belum siap direalisasi (status %)', q.request_no, q.status;
  END IF;
  DELETE FROM fin_realizations WHERE request_id = p_request_id;
  FOR v IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
    n := n + 1;
    INSERT INTO fin_realizations(request_id, line_no, real_date, description, account_code, project_id, amount, receipt_attachment_id)
    VALUES (p_request_id, n, (v->>'date')::date, v->>'description', COALESCE(v->>'account', q.account_code),
            COALESCE((v->>'project_id')::int, q.project_id), (v->>'amount')::numeric, (v->>'attachment_id')::int);
  END LOOP;
  SELECT sum(amount), max(real_date) INTO tot, v_date FROM fin_realizations WHERE request_id = p_request_id;
  SELECT jsonb_agg(jsonb_build_object('account', account_code, 'debit', amount, 'description', description,
                   'project_id', project_id, 'party_id', q.payee_party_id, 'fund', 'Nonkas') ORDER BY line_no)
    INTO lines FROM fin_realizations WHERE request_id = p_request_id;
  IF q.kind = 'uang_muka' THEN
    k_adv := '1140|' || q.request_no; paid := q.paid_amount;
    lines := lines || jsonb_build_object('account','1140','credit', least(tot, paid),'key',k_adv,'party_id',q.payee_party_id,'fund','Nonkas');
    diff := tot - paid;
    IF diff > 0 THEN
      k_rb := '2150|' || q.request_no;
      PERFORM fin_ensure_obligation(k_rb, 'utang_tim', q.payee_party_id, q.project_id, NULL, 'request', q.id::text, 'Kekurangan uang muka');
      lines := lines || jsonb_build_object('account','2150','credit',diff,'key',k_rb,'party_id',q.payee_party_id,'fund','Nonkas');
      steps := steps || fin_step('finance', format('Bayar kekurangan %s ke pemohon (reimburse)', fin_rp(diff)));
    ELSIF diff < 0 THEN
      steps := steps || fin_step('pemohon', format('Kembalikan sisa uang muka %s ke rekening/kas perusahaan', fin_rp(-diff)));
      steps := steps || fin_step('finance', 'Catat pengembalian sisa saat uang diterima (Realisasi › Catat pengembalian)');
    END IF;
  ELSE
    k_rb := '2150|' || q.request_no;
    PERFORM fin_ensure_obligation(k_rb, 'utang_tim', q.payee_party_id, q.project_id, NULL, 'request', q.id::text, 'Reimburse');
    lines := lines || jsonb_build_object('account','2150','credit',tot,'key',k_rb,'party_id',q.payee_party_id,'fund','Nonkas');
    steps := steps || fin_step('finance', format('Transfer reimburse %s ke pemohon lalu catat pembayaran', fin_rp(tot)));
  END IF;
  v_entry := fin_create_entry(v_date, 'Realisasi ' || q.request_no || ': ' || q.purpose, 'realization', q.id::text, lines);
  UPDATE fin_requests SET realized_entry_id = v_entry, realized_amount = tot,
         status = CASE WHEN q.kind = 'uang_muka' AND tot >= q.paid_amount THEN
                         CASE WHEN tot = q.paid_amount THEN 'selesai' ELSE 'direalisasi' END
                       ELSE 'direalisasi' END
  WHERE id = q.id;
  IF EXISTS (SELECT 1 FROM fin_realizations WHERE request_id = q.id AND receipt_attachment_id IS NULL) THEN
    steps := steps || fin_step('pemohon', 'Lengkapi foto nota untuk setiap baris realisasi');
  END IF;
  RETURN jsonb_build_object('ok', true, 'journal_entry_id', v_entry, 'total_realisasi', tot,
    'uang_muka', q.paid_amount, 'selisih', tot - q.paid_amount, 'next_steps', steps);
END $$;

-- Pengembalian sisa uang muka
CREATE OR REPLACE FUNCTION fin_settle_refund(p_request_id int, p_date date, p_fund text DEFAULT 'Bank', p_bank_line_id text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE q record; k text; sisa numeric; v_entry bigint;
BEGIN
  PERFORM fin_require('input');
  SELECT * INTO q FROM fin_requests WHERE id = p_request_id;
  k := '1140|' || q.request_no;
  SELECT outstanding INTO sisa FROM fin_v_obligations WHERE key = k;
  IF COALESCE(sisa,0) <= 0 THEN RAISE EXCEPTION 'Tidak ada sisa uang muka'; END IF;
  v_entry := fin_create_entry(p_date, 'Pengembalian sisa uang muka ' || q.request_no, 'refund', q.id::text,
    jsonb_build_array(
      jsonb_build_object('account', CASE WHEN p_fund='Kas Kecil' THEN '1120' ELSE '1110' END,'debit',sisa,'fund',p_fund,'bank_ref',p_bank_line_id,'party_id',q.payee_party_id),
      jsonb_build_object('account','1140','credit',sisa,'key',k,'fund',p_fund,'bank_ref',p_bank_line_id,'party_id',q.payee_party_id)));
  UPDATE fin_requests SET status = 'selesai', settled_entry_id = v_entry WHERE id = q.id;
  IF p_bank_line_id IS NOT NULL THEN
    UPDATE fin_bank_lines SET match_status = 'cocok', matched_entry_id = v_entry, matched_at = now() WHERE id = p_bank_line_id;
  END IF;
  RETURN jsonb_build_object('ok', true, 'journal_entry_id', v_entry, 'dikembalikan', sisa);
END $$;

-- =====================================================================
-- 8. Penyusutan, tutup buku, alokasi 70/30
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_run_depreciation(p_period date) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE m date := date_trunc('month', p_period)::date; eom date; lines jsonb := '[]'; a record; amt numeric; v_entry bigint; tot numeric := 0;
BEGIN
  PERFORM fin_require('input');
  eom := (m + interval '1 month - 1 day')::date;
  IF EXISTS (SELECT 1 FROM fin_journal_entries WHERE source_type = 'depreciation' AND source_id = to_char(m,'YYYY-MM') AND status = 'posted') THEN
    RETURN jsonb_build_object('ok', true, 'sudah_ada', true);
  END IF;
  FOR a IN SELECT * FROM fin_fixed_assets
           WHERE useful_life_months IS NOT NULL AND acquired_on <= eom AND (disposed_on IS NULL OR disposed_on > eom)
             AND COALESCE(depreciation_start, (date_trunc('month', acquired_on) + interval '1 month')::date) <= m
  LOOP
    -- nilai susut bulan ini = akumulasi seharusnya s.d. bulan ini − akumulasi yang sudah dijurnal
    SELECT d.akumulasi - COALESCE((SELECT sum(l.credit - l.debit) FROM fin_v_ledger l
                                   WHERE l.account_code = a.accum_account AND l.source_type = 'depreciation'
                                     AND l.description LIKE '%[aset ' || a.id || ']%' AND l.txn_date < m), 0)
      INTO amt FROM fin_daftar_aset(eom) d WHERE d.id = a.id;
    IF amt > 0 THEN
      lines := lines || jsonb_build_object('account', a.expense_account, 'debit', amt, 'description', 'Penyusutan ' || a.name || ' [aset ' || a.id || ']', 'fund','Nonkas')
                     || jsonb_build_object('account', a.accum_account, 'credit', amt, 'description', 'Penyusutan ' || a.name || ' [aset ' || a.id || ']', 'fund','Nonkas');
      tot := tot + amt;
    END IF;
  END LOOP;
  IF tot = 0 THEN RETURN jsonb_build_object('ok', true, 'penyusutan', 0); END IF;
  v_entry := fin_create_entry(eom, 'Penyusutan aset ' || to_char(m,'MM/YYYY'), 'depreciation', to_char(m,'YYYY-MM'), lines);
  RETURN jsonb_build_object('ok', true, 'journal_entry_id', v_entry, 'penyusutan', tot);
END $$;

CREATE OR REPLACE FUNCTION fin_compute_allocation(p_period date) RETURNS fin_allocations
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE m date := date_trunc('month', p_period)::date; net numeric; carry numeric; base numeric; r fin_allocations;
        ret_pct numeric := fin_setting('alloc_retained_pct')::numeric;
BEGIN
  SELECT amount INTO net FROM fin_laba_rugi(m, (m + interval '1 month - 1 day')::date) WHERE line_key = 'laba_bersih';
  SELECT COALESCE(carry_out_loss, 0) INTO carry FROM fin_allocations WHERE period = (m - interval '1 month')::date;
  IF carry IS NULL AND fin_setting('loss_carry_over') = 'true' THEN
    -- bulan sebelumnya belum ditutup: hitung rugi bawaan langsung dari jurnal
    SELECT LEAST(amount, 0) INTO carry FROM fin_laba_rugi((m - interval '1 month')::date, (m - interval '1 day')::date)
    WHERE line_key = 'laba_bersih';
  END IF;
  carry := COALESCE(carry, 0);
  base := net + carry;
  r.period := m; r.net_profit := net; r.carry_in_loss := carry; r.base := base;
  r.retained := CASE WHEN base > 0 THEN round(base * ret_pct, 0) ELSE 0 END;
  r.emergency := CASE WHEN base > 0 THEN round(base, 0) - round(base * ret_pct, 0) ELSE 0 END;
  r.carry_out_loss := CASE WHEN base < 0 THEN base ELSE 0 END;
  r.computed_at := now();
  RETURN r;
END $$;

CREATE OR REPLACE FUNCTION fin_close_period(p_period date, p_force_note text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE m date := date_trunc('month', p_period)::date; eom date; chk jsonb; failed jsonb; dep jsonb; a fin_allocations;
BEGIN
  PERFORM fin_require('approve');
  eom := (m + interval '1 month - 1 day')::date;
  IF EXISTS (SELECT 1 FROM fin_periods WHERE period = m AND status = 'closed') THEN RAISE EXCEPTION 'Periode sudah ditutup'; END IF;
  IF p_force_note IS NULL
     AND m > COALESCE(NULLIF(fin_setting('close_start_period'),'')::date, '2000-01-01')
     AND EXISTS (SELECT 1 FROM fin_journal_entries WHERE status <> 'draft' AND NOT is_opening AND entry_date < m)
     AND NOT EXISTS (SELECT 1 FROM fin_periods WHERE period = (m - interval '1 month')::date AND status = 'closed') THEN
    RAISE EXCEPTION 'Tutup bulan sebelumnya dulu (atau isi alasan untuk menutup tidak berurutan)';
  END IF;
  dep := fin_run_depreciation(m);
  SELECT jsonb_agg(to_jsonb(c) ORDER BY urutan) INTO chk FROM fin_cek_kontrol(eom) c;
  SELECT jsonb_agg(x) INTO failed FROM jsonb_array_elements(chk) x WHERE NOT (x->>'lolos')::boolean;
  IF failed IS NOT NULL AND p_force_note IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'ditutup', false, 'cek_gagal', failed,
      'next_steps', (SELECT jsonb_agg(fin_step('finance', 'Perbaiki: ' || (x->>'cek') || COALESCE(' — ' || (x->>'keterangan'),'')))
                     FROM jsonb_array_elements(failed) x));
  END IF;
  a := fin_compute_allocation(m);
  INSERT INTO fin_periods(period, status, checks, forced_note, closed_by, closed_at)
  VALUES (m, 'closed', chk, p_force_note, fin_current_membership(), now())
  ON CONFLICT (period) DO UPDATE SET status = 'closed', checks = EXCLUDED.checks, forced_note = EXCLUDED.forced_note,
    closed_by = EXCLUDED.closed_by, closed_at = now();
  INSERT INTO fin_allocations VALUES (a.*)
  ON CONFLICT (period) DO UPDATE SET net_profit = EXCLUDED.net_profit, carry_in_loss = EXCLUDED.carry_in_loss,
    base = EXCLUDED.base, retained = EXCLUDED.retained, emergency = EXCLUDED.emergency,
    carry_out_loss = EXCLUDED.carry_out_loss, computed_at = now();
  RETURN jsonb_build_object('ok', true, 'ditutup', true, 'penyusutan', dep, 'alokasi', to_jsonb(a),
    'next_steps', jsonb_build_array(
      fin_step('CEO/COO', format('Pindahkan dana darurat %s ke rekening cadangan', fin_rp(a.emergency))),
      fin_step('CEO/COO', 'Unduh paket laporan bulan ini (internal & investor)'),
      fin_step('finance', 'Setor PPh final bulan ini paling lambat tanggal 15')));
END $$;

CREATE OR REPLACE FUNCTION fin_reopen_period(p_period date, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
BEGIN
  PERFORM fin_require('approve');
  IF EXISTS (SELECT 1 FROM fin_periods WHERE period > date_trunc('month', p_period)::date AND status = 'closed') THEN
    RAISE EXCEPTION 'Buka dulu periode setelahnya';
  END IF;
  UPDATE fin_periods SET status = 'open', reopened_by = fin_current_membership(), reopened_at = now(),
         forced_note = COALESCE(forced_note || ' | ', '') || 'Dibuka: ' || p_reason
  WHERE period = date_trunc('month', p_period)::date;
  DELETE FROM fin_allocations WHERE period = date_trunc('month', p_period)::date;
  RETURN jsonb_build_object('ok', true);
END $$;
