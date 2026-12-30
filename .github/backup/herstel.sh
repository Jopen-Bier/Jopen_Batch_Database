#!/usr/bin/env bash
# Zet een backup terug in een LEGE Postgres-database (de wegwerpcontainer in
# GitHub Actions). Gebruikt door de nachtelijke backup én de wekelijkse
# restore-test, zodat beide exact dezelfde procedure volgen.
#
#   herstel.sh <public-dump> <auth-dump> <doel-connectionstring> [<project-sql>]
#
# Volgorde is belangrijk:
#   1. supabase_stub.sql  - rollen, schema's en auth.uid()/jwt() die een echt
#                           Supabase-project al heeft
#   2. auth-dump          - auth.users + auth.identities (structuur + data)
#   3. prepare_project.sql - rollen van de connector, standaardrechten uit
#   4. public-dump        - al onze eigen schema's (public, core, ...); de 9 foreign keys naar
#                           auth.users slagen alleen als stap 2 al gedaan is.
#                           MET rechten (geen --no-privileges): zonder zijn
#                           functies die wij hebben afgeschermd weer open
#   5. project-sql        - buckets, Storage-policies en de lijst met migraties
#                           (backups van vóór 30-12-2026 hebben dit bestand niet)
#
# --exit-on-error: elke fout breekt de restore af. Vroeger werden fouten
# "genegeerd" en leek een half mislukte restore geslaagd.
#
# De regel "SCHEMA - public" wordt uit de inhoudsopgave gefilterd: het
# public-schema bestaat al in elke database, opnieuw aanmaken geeft alleen
# een (onschuldige) fout die --exit-on-error anders zou laten afbreken.

set -euo pipefail

PUBLIC_DUMP="$1"
AUTH_DUMP="$2"
DOEL="$3"
PROJECT_SQL="${4:-}"
PG_BIN="${PG_BIN:-/usr/lib/postgresql/17/bin}"
HIER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIJST="$(mktemp)"

echo "== Stub-schema laden"
"$PG_BIN/psql" "$DOEL" -v ON_ERROR_STOP=1 -q -f "$HIER/supabase_stub.sql"

echo "== auth.users / auth.identities terugzetten"
"$PG_BIN/pg_restore" --no-owner --no-privileges --exit-on-error \
  -d "$DOEL" "$AUTH_DUMP"

echo "== Rollen en standaardrechten voorbereiden"
"$PG_BIN/psql" "$DOEL" -v ON_ERROR_STOP=1 -q -f "$HIER/prepare_project.sql"

echo "== eigen schema's terugzetten (public, core, ...)"
"$PG_BIN/pg_restore" -l "$PUBLIC_DUMP" | grep -v ' SCHEMA - public ' > "$LIJST"
"$PG_BIN/pg_restore" --no-owner --exit-on-error \
  -L "$LIJST" -d "$DOEL" "$PUBLIC_DUMP"

rm -f "$LIJST"

if [ -n "$PROJECT_SQL" ] && [ -f "$PROJECT_SQL" ]; then
  echo "== Buckets, Storage-policies en lijst met migraties"
  "$PG_BIN/psql" "$DOEL" -v ON_ERROR_STOP=1 -q -f "$PROJECT_SQL"
  "$PG_BIN/psql" "$DOEL" -v ON_ERROR_STOP=1 -tA -c "select format('%s buckets, %s Storage-policies, %s migraties', (select count(*) from storage.buckets), (select count(*) from pg_policies where schemaname = 'storage'), (select count(*) from supabase_migrations.schema_migrations))"
else
  echo "== Geen projectbestand (jopen_project_<datum>.sql) bij deze backup; overgeslagen"
fi

echo "== Restore zonder fouten voltooid"
