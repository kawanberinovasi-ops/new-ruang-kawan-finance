-- =====================================================================
-- Ruang Kawan Finance — 04 tampilan modul, langkah berikutnya, paket unduhan
-- =====================================================================
SET search_path = finance_pilot_dev, public;

-- Sumber deal: pipeline Ruang Kawan (baca saja). Saat pindah ke Supabase inti,
-- cukup arahkan view ini ke tabel pipeline yang sama.
CREATE OR REPLACE VIEW fin_src_deals AS
SELECT id, lead_code, account_name, business_unit, stage, deal_value, won_value, won_at, expected_close_date
FROM public.pipeline_leads;

-- ---------------------------------------------------------------------
-- Proyek: kontrak vs RAB vs aktual (semua terisi otomatis)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW fin_v_project_control WITH (security_invoker = true) AS
WITH rab AS (
  SELECT project_id,
         sum(amount) FILTER (WHERE category = 'hpp')      AS rab_hpp,
         sum(amount) FILTER (WHERE category = 'fee')      AS rab_fee,
         sum(amount) FILTER (WHERE category = 'overhead') AS rab_overhead
  FROM fin_rab_lines GROUP BY project_id
),
led AS (
  SELECT project_id,
         -sum(net_debit) FILTER (WHERE left(account_code,1) = '4')                     AS revenue,
         sum(net_debit)  FILTER (WHERE left(account_code,1) = '5' OR account_code = '7990') AS actual_hpp
  FROM fin_v_ledger WHERE project_id IS NOT NULL GROUP BY project_id
),
inv AS (
  SELECT i.project_id, sum(i.amount) AS invoiced,
         sum(COALESCE(o.outstanding,0)) AS receivable
  FROM fin_invoices i LEFT JOIN fin_v_obligations o ON o.key = '1130|' || i.invoice_no
  WHERE i.status = 'terbit' GROUP BY i.project_id
),
req AS (   -- biaya yang sudah dijanjikan tapi belum jadi beban: pengajuan disetujui/dibayar belum direalisasi
  SELECT project_id, sum(amount) AS committed
  FROM fin_requests WHERE status IN ('disetujui','dibayar') GROUP BY project_id
)
SELECT p.id AS project_id, p.code, p.name, c.name AS client, p.service_line, p.status, p.rab_status,
       p.contract_value,
       COALESCE(r.rab_hpp,0) AS rab_hpp, COALESCE(r.rab_fee,0) AS rab_fee, COALESCE(r.rab_overhead,0) AS rab_overhead,
       p.contract_value - COALESCE(r.rab_hpp,0) AS rab_margin,
       CASE WHEN p.contract_value > 0 THEN (p.contract_value - COALESCE(r.rab_hpp,0)) / p.contract_value END AS rab_margin_pct,
       GREATEST(COALESCE(i.invoiced,0), COALESCE(l.revenue,0)) AS invoiced,   -- omzet diakui saat invoice
       GREATEST(p.contract_value - GREATEST(COALESCE(i.invoiced,0), COALESCE(l.revenue,0)), 0) AS not_yet_invoiced,
       COALESCE(i.receivable,0) AS receivable,
       COALESCE(l.revenue,0) AS revenue,
       COALESCE(l.actual_hpp,0) AS actual_hpp,
       COALESCE(q.committed,0) AS committed,
       COALESCE(r.rab_hpp,0) - COALESCE(l.actual_hpp,0) - COALESCE(q.committed,0) AS rab_remaining,
       COALESCE(l.revenue,0) - COALESCE(l.actual_hpp,0) AS actual_gross_profit,
       CASE WHEN COALESCE(l.revenue,0) > 0 THEN (COALESCE(l.revenue,0) - COALESCE(l.actual_hpp,0)) / l.revenue END AS actual_margin_pct
