#!/usr/bin/env bash
# Запуск веб-GUI модуля версионирования.
# Параметры подключения можно переопределить переменными окружения:
#   PGHOST, PGPORT, PGDATABASE, PGUSER, PGPASSWORD, GUI_HOST, GUI_PORT
set -euo pipefail

cd "$(dirname "$0")/.."

if [ ! -d .venv ]; then
    python3 -m venv .venv
fi

if ! .venv/bin/python -c "import flask, psycopg" >/dev/null 2>&1; then
    .venv/bin/pip install --quiet -r requirements.txt
fi

export PGHOST="${PGHOST:-localhost}"
export PGPORT="${PGPORT:-5432}"
export PGDATABASE="${PGDATABASE:-postgres}"
export PGUSER="${PGUSER:-postgres}"
export PGPASSWORD="${PGPASSWORD:-password}"
export GUI_HOST="${GUI_HOST:-127.0.0.1}"
export GUI_PORT="${GUI_PORT:-5000}"

echo "GUI: http://${GUI_HOST}:${GUI_PORT}"
echo "БД:  ${PGUSER}@${PGHOST}:${PGPORT}/${PGDATABASE}"

exec .venv/bin/python gui/app.py
