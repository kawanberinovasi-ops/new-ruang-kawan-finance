-- =====================================================================
-- Ruang Kawan Finance — 06 OPEX akrual (keputusan CEO 18 Des 2026, opsi A)
-- Biaya bulan berjalan yang sudah terjadi tapi belum dibayar (gaji, sewa,
-- listrik, internet, dll.) dicatat di akhir bulan: Dr beban 6xxx / Cr 2130
-- Beban Akrual dengan ID tagihan. Saat dibayar: Dr 2130 / Cr bank.
-- Dengan begini laba di jurnal = laba di dashboard manajemen, dan aturan
-- "rugi bulan lalu ditutup dulu sebelum 70/30" memakai angka yang sama.
-- =====================================================================
SET search_path = finance_pilot_dev, public;

UPDATE fin_accounts SET needs_id_tagihan = true WHERE code = '2130';

ALTER TABLE fin_obligations DROP CONSTRAINT IF EXISTS fin_obligations_kind_check;
ALTER TABLE fin_obligations ADD CONSTRAINT fin_obligations_kind_check
  CHECK (kind IN ('piutang','utang_vendor','utang_pajak','uang_muka','utang_tim','utang_lain','beban_akrual','lainnya'));

CREATE OR REPLACE FUNCTION fin_kind_for(p_account text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE p_account WHEN '1130' THEN 'piutang' WHEN '2120' THEN 'piutang' WHEN '2110' THEN 'utang_vendor'
                        WHEN '2130' THEN 'beban_akrual' WHEN '2140' THEN 'utang_pajak' WHEN '1140' THEN 'uang_muka'
                        WHEN '2150' THEN 'utang_tim' WHEN '2190' THEN 'utang_lain' ELSE 'lainnya' END
$$;

-- p: { period: '2026-12-01', items: [ {account, amount, vendor, description, due_date, project_id} ] }
CREATE OR REPLACE FUNCTION fin_accrue_opex(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE m date := date_trunc('month', (p->>'period')::date)::date; eom date; v jsonb; n int := 0; lines jsonb := '[]';
        k text; v_party int; v_entry bigint; tot numeric := 0;
BEGIN
  PERFORM fin_require('input');
  eom := (m + interval '1 month - 1 day')::date;
  FOR v IN SELECT * FROM jsonb_array_elements(p->'items') LOOP
    IF left(v->>'account',1) NOT IN ('5','6','7') THEN RAISE EXCEPTION 'Akrual hanya untuk akun beban (5xxx–7xxx): %', v->>'account'; END IF;
    n := n + 1;
    k := '2130|OPEX-' || to_char(m,'YYYYMM') || '-' || (v->>'account') || '-' ||
         lpad((SELECT count(*) + 1 FROM fin_obligations WHERE key LIKE '2130|OPEX-' || to_char(m,'YYYYMM') || '-' || (v->>'account') || '-%')::text, 2, '0');
    v_party := CASE WHEN v->>'vendor' IS NOT NULL THEN fin_upsert_party(v->>'vendor', 'vendor') END;
    PERFORM fin_ensure_obligation(k, 'beban_akrual', v_party, (v->>'project_id')::int,
                                  COALESCE((v->>'due_date')::date, (m + interval '1 month')::date + 9), 'opex_accrual',
                                  to_char(m,'YYYY-MM'), v->>'description');
    lines := lines
      || jsonb_build_object('account', v->>'account', 'debit', (v->>'amount')::numeric, 'description', v->>'description',
                            'party_id', v_party, 'project_id', (v->>'project_id')::int, 'fund', 'Akrual')
      || jsonb_build_object('account', '2130', 'credit', (v->>'amount')::numeric, 'key', k, 'description', v->>'description',
                            'party_id', v_party, 'fund', 'Akrual');
    tot := tot + (v->>'amount')::numeric;
  END LOOP;
  IF n = 0 THEN RAISE EXCEPTION 'Tidak ada item akrual'; END IF;
  v_entry := fin_create_entry(eom, 'Akrual OPEX belum dibayar ' || to_char(m,'MM/YYYY'), 'manual', 'OPEX-' || to_char(m,'YYYY-MM'), lines);
  RETURN jsonb_build_object('ok', true, 'journal_entry_id', v_entry, 'item', n, 'total', tot,
    'next_steps', jsonb_build_array(
      fin_step('finance', format('Bayar %s tagihan OPEX (total %s); saat transfer, pilih ID tagihan 2130|OPEX-%s-… agar akrual tertutup', n, fin_rp(tot), to_char(m,'YYYYMM'))),
      fin_step('CEO/COO', 'Laba bulan ini sudah memuat OPEX belum dibayar; lanjut tutup buku')));
END $$;

-- Pencocok mutasi: uang keluar juga dicocokkan ke beban akrual yang terbuka
CREATE OR REPLACE FUNCTION fin_suggest_match_payable(p_line_id text) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
  SELECT jsonb_build_object('type','new_transaction','debit_account','2130','debit_key',o.key,
           'credit_account',b.account_code,'description','Bayar ' || COALESCE(o.party || ' — ','') || split_part(o.key,'|',2),
           'reason','Nominal sama dengan OPEX akrual terbuka','confidence',0.7)
  FROM fin_bank_lines b JOIN fin_v_obligations o ON o.account_code = '2130' AND o.outstanding = b.amount_out
  WHERE b.id = p_line_id AND b.amount_out > 0
  ORDER BY o.due_date NULLS LAST LIMIT 1
$$;

CREATE OR REPLACE FUNCTION fin_bank_line_after_suggest() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE s jsonb;
BEGIN
  -- hanya mengisi bila mesin utama tidak menemukan apa-apa ATAU hanya menemukan aturan kata kunci
  IF NEW.match_status IN ('baru','disarankan') AND NEW.amount_out > 0
     AND (NEW.suggestion IS NULL OR NEW.suggestion->>'reason' LIKE 'Aturan:%') THEN
    s := fin_suggest_match_payable(NEW.id);
    IF s IS NOT NULL THEN NEW.suggestion := s; NEW.match_status := 'disarankan'; END IF;
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_fin_bank_line_payable ON fin_bank_lines;
CREATE TRIGGER trg_fin_bank_line_payable BEFORE UPDATE OF suggestion ON fin_bank_lines
  FOR EACH ROW EXECUTE FUNCTION fin_bank_line_after_suggest();

-- Langkah berikutnya: OPEX akrual yang lewat jatuh tempo
CREATE OR REPLACE VIEW fin_v_next_steps_opex WITH (security_invoker = true) AS
SELECT 14 AS prioritas, 'finance'::text AS siapa,
       'Bayar OPEX akrual ' || key || COALESCE(' (' || party || ')','') AS langkah,
       'obligation'::text AS entitas, key AS entitas_id, outstanding AS nominal, due_date AS tanggal
FROM fin_v_obligations WHERE account_code = '2130' AND outstanding > 0 AND due_date <= current_date + 3;

CREATE OR REPLACE FUNCTION fin_my_next_steps() RETURNS SETOF fin_v_next_steps
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
  SELECT s.* FROM (SELECT * FROM fin_v_next_steps UNION ALL SELECT * FROM fin_v_next_steps_opex) s
  WHERE CASE fin_role()
          WHEN 'exec' THEN true WHEN 'system' THEN true
          WHEN 'finance' THEN s.siapa IN ('finance','project lead')
          WHEN 'requester' THEN s.siapa = 'pemohon' AND s.entitas = 'request'
               AND EXISTS (SELECT 1 FROM fin_requests q WHERE q.id::text = s.entitas_id AND q.requested_by = fin_current_membership())
          ELSE false END
  ORDER BY s.prioritas, s.tanggal NULLS LAST
$$;

REVOKE ALL ON fin_v_next_steps_opex FROM anon, authenticated;
REVOKE ALL ON FUNCTION fin_accrue_opex(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION fin_accrue_opex(jsonb) TO authenticated;
REVOKE ALL ON FUNCTION fin_suggest_match_payable(text), fin_bank_line_after_suggest() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fin_my_next_steps() TO authenticated;