FROM fin_projects p
LEFT JOIN fin_parties c ON c.id = p.client_party_id
LEFT JOIN rab r ON r.project_id = p.id
LEFT JOIN led l ON l.project_id = p.id
LEFT JOIN inv i ON i.project_id = p.id
LEFT JOIN req q ON q.project_id = p.id;

-- ---------------------------------------------------------------------
-- OPEX bulanan vs anggaran
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fin_opex_vs_budget(p_period date)
RETURNS TABLE (account_code text, akun text, kelas text, anggaran numeric, tercatat numeric, selisih numeric, pakai_pct numeric)
LANGUAGE sql STABLE SET search_path = finance_pilot_dev, public AS $$
  WITH m AS (SELECT date_trunc('month', p_period)::date AS s),
  act AS (SELECT l.account_code, sum(l.net_debit) AS amt FROM fin_v_ledger l, m
          WHERE left(l.account_code,1) = '6' AND date_trunc('month', l.txn_date) = m.s GROUP BY 1),
  bud AS (SELECT b.account_code, b.amount FROM fin_opex_budget b, m WHERE b.period = m.s)
  SELECT a.code, a.name, a.dashboard_class, COALESCE(b.amount,0), COALESCE(x.amt,0),
         COALESCE(b.amount,0) - COALESCE(x.amt,0),
         CASE WHEN COALESCE(b.amount,0) > 0 THEN round(COALESCE(x.amt,0) / b.amount * 100, 1) END
  FROM fin_accounts a LEFT JOIN act x ON x.account_code = a.code LEFT JOIN bud b ON b.account_code = a.code
  WHERE left(a.code,1) = '6' AND (x.amt IS NOT NULL OR b.amount IS NOT NULL)
  ORDER BY a.code
$$;

-- ---------------------------------------------------------------------
-- Pengajuan & realisasi
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW fin_v_requests WITH (security_invoker = true) AS
SELECT q.id, q.request_no, q.kind, q.status, q.purpose, q.amount, q.approvals_needed,
       (SELECT count(*) FROM fin_approvals a WHERE a.entity_type = 'request' AND a.entity_id = q.id::text AND a.decision = 'setuju') AS approvals,
       m.full_name AS pemohon, pa.name AS penerima, p.name AS proyek, q.account_code,
       q.paid_amount, q.realized_amount,
       CASE WHEN q.kind = 'uang_muka' THEN COALESCE(o.outstanding, 0) END AS uang_muka_belum_realisasi,
       pe.entry_date AS tanggal_bayar,
       CASE WHEN q.status = 'dibayar' THEN current_date - pe.entry_date END AS hari_sejak_bayar,
       q.created_at
FROM fin_requests q
LEFT JOIN public.memberships m ON m.id = q.requested_by
LEFT JOIN fin_parties pa ON pa.id = q.payee_party_id
LEFT JOIN fin_projects p ON p.id = q.project_id
LEFT JOIN fin_journal_entries pe ON pe.id = q.paid_entry_id
LEFT JOIN fin_v_obligations o ON o.key = '1140|' || q.request_no;

-- ---------------------------------------------------------------------
-- Kas & bank per bulan, piutang per umur
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fin_cash_by_month(p_from date, p_to date)
RETURNS TABLE (periode text, saldo_awal numeric, masuk numeric, keluar numeric, saldo_akhir numeric)
LANGUAGE sql STABLE SET search_path = finance_pilot_dev, public AS $$
  WITH months AS (SELECT generate_series(date_trunc('month', p_from), date_trunc('month', p_to), interval '1 month')::date AS m)
  SELECT to_char(m,'YYYY-MM'),
    COALESCE((SELECT sum(net_debit) FROM fin_v_ledger WHERE account_code IN ('1110','1120') AND txn_date < m),0),
    COALESCE((SELECT sum(debit)  FROM fin_v_ledger WHERE account_code IN ('1110','1120') AND date_trunc('month',txn_date) = m),0),
    COALESCE((SELECT sum(credit) FROM fin_v_ledger WHERE account_code IN ('1110','1120') AND date_trunc('month',txn_date) = m),0),
    COALESCE((SELECT sum(net_debit) FROM fin_v_ledger WHERE account_code IN ('1110','1120') AND txn_date < m + interval '1 month'),0)
  FROM months ORDER BY m
