-- =====================================================================
-- Ruang Kawan Finance — 03 laporan (port dari Fase 3, membaca fin_v_ledger)
-- Laporan hanya MEMBACA fin_v_ledger + fin_report_map. Tidak ada angka diketik.
--   fin_neraca(tanggal)                 / v_neraca           (per tanggal posting terakhir)
--   fin_laba_rugi(dari, sampai)         / v_laba_rugi_ytd, v_laba_rugi_bulanan
--   fin_perubahan_ekuitas(tahun, per)   / v_perubahan_ekuitas
--   fin_rekap_pph_final(tahun)          / v_rekap_pph_final
--   fin_lampiran_1d(tahun)              / v_lampiran_1d
--   fin_daftar_aset(tanggal)            / v_daftar_aset
--   fin_cek_kontrol(tanggal)            / v_cek_kontrol
-- Konvensi tanda: angka neraca positif sesuai saldo normal pos (prive dan
-- akumulasi penyusutan negatif). Laba rugi: pendapatan positif, beban negatif.
-- =====================================================================
SET search_path = finance_pilot_dev, public;

CREATE OR REPLACE FUNCTION fin_setting(p_key text) RETURNS text
LANGUAGE sql STABLE AS $$ SELECT value FROM fin_settings WHERE key = p_key $$;

-- Tanggal posting terakhir (dipakai view default) -------------------------
CREATE OR REPLACE FUNCTION fin_last_posted_date() RETURNS date
LANGUAGE sql STABLE AS $$ SELECT COALESCE(max(txn_date), current_date) FROM fin_v_ledger $$;

-- =====================================================================
-- NERACA
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_neraca(p_as_of date)
RETURNS TABLE (section text, section_label text, line_key text, line_label text,
               line_order int, amount numeric, account_codes text)
LANGUAGE sql STABLE AS $$
WITH params AS (
  SELECT p_as_of AS as_of, date_trunc('year', p_as_of)::date AS year_start
),
bal AS (   -- saldo per akun s.d. tanggal
  SELECT l.account_code, sum(l.net_debit) AS net_debit
  FROM fin_v_ledger l, params p
  WHERE l.txn_date <= p.as_of
  GROUP BY l.account_code
),
bs AS (
  SELECT COALESCE(m.section, 'belum_dipetakan')       AS section,
         COALESCE(m.line_key, 'belum_dipetakan_' || b.account_code) AS line_key,
         COALESCE(m.line_label, 'Akun ' || b.account_code || ' belum dipetakan') AS line_label,
         COALESCE(m.line_order, 199)                   AS line_order,
         CASE WHEN COALESCE(m.section, CASE WHEN left(b.account_code,1)='1' THEN 'aset_lancar' END)
                   IN ('aset_lancar','aset_tidak_lancar')
              THEN b.net_debit ELSE -b.net_debit END   AS amount,
         b.account_code
  FROM bal b
  LEFT JOIN fin_report_map m ON m.account_code = b.account_code
  WHERE COALESCE(m.statement, CASE WHEN left(b.account_code,1) IN ('1','2','3') THEN 'BS' ELSE 'PL' END) = 'BS'
),
pl_prior AS (   -- laba rugi tahun-tahun lalu yang belum ditutup → laba ditahan
  SELECT -COALESCE(sum(l.net_debit),0) AS amt
  FROM fin_v_ledger l
  LEFT JOIN fin_report_map m ON m.account_code = l.account_code, params p
  WHERE COALESCE(m.statement, CASE WHEN left(l.account_code,1) IN ('1','2','3') THEN 'BS' ELSE 'PL' END) = 'PL'
    AND l.txn_date < p.year_start
),
pl_current AS (
  SELECT -COALESCE(sum(l.net_debit),0) AS amt
  FROM fin_v_ledger l
  LEFT JOIN fin_report_map m ON m.account_code = l.account_code, params p
  WHERE COALESCE(m.statement, CASE WHEN left(l.account_code,1) IN ('1','2','3') THEN 'BS' ELSE 'PL' END) = 'PL'
    AND l.txn_date >= p.year_start AND l.txn_date <= p.as_of
),
lines AS (
  SELECT section, line_key, line_label, line_order, amount, account_code FROM bs
  UNION ALL   -- pos yang dipetakan tetap tampil walau saldonya nol
  SELECT section, line_key, line_label, line_order, 0, account_code FROM fin_report_map WHERE statement = 'BS'
  UNION ALL
  SELECT 'ekuitas','laba_ditahan','Laba ditahan',302, amt, '(laba rugi tahun lalu belum ditutup)'
  FROM pl_prior WHERE amt <> 0
  UNION ALL
  SELECT 'ekuitas','laba_tahun_berjalan','Laba tahun berjalan',304, amt, '4xxx–7xxx tahun berjalan'
  FROM pl_current
)
SELECT l.section,
       CASE l.section WHEN 'aset_lancar' THEN 'Aset lancar'
                      WHEN 'aset_tidak_lancar' THEN 'Aset tidak lancar'
                      WHEN 'liabilitas_pendek' THEN 'Liabilitas jangka pendek'
                      WHEN 'liabilitas_panjang' THEN 'Liabilitas jangka panjang'
                      WHEN 'ekuitas' THEN 'Ekuitas'
                      ELSE 'Belum dipetakan' END,
       l.line_key, min(l.line_label), min(l.line_order),
       sum(l.amount), string_agg(DISTINCT l.account_code, ', ')
