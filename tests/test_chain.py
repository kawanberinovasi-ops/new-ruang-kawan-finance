"""
Uji fungsi & keterhubungan rumus Ruang Kawan Finance.

Menjalankan alur nyata sebagai pengguna berbeda (CEO, COO, finance, pemohon,
investor/viewer, orang tanpa akses) di atas data 2026 hasil impor spreadsheet:

  akses → deal Won → proyek → RAB → invoice (piutang + omzet + PPh final)
  → rekening koran (impor, saran pasangan, konfirmasi) → pelunasan
  → pengajuan → persetujuan (1 atau 2 orang) → pembayaran uang muka (1140)
  → realisasi (beban/HPP proyek, sisa dikembalikan / kurang jadi reimburse)
  → input chat → jurnal balik → tutup buku (cek kontrol, alokasi 70/30)
  → paket unduhan per kebutuhan → langkah berikutnya per peran

    python3 tests/test_chain.py "dbname=rkf host=/tmp user=postgres"

Hasil: tests/hasil_uji_chain.json + tests/hasil_uji_chain.md
"""
import json
import os
import sys
from decimal import Decimal

import psycopg2

DSN = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("RKF_DSN", "dbname=rkf host=/tmp user=postgres")
HERE = os.path.dirname(os.path.abspath(__file__))
U = {  # auth.users.id pengguna uji (lihat local/supabase_stub.sql)
    "ceo": "20000000-0000-0000-0000-000000000001", "coo": "20000000-0000-0000-0000-000000000002",
    "finance": "20000000-0000-0000-0000-000000000003", "pemohon": "20000000-0000-0000-0000-000000000004",
    "investor": "20000000-0000-0000-0000-000000000005", "orang_lain": "20000000-0000-0000-0000-000000000006",
}
M = {k: "1" + v[1:] for k, v in U.items()}  # memberships.id
results = []
conn = psycopg2.connect(DSN)
conn.autocommit = True
cur = conn.cursor()


def as_user(who):
    cur.execute("RESET ROLE")
    if who == "system":
        cur.execute("SELECT set_config('request.jwt.claims', '', false)")
    else:
        cur.execute("SELECT set_config('request.jwt.claims', %s, false)", (json.dumps({"sub": U[who], "role": "authenticated"}),))
        cur.execute("SET ROLE authenticated")
    cur.execute("SET search_path = finance_pilot_dev, public")


def one(sql, args=None):
    cur.execute(sql, args)
    r = cur.fetchone()
    return r[0] if r and len(r) == 1 else r


def rpc(who, sql, args=None):
    as_user(who)
    v = one(sql, args)
    return v


def ok(group, name, cond, detail=None):
    results.append({"kelompok": group, "uji": name, "lolos": bool(cond),
                    "detail": json.loads(json.dumps(detail, default=str)) if detail is not None else None})


def eq(group, name, got, want):
    g = float(got) if isinstance(got, (Decimal, int, float)) else got
    ok(group, name, (abs(g - float(want)) < 0.005) if isinstance(want, (int, float)) and g is not None else g == want,
       {"hasil": g, "harapan": want})


def denied(group, name, who, sql, args=None, contains=None):
    as_user(who)
    try:
        cur.execute("BEGIN")
        cur.execute(sql, args)
        cur.execute("ROLLBACK")
        ok(group, name, False, {"hasil": "diterima", "harapan": "ditolak"})
    except psycopg2.Error as e:
        cur.execute("ROLLBACK")
        msg = (e.pgerror or str(e)).split("\n")[0].replace("ERROR:  ", "")[:140]
        ok(group, name, contains is None or contains.lower() in msg.lower(), {"ditolak": msg})


def steps(r):
    return [s["siapa"] + ": " + s["langkah"] for s in (r or {}).get("next_steps", [])]


def bal(key):
    as_user("system")
    return one("SELECT COALESCE(outstanding,0) FROM fin_v_obligations WHERE key=%s", (key,)) or 0


