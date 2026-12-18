# Hasil uji alur Ruang Kawan Finance — 121/121 lolos


## 0 Data awal (impor spreadsheet)

- ✅ Total aset per 16 Des 2026 = Rp213.256.644
- ✅ Neraca seimbang
- ✅ Laba berjalan 2026 = Rp65.289.628
- ✅ Deanendra sudah di omzet: saldo 4290 = 0
- ✅ Piutang ber-ID tagihan = Rp170.400.473
- ✅ OPEX Des belum dibayar diakrualkan (2130) = Rp13.544.102
- ✅ Laba Des di jurnal ≈ dashboard (19.341.939; beda = proyeksi biaya bank Rp16.000)
- ✅ Nov di jurnal laba Rp374.880 (omzet diakui saat invoice) → tidak ada rugi dibawa
- ✅ Alokasi Des 70/30 = Rp13.550.557 / Rp5.807.382

## 1 Akses: CEO & COO penuh, lainnya hanya bila diberi

- ✅ CEO dikenali sebagai exec
- ✅ COO dikenali sebagai exec
- ✅ Finance belum diberi akses → tanpa peran
- ✅ Tanpa akses: jurnal tidak terlihat (RLS)
- ✅ Tanpa akses: tidak bisa input transaksi
- ✅ Setelah diberi CEO: finance berperan finance
- ✅ Finance tidak bisa memberi akses
- ✅ Tidak ada peran 'exec' yang bisa diberikan
- ✅ Viewer bisa baca laporan
- ✅ Viewer tidak bisa input
- ✅ Pemohon tidak melihat jurnal
- ✅ Finance tidak melihat daftar akses
- ✅ CEO melihat daftar akses (3)

## 2 Deal Won → proyek → RAB (otomatis)

- ✅ Proyek dibuat dari deal Won, nilai kontrak Rp60 jt
- ✅ Lini layanan ditebak dari business unit (MICE → event)
- ✅ Langkah berikutnya: isi RAB
- ✅ Deal yang sama tidak membuat proyek dobel
- ✅ Deal belum Won ditolak
- ✅ RAB HPP = Rp40 jt (qty × harga)
- ✅ Margin RAB = Rp20 jt
- ✅ Akun HPP otomatis dari lini layanan (5110)
- ✅ Finance tidak bisa menyetujui RAB
- ✅ RAB disetujui terkunci

## 3 Invoice → piutang + omzet + PPh final 0,5% (otomatis)

- ✅ PPh final = 0,5% × Rp30 jt = Rp150.000
- ✅ Piutang ID 1130|INV/CI/2026/12/UJI-1 = Rp30 jt
- ✅ Utang PPh masa Des naik Rp150.000 (ID 2140|PPH-202612)
- ✅ Omzet proyek di kontrol proyek = Rp30 jt
- ✅ Sisa kontrak belum ditagih = Rp30 jt
- ✅ Laba bersih naik Rp29,85 jt (omzet − PPh)
- ✅ Rekap PPh Des: terutang ikut naik
- ✅ Langkah berikutnya: kirim invoice, jatuh tempo, setor PPh tgl 15
- ✅ Neraca tetap seimbang

## 4 Pengajuan → persetujuan (batas Rp50 jt)

- ✅ Rp15 jt cukup 1 persetujuan
- ✅ Pemohon melihat pengajuannya sendiri
- ✅ Pemohon tidak bisa menyetujui
- ✅ Disetujui CEO → status disetujui
- ✅ Langkah berikutnya: finance transfer
- ✅ Rp50 jt perlu 2 persetujuan (CEO & COO)
- ✅ Peringatan: total biaya melebihi RAB
- ✅ Satu persetujuan belum cukup
- ✅ CEO tidak bisa menyetujui dua kali
- ✅ COO menyetujui → disetujui
- ✅ CEO tidak bisa menyetujui pengajuannya sendiri
- ✅ Uang muka belum disetujui tidak bisa dibayar
- ✅ Pengajuan ditolak → status ditolak

## 5 Rekening koran → saran pasangan → konfirmasi

- ✅ 4 baris baru
- ✅ 3 baris punya saran pasangan
- ✅ 1 baris belum dikenali
- ✅ Uang masuk Rp30 jt → pelunasan piutang invoice
- ✅ Uang keluar Rp15 jt → bayar pengajuan disetujui
- ✅ 'BIAYA ADM' → akun 6430 (aturan)
- ✅ File yang sama tidak bisa diimpor dua kali
- ✅ Baris yang sama di file lain terdeteksi duplikat
- ✅ Setelah dikonfirmasi: piutang invoice lunas (0)
- ✅ Pengajuan dibayar → uang muka 1140 Rp15 jt (belum biaya)
- ✅ Langkah berikutnya: pemohon unggah realisasi
- ✅ Uang muka + pengajuan disetujui masuk 'committed' (15 + 50 jt), belum HPP
- ✅ Baris tanpa saran harus diisi akunnya dulu
- ✅ Semua baris impor cocok