FROM lines l
GROUP BY l.section, l.line_key
ORDER BY min(l.line_order);
$$;

CREATE OR REPLACE FUNCTION fin_neraca_total(p_as_of date)
RETURNS TABLE (total_aset numeric, total_liabilitas numeric, total_ekuitas numeric, selisih numeric)
LANGUAGE sql STABLE AS $$
  SELECT sum(amount) FILTER (WHERE section IN ('aset_lancar','aset_tidak_lancar')),
         sum(amount) FILTER (WHERE section IN ('liabilitas_pendek','liabilitas_panjang')),
         sum(amount) FILTER (WHERE section = 'ekuitas'),
         sum(amount) FILTER (WHERE section IN ('aset_lancar','aset_tidak_lancar'))
       - sum(amount) FILTER (WHERE section IN ('liabilitas_pendek','liabilitas_panjang','ekuitas'))
       - COALESCE(sum(amount) FILTER (WHERE section = 'belum_dipetakan'),0)
  FROM fin_neraca(p_as_of);
$$;

CREATE OR REPLACE VIEW fin_v_neraca WITH (security_invoker = true) AS
  SELECT fin_last_posted_date() AS per_tanggal, n.* FROM fin_neraca(fin_last_posted_date()) n;

-- =====================================================================
-- LABA RUGI KOMERSIAL (SAK EMKM, dikelompokkan logika PSAK 118)
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_laba_rugi(p_from date, p_to date)
RETURNS TABLE (line_order int, line_key text, line_label text, category text,
               is_subtotal boolean, amount numeric, account_codes text)