$$;

CREATE OR REPLACE FUNCTION fin_aging(p_as_of date, p_account text DEFAULT '1130')
RETURNS TABLE (id_tagihan text, pihak text, jatuh_tempo date, sisa numeric, umur_hari int, kelompok text)
LANGUAGE sql STABLE SET search_path = finance_pilot_dev, public AS $$
  WITH b AS (
    SELECT l.invoice_ref, sum(l.net_debit) * CASE WHEN a.normal_balance = 'Debit' THEN 1 ELSE -1 END AS sisa,
           min(l.txn_date) AS d0
    FROM fin_v_ledger l JOIN fin_accounts a ON a.code = l.account_code
    WHERE l.account_code = p_account AND l.invoice_ref IS NOT NULL AND l.txn_date <= p_as_of
    GROUP BY l.invoice_ref, a.normal_balance HAVING sum(l.net_debit) <> 0)
  SELECT b.invoice_ref, pa.name, o.due_date, b.sisa,
         (p_as_of - COALESCE(o.due_date, b.d0))::int,
         CASE WHEN p_as_of <= COALESCE(o.due_date, b.d0) THEN 'Belum jatuh tempo'
              WHEN p_as_of - COALESCE(o.due_date, b.d0) <= 30 THEN '1–30 hari'
              WHEN p_as_of - COALESCE(o.due_date, b.d0) <= 60 THEN '31–60 hari'
              WHEN p_as_of - COALESCE(o.due_date, b.d0) <= 90 THEN '61–90 hari'
              ELSE '> 90 hari' END
  FROM b LEFT JOIN fin_obligations o ON o.key = b.invoice_ref LEFT JOIN fin_parties pa ON pa.id = o.party_id
  ORDER BY 5 DESC
$$;

-- ---------------------------------------------------------------------
-- PSAK 118: laba rugi per kategori (operasi, investasi, pendanaan, pajak)
-- Berlaku 1 Jan 2027 untuk entitas SAK; Campus Innovate (PT Perorangan) memakai
-- SAK EMKM, jadi format ini disajikan sebagai format manajemen/tender.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fin_psak118(p_from date, p_to date)
RETURNS TABLE (urutan int, kategori text, pos text, jumlah numeric, subtotal boolean)
LANGUAGE sql STABLE SET search_path = finance_pilot_dev, public AS $$
  SELECT line_order,
         CASE WHEN is_subtotal THEN 'Subtotal'
              ELSE initcap(replace(category,'_',' ')) END,
         CASE line_key WHEN 'laba_operasi' THEN 'Laba usaha (kategori operasi)'
                       WHEN 'laba_sebelum_pendanaan_pajak' THEN 'Laba sebelum pendanaan dan pajak penghasilan'
                       ELSE line_label END,
         amount, is_subtotal
  FROM fin_laba_rugi(p_from, p_to)
  WHERE line_key <> 'laba_kotor'
  ORDER BY line_order
$$;