## 6 Realisasi: di mana & apa yang terisi otomatis

- ✅ Orang lain tidak bisa merealisasi pengajuan pemohon
- ✅ Total realisasi Rp13,5 jt, selisih −Rp1,5 jt
- ✅ Langkah berikutnya: kembalikan sisa Rp1,5 jt
- ✅ Sisa uang muka 1140 = Rp1,5 jt
- ✅ HPP aktual proyek = Rp13,5 jt (akun 5110 dari pengajuan)
- ✅ Committed proyek tinggal pengajuan Rp50 jt yang disetujui
- ✅ Sisa RAB = 40 − 13,5 − 50 = −Rp23,5 jt (tanda bahaya)
- ✅ Sisa dikembalikan → 1140 = 0, pengajuan selesai
- ✅ Reimburse direalisasi → utang ke pemohon 2150 Rp2 jt
- ✅ Reimburse dibayar → 2150 = 0
- ✅ Realisasi lebih besar → 1140 tutup, kekurangan Rp200 rb jadi utang 2150
- ✅ OPEX Des akun 6610 = realisasi Rp1,2 jt + akrual transport Rp91 rb

## 7 Input chat → usulan → transaksi

- ✅ Chat menjadi draft transaksi + langkah 'unggah bukti'
- ✅ Diposting; bank belum dicocokkan → ada langkah cocokkan

## 7b OPEX akrual → dibayar lewat rekening koran

- ✅ Transfer Rp6 jt disarankan melunasi akrual sewa Des
- ✅ Akrual sewa lunas; sisa akrual = Rp7.544.102
- ✅ Beban sewa tidak tercatat dua kali (6810 Des = Rp6 jt akrual + Rp123.456 uji lain)
- ✅ Akrual baru → ID tagihan & langkah bayar
- ✅ Akrual hanya untuk akun beban

## 8 Penjaga: angka tidak bisa diubah diam-diam

- ✅ Baris jurnal posted tidak bisa diubah
- ✅ Jurnal posted tidak bisa dihapus
- ✅ Jurnal tidak seimbang ditolak
- ✅ Akun kontrol tanpa ID tagihan ditolak
- ✅ Pengguna login tidak bisa menulis tabel langsung
- ✅ Log audit tidak bisa diubah
- ✅ Jurnal balik: jurnal asal berstatus reversed
- ✅ Jurnal balik: efek bersih nol
- ✅ Audit mencatat perubahan oleh finance

## 9 Tutup buku Desember: cek kontrol & alokasi 70/30

- ✅ Finance tidak bisa menutup buku
- ✅ Cek gagal → buku tidak ditutup, daftar perbaikan muncul
- ✅ Laba bersih Des (jurnal) dipakai sebagai dasar
- ✅ Rugi Nov dibawa ke Des (jurnal)
- ✅ Dasar alokasi = laba Des + rugi Nov
- ✅ Laba ditahan = 70% dasar
- ✅ Dana darurat = dasar − laba ditahan
- ✅ Periode tertutup menolak posting baru
- ✅ Uji rumus alokasi sheet: Des 19.341.939 + Nov −5.264.860
- ✅ Dibuka kembali → status open

## 10 Paket unduhan per kebutuhan

- ✅ Paket ahu: sheet lengkap & terisi
- ✅ Paket coretax: sheet lengkap & terisi
- ✅ Paket bank_tender: sheet lengkap & terisi
- ✅ Paket investor: sheet lengkap & terisi
- ✅ Paket internal: sheet lengkap & terisi
- ✅ Temuan: belum ada setoran PPh final tercatat di 2026
- ✅ Pemohon tidak bisa mengunduh laporan
- ✅ PSAK 118: kategori operasi/investasi/pendanaan/pajak

## 11 Langkah berikutnya per peran

- ✅ CEO melihat semua tugas termasuk 'Tentukan umur manfaat aset'
- ✅ Finance hanya melihat tugas finance/project lead
- ✅ Pemohon hanya melihat tugas pengajuannya
- ✅ Investor tidak mendapat tugas

## 12 Akhir: semua tetap seimbang

- ✅ Neraca seimbang setelah semua alur
- ✅ Jurnal seimbang
- ✅ Aset 16 Des tidak berubah oleh transaksi uji setelahnya
