"""
Ruang Kawan Finance — buat SQL impor data 2026 dari snapshot spreadsheet.

Spreadsheet "Finance Corporate at Campus Innovate | Owner Dashboard" hanya DIBACA.
Snapshot JSON (Sheets API values.get) ada di data/. Hasil: data/import_2026.sql,
yang dijalankan sama persis di Postgres lokal dan di Supabase (finance_pilot_dev).

    python3 scripts/build_import_sql.py

Isi impor:
  fin_parties       <- Kontrol Piutang & Kewajiban (kolom Pihak) + klien proyek
  fin_projects      <- Project P&L (data/project_pl.json) + Project ID lain di jurnal
  fin_rab_lines     <- total HPP per proyek dari Project P&L (satu baris "HPP impor")
  fin_journal_*     <- Jurnal Umum (baris Posted), ID tagihan dari Input Transaksi kolom N
  fin_obligations   <- semua ID tagihan yang muncul di jurnal
  fin_bank_*        <- Mutasi Bank (cocok bila ID bank dipakai jurnal, selain itu 'historis')
  fin_fixed_assets  <- pembelian akun 1210
  reklas Deanendra  <- keputusan 18 Des 2026: Rp12.950.000 di 4290 adalah omzet (4110)
"""
import hashlib
import json
import os
import re
from collections import OrderedDict, defaultdict
from datetime import datetime

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
DATA = os.path.join(ROOT, "data")


def values(name):
    with open(os.path.join(DATA, name), encoding="utf-8") as f:
        return json.load(f)["values"]


