#!/usr/bin/env bash
set -euo pipefail

: "${PGHOST:=db}"
: "${PGPORT:=5432}"
: "${PGUSER:=postgres}"
: "${PGPASSWORD:=postgres}"
: "${PGDATABASE:=mlbench}"
: "${MADLIB_SCHEMA:=madlib}"
: "${RUN_INSTALL_CHECK:=false}"

export PGPASSWORD

PSQL=(psql -v ON_ERROR_STOP=1 -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$PGDATABASE")
MADPACK_BIN="/usr/local/madlib/bin/madpack"

echo ">>> ожидание ${PGHOST}:${PGPORT} ..."
for _ in $(seq 1 60); do
    if pg_isready -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" >/dev/null 2>&1; then
        break
    fi
    sleep 2
done
pg_isready -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" >/dev/null

echo ">>> CREATE EXTENSION plpython3u / pg_stat_statements"
"${PSQL[@]}" -c "CREATE EXTENSION IF NOT EXISTS plpython3u;"
"${PSQL[@]}" -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements;"

installed=$("${PSQL[@]}" -At -c \
    "SELECT count(*) FROM pg_namespace WHERE nspname = '${MADLIB_SCHEMA}';")

if [ "$installed" = "0" ]; then
    echo ">>> madpack install (schema=${MADLIB_SCHEMA})"
    "$MADPACK_BIN" \
        -s "$MADLIB_SCHEMA" \
        -p postgres \
        -c "${PGUSER}@${PGHOST}:${PGPORT}/${PGDATABASE}" \
        install
else
    echo ">>> схема ${MADLIB_SCHEMA} уже существует — пропускаем установку"
fi

echo ">>> версия MADlib:"
"${PSQL[@]}" -c "SELECT madlib.version();"

if [ "$RUN_INSTALL_CHECK" = "true" ]; then
    echo ">>> madpack install-check (долго)"
    "$MADPACK_BIN" \
        -s "$MADLIB_SCHEMA" \
        -p postgres \
        -c "${PGUSER}@${PGHOST}:${PGPORT}/${PGDATABASE}" \
        install-check
fi

echo ">>> готово"