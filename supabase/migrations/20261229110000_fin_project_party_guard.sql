-- =====================================================================
-- Ruang Kawan Finance — 08 proyek manual & penjaga data pihak
-- (temuan uji asap di Supabase dev, 29 Des 2026)
--  * fin_upsert_party bisa dipanggil pengguna tanpa akses → sekarang wajib akses input/pengajuan
--  * belum ada cara membuat proyek di luar deal pipeline → fin_create_project / fin_update_project
-- =====================================================================
SET search_path = finance_pilot_dev, public;

CREATE OR REPLACE FUNCTION fin_upsert_party(p_name text, p_kind text) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE v int;
BEGIN
  IF NOT (fin_can('input') OR fin_can('request')) THEN
    RAISE EXCEPTION 'Akses ditolak: peran % tidak boleh menambah pihak', COALESCE(fin_role(), 'tanpa akses') USING ERRCODE = '42501';
  END IF;
  IF COALESCE(trim(p_name), '') = '' THEN RAISE EXCEPTION 'Nama pihak wajib diisi'; END IF;
  SELECT id INTO v FROM fin_parties WHERE lower(name) = lower(trim(p_name)) AND kind = p_kind;
  IF v IS NULL THEN
    INSERT INTO fin_parties(name, kind) VALUES (trim(p_name), p_kind) RETURNING id INTO v;
  END IF;
  RETURN v;
END $$;

-- p: { name, client, service_line, contract_value, start_date, end_date, code }
CREATE OR REPLACE FUNCTION fin_create_project(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
DECLARE v_id int; v_party int; steps jsonb := '[]';
BEGIN
  PERFORM fin_require('input');
  IF COALESCE(trim(p->>'name'), '') = '' THEN RAISE EXCEPTION 'Nama proyek wajib diisi'; END IF;
  IF p->>'service_line' IS NOT NULL AND NOT EXISTS (SELECT 1 FROM fin_service_lines WHERE key = p->>'service_line') THEN
    RAISE EXCEPTION 'Lini layanan % tidak dikenal', p->>'service_line';
  END IF;
  v_party := CASE WHEN p->>'client' IS NOT NULL THEN fin_upsert_party(p->>'client', 'client') END;
  INSERT INTO fin_projects(code, name, client_party_id, service_line, contract_value, start_date, end_date)
  VALUES (NULLIF(p->>'code',''), trim(p->>'name'), v_party, p->>'service_line', COALESCE((p->>'contract_value')::numeric, 0),
          COALESCE((p->>'start_date')::date, current_date), (p->>'end_date')::date)
  RETURNING id INTO v_id;
  steps := steps || fin_step('project lead', 'Isi RAB: HPP per vendor, fee, dan overhead sebelum ada pengeluaran');
  IF p->>'service_line' IS NULL THEN steps := steps || fin_step('finance', 'Pilih lini layanan agar akun pendapatan & HPP benar'); END IF;
  IF v_party IS NULL THEN steps := steps || fin_step('finance', 'Isi klien proyek sebelum menerbitkan invoice'); END IF;
  RETURN jsonb_build_object('ok', true, 'project_id', v_id, 'next_steps', steps);
END $$;

CREATE OR REPLACE FUNCTION fin_update_project(p_id int, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = finance_pilot_dev, public AS $$
BEGIN
  PERFORM fin_require('input');
  IF p ? 'status' AND p->>'status' NOT IN ('aktif','selesai','batal') THEN RAISE EXCEPTION 'Status % tidak dikenal', p->>'status'; END IF;
  UPDATE fin_projects SET
    name           = COALESCE(NULLIF(trim(p->>'name'),''), name),
    client_party_id = CASE WHEN p ? 'client' THEN fin_upsert_party(p->>'client','client') ELSE client_party_id END,
    service_line   = COALESCE(p->>'service_line', service_line),
    contract_value = COALESCE((p->>'contract_value')::numeric, contract_value),
    start_date     = COALESCE((p->>'start_date')::date, start_date),
    end_date       = COALESCE((p->>'end_date')::date, end_date),
    status         = COALESCE(p->>'status', status)
  WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan'; END IF;
  RETURN jsonb_build_object('ok', true, 'project_id', p_id);
END $$;

REVOKE ALL ON FUNCTION fin_create_project(jsonb), fin_update_project(int, jsonb), fin_upsert_party(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION fin_create_project(jsonb), fin_update_project(int, jsonb), fin_upsert_party(text, text) TO authenticated;
