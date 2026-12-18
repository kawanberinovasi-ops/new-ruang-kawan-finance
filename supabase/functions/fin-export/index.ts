// fin-export — unduh paket laporan sesuai kebutuhan tiap pihak.
// GET /fin-export?pack=ahu|coretax|bank_tender|investor|internal&from=2026-01-01&to=2026-12-31&format=xlsx|csv[&sheet=Nama]
// Isi angka dibuat oleh fungsi SQL fin_export (membaca jurnal Posted saja).
import { createClient } from "npm:@supabase/supabase-js@2.45.4";
import * as XLSX from "npm:xlsx@0.18.5";

const SCHEMA = Deno.env.get("FIN_SCHEMA") ?? "finance_pilot_dev";
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type" };

type Sheet = { name: string; rows: Record<string, unknown>[]; pivot?: { row: string; col: string; val: string; order?: string } | null };

function pivot(s: Sheet): Record<string, unknown>[] {
  const p = s.pivot!;
  const cols = [...new Set(s.rows.map((r) => String(r[p.col])))].sort();
  const byRow = new Map<string, Record<string, unknown>>();
  const ord = new Map<string, number>();
  for (const r of s.rows) {
    const k = String(r[p.row]);
    if (!byRow.has(k)) { byRow.set(k, { [p.row]: k }); ord.set(k, Number(r[p.order ?? ""] ?? 0)); }
    byRow.get(k)![String(r[p.col])] = r[p.val];
  }
  return [...byRow.entries()].sort((a, b) => ord.get(a[0])! - ord.get(b[0])!).map(([, v]) => {
    const total = cols.reduce((t, c) => t + Number(v[c] ?? 0), 0);
    return { ...Object.fromEntries([[p.row, v[p.row]], ...cols.map((c) => [c, v[c] ?? 0])]), Total: total };
  });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const u = new URL(req.url);
  const pack = u.searchParams.get("pack") ?? "internal";
  const from = u.searchParams.get("from") ?? `${new Date().getFullYear()}-01-01`;
  const to = u.searchParams.get("to") ?? new Date().toISOString().slice(0, 10);
  const format = u.searchParams.get("format") ?? "xlsx";
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, {
    global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } }, db: { schema: SCHEMA },
  });
  const { data, error } = await sb.rpc("fin_export", { p_pack: pack, p_from: from, p_to: to });
  if (error) {
    return Response.json({ ok: false, error: error.message }, { status: /Akses ditolak/.test(error.message) ? 403 : 400, headers: cors });
  }
  const sheets: Sheet[] = (data.sheets ?? []).map((s: Sheet) => ({ ...s, rows: s.pivot ? pivot(s) : s.rows }));
  const base = `${pack}_${from}_${to}`;

  if (format === "csv") {
    const want = u.searchParams.get("sheet") ?? sheets[0]?.name;
    const s = sheets.find((x) => x.name === want);
    if (!s) return Response.json({ ok: false, error: "Sheet tidak ada", sheets: sheets.map((x) => x.name) }, { status: 404, headers: cors });
    const csv = XLSX.utils.sheet_to_csv(XLSX.utils.json_to_sheet(s.rows));
    return new Response("\ufeff" + csv, { headers: { ...cors, "Content-Type": "text/csv; charset=utf-8",
      "Content-Disposition": `attachment; filename="${base}_${want.replace(/[^\w-]+/g, "_")}.csv"` } });
  }

  const wb = XLSX.utils.book_new();
  const cover = XLSX.utils.aoa_to_sheet([
    [data.judul], [data.catatan], [], ["Periode", `${from} s.d. ${to}`], ["Dibuat", data.dibuat],
    ["Sumber", "Ruang Kawan Finance — jurnal Posted; tidak ada angka yang diketik di laporan"], [],
    ["Isi"], ...sheets.map((s) => [s.name, `${s.rows.length} baris`]),
  ]);
  cover["!cols"] = [{ wch: 28 }, { wch: 90 }];
  XLSX.utils.book_append_sheet(wb, cover, "Sampul");
  for (const s of sheets) {
    const ws = XLSX.utils.json_to_sheet(s.rows.length ? s.rows : [{ keterangan: "Tidak ada data pada periode ini" }]);
    const keys = Object.keys(s.rows[0] ?? { keterangan: "" });
    ws["!cols"] = keys.map((k) => ({ wch: Math.min(60, Math.max(12, k.length + 2, ...s.rows.slice(0, 50).map((r) => String(r[k] ?? "").length))) }));
    // angka rupiah: format ribuan
    const range = XLSX.utils.decode_range(ws["!ref"]!);
    for (let R = 1; R <= range.e.r; R++) for (let C = 0; C <= range.e.c; C++) {
      const c = ws[XLSX.utils.encode_cell({ r: R, c: C })];
      if (c && c.t === "n" && Math.abs(c.v) >= 1000) c.z = "#,##0;(#,##0)";
    }
    XLSX.utils.book_append_sheet(wb, ws, s.name.slice(0, 31));
  }
  const out = XLSX.write(wb, { type: "array", bookType: "xlsx" });
  return new Response(out, { headers: { ...cors,
    "Content-Type": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "Content-Disposition": `attachment; filename="${base}.xlsx"` } });
});
