# Peta data Ruang Kawan Finance

Diagram ini sama dengan papan "Ruang Kawan Finance — peta data & alur otomatis".
Semua laporan membaca **satu jurnal** (`fin_journal_entries` + `fin_journal_lines`, dilihat lewat `fin_v_ledger`).

```mermaid
erDiagram
  public_memberships ||--o| fin_access_grants : "CEO/COO memberi akses"
  public_pipeline_leads ||--o| fin_projects : "deal Won → proyek"
  fin_parties ||--o{ fin_projects : klien
  fin_service_lines ||--o{ fin_projects : "akun pendapatan & HPP"
  fin_projects ||--o{ fin_rab_lines : RAB
  fin_projects ||--o{ fin_invoices : ditagih
  fin_invoices ||--|| fin_journal_entries : "jurnal otomatis"
  fin_transactions ||--o| fin_journal_entries : "posting"
  fin_bank_imports ||--o{ fin_bank_lines : "isi rekening koran"
  fin_bank_lines }o--o| fin_journal_entries : "dicocokkan"
  fin_chat_inputs ||--o| fin_transactions : "usulan chat"
  fin_requests ||--o{ fin_approvals : "persetujuan CEO/COO"
  fin_requests ||--o{ fin_realizations : "nota realisasi"
  fin_requests ||--o| fin_journal_entries : "bayar (1140) & realisasi"
  fin_fixed_assets ||--o{ fin_journal_entries : "penyusutan bulanan"
  fin_journal_entries ||--|{ fin_journal_lines : baris
  fin_accounts ||--o{ fin_journal_lines : akun
  fin_accounts ||--|| fin_report_map : "pos laporan, PSAK 118, 1-D"
  fin_obligations ||--o{ fin_journal_lines : "ID tagihan"
  fin_periods ||--o| fin_allocations : "tutup buku → 70/30"
```

## Rumus yang terisi otomatis

| Kejadian | Yang terisi sendiri |
|---|---|
| Deal Won di pipeline | `fin_projects` (klien, nilai kontrak, lini layanan → akun 41xx/51xx) |
| RAB diisi | HPP RAB, margin RAB, peringatan bila di bawah target 25% |
| Invoice terbit | Dr 1130 (ID tagihan) / Cr 41xx; Dr 6920 / Cr 2140 PPh final 0,5% (ID `2140\|PPH-YYYYMM`, jatuh tempo tgl 15) |
| Rekening koran diunggah | baris mutasi, cek duplikat, saran pasangan (jurnal bank, piutang, pengajuan, utang, aturan kata kunci) |
| Pengajuan diajukan | jumlah persetujuan (≥ Rp50 jt: CEO **dan** COO), peringatan melebihi RAB |
| Pengajuan dibayar | Dr 1140 uang muka (ID `1140\|PJ-…`) / Cr bank — **belum biaya** |
| Realisasi diunggah | Dr beban/HPP proyek per nota / Cr 1140; sisa → tugas kembalikan, kurang → Cr 2150 reimburse |
| Akhir bulan: OPEX belum dibayar | Dr beban 6xxx / Cr 2130 (ID `2130\|OPEX-YYYYMM-akun-nn`); transfer yang cocok nominalnya otomatis disarankan melunasi |
| Tutup buku | penyusutan, 9 cek kontrol, kunci periode, alokasi 70/30 setelah rugi bulan lalu |
| Apa pun | log audit, langkah berikutnya per peran (`fin_my_next_steps()`) |
