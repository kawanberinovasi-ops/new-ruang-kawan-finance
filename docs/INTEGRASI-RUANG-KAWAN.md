# Menyambungkan layar Ruang Kawan Finance ke backend

Semua layar memanggil fungsi RPC di schema `finance_pilot_dev` dengan sesi login Ruang Kawan
(Supabase Auth). Jangan menulis ke tabel langsung: RLS hanya membuka baca, tulis selalu lewat RPC.

```ts
const fin = supabase.schema('finance_pilot_dev');           // schema harus ada di "Exposed schemas"
const { data, error } = await fin.rpc('fin_issue_invoice', { p: { project_id, invoice_date, amount } });
// data.next_steps = [{ siapa, langkah }]  → tampilkan sebagai kartu "Langkah berikutnya"
// error.message diawali "Akses ditolak" → tampilkan pesan tanpa akses
```

Aturan tampilan:
- Setelah setiap simpan, tampilkan `next_steps` dari hasil RPC.
- Lonceng di top bar = `fin.rpc('fin_my_next_steps')` (sudah disaring per peran).
- Menu dan tombol mengikuti `fin.rpc('fin_whoami')` → `can.read / input / request / approve / admin`.
- Rupiah dari backend selalu angka penuh; format di layar ("Rp12,5 jt" boleh, tapi tooltip angka penuh).

## Per layar (mengikuti desain di canvas)

| Layar | Baca | Tulis |
|---|---|---|
| Ringkasan | `fin_laba_rugi(from,to)`, `fin_neraca_total(as_of)`, `fin_cash_by_month(from,to)`, `fin_my_next_steps()` | — |
| Penjualan & proyek | view `fin_v_project_control` | `fin_project_from_deal(lead_id)`, `fin_create_project(p)` (proyek di luar pipeline), `fin_update_project(id, p)` |
| RAB | tabel `fin_rab_lines`, view `fin_v_project_control` | `fin_set_rab(project_id, lines)`, `fin_approve_rab(project_id)` (CEO/COO) |
| Invoice | tabel `fin_invoices`, view `fin_v_obligations` (akun 1130) | `fin_issue_invoice(p)`, `fin_receive_payment(...)`, `fin_void_invoice(...)` |
| Transaksi | view `fin_v_ledger`, tabel `fin_transactions` | `fin_save_transaction(p)` → `fin_post_transaction(id)`, `fin_reverse_entry(entry_id, alasan)` |
| Chat pencatatan | — | edge function `fin-parse` `{mode:'chat', text}` → tampilkan usulan → `fin_chat_confirm(id, edits)` |
| Mutasi bank | tabel `fin_bank_lines` (kolom `suggestion`, `match_status`) | edge function `fin-parse` `{mode:'bank', file_name, content_base64}`; per baris `fin_confirm_bank_line(id, override?)` |
| Biaya › OPEX | `fin_opex_vs_budget(period)` | `fin_accrue_opex({period, items})` di akhir bulan |
| Biaya › Pengajuan & Realisasi | view `fin_v_requests` | `fin_submit_request(p)` → `fin_decide_request(id,'setuju'/'tolak')` → `fin_pay_request(id, date)` → `fin_submit_realization(id, lines)` → `fin_settle_refund(id, date)` |
| Pajak | `fin_rekap_pph_final(year)`, `fin_lampiran_1d(year)` | — |
| Laporan | `fin_neraca`, `fin_laba_rugi`, `fin_psak118`, `fin_perubahan_ekuitas`, `fin_cek_kontrol` | unduh: edge function `fin-export?pack=ahu|coretax|bank_tender|investor|internal&from&to&format=xlsx` |
| Tutup buku | `fin_cek_kontrol(eom)`, tabel `fin_periods`, `fin_allocations` | `fin_close_period(period, alasan?)`, `fin_reopen_period(period, alasan)` |
| Pengaturan | `fin_accounts`, `fin_report_map`, `fin_settings`, `fin_parties`, `fin_fixed_assets` | `fin_grant_access`, `fin_revoke_access`, `fin_set_opening_balance` (CEO/COO) |

## Urutan uji fungsi (data kosong)

1. CEO login → whoami `exec`. COO login → `exec`. Orang lain → tanpa akses.
2. CEO beri akses finance & pemohon.
3. CEO isi saldo awal (bank sesuai rekening koran).
4. Finance buat proyek dari deal Won → isi RAB → COO setujui.
5. Finance terbitkan invoice → cek piutang, omzet, PPh 0,5% di Laporan.
6. Pemohon ajukan uang muka → CEO setujui → finance bayar → pemohon unggah realisasi.
7. Finance unggah rekening koran → setujui saran pasangan.
8. Akhir bulan: akrual OPEX belum dibayar → Tutup buku → lihat alokasi 70/30 → unduh paket laporan.