-- ---------------------------------------------------------------------
-- Langkah berikutnya: daftar tugas hidup untuk finance, CEO/COO, pemohon
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW fin_v_next_steps WITH (security_invoker = true) AS
WITH cfg AS (SELECT COALESCE(fin_setting('realization_days')::int, 7) AS rdays)
SELECT * FROM (
  SELECT 10 AS prioritas, 'CEO/COO' AS siapa, 'Setujui/tolak pengajuan ' || request_no || ': ' || purpose AS langkah,
         'request' AS entitas, id::text AS entitas_id, amount AS nominal, created_at::date AS tanggal
  FROM fin_requests WHERE status = 'diajukan'
  UNION ALL
  SELECT 15, 'finance', 'Bayar pengajuan disetujui ' || request_no, 'request', id::text, amount, created_at::date
  FROM fin_requests WHERE status = 'disetujui' AND kind = 'uang_muka'
  UNION ALL
  SELECT 15, 'finance', 'Bayar reimburse ' || q.request_no, 'request', q.id::text, q.realized_amount, q.created_at::date
  FROM fin_requests q WHERE q.status = 'direalisasi' AND q.kind = 'reimburse'
  UNION ALL
  SELECT 20, 'pemohon', 'Unggah realisasi ' || r.request_no || ' (sudah ' || r.hari_sejak_bayar || ' hari)', 'request', r.id::text,
         r.uang_muka_belum_realisasi, r.tanggal_bayar
  FROM fin_v_requests r, cfg WHERE r.status = 'dibayar' AND r.hari_sejak_bayar > cfg.rdays
  UNION ALL
  SELECT 22, 'pemohon', 'Kembalikan sisa uang muka ' || r.request_no, 'request', r.id::text, r.uang_muka_belum_realisasi, r.created_at::date
  FROM fin_v_requests r WHERE r.status = 'direalisasi' AND r.kind = 'uang_muka' AND r.uang_muka_belum_realisasi > 0
  UNION ALL
  SELECT 25, 'finance', 'Posting transaksi draft #' || id || ': ' || description, 'transaction', id::text, amount, txn_date
  FROM fin_transactions WHERE status = 'draft'
  UNION ALL
  SELECT 30, 'finance', 'Setujui saran pasangan mutasi ' || id || ': ' || COALESCE(suggestion->>'reason',''), 'bank_line', id,
         amount_in + amount_out, line_date
  FROM fin_bank_lines WHERE match_status = 'disarankan'
  UNION ALL
  SELECT 32, 'finance', 'Isi akun untuk mutasi ' || id || ': ' || COALESCE(memo,''), 'bank_line', id, amount_in + amount_out, line_date
  FROM fin_bank_lines WHERE match_status = 'baru'
  UNION ALL
  SELECT 35, 'finance', 'Tagih ' || key || COALESCE(' (' || party || ')','') || ' — lewat ' || days_overdue || ' hari', 'obligation', key,
         outstanding, due_date
  FROM fin_v_obligations WHERE account_code = '1130' AND days_overdue > 0
  UNION ALL
  SELECT 12, 'finance', 'Setor ' || key || ' sebelum ' || to_char(due_date,'DD Mon YYYY'), 'obligation', key, outstanding, due_date
  FROM fin_v_obligations WHERE account_code = '2140' AND outstanding > 0 AND due_date <= current_date + 10
  UNION ALL
  SELECT 40, 'finance', 'Buat proyek keuangan untuk deal Won ' || d.account_name, 'deal', d.id::text,
         COALESCE(d.won_value, d.deal_value), d.won_at::date
  FROM fin_src_deals d WHERE d.stage = 'Won' AND d.won_at >= '2026-12-01'
    AND NOT EXISTS (SELECT 1 FROM fin_projects p WHERE p.pipeline_lead_id = d.id)
  UNION ALL
  SELECT 42, 'project lead', 'Isi RAB proyek ' || p.name, 'project', p.id::text, p.contract_value, p.start_date
  FROM fin_projects p WHERE p.status = 'aktif' AND p.pipeline_lead_id IS NOT NULL
    AND NOT EXISTS (SELECT 1 FROM fin_rab_lines r WHERE r.project_id = p.id)
  UNION ALL
  SELECT 44, 'CEO/COO', 'Setujui RAB ' || p.name, 'project', p.id::text, p.contract_value, p.start_date
  FROM fin_projects p WHERE p.rab_status = 'draft' AND EXISTS (SELECT 1 FROM fin_rab_lines r WHERE r.project_id = p.id)
  UNION ALL
  SELECT 46, 'finance', 'Terbitkan invoice sisa kontrak ' || name, 'project', project_id::text, not_yet_invoiced, NULL
  FROM fin_v_project_control WHERE status = 'aktif' AND rab_status = 'disetujui' AND not_yet_invoiced > 0
  UNION ALL
  SELECT 50, 'CEO/COO', 'Tentukan umur manfaat aset: ' || name, 'asset', id::text, cost, acquired_on
  FROM fin_fixed_assets WHERE useful_life_months IS NULL AND disposed_on IS NULL
  UNION ALL
  SELECT 5, 'CEO/COO', 'Tutup buku ' || to_char(m,'Mon YYYY'), 'period', to_char(m,'YYYY-MM'), NULL, (m + interval '1 month')::date
  FROM (SELECT (date_trunc('month', current_date) - interval '1 month')::date AS m) x
  WHERE extract(day FROM current_date) >= 5
    AND m >= COALESCE(NULLIF(fin_setting('close_start_period'),'')::date, '2000-01-01')
    AND NOT EXISTS (SELECT 1 FROM fin_periods WHERE period = x.m AND status = 'closed')
) t;

