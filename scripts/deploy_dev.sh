#!/bin/sh
# Terapkan migrasi ke Supabase dev (schema finance_pilot_dev), impor data 2026 sekali,
# lalu cek angka kunci. Butuh DB_URL (connection string Supabase, role postgres).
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
if [ "$(P -c "select count(*) from finance_pilot_dev.fin_journal_entries")" = "0" ]; then
  echo "→ impor data 2026 dari snapshot spreadsheet"
  P -1 -f data/import_2026.sql > /dev/null
fi
echo "→ cek angka kunci per 16 Des 2026"
P -c "select 'total aset', round(total_aset), 'selisih neraca', selisih from finance_pilot_dev.fin_neraca_total('2026-12-16')"
P -c "select 'laba berjalan', round(amount) from finance_pilot_dev.fin_laba_rugi('2026-01-01','2026-12-16') where line_key='laba_bersih'"
test "$(P -c "select round(total_aset) from finance_pilot_dev.fin_neraca_total('2026-12-16')")" = "213256644"
