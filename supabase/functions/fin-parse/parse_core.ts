// Fungsi murni parser (tanpa dependensi) — diuji di tests/test_parser.mjs
// ---------------------------------------------------------------- angka & tanggal
const MONTHS: Record<string, number> = {
  jan: 1, januari: 1, feb: 2, februari: 2, mar: 3, maret: 3, apr: 4, april: 4, mei: 5, may: 5, jun: 6, juni: 6,
  jul: 7, juli: 7, agu: 8, agt: 8, aug: 8, agustus: 8, sep: 9, september: 9, okt: 10, oct: 10, oktober: 10,
  nov: 11, november: 11, des: 12, dec: 12, desember: 12,
};

export function parseRupiah(s: string): number | null {
  const t = s.toLowerCase().replace(/rp\.?\s*/g, "").trim();
  const m = t.match(/^(-?[\d.,]+)\s*(jt|juta|rb|ribu|k|m)?$/);
  if (!m) return null;
  let n = m[1];
  const unit = m[2];
  if (unit) {
    n = n.replace(",", ".");                      // 1,5jt → 1.5
    const v = parseFloat(n.replace(/\.(?=.*\.)/g, ""));
    return Math.round(v * (unit === "jt" || unit === "juta" ? 1e6 : unit === "m" ? 1e9 : 1e3));
  }
  // 1.500.000 | 1,500,000.00 | 1500000
  if (/^\d{1,3}(\.\d{3})+(,\d+)?$/.test(n)) return parseFloat(n.replace(/\./g, "").replace(",", "."));
  if (/^\d{1,3}(,\d{3})+(\.\d+)?$/.test(n)) return parseFloat(n.replace(/,/g, ""));
  return parseFloat(n.replace(",", "."));
}

function iso(y: number, m: number, d: number) {
  return `${y}-${String(m).padStart(2, "0")}-${String(d).padStart(2, "0")}`;
}

export function parseDate(s: string, today = new Date()): string | null {
  const t = s.trim().toLowerCase();
  let m = t.match(/^(\d{4})-(\d{2})-(\d{2})/);
  if (m) return iso(+m[1], +m[2], +m[3]);
  m = t.match(/^(\d{1,2})[\/\-.](\d{1,2})(?:[\/\-.](\d{2,4}))?/);
  if (m) {
    const y = m[3] ? (m[3].length === 2 ? 2000 + +m[3] : +m[3]) : today.getFullYear();
    return iso(y, +m[2], +m[1]);
  }
  m = t.match(/^(\d{1,2})\s+([a-z]+)\.?\s*(\d{4})?/);
  if (m && MONTHS[m[2]]) return iso(m[3] ? +m[3] : today.getFullYear(), MONTHS[m[2]], +m[1]);
  return null;
}

// ---------------------------------------------------------------- rekening koran
type BankLine = { date: string; memo: string; amount_in: number; amount_out: number; balance: number | null };

export function parseBankRows(rows: unknown[][]): { lines: BankLine[]; header: string[]; skipped: number } {
  const norm = (v: unknown) => String(v ?? "").trim();
  // cari baris judul kolom
  let h = -1;
  for (let i = 0; i < Math.min(rows.length, 40); i++) {
    const r = rows[i].map((x) => norm(x).toLowerCase());
    if (r.some((c) => /tanggal|date|tgl/.test(c)) && r.some((c) => /keterangan|description|remark|uraian|memo/.test(c))) { h = i; break; }
  }
  if (h < 0) throw new Error("Judul kolom (Tanggal & Keterangan) tidak ditemukan");
  const header = rows[h].map((x) => norm(x).toLowerCase());
  const col = (re: RegExp) => header.findIndex((c) => re.test(c));
  const cDate = col(/^(tanggal|date|tgl|posting date|transaction date)/);
  const cMemo = col(/keterangan|description|remark|uraian|memo/);
  const cIn = col(/^(kredit|credit|masuk|cr)$|kredit|credit/);
  const cOut = col(/^(debit|debet|keluar|db)$|debit|debet/);
  const cAmt = col(/^(amount|jumlah|nominal|mutasi)$/);
  const cDc = col(/^(db\/cr|d\/k|dk|type|jenis)$/);
  const cBal = col(/saldo|balance/);
  const lines: BankLine[] = [];
  let skipped = 0;
  for (const r of rows.slice(h + 1)) {
    const d = parseDate(norm(r[cDate]));
    if (!d) { skipped++; continue; }
    let inn = 0, out = 0;
    if (cAmt >= 0) {
      const a = parseRupiah(norm(r[cAmt]).replace(/\s*(cr|db|d|k)$/i, "")) ?? 0;
      const dc = cDc >= 0 ? norm(r[cDc]).toLowerCase() : norm(r[cAmt]).toLowerCase();
      if (/cr|k|kredit/.test(dc)) inn = Math.abs(a); else out = Math.abs(a);
    } else {
      inn = Math.abs(parseRupiah(norm(r[cIn])) ?? 0);
      out = Math.abs(parseRupiah(norm(r[cOut])) ?? 0);
    }
    if (inn === 0 && out === 0) { skipped++; continue; }
    const bal = cBal >= 0 ? parseRupiah(norm(r[cBal])) : null;
    lines.push({ date: d, memo: norm(r[cMemo]).replace(/\s+/g, " "), amount_in: inn, amount_out: out, balance: bal });
  }
  return { lines, header, skipped };
}

// ---------------------------------------------------------------- chat
export function parseChatBasics(text: string, today = new Date()) {
  const t = text.toLowerCase();
  const amt = t.match(/rp\.?\s*[\d.,]+\s*(jt|juta|rb|ribu|k)?|\b\d[\d.,]*\s*(jt|juta|rb|ribu|k)\b|\b\d{1,3}(\.\d{3}){1,4}\b|\b\d{5,}\b/);
  const amount = amt ? parseRupiah(amt[0]) : null;
  let date: string | null = null;
  const dm = t.match(/(?:tgl|tanggal)?\s*(\d{1,2}\s+(?:jan|feb|mar|apr|mei|jun|jul|agu|agt|aug|sep|okt|oct|nov|des|dec)[a-z]*\.?(?:\s+\d{4})?|\d{1,2}\/\d{1,2}(?:\/\d{2,4})?)/);
  if (dm) date = parseDate(dm[1], today);
  if (!date && /kemarin/.test(t)) { const d = new Date(today); d.setDate(d.getDate() - 1); date = d.toISOString().slice(0, 10); }
  if (!date) date = today.toISOString().slice(0, 10);
  const fund = /kas kecil|tunai|cash|petty/.test(t) ? "Kas Kecil" : "Bank";
  const incoming = /\b(terima|diterima|masuk|pelunasan|dp dari|dibayar oleh|transfer dari|pembayaran dari)\b/.test(t);
  return { amount, date, fund, incoming };
}