CREATE OR REPLACE FUNCTION fin_my_next_steps() RETURNS SETOF fin_v_next_steps
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
  SELECT s.* FROM fin_v_next_steps s
  WHERE CASE fin_role()
          WHEN 'exec' THEN true WHEN 'system' THEN true
          WHEN 'finance' THEN s.siapa IN ('finance','project lead')
          WHEN 'requester' THEN s.siapa = 'pemohon' AND s.entitas = 'request'
               AND EXISTS (SELECT 1 FROM fin_requests q WHERE q.id::text = s.entitas_id AND q.requested_by = fin_current_membership())
          ELSE false END
  ORDER BY s.prioritas, s.tanggal NULLS LAST
$$;

-- =====================================================================
-- Paket unduhan per kebutuhan. Hasil: json { judul, catatan, sheets: [ {name, rows:[{...}], pivot?} ] }
-- Edge function fin-export mengubahnya menjadi .xlsx (satu sheet per tabel) atau .csv
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_q(p_name text, p_rows json, p_pivot json DEFAULT NULL) RETURNS json
LANGUAGE sql IMMUTABLE AS $$ SELECT json_build_object('name', p_name, 'rows', COALESCE(p_rows, '[]'::json), 'pivot', p_pivot) $$;

CREATE OR REPLACE FUNCTION fin_export(p_pack text, p_from date, p_to date) RETURNS json
LANGUAGE plpgsql STABLE SET search_path = finance_pilot_dev, public AS $$
DECLARE s json[] := '{}'; title text; note text; y int := extract(year FROM p_to)::int;
        lr_pivot json := json_build_object('row','pos','col','periode','val','jumlah','order','urutan');
