#!/bin/sh
# Terapkan migrasi baru ke Supabase dev (schema finance_pilot_dev) lalu cek data induk.
# Mode kosong: tidak ada data transaksi yang diimpor. Butuh DB_URL (connection string Supabase, role postgres).
set -e
cd "$(dirname "$0")/.."
P() { psql "$DB_URL" -v ON_ERROR_STOP=1 -q -At "$@"; }
P -c "select 1" > /dev/null || { echo "Tidak bisa terhubung ke database"; exit 1; }
for f in supabase/migrations/*.sql; do
  b=$(basename "$f" .sql); ver=${b%%_*}; name=${b#*_}
  if [ "$(P -c "select count(*) from supabase_migrations.schema_migrations where version='$ver'")" = "0" ]; then
    echo "→ migrasi $b"
    P -1 -f "$f" > /dev/null
    P -c "insert into supabase_migrations.schema_migrations(version, name, statements) values ('$ver', '$name', ARRAY['-- diterapkan oleh scripts/deploy_dev.sh dari git ${GITHUB_SHA:-lokal}; isi lengkap: supabase/migrations/$b.sql'])" > /dev/null
  else
    echo "  sudah ada: $b"
  fi
done
echo "→ cek data induk & mode kosong"
P -c "select 'akun', count(*) from finance_pilot_dev.fin_accounts"
P -c "select 'akun tanpa pemetaan laporan', count(*) from finance_pilot_dev.fin_accounts a left join finance_pilot_dev.fin_report_map m on m.account_code=a.code where m.account_code is null"
P -c "select 'jurnal', count(*) from finance_pilot_dev.fin_journal_entries"
P -c "select 'neraca seimbang', selisih = 0 from finance_pilot_dev.fin_neraca_total(current_date)"
test "$(P -c "select count(*) from finance_pilot_dev.fin_accounts a join finance_pilot_dev.fin_report_map m on m.account_code=a.code")" = "75"
