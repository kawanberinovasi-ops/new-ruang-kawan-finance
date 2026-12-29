# Ruang Kawan Finance — backend (dev)

Backend keuangan Campus Innovate yang menggantikan spreadsheet
"Finance Corporate at Campus Innovate | Owner Dashboard" (spreadsheet hanya dibaca, tidak diubah).
Semua input lewat sistem; jurnal dibuat otomatis; laporan hanya membaca jurnal.

- **Tempat sekarang:** Supabase project `ruang-kawan`, schema terpisah `finance_pilot_dev`, semua tabel berawalan `fin_`.
  Tidak ada tabel finance produksi yang disentuh. Nanti dipindah ke Ruang Kawan inti dengan mengganti nama schema.
- **Peta data & alur otomatis:** [docs/ERD.md](docs/ERD.md) dan papan Whiteboard dengan judul yang sama.

## Akses

| Peran | Siapa | Boleh |
|---|---|---|
| exec | posisi `ceo` / `coo` di `public.memberships` (otomatis) | semua, termasuk menyetujui, tutup buku, memberi akses |
| finance | diberi CEO/COO lewat `fin_grant_access` | input, rekening koran, realisasi, baca laporan |
| requester | diberi CEO/COO | hanya membuat pengajuan & realisasi miliknya |
| viewer | diberi CEO/COO (mis. investor, akuntan) | baca & unduh laporan |

Penulisan hanya lewat fungsi RPC (`SECURITY DEFINER`, cek peran di dalam). RLS menutup baca langsung.
Pemohon tidak boleh menyetujui pengajuannya sendiri. Pengajuan ≥ Rp50 jt butuh CEO **dan** COO.

## Fungsi utama (RPC)

| Modul | Fungsi |
|---|---|
| Akses | `fin_whoami`, `fin_grant_access`, `fin_revoke_access` |
| Saldo awal | `fin_set_opening_balance` |
| Penjualan & proyek | `fin_project_from_deal`, `fin_create_project`, `fin_update_project`, `fin_set_rab`, `fin_approve_rab` |
| Invoice | `fin_issue_invoice`, `fin_receive_payment`, `fin_void_invoice` |
| Transaksi | `fin_save_transaction`, `fin_post_transaction`, `fin_reverse_entry` |
| Rekening koran & chat | `fin_import_bank`, `fin_confirm_bank_line`, `fin_chat_propose`, `fin_chat_confirm`, `fin_guess_account` |
| Pengajuan & realisasi | `fin_submit_request`, `fin_decide_request`, `fin_pay_request`, `fin_submit_realization`, `fin_settle_refund` |
| OPEX akrual | `fin_accrue_opex` (biaya sudah terjadi, belum dibayar → Dr 6xxx / Cr 2130 dengan ID tagihan) |
| Tutup buku | `fin_run_depreciation`, `fin_close_period`, `fin_reopen_period` |
| Laporan | `fin_neraca`, `fin_laba_rugi`, `fin_psak118`, `fin_perubahan_ekuitas`, `fin_rekap_pph_final`, `fin_lampiran_1d`, `fin_cek_kontrol`, `fin_export` |
| Tugas | `fin_my_next_steps` |

Setiap fungsi input mengembalikan `next_steps` (siapa melakukan apa berikutnya).

## Edge functions

- `fin-parse` — rekening koran CSV/Excel dan input chat → usulan transaksi. **Gratis, tanpa AI**:
  aturan kata kunci + riwayat jurnal. PDF belum didukung (unduh CSV/Excel dari Livin'/MCM).
- `fin-export` — paket unduhan `.xlsx`/`.csv`: `ahu` (SAK EMKM untuk AHU/SABH), `coretax`
  (rekap PPh final + draf Lampiran 1-D), `bank_tender` (laba rugi per kategori PSAK 118), `investor`, `internal`.

Keduanya memanggil RPC dengan JWT pengguna, jadi `finance_pilot_dev` perlu masuk "Exposed schemas" di Data API.

## Uji

```sh
PGHOST=/tmp PGUSER=postgres ./local/reset.sh   # tiruan Supabase + migrasi (kosong)
python3 tests/test_chain.py                     # 126 uji alur & rumus, sebagai CEO/COO/finance/pemohon/investor
node --experimental-strip-types tests/test_parser.ts   # 15 uji parser
```

**Mode kosong (default).** Sistem dipasang tanpa data transaksi: hanya akun (75), pemetaan laporan, aturan,
lini layanan. Data perusahaan tidak pernah disimpan di repo ini. Uji di CI berjalan di database kosong
(126 uji, termasuk saldo awal). Uji dengan data spreadsheet hanya dijalankan lokal (`RKF_MODE=data`).

### Hari pertama memakai sistem

1. CEO/COO login → `fin_whoami()` harus `exec`.
2. CEO/COO memberi akses: `fin_grant_access(membership_id, 'finance' | 'requester' | 'viewer')`.
3. CEO/COO mengisi saldo awal satu kali: `fin_set_opening_balance({date, lines:[{account, amount, key?, party?}], balancing_account?})`.
   Piutang/utang wajib ID tagihan per pihak. Tanggal saldo awal menjadi awal tutup buku berurutan.
4. Finance mengunggah rekening koran mulai tanggal saldo awal; saldo bank sistem harus sama dengan bank.
5. Proyek berjalan: `fin_project_from_deal` (deal Won) → `fin_set_rab` → `fin_approve_rab`.

## Deploy ke Supabase dev

GitHub Actions (`.github/workflows/ci.yml`) menjalankan uji di setiap push. Bila secret
`SUPABASE_DEV_DB_URL` diisi (connection string Supabase), job `deploy-dev` menerapkan migrasi baru ke
`finance_pilot_dev` (mode kosong) lalu memeriksa 75 akun terpetakan dan neraca seimbang.
Bila `SUPABASE_ACCESS_TOKEN` diisi, edge functions ikut dideploy.

