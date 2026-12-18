// fin-parse — membaca rekening koran (CSV/Excel) dan catatan chat finance.
// Gratis: memakai aturan, bukan AI. Hasilnya hanya USULAN; finance tetap
// memeriksa & mengonfirmasi di layar sebelum menjadi jurnal.
//
// POST /fin-parse  (header Authorization: Bearer <JWT pengguna>)
//   { "mode": "bank", "file_name": "mandiri-des.csv", "content_base64": "...", "account_code": "1110" }
//   { "mode": "chat", "text": "bayar canva 150rb dari bank tgl 20 des proyek pertamina" }
//
// Butuh: schema finance_pilot_dev ditambahkan ke "Exposed schemas" (Data API).
import { createClient } from "npm:@supabase/supabase-js@2.45.4";
import * as XLSX from "npm:xlsx@0.18.5";
import { parseBankRows, parseChatBasics } from "./parse_core.ts";

const SCHEMA = Deno.env.get("FIN_SCHEMA") ?? "finance_pilot_dev";
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

async function sha256hex(bytes: Uint8Array) {
  const b = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(b)).map((x) => x.toString(16).padStart(2, "0")).join("");
}

// ---------------------------------------------------------------- handler
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const auth = req.headers.get("Authorization") ?? "";
    const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, {
      global: { headers: { Authorization: auth } }, db: { schema: SCHEMA },
    });
    const body = await req.json();

    if (body.mode === "bank") {
      const bytes = Uint8Array.from(atob(body.content_base64), (c) => c.charCodeAt(0));
      const name = String(body.file_name ?? "rekening.csv");
      let rows: unknown[][];
      if (/\.(xlsx|xls)$/i.test(name)) {
        const wb = XLSX.read(bytes, { type: "array", cellDates: false, raw: false });
        rows = XLSX.utils.sheet_to_json(wb.Sheets[wb.SheetNames[0]], { header: 1, raw: false }) as unknown[][];
      } else if (/\.csv$/i.test(name)) {
        const text = new TextDecoder().decode(bytes);
        const sep = (text.split("\n")[0].match(/;/g)?.length ?? 0) > (text.split("\n")[0].match(/,/g)?.length ?? 0) ? ";" : ",";
        const wb = XLSX.read(text, { type: "string", FS: sep, raw: true });
        rows = XLSX.utils.sheet_to_json(wb.Sheets[wb.SheetNames[0]], { header: 1, raw: false }) as unknown[][];
      } else {
        return Response.json({ ok: false, error: "Format belum didukung tanpa AI. Unduh mutasi dari Livin'/MCM Mandiri sebagai CSV atau Excel." }, { status: 400, headers: cors });
      }
      const parsed = parseBankRows(rows);
      if (body.preview) return Response.json({ ok: true, preview: parsed }, { headers: cors });
      const { data, error } = await sb.rpc("fin_import_bank", {
        p: { file_name: name, sha256: await sha256hex(bytes), parser: "rules_" + name.split(".").pop(),
             account_code: body.account_code ?? "1110", lines: parsed.lines },
      });
      if (error) throw error;
      return Response.json({ ...data, baris_dilewati: parsed.skipped }, { headers: cors });
    }

    if (body.mode === "chat") {
      const text = String(body.text ?? "");
      const b = parseChatBasics(text);
      const proposal: Record<string, unknown> = { txn_date: b.date, description: text.slice(0, 200), amount: b.amount, fund_source: b.fund };
      const cash = b.fund === "Kas Kecil" ? "1120" : "1110";
      const notes: string[] = [];
      let confidence = 0.3;
      // 1) pelunasan invoice / piutang: sebut nomor invoice atau nama klien
      if (b.incoming) {
        proposal.debit_account = cash;
        const { data: obl } = await sb.from("fin_v_obligations").select("key, party, outstanding").eq("account_code", "1130").gt("outstanding", 0);
        const hit = (obl ?? []).find((o: { key: string; party: string | null; outstanding: number }) =>
          text.toLowerCase().includes(o.key.split("|")[1].toLowerCase()) ||
          (o.party && text.toLowerCase().includes(o.party.toLowerCase().split(" ").filter((w) => w.length > 3)[0] ?? "~")));
        if (hit) { proposal.credit_account = "1130"; proposal.credit_key = hit.key; confidence = 0.75; notes.push(`Pelunasan ${hit.key}`); }
      } else {
        proposal.credit_account = cash;
      }
      // 2) proyek disebut?
      const { data: projects } = await sb.from("fin_projects").select("id, code, name, legacy_names").eq("status", "aktif");
      const pj = (projects ?? []).find((p: { code: string; name: string; legacy_names: string[] }) =>
        [p.code, p.name, ...(p.legacy_names ?? [])].some((n) => n && n.length > 3 && text.toLowerCase().includes(n.toLowerCase().split(" ")[0])));
      if (pj) { proposal.project_id = pj.id; notes.push(`Proyek: ${pj.name}`); }
      // 3) akun lawan: aturan kata kunci, lalu riwayat jurnal
      if (!proposal.debit_account || !proposal.credit_account) {
        const dir = b.incoming ? "in" : "out";
        const { data: rules } = await sb.from("fin_match_rules").select("pattern, direction, account_code, description").order("priority");
        const rule = (rules ?? []).find((r: { pattern: string; direction: string }) =>
          (r.direction === "any" || r.direction === dir) && new RegExp(r.pattern, "i").test(text));
        let acct: string | null = rule?.account_code ?? null;
        if (rule) { confidence = Math.max(confidence, 0.6); notes.push("Aturan: " + rule.description); }
        if (!acct) {
          const { data: g } = await sb.rpc("fin_guess_account", { p_text: text, p_direction: dir });
          if (g?.length) { acct = g[0].account_code; confidence = Math.max(confidence, g[0].skor >= 2 ? 0.6 : 0.4); notes.push(`Mirip riwayat: ${g[0].akun}`); }
        }
        if (!acct && pj && !b.incoming) { acct = "5110"; notes.push("Biaya proyek → HPP (cek lini layanan)"); }
        if (b.incoming) proposal.credit_account = acct; else proposal.debit_account = acct;
      }
      if (!b.amount) notes.push("Nominal tidak terbaca");
      const { data, error } = await sb.rpc("fin_chat_propose", { p_text: text, p_parsed: { ...proposal, notes }, p_confidence: confidence, p_parser: "rules" });
      if (error) throw error;
      return Response.json(data, { headers: cors });
    }
    return Response.json({ ok: false, error: "mode harus 'bank' atau 'chat'" }, { status: 400, headers: cors });
  } catch (e) {
    const msg = (e as { message?: string }).message ?? String(e);
    return Response.json({ ok: false, error: msg }, { status: /Akses ditolak/.test(msg) ? 403 : 400, headers: cors });
  }
});