LANGUAGE sql STABLE AS $$
WITH mv AS (
  SELECT COALESCE(m.line_key, 'belum_dipetakan')            AS line_key,
         COALESCE(m.line_label, 'Akun belum dipetakan')     AS line_label,
         COALESCE(m.line_order, 498)                        AS line_order,
         COALESCE(m.category, 'perlu_klasifikasi')          AS category,
         COALESCE(m.section, 'belum_dipetakan')             AS section,
         l.account_code,
         -l.net_debit                                       AS amount
  FROM fin_v_ledger l
  LEFT JOIN fin_report_map m ON m.account_code = l.account_code
  WHERE COALESCE(m.statement, CASE WHEN left(l.account_code,1) IN ('1','2','3') THEN 'BS' ELSE 'PL' END) = 'PL'
    AND l.txn_date BETWEEN p_from AND p_to
),
base(line_order, line_key, line_label, category) AS (VALUES
  (401,'pendapatan_usaha','Pendapatan usaha','operasi'),
  (411,'beban_pokok','Beban pokok pendapatan','operasi'),
  (421,'beban_gaji_sdm','Beban gaji dan SDM','operasi'),
  (422,'beban_penyusutan','Beban penyusutan','operasi'),
  (423,'beban_umum_adm','Beban umum dan administrasi','operasi'),
  (431,'pendapatan_bunga','Pendapatan bunga bank','investasi'),
  (432,'lain_lain','Pendapatan dan beban lain-lain','perlu_klasifikasi'),
  (441,'beban_pendanaan','Beban pendanaan (bunga atau bagi hasil pinjaman)','pendanaan'),
  (451,'beban_pph_final','Beban PPh final 0,5%','pajak')
),
lines AS (
  SELECT b.line_order, b.line_key, b.line_label, b.category,
         COALESCE(sum(mv.amount),0) AS amount,
         string_agg(DISTINCT mv.account_code, ', ') AS account_codes
  FROM base b LEFT JOIN mv ON mv.line_key = b.line_key
  GROUP BY b.line_order, b.line_key, b.line_label, b.category
  UNION ALL   -- baris yang hanya muncul bila ada saldo
  SELECT min(mv.line_order), mv.line_key, min(mv.line_label), min(mv.category),
         sum(mv.amount), string_agg(DISTINCT mv.account_code, ', ')
  FROM mv WHERE mv.line_key NOT IN (SELECT line_key FROM base)
  GROUP BY mv.line_key HAVING sum(mv.amount) <> 0
),
s AS (SELECT line_key, amount FROM lines),
v AS (
  SELECT
    COALESCE((SELECT sum(amount) FROM s WHERE line_key IN ('pendapatan_usaha','beban_pokok')),0) AS laba_kotor,
    COALESCE((SELECT sum(amount) FROM s WHERE line_key IN ('beban_gaji_sdm','beban_penyusutan','beban_umum_adm')),0) AS beban_usaha,
    COALESCE((SELECT sum(amount) FROM s WHERE line_key IN ('pendapatan_bunga','lain_lain')),0) AS non_operasi,
    COALESCE((SELECT sum(amount) FROM s WHERE line_key = 'beban_pendanaan'),0) AS pendanaan,
    COALESCE((SELECT sum(amount) FROM s WHERE line_key = 'beban_pph_final'),0) AS pajak,
    COALESCE((SELECT sum(amount) FROM s WHERE line_key NOT IN
        ('pendapatan_usaha','beban_pokok','beban_gaji_sdm','beban_penyusutan','beban_umum_adm',
         'pendapatan_bunga','lain_lain','beban_pendanaan','beban_pph_final')),0) AS lainnya  -- clearing / belum dipetakan
)
SELECT line_order, line_key, line_label, category, false, amount, account_codes FROM lines
UNION ALL SELECT 415,'laba_kotor','Laba kotor','subtotal',true, laba_kotor, NULL FROM v
UNION ALL SELECT 425,'laba_operasi','Laba operasi','subtotal',true, laba_kotor+beban_usaha, NULL FROM v
UNION ALL SELECT 435,'laba_sebelum_pendanaan_pajak','Laba sebelum pendanaan dan pajak','subtotal',true,
                 laba_kotor+beban_usaha+non_operasi, NULL FROM v
UNION ALL SELECT 445,'laba_sebelum_pajak','Laba sebelum pajak','subtotal',true,
                 laba_kotor+beban_usaha+non_operasi+pendanaan, NULL FROM v
UNION ALL SELECT 499,'laba_bersih','Laba bersih','total',true,
                 laba_kotor+beban_usaha+non_operasi+pendanaan+pajak+lainnya, NULL FROM v
ORDER BY 1;
$$;

CREATE OR REPLACE VIEW fin_v_laba_rugi_ytd WITH (security_invoker = true) AS
  SELECT date_trunc('year', fin_last_posted_date())::date AS dari, fin_last_posted_date() AS sampai, r.*
  FROM fin_laba_rugi(date_trunc('year', fin_last_posted_date())::date, fin_last_posted_date()) r;

CREATE OR REPLACE VIEW fin_v_laba_rugi_bulanan WITH (security_invoker = true) AS
  SELECT to_char(m,'YYYY-MM') AS periode, r.*
  FROM generate_series(
         (SELECT date_trunc('month', min(txn_date)) FROM fin_v_ledger WHERE NOT is_opening),
         (SELECT date_trunc('month', max(txn_date)) FROM fin_v_ledger), interval '1 month') AS m,
       LATERAL fin_laba_rugi(m::date, (m + interval '1 month - 1 day')::date) r;

