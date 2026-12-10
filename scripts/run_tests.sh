#!/usr/bin/env bash
# Установка модуля и запуск функциональных тестов.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"

"$SCRIPT_DIR/run_sql.sh" "$ROOT_DIR/sql/01_module.sql"
"$SCRIPT_DIR/run_sql.sh" "$ROOT_DIR/sql/03_tests.sql"
"$SCRIPT_DIR/run_sql.sh" "$ROOT_DIR/sql/04_retention.sql"
"$SCRIPT_DIR/run_sql.sh" "$ROOT_DIR/sql/05_tests_retention.sql"
