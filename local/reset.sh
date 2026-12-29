#!/bin/sh
# Bangun ulang DB uji: tiruan Supabase + semua migrasi + impor 2026.
# Lokal: PGHOST=/tmp PGUSER=postgres ./local/reset.sh   (CI memakai service postgres)
set -e
cd "$(dirname "$0")/.."
: "${PGHOST:=/tmp}"; : "${PGUSER:=postgres}"; export PGHOST PGUSER
psql -d postgres -q -c "drop database if exists rkf" -c "create database rkf"
P="psql -d rkf -v ON_ERROR_STOP=1 -q"
$P -f local/supabase_stub.sql
for f in supabase/migrations/*.sql; do $P -f "$f" 2>&1 | grep -v NOTICE || true; done
if [ "${RKF_MODE:-kosong}" = "data" ] && [ -f data/import_2026.sql ]; then $P -f data/import_2026.sql > /dev/null; fi
echo "rkf siap: $(psql -d rkf -At -c 'select count(*) from finance_pilot_dev.fin_journal_entries') jurnal"