-- =====================================================================
-- PERUBAHAN EKUITAS
-- Saldo awal = transaksi sebelum 1 Jan tahun itu + entri pembukaan (is_opening).
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_perubahan_ekuitas(p_year int, p_as_of date DEFAULT NULL)
RETURNS TABLE (urutan int, keterangan text, modal_disetor numeric, laba_ditahan numeric,
               prive numeric, laba_tahun_berjalan numeric, total numeric)
LANGUAGE sql STABLE AS $$
WITH p AS (
  SELECT make_date(p_year,1,1) AS ys,
         COALESCE(p_as_of, make_date(p_year,12,31)) AS ye
),
cls AS (
  SELECT l.*, COALESCE(m.statement, CASE WHEN left(l.account_code,1) IN ('1','2','3') THEN 'BS' ELSE 'PL' END) AS stmt,
         (l.txn_date < p.ys OR l.is_opening) AS is_awal
  FROM fin_v_ledger l LEFT JOIN fin_report_map m ON m.account_code = l.account_code, p
  WHERE l.txn_date <= p.ye
),
awal AS (
  SELECT -COALESCE(sum(net_debit) FILTER (WHERE account_code='3110'),0) AS modal,
         -COALESCE(sum(net_debit) FILTER (WHERE account_code='3210' OR stmt='PL'),0) AS ldt,
         -COALESCE(sum(net_debit) FILTER (WHERE account_code='3310'),0) AS prv
  FROM cls WHERE is_awal
),
mut AS (
  SELECT -COALESCE(sum(net_debit) FILTER (WHERE account_code='3110'),0) AS modal,
         -COALESCE(sum(net_debit) FILTER (WHERE account_code='3210'),0) AS ldt,
         -COALESCE(sum(net_debit) FILTER (WHERE account_code='3310'),0) AS prv,
         -COALESCE(sum(net_debit) FILTER (WHERE stmt='PL'),0) AS laba
  FROM cls WHERE NOT is_awal
)
SELECT 1, 'Saldo awal ' || p_year, a.modal, a.ldt, a.prv, 0::numeric, a.modal+a.ldt+a.prv FROM awal a
UNION ALL SELECT 2, 'Setoran modal', m.modal, 0, 0, 0, m.modal FROM mut m
UNION ALL SELECT 3, 'Laba tahun berjalan', 0, 0, 0, m.laba, m.laba FROM mut m
UNION ALL SELECT 4, 'Prive / distribusi owner', 0, 0, m.prv, 0, m.prv FROM mut m
UNION ALL SELECT 5, 'Mutasi laba ditahan (penyesuaian, entri penutup)', 0, m.ldt, 0, 0, m.ldt FROM mut m
UNION ALL SELECT 9, 'Saldo akhir', a.modal+m.modal, a.ldt+m.ldt, a.prv+m.prv, m.laba,
                 a.modal+m.modal+a.ldt+m.ldt+a.prv+m.prv+m.laba
FROM awal a, mut m
ORDER BY 1;
$$;

CREATE OR REPLACE VIEW fin_v_perubahan_ekuitas WITH (security_invoker = true) AS
  SELECT * FROM fin_perubahan_ekuitas(extract(year FROM fin_last_posted_date())::int, fin_last_posted_date());

-- =====================================================================
-- REKAP PPh FINAL 0,5%
-- Omzet = kredit − debit akun pph_final_base pada bulan tanggal invoice.
-- Disetor = debit 2140 ber-ID tagihan awalan settings.pph_final_payment_ref
--           di bulan berikutnya.
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_rekap_pph_final(p_year int)
RETURNS TABLE (periode text, omzet_bruto numeric, tarif numeric, pph_terutang numeric,
               pph_diakru numeric, selisih_akrual numeric, tenggat_setor date,
               pph_disetor numeric, selisih_setor numeric, status text)