BEGIN
  PERFORM fin_require('read');
  IF p_pack = 'ahu' THEN
    title := 'Laporan Keuangan PT Campus Inovasi Inspirasi — SAK EMKM ' || y;
    note  := 'Format SAK EMKM untuk pelaporan PT Perorangan (AHU/SABH). Angka dari jurnal Posted; laporan tidak diketik.';
    s := s || fin_q('Laporan Posisi Keuangan', (SELECT json_agg(json_build_object('bagian', section_label, 'pos', line_label, 'jumlah', round(amount)) ORDER BY line_order) FROM fin_neraca(p_to) WHERE amount <> 0 OR line_key LIKE 'laba%'));
    s := s || fin_q('Laporan Laba Rugi', (SELECT json_agg(json_build_object('pos', line_label, 'jumlah', round(amount), 'subtotal', is_subtotal) ORDER BY line_order) FROM fin_laba_rugi(p_from, p_to)));
    s := s || fin_q('Catatan', (SELECT json_agg(x) FROM (VALUES
      (json_build_object('no',1,'catatan','Entitas: PT Perorangan; laporan disusun dengan SAK EMKM, dasar akrual, mata uang Rupiah.')),
      (json_build_object('no',2,'catatan','Pendapatan diakui pada tanggal invoice.')),
      (json_build_object('no',3,'catatan','PPh final 0,5% (PP 55/2022) dicatat sebagai beban pada saat pendapatan diakui.')),
      (json_build_object('no',4,'catatan','Aset tetap disusutkan garis lurus sesuai umur manfaat yang ditetapkan direksi.'))) v(x)));
  ELSIF p_pack = 'coretax' THEN
    title := 'Pajak ' || y || ' — rekap PPh final & draf Lampiran 1-D';
    note  := 'Kode Lampiran 1-D berstatus draf wajib dicocokkan dengan formulir Coretax sebelum disalin.';
    s := s || fin_q('Rekap PPh Final', (SELECT json_agg(r) FROM fin_rekap_pph_final(y) r));
    s := s || fin_q('Lampiran 1-D (draf)', (SELECT json_agg(r) FROM fin_lampiran_1d(y) r));
    s := s || fin_q('Setoran PPh', (SELECT json_agg(json_build_object('tanggal', txn_date, 'id_tagihan', invoice_ref, 'jumlah', debit, 'keterangan', description) ORDER BY txn_date)
                                    FROM fin_v_ledger WHERE account_code = '2140' AND debit > 0 AND extract(year FROM txn_date) = y));
  ELSIF p_pack = 'bank_tender' THEN
    title := 'Laporan keuangan untuk bank / tender — ' || y;
    note  := 'Laba rugi dikelompokkan per kategori PSAK 118 (operasi, investasi, pendanaan, pajak).';
    s := s || fin_q('Posisi Keuangan', (SELECT json_agg(json_build_object('bagian', section_label, 'pos', line_label, 'jumlah', round(amount)) ORDER BY line_order) FROM fin_neraca(p_to)));
    s := s || fin_q('Laba Rugi (PSAK 118)', (SELECT json_agg(r ORDER BY urutan) FROM fin_psak118(p_from, p_to) r));
    s := s || fin_q('Perubahan Ekuitas', (SELECT json_agg(r ORDER BY urutan) FROM fin_perubahan_ekuitas(y, p_to) r));
    s := s || fin_q('Aset Tetap', (SELECT json_agg(r) FROM fin_daftar_aset(p_to) r));
    s := s || fin_q('Pengalaman Proyek', (SELECT json_agg(json_build_object('proyek', name, 'klien', client, 'nilai_kontrak', contract_value, 'status', status) ORDER BY contract_value DESC) FROM fin_v_project_control));
    s := s || fin_q('Umur Piutang', (SELECT json_agg(r) FROM fin_aging(p_to) r));
  ELSIF p_pack = 'investor' THEN
    title := 'Laporan investor — ' || to_char(p_from,'Mon YYYY') || ' s.d. ' || to_char(p_to,'Mon YYYY');
    note  := 'Ringkasan kinerja, kas, piutang dan alokasi laba 70/30 (setelah rugi bulan lalu ditutup).';
    s := s || fin_q('Ringkasan', (SELECT json_agg(x) FROM (
       SELECT json_build_object('indikator','Pendapatan','nilai', round(sum(amount) FILTER (WHERE line_key='pendapatan_usaha'))) x FROM fin_laba_rugi(p_from,p_to)
       UNION ALL SELECT json_build_object('indikator','Laba kotor','nilai', round(sum(amount) FILTER (WHERE line_key='laba_kotor'))) FROM fin_laba_rugi(p_from,p_to)
       UNION ALL SELECT json_build_object('indikator','Laba bersih','nilai', round(sum(amount) FILTER (WHERE line_key='laba_bersih'))) FROM fin_laba_rugi(p_from,p_to)
       UNION ALL SELECT json_build_object('indikator','Kas & bank akhir','nilai', round(saldo_akhir)) FROM fin_cash_by_month(p_to,p_to)
       UNION ALL SELECT json_build_object('indikator','Piutang klien','nilai', round(sum(sisa))) FROM fin_aging(p_to)) z));
    s := s || fin_q('Laba Rugi Bulanan', (SELECT json_agg(json_build_object('periode', to_char(m,'YYYY-MM'), 'urutan', r.line_order, 'pos', r.line_label, 'jumlah', round(r.amount)))
                    FROM generate_series(date_trunc('month',p_from), date_trunc('month',p_to), interval '1 month') m,
                         LATERAL fin_laba_rugi(m::date, (m + interval '1 month - 1 day')::date) r), lr_pivot);
    s := s || fin_q('Kas Bulanan', (SELECT json_agg(r) FROM fin_cash_by_month(p_from, p_to) r));
    s := s || fin_q('Umur Piutang', (SELECT json_agg(r) FROM fin_aging(p_to) r));
    s := s || fin_q('Alokasi 70-30', (SELECT json_agg(a ORDER BY period) FROM fin_allocations a WHERE period BETWEEN p_from AND p_to));
  ELSIF p_pack = 'internal' THEN
    title := 'Paket internal — ' || to_char(p_from,'DD Mon YYYY') || ' s.d. ' || to_char(p_to,'DD Mon YYYY');
    note  := 'Untuk CEO/COO dan finance: jurnal lengkap, proyek vs RAB, OPEX vs anggaran, pengajuan & realisasi, kontrol.';
    s := s || fin_q('Laba Rugi Bulanan', (SELECT json_agg(json_build_object('periode', to_char(m,'YYYY-MM'), 'urutan', r.line_order, 'pos', r.line_label, 'jumlah', round(r.amount)))
                    FROM generate_series(date_trunc('month',p_from), date_trunc('month',p_to), interval '1 month') m,
                         LATERAL fin_laba_rugi(m::date, (m + interval '1 month - 1 day')::date) r), lr_pivot);
    s := s || fin_q('Neraca', (SELECT json_agg(json_build_object('bagian', section_label, 'pos', line_label, 'akun', account_codes, 'jumlah', amount) ORDER BY line_order) FROM fin_neraca(p_to)));
    s := s || fin_q('Proyek vs RAB', (SELECT json_agg(r ORDER BY project_id) FROM fin_v_project_control r));
    s := s || fin_q('OPEX vs Anggaran', (SELECT json_agg(json_build_object('periode', to_char(m,'YYYY-MM')) ::jsonb || to_jsonb(o))
                    FROM generate_series(date_trunc('month',p_from), date_trunc('month',p_to), interval '1 month') m,
                         LATERAL fin_opex_vs_budget(m::date) o)::json);
    s := s || fin_q('Pengajuan & Realisasi', (SELECT json_agg(r ORDER BY created_at) FROM fin_v_requests r WHERE created_at::date BETWEEN p_from AND p_to));
    s := s || fin_q('Piutang & Utang', (SELECT json_agg(r ORDER BY account_code, key) FROM fin_v_obligations r WHERE outstanding <> 0));
    s := s || fin_q('Mutasi Bank', (SELECT json_agg(json_build_object('id', id, 'tanggal', line_date, 'keterangan', memo, 'masuk', amount_in, 'keluar', amount_out, 'saldo', running_balance, 'status', match_status) ORDER BY line_date, id)
                                    FROM fin_bank_lines WHERE line_date BETWEEN p_from AND p_to));
    s := s || fin_q('Jurnal Umum', (SELECT json_agg(json_build_object('no', txn_id, 'tanggal', txn_date, 'akun', account_code, 'debit', debit, 'kredit', credit, 'id_tagihan', invoice_ref, 'proyek', project_ref, 'keterangan', description) ORDER BY txn_date, txn_id, line_no)
                                    FROM fin_v_ledger WHERE txn_date BETWEEN p_from AND p_to));
    s := s || fin_q('Cek Kontrol', (SELECT json_agg(r ORDER BY urutan) FROM fin_cek_kontrol(p_to) r));
  ELSE
    RAISE EXCEPTION 'Paket % tidak dikenal (ahu, coretax, bank_tender, investor, internal)', p_pack;
  END IF;
  RETURN json_build_object('pack', p_pack, 'judul', title, 'catatan', note, 'dari', p_from, 'sampai', p_to,
                           'dibuat', now(), 'sheets', array_to_json(s));