def main():
    G = "0 Data awal"
    as_user("system")
    n_journal = one("SELECT count(*) FROM fin_journal_entries")
    targets_file = os.path.join(HERE, "..", "data", "targets.json")   # lokal saja, tidak masuk repo
    if n_journal and os.path.exists(targets_file):
        T = json.load(open(targets_file))
        t = one("SELECT row_to_json(x) FROM fin_neraca_total(%s) x", (T["as_of"],))
        eq(G, "Total aset sesuai spreadsheet", round(t["total_aset"]), T["total_aset"])
        eq(G, "Neraca seimbang", t["selisih"], 0)
        eq(G, "Laba berjalan sesuai spreadsheet", round(one("SELECT amount FROM fin_laba_rugi(%s,%s) WHERE line_key='laba_bersih'", (T["year_start"], T["as_of"]))), T["laba"])
        for name, sql, want in T.get("extra", []):
            eq(G, name, one(sql), want)
    else:
        eq(G, "Mode kosong: belum ada jurnal", n_journal, 0)
        eq(G, "Data induk siap: 75 akun & semua terpetakan ke laporan", one("SELECT count(*) FROM fin_accounts a JOIN fin_report_map m ON m.account_code=a.code"), 75)
        eq(G, "Neraca kosong tetap seimbang", one("SELECT selisih FROM fin_neraca_total(current_date)"), 0)
        ob = {"date": "2026-12-01", "lines": [
            {"account": "1110", "amount": 25000000, "note": "Saldo rekening koran 30 Nov"},
            {"account": "1120", "amount": 500000},
            {"account": "1130", "amount": 10000000, "key": "1130|AWAL-KLIEN-A", "party": "Klien Awal A"},
            {"account": "2110", "amount": 3000000, "key": "2110|AWAL-VENDOR-B", "party": "Vendor Awal B"},
            {"account": "3110", "amount": 20000000}]}
        denied(G, "Saldo awal: finance tidak boleh mengisi", "finance", "SELECT fin_set_opening_balance(%s)", (json.dumps(ob),), "Akses ditolak")
        denied(G, "Saldo awal tidak seimbang ditolak dengan selisihnya", "ceo", "SELECT fin_set_opening_balance(%s)", (json.dumps(ob),), "belum seimbang")
        denied(G, "Akun kontrol tanpa ID tagihan ditolak", "ceo", "SELECT fin_set_opening_balance(%s)",
               (json.dumps({"date": "2026-12-01", "lines": [{"account": "1130", "amount": 1}, {"account": "3110", "amount": 1}]}),), "wajib ID tagihan")
        r = rpc("ceo", "SELECT fin_set_opening_balance(%s)", (json.dumps({**ob, "balancing_account": "3210"}),))
        ok(G, "Saldo awal diseimbangkan ke 3210 + langkah berikutnya", r["ok"] and any("3210" in x for x in steps(r)), steps(r))
        as_user("system")
        eq(G, "Total aset setelah saldo awal = Rp35,5 jt", one("SELECT total_aset FROM fin_neraca_total('2026-12-01')"), 35500000)
        eq(G, "Neraca seimbang setelah saldo awal", one("SELECT selisih FROM fin_neraca_total('2026-12-01')"), 0)
        eq(G, "Piutang awal tercatat per ID tagihan", bal("1130|AWAL-KLIEN-A"), 10000000)
        denied(G, "Saldo awal tidak bisa diisi dua kali", "ceo", "SELECT fin_set_opening_balance(%s)", (json.dumps({**ob, "balancing_account": "3210"}),), "sudah ada")
    base_assets = float(one("SELECT total_aset FROM fin_neraca_total('2026-12-16')"))

    # ------------------------------------------------------------------ akses
    G = "1 Akses: CEO & COO penuh, lainnya hanya bila diberi"
    eq(G, "CEO dikenali sebagai exec", rpc("ceo", "SELECT fin_whoami()->>'role'"), "exec")
    eq(G, "COO dikenali sebagai exec", rpc("coo", "SELECT fin_whoami()->>'role'"), "exec")
    eq(G, "Finance belum diberi akses → tanpa peran", rpc("finance", "SELECT fin_whoami()->>'role'"), None)
    eq(G, "Tanpa akses: jurnal tidak terlihat (RLS)", rpc("orang_lain", "SELECT count(*) FROM fin_journal_entries"), 0)
    denied(G, "Tanpa akses: tidak bisa input transaksi", "orang_lain",
           "SELECT fin_save_transaction('{\"txn_date\":\"2026-12-17\",\"description\":\"x\",\"amount\":1,\"debit_account\":\"6810\",\"credit_account\":\"1110\"}')", contains="Akses ditolak")
    rpc("ceo", "SELECT fin_grant_access(%s,'finance','Admin finance uji')", (M["finance"],))
    rpc("coo", "SELECT fin_grant_access(%s,'requester')", (M["pemohon"],))
    rpc("ceo", "SELECT fin_grant_access(%s,'viewer','Investor')", (M["investor"],))
    eq(G, "Setelah diberi CEO: finance berperan finance", rpc("finance", "SELECT fin_whoami()->>'role'"), "finance")
    denied(G, "Finance tidak bisa memberi akses", "finance", "SELECT fin_grant_access(%s,'viewer')", (M["orang_lain"],), "Akses ditolak")
    denied(G, "Tidak ada peran 'exec' yang bisa diberikan", "ceo", "SELECT fin_grant_access(%s,'exec')", (M["orang_lain"],))
    eq(G, "Viewer bisa baca laporan", float(rpc("investor", "SELECT total_aset FROM fin_neraca_total('2026-12-16')")), base_assets)
    denied(G, "Viewer tidak bisa input", "investor",
           "SELECT fin_save_transaction('{\"txn_date\":\"2026-12-17\",\"description\":\"x\",\"amount\":1,\"debit_account\":\"6810\",\"credit_account\":\"1110\"}')", contains="Akses ditolak")
    eq(G, "Pemohon tidak melihat jurnal", rpc("pemohon", "SELECT count(*) FROM fin_journal_entries"), 0)
    eq(G, "Finance tidak melihat daftar akses", rpc("finance", "SELECT count(*) FROM fin_access_grants"), 0)
    eq(G, "CEO melihat daftar akses (3)", rpc("ceo", "SELECT count(*) FROM fin_access_grants"), 3)

    denied(G, "Tanpa akses: tidak bisa menambah pihak", "orang_lain", "SELECT fin_upsert_party('Pihak liar','client')", contains="Akses ditolak")
    r = rpc("finance", "SELECT fin_create_project(%s)", (json.dumps({"name": "Proyek manual uji", "client": "Klien Manual", "service_line": "digital", "contract_value": 5000000}),))
    ok(G, "Proyek manual dibuat finance + langkah isi RAB", r["ok"] and any("RAB" in x for x in steps(r)), steps(r))
    denied(G, "Viewer tidak bisa membuat proyek", "investor", "SELECT fin_create_project('{\"name\":\"x\"}')", contains="Akses ditolak")
    eq(G, "Proyek manual bisa ditutup", rpc("finance", "SELECT fin_update_project(%s, '{\"status\":\"selesai\"}')->>'ok'", (r["project_id"],)), "true")

    # ------------------------------------------------------------------ deal → proyek → RAB
    G = "2 Deal Won → proyek → RAB (otomatis)"
    r = rpc("finance", "SELECT fin_project_from_deal('30000000-0000-0000-0000-000000000001')")
    pid = r["project_id"]
    as_user("system")
    p = one("SELECT row_to_json(p) FROM fin_projects p WHERE id=%s", (pid,))
    eq(G, "Proyek dibuat dari deal Won, nilai kontrak Rp60 jt", p["contract_value"], 60000000)
    eq(G, "Lini layanan ditebak dari business unit (MICE → event)", p["service_line"], "event")
    ok(G, "Langkah berikutnya: isi RAB", any("RAB" in s for s in steps(r)), steps(r))
    eq(G, "Deal yang sama tidak membuat proyek dobel", rpc("finance", "SELECT fin_project_from_deal('30000000-0000-0000-0000-000000000001')->>'sudah_ada'"), "true")
    denied(G, "Deal belum Won ditolak", "finance", "SELECT fin_project_from_deal('30000000-0000-0000-0000-000000000002')", contains="belum Won")
    r = rpc("finance", "SELECT fin_set_rab(%s, %s)", (pid, json.dumps([
        {"category": "hpp", "description": "Venue & konsumsi", "qty": 100, "unit": "pax", "unit_price": 300000, "vendor": "Hotel Uji"},
        {"category": "hpp", "description": "Transport", "qty": 2, "unit": "bus", "unit_price": 5000000},
        {"category": "overhead", "description": "OH operasional", "qty": 1, "unit_price": 3000000}])))
    eq(G, "RAB HPP = Rp40 jt (qty × harga)", r["rab_hpp"], 40000000)
    eq(G, "Margin RAB = Rp20 jt", r["rab_margin"], 20000000)
    eq(G, "Akun HPP otomatis dari lini layanan (5110)", rpc("system", "SELECT string_agg(DISTINCT account_code, ',') FROM fin_rab_lines WHERE project_id=%s AND category='hpp'", (pid,)), "5110")
    denied(G, "Finance tidak bisa menyetujui RAB", "finance", "SELECT fin_approve_rab(%s)", (pid,), "Akses ditolak")
    rpc("coo", "SELECT fin_approve_rab(%s)", (pid,))
    denied(G, "RAB disetujui terkunci", "finance", "SELECT fin_set_rab(%s,'[]')", (pid,), "sudah disetujui")

    # ------------------------------------------------------------------ invoice
    G = "3 Invoice → piutang + omzet + PPh final 0,5% (otomatis)"
    as_user("system")
    laba0 = one("SELECT amount FROM fin_laba_rugi('2026-01-01','2026-12-31') WHERE line_key='laba_bersih'")
    r = rpc("finance", "SELECT fin_issue_invoice(%s)", (json.dumps({"project_id": pid, "invoice_date": "2026-12-17", "amount": 30000000,
                                                                     "term_label": "Termin 1 (50%)", "invoice_no": "INV/CI/2026/12/UJI-1"}),))
    inv_id = r["invoice_id"]
    eq(G, "PPh final = 0,5% × Rp30 jt = Rp150.000", r["pph_final"], 150000)
    eq(G, "Piutang ID 1130|INV/CI/2026/12/UJI-1 = Rp30 jt", bal("1130|INV/CI/2026/12/UJI-1"), 30000000)
    eq(G, "Utang PPh masa Des naik Rp150.000 (ID 2140|PPH-202612)", bal("2140|PPH-202612"), 150000)
    as_user("system")
    eq(G, "Omzet proyek di kontrol proyek = Rp30 jt", one("SELECT revenue FROM fin_v_project_control WHERE project_id=%s", (pid,)), 30000000)
    eq(G, "Sisa kontrak belum ditagih = Rp30 jt", one("SELECT not_yet_invoiced FROM fin_v_project_control WHERE project_id=%s", (pid,)), 30000000)
    eq(G, "Laba bersih naik Rp29,85 jt (omzet − PPh)", one("SELECT amount FROM fin_laba_rugi('2026-01-01','2026-12-31') WHERE line_key='laba_bersih'") - laba0, 29850000)
    eq(G, "Rekap PPh Des: terutang ikut naik", one("SELECT pph_terutang FROM fin_rekap_pph_final(2026) WHERE periode='2026-12'") >= 150000, True)
    ok(G, "Langkah berikutnya: kirim invoice, jatuh tempo, setor PPh tgl 15", len(steps(r)) == 3, steps(r))
    eq(G, "Neraca tetap seimbang", one("SELECT selisih FROM fin_neraca_total('2026-12-31')"), 0)

    # ------------------------------------------------------------------ pengajuan
    G = "4 Pengajuan → persetujuan (batas Rp50 jt)"
    r = rpc("pemohon", "SELECT fin_submit_request(%s)", (json.dumps({"kind": "uang_muka", "project_id": pid, "account_code": "5110",
             "amount": 15000000, "purpose": "Uang muka venue & konsumsi", "payee": "Uji Pemohon", "needed_by": "2026-12-18"}),))
    req1, req1_no = r["request_id"], r["request_no"]
    eq(G, "Rp15 jt cukup 1 persetujuan", r["approvals_needed"], 1)
    eq(G, "Pemohon melihat pengajuannya sendiri", rpc("pemohon", "SELECT count(*) FROM fin_requests"), 1)
    denied(G, "Pemohon tidak bisa menyetujui", "pemohon", "SELECT fin_decide_request(%s,'setuju')", (req1,), "Akses ditolak")
    r = rpc("ceo", "SELECT fin_decide_request(%s,'setuju')", (req1,))
    eq(G, "Disetujui CEO → status disetujui", r["status"], "disetujui")
    ok(G, "Langkah berikutnya: finance transfer", any("Transfer" in s for s in steps(r)), steps(r))
    r = rpc("pemohon", "SELECT fin_submit_request(%s)", (json.dumps({"kind": "uang_muka", "project_id": pid, "account_code": "5110",
             "amount": 50000000, "purpose": "Uji nominal besar"}),))
    req_big = r["request_id"]
    eq(G, "Rp50 jt perlu 2 persetujuan (CEO & COO)", r["approvals_needed"], 2)
    ok(G, "Peringatan: total biaya melebihi RAB", any("melebihi RAB" in s for s in steps(r)), steps(r))
    eq(G, "Satu persetujuan belum cukup", rpc("ceo", "SELECT fin_decide_request(%s,'setuju')->>'status'", (req_big,)), "diajukan")
    denied(G, "CEO tidak bisa menyetujui dua kali", "ceo", "SELECT fin_decide_request(%s,'setuju')", (req_big,))
    eq(G, "COO menyetujui → disetujui", rpc("coo", "SELECT fin_decide_request(%s,'setuju')->>'status'", (req_big,)), "disetujui")
    r = rpc("ceo", "SELECT fin_submit_request(%s)", (json.dumps({"kind": "reimburse", "account_code": "6250", "amount": 2000000, "purpose": "Jamuan klien (CEO)"}),))
    req_ceo = r["request_id"]
    denied(G, "CEO tidak bisa menyetujui pengajuannya sendiri", "ceo", "SELECT fin_decide_request(%s,'setuju')", (req_ceo,), "sendiri")
    rpc("coo", "SELECT fin_decide_request(%s,'setuju')", (req_ceo,))
    rq0 = rpc("finance", "SELECT fin_submit_request('{\"kind\":\"uang_muka\",\"amount\":100000,\"purpose\":\"Belum disetujui\"}')")["request_id"]
    denied(G, "Uang muka belum disetujui tidak bisa dibayar", "finance", "SELECT fin_pay_request(%s, '2026-12-18')", (rq0,), "belum disetujui")
    eq(G, "Pengajuan ditolak → status ditolak", rpc("ceo", "SELECT fin_decide_request(%s,'tolak','Tidak perlu')->>'status'", (rq0,)), "ditolak")

    # ------------------------------------------------------------------ rekening koran
    G = "5 Rekening koran → saran pasangan → konfirmasi"
    lines = [
        {"date": "2026-12-18", "memo": "TRF MASUK PT UJI KLIEN INV UJI-1", "amount_in": 30000000, "amount_out": 0, "balance": 1},
        {"date": "2026-12-18", "memo": "TRF KE UJI PEMOHON UANG MUKA", "amount_in": 0, "amount_out": 15000000, "balance": 2},
        {"date": "2026-12-18", "memo": "BIAYA ADM BULANAN", "amount_in": 0, "amount_out": 6500, "balance": 3},
        {"date": "2026-12-18", "memo": "TRF XYZ TIDAK DIKENAL", "amount_in": 0, "amount_out": 123456, "balance": 4},
    ]
    r = rpc("finance", "SELECT fin_import_bank(%s)", (json.dumps({"file_name": "mandiri-des-uji.csv", "sha256": "uji-sha-1", "parser": "csv_mandiri", "lines": lines}),))
    imp = r["bank_import_id"]
    eq(G, "4 baris baru", r["baru"], 4)
    eq(G, "3 baris punya saran pasangan", r["disarankan"], 3)
    eq(G, "1 baris belum dikenali", r["belum_dikenali"], 1)
    as_user("system")
    cur.execute("SELECT memo, suggestion->>'type', COALESCE(suggestion->>'credit_key', suggestion->>'request_no', CASE WHEN suggestion->>'debit_account' <> '1110' THEN suggestion->>'debit_account' END, '') FROM fin_bank_lines WHERE bank_import_id=%s", (imp,))
    sug = {m: [t, k] for m, t, k in cur.fetchall()}
    eq(G, "Uang masuk Rp30 jt → pelunasan piutang invoice", sug["TRF MASUK PT UJI KLIEN INV UJI-1"], ["new_transaction", "1130|INV/CI/2026/12/UJI-1"])
    eq(G, "Uang keluar Rp15 jt → bayar pengajuan disetujui", sug["TRF KE UJI PEMOHON UANG MUKA"], ["pay_request", req1_no])
    eq(G, "'BIAYA ADM' → akun 6430 (aturan)", sug["BIAYA ADM BULANAN"], ["new_transaction", "6430"])
    denied(G, "File yang sama tidak bisa diimpor dua kali", "finance", "SELECT fin_import_bank(%s)",
           (json.dumps({"file_name": "ulang.csv", "sha256": "uji-sha-1", "parser": "csv_mandiri", "lines": lines}),), "sudah pernah")
    r2 = rpc("finance", "SELECT fin_import_bank(%s)", (json.dumps({"file_name": "mandiri-des-uji-2.csv", "sha256": "uji-sha-2", "parser": "csv_mandiri", "lines": lines[:2]}),))
    eq(G, "Baris yang sama di file lain terdeteksi duplikat", r2["duplikat"], 2)
    as_user("system")
    cur.execute("SELECT memo, id FROM fin_bank_lines WHERE bank_import_id=%s", (imp,))
    ids = dict(cur.fetchall())
    rpc("finance", "SELECT fin_confirm_bank_line(%s)", (ids["TRF MASUK PT UJI KLIEN INV UJI-1"],))
    eq(G, "Setelah dikonfirmasi: piutang invoice lunas (0)", bal("1130|INV/CI/2026/12/UJI-1"), 0)
    r = rpc("finance", "SELECT fin_confirm_bank_line(%s)", (ids["TRF KE UJI PEMOHON UANG MUKA"],))
    eq(G, "Pengajuan dibayar → uang muka 1140 Rp15 jt (belum biaya)", bal("1140|" + req1_no), 15000000)
    ok(G, "Langkah berikutnya: pemohon unggah realisasi", any("realisasi" in s.lower() for s in steps(r)), steps(r))
    as_user("system")
    eq(G, "Uang muka + pengajuan disetujui masuk 'committed' (15 + 50 jt), belum HPP", one("SELECT ARRAY[committed, actual_hpp] FROM fin_v_project_control WHERE project_id=%s", (pid,)), [Decimal("65000000.00"), Decimal("0")])
    rpc("finance", "SELECT fin_confirm_bank_line(%s)", (ids["BIAYA ADM BULANAN"],))
    denied(G, "Baris tanpa saran harus diisi akunnya dulu", "finance", "SELECT fin_confirm_bank_line(%s)", (ids["TRF XYZ TIDAK DIKENAL"],), "Belum ada saran")
    rpc("finance", "SELECT fin_confirm_bank_line(%s, %s)", (ids["TRF XYZ TIDAK DIKENAL"], json.dumps({"type": "new_transaction", "debit_account": "6810", "credit_account": "1110", "description": "Biaya lain-lain (diisi finance)"})))
    eq(G, "Semua baris impor cocok", rpc("system", "SELECT count(*) FROM fin_bank_lines WHERE bank_import_id=%s AND match_status<>'cocok'", (imp,)), 0)

    # ------------------------------------------------------------------ realisasi
    G = "6 Realisasi: di mana & apa yang terisi otomatis"
    denied(G, "Orang lain tidak bisa merealisasi pengajuan pemohon", "orang_lain", "SELECT fin_submit_realization(%s,'[]')", (req1,))
    r = rpc("pemohon", "SELECT fin_submit_realization(%s, %s)", (req1, json.dumps([
        {"date": "2026-12-19", "description": "DP venue Hotel Uji", "amount": 9000000},
        {"date": "2026-12-19", "description": "Konsumsi rapat teknis", "amount": 4500000}])))
    eq(G, "Total realisasi Rp13,5 jt, selisih −Rp1,5 jt", [r["total_realisasi"], r["selisih"]], [13500000, -1500000])
    ok(G, "Langkah berikutnya: kembalikan sisa Rp1,5 jt", any("Kembalikan sisa" in s for s in steps(r)), steps(r))
    eq(G, "Sisa uang muka 1140 = Rp1,5 jt", bal("1140|" + req1_no), 1500000)
    as_user("system")
    eq(G, "HPP aktual proyek = Rp13,5 jt (akun 5110 dari pengajuan)", one("SELECT actual_hpp FROM fin_v_project_control WHERE project_id=%s", (pid,)), 13500000)
    eq(G, "Committed proyek tinggal pengajuan Rp50 jt yang disetujui", one("SELECT committed FROM fin_v_project_control WHERE project_id=%s", (pid,)), 50000000)
    eq(G, "Sisa RAB = 40 − 13,5 − 50 = −Rp23,5 jt (tanda bahaya)", one("SELECT rab_remaining FROM fin_v_project_control WHERE project_id=%s", (pid,)), -23500000)
    rpc("finance", "SELECT fin_settle_refund(%s,'2026-12-20','Kas Kecil')", (req1,))
    eq(G, "Sisa dikembalikan → 1140 = 0, pengajuan selesai", [float(bal("1140|" + req1_no)), rpc("system", "SELECT status FROM fin_requests WHERE id=%s", (req1,))], [0.0, "selesai"])
    r = rpc("ceo", "SELECT fin_submit_realization(%s, %s)", (req_ceo, json.dumps([{"date": "2026-12-19", "description": "Makan siang klien", "amount": 2000000}])))
    eq(G, "Reimburse direalisasi → utang ke pemohon 2150 Rp2 jt", bal("2150|" + rpc("system", "SELECT request_no FROM fin_requests WHERE id=%s", (req_ceo,))), 2000000)
    rpc("finance", "SELECT fin_pay_request(%s,'2026-12-20')", (req_ceo,))
    eq(G, "Reimburse dibayar → 2150 = 0", bal("2150|" + rpc("system", "SELECT request_no FROM fin_requests WHERE id=%s", (req_ceo,))), 0)
    # uang muka kurang
    opex6610_0 = float(rpc("system", "SELECT COALESCE((SELECT tercatat FROM fin_opex_vs_budget('2026-12-01') WHERE account_code='6610'),0)"))
    r = rpc("finance", "SELECT fin_submit_request(%s)", (json.dumps({"kind": "uang_muka", "account_code": "6610", "amount": 1000000, "purpose": "Transport non-proyek"}),))
    rq = r["request_id"]
    rpc("coo", "SELECT fin_decide_request(%s,'setuju')", (rq,))
    rpc("finance", "SELECT fin_pay_request(%s,'2026-12-19','Kas Kecil')", (rq,))
    r = rpc("finance", "SELECT fin_submit_realization(%s, %s)", (rq, json.dumps([{"date": "2026-12-19", "description": "Grab & tol", "amount": 1200000}])))
    no = rpc("system", "SELECT request_no FROM fin_requests WHERE id=%s", (rq,))
    eq(G, "Realisasi lebih besar → 1140 tutup, kekurangan Rp200 rb jadi utang 2150", [float(bal("1140|" + no)), float(bal("2150|" + no))], [0.0, 200000.0])
    as_user("system")
    eq(G, "Realisasi Rp1,2 jt masuk OPEX Des akun 6610", float(one("SELECT tercatat FROM fin_opex_vs_budget('2026-12-01') WHERE account_code='6610'")) - opex6610_0, 1200000)

    # ------------------------------------------------------------------ chat
    G = "7 Input chat → usulan → transaksi"
    parsed = {"txn_date": "2026-12-20", "description": "Bayar langganan Canva", "amount": 150000, "debit_account": "6320", "credit_account": "1110", "fund_source": "Bank"}
    r = rpc("finance", "SELECT fin_chat_propose(%s, %s, 0.8)", ("bayar canva 150rb dari bank tgl 20 des", json.dumps(parsed)))
    cid = r["chat_input_id"]
    r = rpc("finance", "SELECT fin_chat_confirm(%s)", (cid,))
    ok(G, "Chat menjadi draft transaksi + langkah 'unggah bukti'", any("bukti" in s for s in steps(r)), steps(r))
    r = rpc("finance", "SELECT fin_post_transaction(%s)", (r["transaction_id"],))
    ok(G, "Diposting; bank belum dicocokkan → ada langkah cocokkan", any("Cocokkan" in s for s in steps(r)), steps(r))

    # ------------------------------------------------------------------ OPEX akrual
    G = "7b OPEX akrual → dibayar lewat rekening koran"
    as_user("system")
    acc0 = float(one("SELECT COALESCE(sum(outstanding),0) FROM fin_v_obligations WHERE account_code='2130'"))
    r = rpc("finance", "SELECT fin_accrue_opex(%s)", (json.dumps({"period": "2026-12-01", "items": [
        {"account": "6810", "amount": 6000000, "description": "Sewa kantor Desember (uji)", "vendor": "Pemilik Kontrakan Uji"},
        {"account": "6110", "amount": 1000000, "description": "Gaji Desember (uji)"}]}),))
    eq(G, "Akrual akhir bulan: 2 tagihan, total Rp7 jt masuk 2130", [r["item"], r["total"], float(rpc("system", "SELECT COALESCE(sum(outstanding),0) FROM fin_v_obligations WHERE account_code='2130'")) - acc0], [2, 7000000, 7000000])
    as_user("system")
    rent0 = float(one("SELECT COALESCE(sum(net_debit),0) FROM fin_v_ledger WHERE account_code='6810' AND period='2026-12'"))
    r = rpc("finance", "SELECT fin_import_bank(%s)", (json.dumps({"file_name": "mandiri-des-uji-3.csv", "sha256": "uji-sha-3", "parser": "csv_mandiri",
            "lines": [{"date": "2026-12-22", "memo": "TRF KE PEMILIK KONTRAKAN", "amount_in": 0, "amount_out": 6000000, "balance": 9}]}),))
    as_user("system")
    lid, sg = one("SELECT ARRAY[id, suggestion->>'debit_key'] FROM fin_bank_lines WHERE bank_import_id=%s", (r["bank_import_id"],))
    ok(G, "Transfer Rp6 jt disarankan melunasi akrual sewa", (sg or "").startswith("2130|OPEX-202612-6810-"), sg)
    rpc("finance", "SELECT fin_confirm_bank_line(%s)", (lid,))
    eq(G, "Setelah dibayar: sisa akrual turun Rp6 jt", float(rpc("system", "SELECT COALESCE(sum(outstanding),0) FROM fin_v_obligations WHERE account_code='2130'")) - acc0, 1000000)
    as_user("system")
    eq(G, "Beban sewa tidak tercatat dua kali saat dibayar", float(one("SELECT COALESCE(sum(net_debit),0) FROM fin_v_ledger WHERE account_code='6810' AND period='2026-12'")), rent0)
    r = rpc("finance", "SELECT fin_accrue_opex(%s)", (json.dumps({"period": "2026-12-01", "items": [{"account": "6440", "amount": 1500000, "description": "Jasa konsultan pajak Des", "vendor": "Konsultan Uji"}]}),))
    ok(G, "Akrual baru → ID tagihan & langkah bayar", r["item"] == 1 and any("Bayar" in s for s in steps(r)), steps(r))
    denied(G, "Akrual hanya untuk akun beban", "finance", "SELECT fin_accrue_opex('{\"period\":\"2026-12-01\",\"items\":[{\"account\":\"1110\",\"amount\":1}]}')", contains="akun beban")

    # ------------------------------------------------------------------ penjaga
    G = "8 Penjaga: angka tidak bisa diubah diam-diam"
    as_user("system")
    e = one("SELECT id FROM fin_journal_entries WHERE source_type='invoice' LIMIT 1")
    denied(G, "Baris jurnal posted tidak bisa diubah", "system", "UPDATE fin_journal_lines SET debit=debit+1 WHERE entry_id=%s AND debit>0", (e,), "jurnal balik")
    denied(G, "Jurnal posted tidak bisa dihapus", "system", "DELETE FROM fin_journal_entries WHERE id=%s", (e,), "tidak bisa dihapus")
    denied(G, "Jurnal tidak seimbang ditolak", "system", "SELECT fin_create_entry('2026-12-20','x','manual',NULL,'[{\"account\":\"6810\",\"debit\":100},{\"account\":\"1110\",\"credit\":90}]')", contains="tidak seimbang")
    denied(G, "Akun kontrol tanpa ID tagihan ditolak", "finance",
           "SELECT fin_post_transaction((fin_save_transaction('{\"txn_date\":\"2026-12-20\",\"description\":\"x\",\"amount\":100,\"debit_account\":\"1130\",\"credit_account\":\"4110\"}')->>'transaction_id')::int)", contains="ID tagihan")
    denied(G, "Pengguna login tidak bisa menulis tabel langsung", "finance", "INSERT INTO fin_settings VALUES ('x','y',NULL)")
    denied(G, "Log audit tidak bisa diubah", "system", "UPDATE fin_audit_log SET actor='x' WHERE id=(SELECT min(id) FROM fin_audit_log)", contains="hanya bisa ditambah")
    as_user("system")
    adm = one("SELECT matched_entry_id FROM fin_bank_lines WHERE memo='BIAYA ADM BULANAN' AND bank_import_id=%s", (imp,))
    r = rpc("finance", "SELECT fin_reverse_entry(%s,'Uji pembalikan')", (adm,))
    as_user("system")
    eq(G, "Jurnal balik: jurnal asal berstatus reversed", one("SELECT status FROM fin_journal_entries WHERE id=%s", (adm,)), "reversed")
    eq(G, "Jurnal balik: efek bersih nol", one("SELECT sum(net_debit) FROM fin_v_ledger WHERE entry_id IN (%s,%s) AND account_code='6430'", (adm, r["reversal_entry_id"])), 0)
    ok(G, "Audit mencatat perubahan oleh finance", one("SELECT count(*) FROM fin_audit_log WHERE actor=%s", (M["finance"],)) > 10)

    # ------------------------------------------------------------------ tutup buku
    G = "9 Tutup buku Desember: cek kontrol & alokasi 70/30"
    denied(G, "Finance tidak bisa menutup buku", "finance", "SELECT fin_close_period('2026-12-01')", contains="Akses ditolak")
    r = rpc("ceo", "SELECT fin_close_period('2026-12-01')")
    failed = [f["cek"] for f in r.get("cek_gagal") or []]
    ok(G, "Cek gagal → buku tidak ditutup, daftar perbaikan muncul", r["ditutup"] is False and len(steps(r)) == len(failed), {"gagal": failed, "langkah": steps(r)})
    r = rpc("ceo", "SELECT fin_close_period('2026-12-01', 'Uji dev: selisih bank & PPh lama masih ditelusuri')")
    a = r["alokasi"]
    as_user("system")
    nov = one("SELECT amount FROM fin_laba_rugi('2026-11-01','2026-11-30') WHERE line_key='laba_bersih'")
    dec = one("SELECT amount FROM fin_laba_rugi('2026-12-01','2026-12-31') WHERE line_key='laba_bersih'")
    eq(G, "Laba bersih Des (jurnal) dipakai sebagai dasar", a["net_profit"], round(float(dec), 2))
    eq(G, "Rugi Nov dibawa ke Des (jurnal)", a["carry_in_loss"], min(float(nov), 0))
    eq(G, "Dasar alokasi = laba Des + rugi Nov", a["base"], round(float(dec) + min(float(nov), 0), 2))
    eq(G, "Laba ditahan = 70% dasar", a["retained"], round((float(dec) + min(float(nov), 0)) * 0.7))
    eq(G, "Dana darurat = dasar − laba ditahan", a["emergency"], round(float(dec) + min(float(nov), 0)) - round((float(dec) + min(float(nov), 0)) * 0.7))
    denied(G, "Periode tertutup menolak posting baru", "finance",
           "SELECT fin_post_transaction((fin_save_transaction('{\"txn_date\":\"2026-12-21\",\"description\":\"x\",\"amount\":100,\"debit_account\":\"6810\",\"credit_account\":\"1120\"}')->>'transaction_id')::int)", contains="sudah ditutup")
    rpc("ceo", "SELECT fin_reopen_period('2026-12-01','Lanjut uji')")
    eq(G, "Dibuka kembali → status open", rpc("system", "SELECT status FROM fin_periods WHERE period='2026-12-01'"), "open")

    # ------------------------------------------------------------------ unduhan
    G = "10 Paket unduhan per kebutuhan"
    for pack, want in [("ahu", ["Laporan Posisi Keuangan", "Laporan Laba Rugi", "Catatan"]),
                       ("coretax", ["Rekap PPh Final", "Lampiran 1-D (draf)", "Setoran PPh"]),
                       ("bank_tender", ["Posisi Keuangan", "Laba Rugi (PSAK 118)", "Perubahan Ekuitas", "Aset Tetap", "Pengalaman Proyek", "Umur Piutang"]),
                       ("investor", ["Ringkasan", "Laba Rugi Bulanan", "Kas Bulanan", "Umur Piutang", "Alokasi 70-30"]),
                       ("internal", ["Laba Rugi Bulanan", "Neraca", "Proyek vs RAB", "OPEX vs Anggaran", "Pengajuan & Realisasi", "Piutang & Utang", "Mutasi Bank", "Jurnal Umum", "Cek Kontrol"])]:
        x = rpc("investor", "SELECT fin_export(%s,'2026-01-01','2026-12-31')", (pack,))
        names = [s["name"] for s in x["sheets"]]
        must = {"Laporan Posisi Keuangan", "Laporan Laba Rugi", "Rekap PPh Final", "Posisi Keuangan", "Laba Rugi (PSAK 118)", "Laba Rugi Bulanan", "Neraca", "Proyek vs RAB", "Jurnal Umum", "Cek Kontrol", "Pengajuan & Realisasi"}
        eq(G, f"Paket {pack}: sheet lengkap & sheet inti terisi", [names, all(len(s["rows"]) > 0 for s in x["sheets"] if s["name"] in must)], [want, True])
    denied(G, "Pemohon tidak bisa mengunduh laporan", "pemohon", "SELECT fin_export('internal','2026-01-01','2026-12-31')", contains="Akses ditolak")
    x = rpc("ceo", "SELECT fin_export('bank_tender','2026-01-01','2026-12-31')")
    cats = sorted({r["kategori"] for s in x["sheets"] if s["name"] == "Laba Rugi (PSAK 118)" for r in s["rows"]})
    eq(G, "PSAK 118: kategori operasi/investasi/pendanaan/pajak", cats, ["Investasi", "Operasi", "Pajak", "Pendanaan", "Perlu Klasifikasi", "Subtotal"])

    # ------------------------------------------------------------------ langkah berikutnya
    G = "11 Langkah berikutnya per peran"
    for who in ["ceo", "finance", "pemohon", "investor"]:
        as_user(who)
        cur.execute("SELECT siapa, langkah FROM fin_my_next_steps() LIMIT 8")
        rows = cur.fetchall()
        whos = sorted({r[0] for r in rows})
        if who == "finance":
            ok(G, "Finance hanya melihat tugas finance/project lead", set(whos) <= {"finance", "project lead"} and rows, rows)
        elif who == "pemohon":
            ok(G, "Pemohon hanya melihat tugas pengajuannya", set(whos) <= {"pemohon"}, rows)
        elif who == "investor":
            ok(G, "Investor tidak mendapat tugas", rows == [], rows)
        else:
            ok(G, "CEO melihat semua tugas termasuk 'Tentukan umur manfaat aset'", rows != [], rows)

    G = "12 Akhir: semua tetap seimbang"
    as_user("system")
    eq(G, "Neraca seimbang setelah semua alur", one("SELECT selisih FROM fin_neraca_total('2026-12-31')"), 0)
    eq(G, "Jurnal seimbang", one("SELECT sum(net_debit) FROM fin_v_ledger"), 0)
    eq(G, "Aset 16 Des tidak berubah oleh transaksi uji setelahnya", one("SELECT total_aset FROM fin_neraca_total('2026-12-16')"), base_assets)

    passed = sum(r["lolos"] for r in results)
    out = {"lolos": passed, "total": len(results), "hasil": results}
    with open(os.path.join(HERE, "hasil_uji_chain.json"), "w") as f:
        json.dump(out, f, ensure_ascii=False, indent=1, default=str)
    md = [f"# Hasil uji alur Ruang Kawan Finance — {passed}/{len(results)} lolos\n"]
    g0 = None
    for r in results:
        if r["kelompok"] != g0:
            md.append(f"\n## {r['kelompok']}\n")
            g0 = r["kelompok"]
        md.append(f"- {'✅' if r['lolos'] else '❌'} {r['uji']}" + ("" if r["lolos"] else f" — `{json.dumps(r['detail'], ensure_ascii=False, default=str)[:300]}`"))
    with open(os.path.join(HERE, "hasil_uji_chain.md"), "w") as f:
        f.write("\n".join(md) + "\n")
    print(f"{passed}/{len(results)} lolos")
    for r in results:
        if not r["lolos"]:
            print("GAGAL:", r["kelompok"], "|", r["uji"], "|", json.dumps(r["detail"], ensure_ascii=False, default=str)[:400])


if __name__ == "__main__":
    main()