LANGUAGE sql STABLE AS $$
WITH cfg AS (
  SELECT fin_setting('pph_final_rate')::numeric AS rate,
         fin_setting('pph_final_expense_acct') AS exp_acct,
         fin_setting('pph_final_payable_acct') AS pay_acct,
         fin_setting('pph_final_payment_ref')  AS pay_ref,
         fin_setting('pph_final_due_day')::int AS due_day
),
months AS (
  SELECT make_date(p_year, g, 1) AS m FROM generate_series(1,12) g
  WHERE make_date(p_year, g, 1) <= date_trunc('month', fin_last_posted_date())
),
agg AS (
  SELECT mo.m,
    COALESCE((SELECT -sum(l.net_debit) FROM fin_v_ledger l JOIN fin_report_map r ON r.account_code=l.account_code
              WHERE r.pph_final_base AND date_trunc('month', l.txn_date) = mo.m),0) AS omzet,
    COALESCE((SELECT sum(l.net_debit) FROM fin_v_ledger l, cfg
              WHERE l.account_code = cfg.exp_acct AND date_trunc('month', l.txn_date) = mo.m),0) AS diakru,
    COALESCE((SELECT sum(l.debit) FROM fin_v_ledger l, cfg
              WHERE l.account_code = cfg.pay_acct AND l.invoice_ref LIKE cfg.pay_ref || '%'
                AND date_trunc('month', l.txn_date) = mo.m + interval '1 month'),0) AS disetor
  FROM months mo
)
SELECT to_char(a.m,'YYYY-MM'), a.omzet, c.rate,
       round(a.omzet * c.rate, 0) AS terutang,
       a.diakru,
       round(a.omzet * c.rate, 0) - a.diakru,
       (a.m + interval '1 month')::date + (c.due_day - 1),
       a.disetor,
       round(a.omzet * c.rate, 0) - a.disetor,
       CASE WHEN round(a.omzet * c.rate, 0) = 0 THEN 'Tidak ada omzet'
            WHEN a.disetor >= round(a.omzet * c.rate, 0) THEN 'Lunas'
            WHEN current_date > (a.m + interval '1 month')::date + (c.due_day - 1) THEN 'Lewat tenggat, belum lunas'
            ELSE 'Belum jatuh tempo' END
FROM agg a, cfg c
ORDER BY a.m;
$$;

CREATE OR REPLACE VIEW fin_v_rekap_pph_final WITH (security_invoker = true) AS
  SELECT * FROM fin_rekap_pph_final(extract(year FROM fin_last_posted_date())::int);

-- =====================================================================
-- ISIAN LAMPIRAN 1-D (SPT Tahunan PPh Badan, Coretax) — DRAF
-- Rezim PPh final 0,5%: omzet usaha masuk kolom "dikenakan PPh final",
-- biaya untuk penghasilan final dikoreksi positif. Kode berstatus 'draf'
-- wajib dicocokkan dengan formulir Coretax sebelum disalin.
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_lampiran_1d(p_year int)
RETURNS TABLE (urutan int, kelompok text, kode_1d text, uraian text, status_kode text, akun text,
               komersial numeric, dikenakan_pph_final_non_objek numeric,
               koreksi_fiskal_positif numeric, koreksi_fiskal_negatif numeric, fiskal numeric, catatan text)
LANGUAGE sql STABLE AS $$
WITH mv AS (
  SELECT l.account_code, m.section, m.line_key, m.line_label, m.line_order, m.pph_final_base,
         m.lampiran_1d_code, m.lampiran_1d_label, m.lampiran_1d_status,
         -l.net_debit AS signed
  FROM fin_v_ledger l JOIN fin_report_map m ON m.account_code = l.account_code
  WHERE m.statement = 'PL' AND extract(year FROM l.txn_date) = p_year
),
g AS (
  SELECT COALESCE(lampiran_1d_code, '(cek formulir) ' || line_key) AS kode,
         min(COALESCE(lampiran_1d_label, line_label)) AS uraian,
         min(lampiran_1d_status) AS status_kode,
         min(line_order) AS ord,
         string_agg(DISTINCT account_code, ', ') AS akun,
         bool_or(pph_final_base) AS final_base,
         bool_or(account_code = '4210') AS bunga,
         bool_or(section IN ('pendapatan','investasi')) AS is_income,
         bool_or(section = 'lain_lain') AS is_other,
         sum(signed) AS signed
  FROM mv
  GROUP BY 1
  HAVING sum(signed) <> 0
)
SELECT ord,
  CASE WHEN is_income THEN 'Penghasilan' WHEN is_other THEN 'Penghasilan/beban lain' ELSE 'Beban' END,
  kode, uraian, status_kode, akun,
  abs(signed),
  CASE WHEN final_base OR bunga THEN abs(signed) ELSE 0 END,
  CASE WHEN NOT is_income AND NOT is_other THEN abs(signed) ELSE 0 END,
  0::numeric,
  CASE WHEN final_base OR bunga THEN 0
       WHEN NOT is_income AND NOT is_other THEN 0
       ELSE abs(signed) END,
  CASE WHEN final_base THEN 'Omzet PPh final 0,5%'
       WHEN bunga THEN 'Bunga/jasa giro: PPh final dipotong bank'
       WHEN is_other THEN 'Perlu klasifikasi; bila bukan objek final, masuk penghasilan kena pajak umum'
       ELSE 'Biaya untuk penghasilan final: koreksi positif' END
