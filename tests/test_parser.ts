import { parseRupiah, parseDate, parseBankRows, parseChatBasics } from "../supabase/functions/fin-parse/parse_core.ts";
let pass = 0, fail = 0;
const eq = (name: string, got: unknown, want: unknown) => {
  const ok = JSON.stringify(got) === JSON.stringify(want);
  ok ? pass++ : fail++;
  console.log(`${ok ? "✅" : "❌"} ${name}${ok ? "" : ` — dapat ${JSON.stringify(got)}, harap ${JSON.stringify(want)}`}`);
};
const today = new Date("2026-12-18T09:00:00Z");
eq("1,5jt", parseRupiah("1,5jt"), 1500000);
eq("150rb", parseRupiah("150rb"), 150000);
eq("Rp 1.250.000", parseRupiah("Rp 1.250.000"), 1250000);
eq("1,250,000.50", parseRupiah("1,250,000.50"), 1250000.5);
eq("12950000", parseRupiah("12950000"), 12950000);
eq("tanggal 5 des", parseDate("5 des", today), "2026-12-05");
eq("17/12/2026", parseDate("17/12/2026", today), "2026-12-17");
eq("2026-12-01", parseDate("2026-12-01"), "2026-12-01");
const c1 = parseChatBasics("bayar canva 150rb dari bank tgl 20 des", today);
eq("chat: nominal/tanggal/sumber/arah", [c1.amount, c1.date, c1.fund, c1.incoming], [150000, "2026-12-20", "Bank", false]);
const c2 = parseChatBasics("terima pelunasan pertamina 84 jt kemarin", today);
eq("chat: uang masuk + 'kemarin'", [c2.amount, c2.date, c2.incoming], [84000000, "2026-12-17", true]);
const c3 = parseChatBasics("beli galon kas kecil Rp 25.000", today);
eq("chat: kas kecil", [c3.amount, c3.fund], [25000, "Kas Kecil"]);
// rekening koran gaya Mandiri (debit/kredit terpisah, ada baris judul di atas)
const rows = [
  ["Rekening Mandiri 13xxxx"], [],
  ["Tanggal", "Keterangan", "Debit", "Kredit", "Saldo"],
  ["01/12/2026", "BIAYA ADM", "12.500", "", "24.960.717"],
  ["02/12/2026", "TRF MASUK PERTAMINA FOUNDATION", "", "84.000.000", "108.960.717"],
  ["Saldo Akhir", "", "", "", ""],
];
const b = parseBankRows(rows);
eq("bank: 2 baris, 1 dilewati", [b.lines.length, b.skipped], [2, 1]);
eq("bank: baris keluar", b.lines[0], { date: "2026-12-01", memo: "BIAYA ADM", amount_in: 0, amount_out: 12500, balance: 24960717 });
eq("bank: baris masuk", [b.lines[1].amount_in, b.lines[1].balance], [84000000, 108960717]);
// gaya amount + DB/CR
const rows2 = [["Date", "Description", "Amount", "DB/CR", "Balance"], ["2026-12-03", "QRIS GOOGLE", "405,508.50", "DB", "1,000,000.00"]];
const b2 = parseBankRows(rows2);
eq("bank: kolom Amount + DB/CR", [b2.lines[0].amount_out, b2.lines[0].amount_in], [405508.5, 0]);
console.log(`${pass}/${pass + fail} lolos`);
if (fail) process.exit(1);
