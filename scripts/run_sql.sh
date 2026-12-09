#!/usr/bin/env bash
# Запуск SQL-файла в контейнере PostgreSQL.
# Переопределяемые переменные: PG_CONTAINER, PGDATABASE, PGUSER.
set -euo pipefail

CONTAINER="${PG_CONTAINER:-my_postgres}"
DATABASE="${PGDATABASE:-postgres}"
DBUSER="${PGUSER:-postgres}"

if [[ $# -lt 1 ]]; then
    echo "Использование: $0 <файл.sql>" >&2
    exit 1
fi

docker exec -i "$CONTAINER" \
    psql -U "$DBUSER" -d "$DATABASE" -v ON_ERROR_STOP=1 -f - < "$1"
