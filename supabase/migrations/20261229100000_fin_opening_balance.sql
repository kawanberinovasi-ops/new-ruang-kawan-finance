-- =====================================================================
-- Ruang Kawan Finance — 07 saldo awal (mulai dari kosong)
-- Sistem dimulai tanpa data. Hari pertama, CEO/COO mengisi saldo awal per akun
-- (kas, bank, piutang, utang, modal) pada satu tanggal. Setelah itu semua angka
-- masuk lewat transaksi biasa.
-- =====================================================================
SET search_path = finance_pilot_dev, public;

-- p: { date: '2027-01-01', balancing_account: '3210' (opsional),
--      lines: [ {account, amount, key?, party?, note?} ] }   amount = saldo di sisi normal akun
CREATE OR REPLACE FUNCTION fin_set_opening_balance(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE v_date date := (p->>'date')::date; v jsonb; a record; lines jsonb := '[]'; d numeric := 0; c numeric := 0;
        amt numeric; v_party int; v_entry bigint; bal text := p->>'balancing_account'; steps jsonb := '[]';
BEGIN
  PERFORM fin_require('approve');
  IF EXISTS (SELECT 1 FROM fin_journal_entries WHERE source_type = 'opening' AND status = 'posted') THEN
    RAISE EXCEPTION 'Saldo awal sudah ada; koreksi lewat jurnal balik lalu isi ulang';
  END IF;
  IF EXISTS (SELECT 1 FROM fin_journal_entries WHERE status = 'posted' AND entry_date < v_date) THEN
    RAISE EXCEPTION 'Sudah ada jurnal sebelum %; saldo awal harus tanggal paling awal', v_date;
  END IF;
  FOR v IN SELECT * FROM jsonb_array_elements(p->'lines') LOOP
    SELECT * INTO a FROM fin_accounts WHERE code = v->>'account';
    IF a.code IS NULL THEN RAISE EXCEPTION 'Akun % tidak ada', v->>'account'; END IF;
    IF left(a.code,1) NOT IN ('1','2','3') THEN RAISE EXCEPTION 'Saldo awal hanya untuk akun neraca (1xxx–3xxx): %', a.code; END IF;
    amt := (v->>'amount')::numeric;
    IF amt = 0 THEN CONTINUE; END IF;
    v_party := CASE WHEN v->>'party' IS NOT NULL THEN fin_upsert_party(v->>'party',
                 CASE WHEN a.code IN ('1130','2120') THEN 'client' WHEN a.code IN ('2110','1150') THEN 'vendor'
                      WHEN a.code IN ('1140','2150') THEN 'team' ELSE 'other' END) END;
    IF a.needs_id_tagihan THEN
      IF v->>'key' IS NULL THEN RAISE EXCEPTION 'Akun % wajib ID tagihan per pihak (mis. %|NAMA-TAGIHAN)', a.code, a.code; END IF;
      PERFORM fin_ensure_obligation(v->>'key', fin_kind_for(a.code), v_party, NULL, NULL, 'opening', v_date::text, v->>'note');
    END IF;
    -- saldo positif di sisi normal; negatif berarti sisi sebaliknya (mis. prive)
    IF (a.normal_balance = 'Debit') = (amt > 0) THEN d := d + abs(amt); ELSE c := c + abs(amt); END IF;
    lines := lines || jsonb_build_object('account', a.code,
               CASE WHEN (a.normal_balance = 'Debit') = (amt > 0) THEN 'debit' ELSE 'credit' END, abs(amt),
               'key', v->>'key', 'party_id', v_party, 'description', COALESCE(v->>'note', 'Saldo awal ' || a.name), 'fund', 'Nonkas');
  END LOOP;
  IF d <> c THEN
    IF bal IS NULL THEN
      RAISE EXCEPTION 'Saldo awal belum seimbang: debit % ≠ kredit % (selisih %). Isi modal/laba ditahan, atau kirim balancing_account',
        fin_rp(d), fin_rp(c), fin_rp(d - c);
    END IF;
    lines := lines || jsonb_build_object('account', bal, CASE WHEN d > c THEN 'credit' ELSE 'debit' END, abs(d - c),
               'description', 'Penyeimbang saldo awal', 'fund', 'Nonkas');
    steps := steps || fin_step('CEO/COO', format('Saldo awal diseimbangkan %s ke akun %s; pastikan memang modal/laba ditahan', fin_rp(abs(d - c)), bal));
  END IF;
  v_entry := fin_create_entry(v_date, 'Saldo awal per ' || to_char(v_date, 'DD Mon YYYY'), 'opening', v_date::text, lines,
                              true, 'OPEN-' || to_char(v_date, 'YYYYMMDD'), true);
  INSERT INTO fin_settings(key, value, note) VALUES ('books_start_date', v_date::text, 'Tanggal saldo awal sistem')
    ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
  INSERT INTO fin_settings(key, value, note) VALUES ('close_start_period', date_trunc('month', v_date)::date::text, 'Tutup buku berurutan mulai bulan saldo awal')
    ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
  RETURN jsonb_build_object('ok', true, 'journal_entry_id', v_entry, 'total', greatest(d, c),
    'next_steps', steps || jsonb_build_array(
      fin_step('finance', 'Unggah rekening koran mulai tanggal saldo awal; saldo bank sistem harus sama dengan saldo di rekening koran'),
      fin_step('finance', 'Isi proyek yang masih berjalan (deal Won) dan RAB-nya'),
      fin_step('CEO/COO', 'Beri akses ke finance dan pemohon pengajuan')));
END $$;

REVOKE ALL ON FUNCTION fin_set_opening_balance(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION fin_set_opening_balance(jsonb) TO authenticated;