END $$;

-- =====================================================================
-- Hak eksekusi: RPC bisa dipanggil pengguna login; pemeriksaan peran ada di dalam fungsi
-- =====================================================================
DO $$
DECLARE f record;
BEGIN
  FOR f IN SELECT p.oid::regprocedure AS sig, p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
           WHERE n.nspname = 'finance_pilot_dev' AND p.proname LIKE 'fin\_%' AND p.prokind = 'f'
  LOOP
    EXECUTE format('ALTER FUNCTION %s SET search_path = finance_pilot_dev, public', f.sig);
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', f.sig);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', f.sig);
  END LOOP;
END $$;
-- Fungsi internal: hanya dipanggil fungsi lain, bukan dari aplikasi
REVOKE EXECUTE ON FUNCTION fin_create_entry(date,text,text,text,jsonb,boolean,text,boolean) FROM authenticated;
REVOKE EXECUTE ON FUNCTION fin_post_entry(bigint) FROM authenticated;
REVOKE EXECUTE ON FUNCTION fin_ensure_obligation(text,text,int,int,date,text,text,text) FROM authenticated;
REVOKE EXECUTE ON FUNCTION fin_compute_allocation(date) FROM authenticated;
REVOKE EXECUTE ON FUNCTION fin_suggest_match(text) FROM authenticated;
GRANT SELECT ON fin_v_ledger, fin_v_obligations, fin_v_project_control, fin_v_requests,
  fin_v_neraca, fin_v_laba_rugi_ytd, fin_v_laba_rugi_bulanan, fin_v_perubahan_ekuitas, fin_v_rekap_pph_final,
  fin_v_lampiran_1d, fin_v_daftar_aset, fin_v_cek_kontrol TO authenticated;
