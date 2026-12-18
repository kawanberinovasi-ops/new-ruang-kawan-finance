// Pratinjau lokal: JSON fin_export → .xlsx dengan logika yang sama seperti edge function fin-export
import fs from "node:fs";
import XLSX from "xlsx";
const [,, inFile, outFile] = process.argv;
const data = JSON.parse(fs.readFileSync(inFile, "utf8"));
function pivot(s) {
  const p = s.pivot; const cols = [...new Set(s.rows.map((r) => String(r[p.col])))].sort();
  const byRow = new Map(), ord = new Map();
  for (const r of s.rows) { const k = String(r[p.row]); if (!byRow.has(k)) { byRow.set(k, { [p.row]: k }); ord.set(k, Number(r[p.order] ?? 0)); } byRow.get(k)[String(r[p.col])] = r[p.val]; }
  return [...byRow.entries()].sort((a, b) => ord.get(a[0]) - ord.get(b[0])).map(([, v]) => ({ ...Object.fromEntries([[p.row, v[p.row]], ...cols.map((c) => [c, v[c] ?? 0])]), Total: cols.reduce((t, c) => t + Number(v[c] ?? 0), 0) }));
}
const sheets = data.sheets.map((s) => ({ ...s, rows: s.pivot ? pivot(s) : s.rows }));
const wb = XLSX.utils.book_new();
const cover = XLSX.utils.aoa_to_sheet([[data.judul], [data.catatan], [], ["Periode", `${data.dari} s.d. ${data.sampai}`], ["Dibuat", data.dibuat], ["Sumber", "Ruang Kawan Finance — jurnal Posted; tidak ada angka yang diketik di laporan"], [], ["Isi"], ...sheets.map((s) => [s.name, `${s.rows.length} baris`])]);
cover["!cols"] = [{ wch: 28 }, { wch: 90 }];
XLSX.utils.book_append_sheet(wb, cover, "Sampul");
for (const s of sheets) {
  const ws = XLSX.utils.json_to_sheet(s.rows.length ? s.rows : [{ keterangan: "Tidak ada data pada periode ini" }]);
  const keys = Object.keys(s.rows[0] ?? { keterangan: "" });
  ws["!cols"] = keys.map((k) => ({ wch: Math.min(60, Math.max(12, k.length + 2, ...s.rows.slice(0, 50).map((r) => String(r[k] ?? "").length))) }));
  const range = XLSX.utils.decode_range(ws["!ref"]);
  for (let R = 1; R <= range.e.r; R++) for (let C = 0; C <= range.e.c; C++) { const c = ws[XLSX.utils.encode_cell({ r: R, c: C })]; if (c && c.t === "n" && Math.abs(c.v) >= 1000) c.z = "#,##0;(#,##0)"; }
  XLSX.utils.book_append_sheet(wb, ws, s.name.slice(0, 31));
}
XLSX.writeFile(wb, outFile);
console.log(outFile, sheets.map((s) => `${s.name}:${s.rows.length}`).join(", "));