FROM g
UNION ALL
SELECT 999, 'Ringkasan', 'LABA', 'Laba (rugi) komersial / fiskal', NULL, NULL,
       sum(signed), NULL, NULL, NULL,
       sum(CASE WHEN final_base OR bunga OR (NOT is_income AND NOT is_other) THEN 0 ELSE signed END),
       'Fiskal ≠ 0 hanya bila ada penghasilan di luar PPh final'
FROM g
ORDER BY 1, 3;
$$;

CREATE OR REPLACE VIEW fin_v_lampiran_1d WITH (security_invoker = true) AS
  SELECT * FROM fin_lampiran_1d(extract(year FROM fin_last_posted_date())::int);

-- =====================================================================
-- DAFTAR ASET & PENYUSUTAN (garis lurus)
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_daftar_aset(p_as_of date)
RETURNS TABLE (id int, nama text, tanggal_perolehan date, nilai_perolehan numeric,
               umur_bulan int, mulai_susut date, penyusutan_per_bulan numeric,
               bulan_berjalan int, akumulasi numeric, nilai_buku numeric, status text)
LANGUAGE sql STABLE AS $$
SELECT a.id, a.name, a.acquired_on, a.cost, a.useful_life_months,
       COALESCE(a.depreciation_start, (date_trunc('month', a.acquired_on) + interval '1 month')::date) AS mulai,
       CASE WHEN a.useful_life_months IS NULL THEN NULL
            ELSE round((a.cost - a.residual_value) / a.useful_life_months, 0) END,
       x.n,
       CASE WHEN a.useful_life_months IS NULL THEN 0
            ELSE least(round((a.cost - a.residual_value) / a.useful_life_months, 0) * x.n,
                       a.cost - a.residual_value) END,
       a.cost - CASE WHEN a.useful_life_months IS NULL THEN 0
            ELSE least(round((a.cost - a.residual_value) / a.useful_life_months, 0) * x.n,
                       a.cost - a.residual_value) END,
       CASE WHEN a.disposed_on IS NOT NULL AND a.disposed_on <= p_as_of THEN 'Dilepas'
            WHEN a.useful_life_months IS NULL THEN 'Umur manfaat belum ditentukan — belum disusutkan'
            WHEN x.n >= a.useful_life_months THEN 'Habis disusutkan'
            ELSE 'Aktif' END
FROM fin_fixed_assets a,
LATERAL (
  SELECT GREATEST(0, LEAST(COALESCE(a.useful_life_months, 0),
          (extract(year FROM age(date_trunc('month', p_as_of) + interval '1 month',
             COALESCE(a.depreciation_start, (date_trunc('month', a.acquired_on) + interval '1 month')::date))) * 12
         + extract(month FROM age(date_trunc('month', p_as_of) + interval '1 month',
             COALESCE(a.depreciation_start, (date_trunc('month', a.acquired_on) + interval '1 month')::date))))::int)) AS n
) x
WHERE a.acquired_on <= p_as_of
ORDER BY a.id;
$$;

CREATE OR REPLACE VIEW fin_v_daftar_aset WITH (security_invoker = true) AS SELECT * FROM fin_daftar_aset(fin_last_posted_date());