def sha(name):
    with open(os.path.join(DATA, name), "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def num(s):
    s = (s or "").strip().replace("Rp", "").replace(" ", "")
    if s in ("", "–", "-", "—"):
        return 0.0
    return float(s.replace(",", ""))


def dt(s):
    return datetime.strptime(s.strip(), "%d %b %Y").date()


def cell(r, i):
    return r[i].strip() if len(r) > i and r[i] is not None else ""


def q(v):
    if v is None or v == "":
        return "NULL"
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return repr(round(v, 2)) if isinstance(v, float) else str(v)
    return "'" + str(v).replace("'", "''") + "'"


LEGACY_PROJECT = {   # Project ID / nama di jurnal -> kode proyek
    "Pertamina Foundation — CB & ASB 2026": "CI-021",
    "KLH/BPLH — Gathering Trembesi": "CI-020",
    "Optima": "CI-015",
}
KIND_BY_ACCT = {"1130": "client", "2120": "client", "2110": "vendor", "1150": "vendor", "1190": "other",
                "1140": "team", "2150": "team", "2190": "investor", "2140": "government"}
OBL_KIND = {"1130": "piutang", "2120": "piutang", "2110": "utang_vendor", "2140": "utang_pajak",
            "1140": "uang_muka", "2150": "utang_tim", "2190": "utang_lain"}


def main():
    out = ["-- Dibuat otomatis oleh scripts/build_import_sql.py — jangan diedit manual",
           "SET search_path = finance_pilot_dev, public;",
           "SELECT set_config('app.actor', 'import:sheet-snapshot-2026-12-18', false);"]

    # ---------------- pihak ----------------
    parties = OrderedDict()
    ko = values("kontrol.json")
    key_party = {}
    for r in ko[8:]:
        k, pihak = cell(r, 0), cell(r, 2)
        if "|" in k and pihak:
            kind = KIND_BY_ACCT.get(k.split("|")[0], "other")
            if "Fauzan" in pihak:
                kind = "owner"
            parties[(pihak, kind)] = True
            key_party[k] = (pihak, kind)
    pl = json.load(open(os.path.join(DATA, "project_pl.json"), encoding="utf-8"))
    for p in pl:
        parties[(p[3], "client")] = True
    out.append("INSERT INTO fin_parties(name, kind) VALUES " +
               ",\n ".join(f"({q(n)},{q(k)})" for n, k in parties) + " ON CONFLICT (name, kind) DO NOTHING;")

    # ---------------- jurnal ----------------
    it = values("input_transaksi.json")
    meta = {}
    for r in it[4:]:
        tid = cell(r, 0)
        if tid:
            meta[tid] = {"fund": cell(r, 3) or None, "ref": cell(r, 13) or None, "proof": cell(r, 10) or None}
    ju = values("jurnal_umum.json")
    entries = OrderedDict()
    for r in ju[4:]:
        tid = cell(r, 0)
        if not tid or len(r) < 10 or cell(r, 9) != "Posted":
            continue
        e = entries.setdefault(tid, {"date": dt(cell(r, 1)), "lines": [], "desc": cell(r, 10)})
        acct = cell(r, 5)
        m = meta.get(tid, {})
        ref = m.get("ref")
        e["lines"].append({"acct": acct, "debit": num(cell(r, 7)), "credit": num(cell(r, 8)),
                           "bank": cell(r, 3) or None, "proj": cell(r, 4) or None,
                           "key": ref if ref and ref.split("|")[0] == acct else None,
                           "fund": m.get("fund"), "desc": cell(r, 10) or None})

    # ---------------- proyek ----------------
    known = {p[0] for p in pl}
    extra = sorted({l["proj"] for e in entries.values() for l in e["lines"]
                    if l["proj"] and l["proj"] not in known and l["proj"] not in LEGACY_PROJECT})
    # 'VK Penta' di jurnal: pakai tanggal untuk memilih proyek Mei (CI-005) atau Des (CI-022)
    rows = []
    for code, y, mth, client, name, sl, val, hpp in pl:
        status = "aktif" if (y, mth) >= (2026, 12) else "selesai"
        legacy = [code] + [k for k, v in LEGACY_PROJECT.items() if v == code]
        rows.append(f"({q(code)},{q(name)},(SELECT id FROM fin_parties WHERE name={q(client)} AND kind='client'),"
                    f"{q(sl)},{val},{q(f'{y}-{mth:02d}-01')},{q(status)},ARRAY[{','.join(q(x) for x in legacy)}]::text[],'disetujui')")
    extra = [x for x in extra if x != "VK Penta"]
    for x in extra:
        rows.append(f"({q(x)},{q(x)},NULL,NULL,0,NULL,'aktif',ARRAY[{q(x)}]::text[],'draft')")
    out.append("INSERT INTO fin_projects(code, name, client_party_id, service_line, contract_value, start_date, status, legacy_names, rab_status) VALUES\n " +
               ",\n ".join(rows) + "\nON CONFLICT (code) DO NOTHING;")
    rab = [f"((SELECT id FROM fin_projects WHERE code={q(code)}),1,'hpp','HPP total (impor dari Project P&L)',1,'paket',{hpp},"
           f"(SELECT hpp_account FROM fin_service_lines WHERE key={q(sl)}))"
           for code, y, mth, client, name, sl, val, hpp in pl if hpp]
    out.append("INSERT INTO fin_rab_lines(project_id, line_no, category, description, qty, unit, unit_price, account_code) VALUES\n " +
               ",\n ".join(rab) + "\nON CONFLICT DO NOTHING;")

    def proj_sql(ref, d):
        if not ref:
            return "NULL"
        code = LEGACY_PROJECT.get(ref, ref)
        if ref == "VK Penta":
            code = "CI-022" if d >= datetime(2026, 12, 1).date() else "CI-005"
        return f"(SELECT id FROM fin_projects WHERE code={q(code)})"

    # ---------------- ID tagihan ----------------
    keys = OrderedDict()
    for tid, e in entries.items():
        for l in e["lines"]:
            if l["key"]:
                keys.setdefault(l["key"], (tid, l["proj"], e["date"]))
    ob = []
    for k, (tid, proj, d) in keys.items():
        p = key_party.get(k)
        party = f"(SELECT id FROM fin_parties WHERE name={q(p[0])} AND kind={q(p[1])})" if p else "NULL"
        ob.append(f"({q(k)},{q(OBL_KIND.get(k.split('|')[0], 'lainnya'))},{q(k.split('|')[0])},{party},{proj_sql(proj, d)},'import',{q(tid)})")
    out.append("INSERT INTO fin_obligations(key, kind, account_code, party_id, project_id, source_type, source_id) VALUES\n " +
               ",\n ".join(ob) + "\nON CONFLICT (key) DO NOTHING;")

    # jurnal: entri draft -> baris -> posted (sumber 'import', nomor = Journal ID sheet)
    for tid, e in entries.items():
        opening = tid.startswith("OPEN")
        out.append(f"INSERT INTO fin_journal_entries(entry_no, entry_date, description, source_type, source_id, is_opening) "
                   f"VALUES ({q(tid)},{q(e['date'].isoformat())},{q((e['desc'] or tid)[:300])},"
                   f"{q('opening' if opening else 'import')},{q(tid)},{q(opening)});")
        vals = []
        for i, l in enumerate(e["lines"], 1):
            vals.append(f"((SELECT id FROM fin_journal_entries WHERE entry_no={q(tid)}),{i},{q(l['acct'])},{l['debit']},{l['credit']},"
                        f"{q(l['desc'])},{proj_sql(l['proj'], e['date'])},{q(l['key'])},{q(l['bank'])},{q(l['proj'])},{q(l['fund'])})")
        out.append("INSERT INTO fin_journal_lines(entry_id, line_no, account_code, debit, credit, description, project_id, "
                   "obligation_key, bank_ref, project_ref, fund_source) VALUES " + ",".join(vals) + ";")
    out.append("UPDATE fin_journal_entries SET status='posted', posted_at=now() WHERE source_type IN ('import','opening') AND status='draft';")

    # ---------------- mutasi bank ----------------
    mb = values("mutasi_bank.json")
    bl = [r for r in mb[4:] if cell(r, 0).startswith("MDR")]
    used = {l["bank"] for e in entries.values() for l in e["lines"] if l["bank"]}
    out.append(f"INSERT INTO fin_bank_imports(account_code, bank, file_name, sha256, parser, period_start, period_end, row_count, rows_new) "
               f"VALUES ('1110','Mandiri','Mutasi Bank — snapshot Google Sheet 18 Des 2026',{q(sha('mutasi_bank.json'))},'sheet',"
               f"{q(dt(cell(bl[0],1)).isoformat())},{q(dt(cell(bl[-1],1)).isoformat())},{len(bl)},{len(bl)});")
    vals = []
    for r in bl:
        bid = cell(r, 0)
        d = dt(cell(r, 1))
        fp = hashlib.md5(f"1110|{d}|{num(cell(r,4))}|{num(cell(r,3))}|{cell(r,5)}|{cell(r,2).upper()}|{bid}".encode()).hexdigest()
        matched = f"(SELECT e.id FROM fin_journal_entries e JOIN fin_journal_lines l ON l.entry_id=e.id WHERE l.bank_ref={q(bid)} LIMIT 1)" if bid in used else "NULL"
        vals.append(f"({q(bid)},(SELECT max(id) FROM fin_bank_imports),'1110',{q(d.isoformat())},{q(cell(r,2))},{num(cell(r,4))},{num(cell(r,3))},"
                    f"{num(cell(r,5)) if cell(r,5) else 'NULL'},{q(fp)},{q('cocok' if bid in used else 'historis')},{matched},{q(cell(r,6))})")
    for i in range(0, len(vals), 40):
        out.append("INSERT INTO fin_bank_lines(id, bank_import_id, account_code, line_date, memo, amount_in, amount_out, running_balance, "
                   "fingerprint, match_status, matched_entry_id, legacy_classification) VALUES\n " + ",\n ".join(vals[i:i + 40]) + ";")

    # ---------------- aset tetap ----------------
    out.append("""INSERT INTO fin_fixed_assets(name, acquired_on, cost, useful_life_months, acquisition_entry_no, note)
SELECT 'Peralatan & aset kantor (' || to_char(txn_date,'DD Mon YYYY') || ')', txn_date, debit, NULL, txn_id,
       'Diimpor dari jurnal; umur manfaat belum ditentukan sehingga belum disusutkan'
FROM fin_v_ledger WHERE account_code='1210' AND debit > 0;""")

    # ---------------- bukti (link) ----------------
    att = [f"('transaction',{q(tid)},'link',{q(m['proof'])})" for tid, m in meta.items()
           if m["proof"] and m["proof"].startswith("http") and tid in entries]
    if att:
        out.append("INSERT INTO fin_attachments(entity_type, entity_id, storage, path_or_url) VALUES " + ",".join(att) +
                   " ON CONFLICT DO NOTHING;")

    # ---------------- reklas Deanendra (keputusan 18 Des 2026) ----------------
    out.append("""SELECT fin_create_entry('2026-06-14', 'Reklas Deanendra Rp12.950.000 dari pendapatan lain (4290) ke omzet event (4110) — keputusan CEO 18 Des 2026',
  'manual', 'JRN26-026', jsonb_build_array(
    jsonb_build_object('account','4290','debit',12950000,'project_id',(SELECT id FROM fin_projects WHERE code='CI-006'),'fund','Nonkas'),
    jsonb_build_object('account','4110','credit',12950000,'project_id',(SELECT id FROM fin_projects WHERE code='CI-006'),'fund','Nonkas')),
  true, 'ADJ26-DEANENDRA');""")
    # ---------------- OPEX Desember belum dibayar → akrual 31 Des (opsi A, keputusan 18 Des 2026) ----------------
    opex = json.load(open(os.path.join(DATA, "opex_belum_dibayar_2026_12.json"), encoding="utf-8"))
    out.append("SELECT setval('fin_entry_seq', 1000, false);")
    out.append("SELECT fin_accrue_opex(" + q(json.dumps({"period": "2026-12-01", "items": opex["items"]}, ensure_ascii=False)) + "::jsonb);")

    path = os.path.join(DATA, "import_2026.sql")
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(out) + "\n")
    lines = sum(len(e["lines"]) for e in entries.values())
    print(json.dumps({"file": path, "journals": len(entries), "lines": lines, "bank_lines": len(bl),
                      "projects": len(rows), "obligations": len(ob), "parties": len(parties),
                      "attachments": len(att), "bytes": os.path.getsize(path)}))


if __name__ == "__main__":
    main()