REVOKE ALL ON fin_src_deals, fin_v_next_steps FROM anon, authenticated;  -- dibaca lewat fin_my_next_steps()

-- =====================================================================
-- Tebakan akun dari riwayat: kata di catatan dicocokkan dengan keterangan jurnal lama
-- (dipakai parser chat/rekening koran; gratis, tanpa AI)
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_guess_account(p_text text, p_direction text DEFAULT 'out')
RETURNS TABLE (account_code text, akun text, skor int, contoh text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
  WITH w AS (SELECT DISTINCT lower(x) AS w FROM regexp_split_to_table(p_text, '[^[:alnum:]]+') x
             WHERE length(x) >= 4 AND lower(x) NOT IN ('bayar','untuk','dari','kepada','transfer','bulan','tanggal','sudah','dengan','biaya','januari','februari','maret','april','juni','juli','agustus','september','oktober','november','desember','kantor','langsung'))
  , hits AS (
    SELECT l.account_code, count(DISTINCT w.w)::int AS s, max(l.description) AS ex
    FROM fin_v_ledger l JOIN w ON l.description ILIKE '%' || w.w || '%'
    WHERE (p_direction = 'out' AND left(l.account_code,1) IN ('5','6','7') AND l.debit > 0)
       OR (p_direction = 'in'  AND left(l.account_code,1) = '4' AND l.credit > 0)
    GROUP BY l.account_code)
  SELECT h.account_code, a.name, h.s, h.ex FROM hits h JOIN fin_accounts a ON a.code = h.account_code
  WHERE fin_can('input')
  ORDER BY h.s DESC, (SELECT count(*) FROM fin_v_ledger x WHERE x.account_code = h.account_code) DESC
  LIMIT 3
$$;
REVOKE ALL ON FUNCTION fin_guess_account(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION fin_guess_account(text, text) TO authenticated;