-- =====================================================================
-- CEK KONTROL
-- =====================================================================
CREATE OR REPLACE FUNCTION fin_cek_kontrol(p_as_of date)
RETURNS TABLE (urutan int, cek text, rumus text, nilai numeric, harus numeric, lolos boolean, keterangan text)
LANGUAGE sql STABLE AS $$
WITH l AS (SELECT * FROM fin_v_ledger WHERE txn_date <= p_as_of),
bal AS (SELECT account_code, sum(net_debit) nd,
               sum(net_debit) FILTER (WHERE invoice_ref IS NULL) nd_noref
        FROM l GROUP BY account_code),
bank AS (SELECT running_balance FROM fin_bank_lines
         WHERE account_code = fin_setting('bank_account') AND line_date <= p_as_of
         ORDER BY line_date DESC, bank_import_id DESC NULLS LAST, id DESC LIMIT 1),
jur AS (SELECT count(*) AS n FROM (SELECT txn_id FROM l GROUP BY txn_id HAVING sum(net_debit) <> 0) z),
pph AS (SELECT COALESCE(sum(pph_terutang),0) t, COALESCE(sum(pph_diakru),0) d
        FROM fin_rekap_pph_final(extract(year FROM p_as_of)::int) WHERE periode <= to_char(p_as_of,'YYYY-MM')),
r AS (
  SELECT 1 u, 'Neraca seimbang' c, 'Aset − (liabilitas + ekuitas)' f,
         (SELECT selisih FROM fin_neraca_total(p_as_of)) v, NULL::text k
  UNION ALL SELECT 2, 'Jurnal seimbang', 'Σ debit − Σ kredit jurnal Posted',
         (SELECT COALESCE(sum(net_debit),0) FROM l),
         (SELECT n || ' jurnal tidak seimbang' FROM jur WHERE n > 0)
  UNION ALL SELECT 3, 'Akun clearing kosong', 'Saldo ' || fin_setting('clearing_account'),
         COALESCE((SELECT nd FROM bal WHERE account_code = fin_setting('clearing_account')),0), NULL
  UNION ALL SELECT 4, 'Bank cocok', 'Saldo 1110 di jurnal − saldo akhir rekening koran',
         COALESCE((SELECT nd FROM bal WHERE account_code = fin_setting('bank_account')),0)
           - COALESCE((SELECT running_balance FROM bank),0),
         CASE WHEN (SELECT running_balance FROM bank) IS NULL THEN 'Belum ada rekening koran'
              ELSE 'Positif = saldo jurnal lebih besar dari rekening koran' END
  UNION ALL SELECT 5, 'Piutang klien cocok', 'Saldo 1130 − total piutang ber-ID tagihan',
         COALESCE((SELECT nd_noref FROM bal WHERE account_code='1130'),0),
         'Selisih = saldo 1130 tanpa ID tagihan'
  UNION ALL SELECT 6, 'Utang vendor cocok', 'Saldo 2110 − total utang vendor ber-ID tagihan',
         -COALESCE((SELECT nd_noref FROM bal WHERE account_code='2110'),0),
         'Selisih = saldo 2110 tanpa ID tagihan'
  UNION ALL SELECT 7, 'Utang lain cocok', 'Saldo 2140 + 2150 + 2190 − total utang lain ber-ID tagihan',
         -COALESCE((SELECT sum(nd_noref) FROM bal WHERE account_code IN ('2140','2150','2190')),0),
         'Selisih = saldo tanpa ID tagihan'
  UNION ALL SELECT 8, 'Semua akun terpetakan', 'Jumlah kode akun di jurnal yang tidak ada di fin_report_map',
         (SELECT count(DISTINCT l.account_code) FROM l LEFT JOIN fin_report_map m USING (account_code)
          WHERE m.account_code IS NULL),
         (SELECT string_agg(DISTINCT l.account_code, ', ') FROM l LEFT JOIN fin_report_map m USING (account_code)
          WHERE m.account_code IS NULL)
  UNION ALL SELECT 9, 'PPh final wajar', 'PPh final diakru (6920) − 0,5% × omzet tahun berjalan',
         (SELECT d - t FROM pph), 'Negatif = kurang diakru'
)
SELECT u, c, f, v, 0::numeric, v = 0, CASE WHEN v = 0 THEN NULL ELSE k END FROM r ORDER BY u;
$$;

CREATE OR REPLACE VIEW fin_v_cek_kontrol WITH (security_invoker = true) AS SELECT * FROM fin_cek_kontrol(fin_last_posted_date());

