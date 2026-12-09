#!/usr/bin/env bash
# Проверка конкурентных обновлений одной строки.
# Сессия A удерживает блокировку строки, сессия B ждёт её завершения.
# После обеих транзакций история должна быть непрерывной и без пересечений.
set -euo pipefail

CONTAINER="${PG_CONTAINER:-my_postgres}"
DATABASE="${PGDATABASE:-postgres}"
DBUSER="${PGUSER:-postgres}"
LOG_DIR="${TMPDIR:-/tmp}/opencode"

mkdir -p "$LOG_DIR"

psql_cmd() {
    docker exec -i "$CONTAINER" \
        psql -U "$DBUSER" -d "$DATABASE" -v ON_ERROR_STOP=1 "$@"
}

psql_cmd <<'SQL'
DROP SCHEMA IF EXISTS course_conc CASCADE;
CREATE SCHEMA course_conc;
CREATE TABLE course_conc.t (
    id    int PRIMARY KEY,
    value text NOT NULL
);
SELECT versioning.enable_versioning('course_conc', 't');
INSERT INTO course_conc.t VALUES (1, 'initial');
SQL

echo "Сессия A: захватывает строку и удерживает блокировку 2 секунды..."
psql_cmd -c "BEGIN; UPDATE course_conc.t SET value = 'session-A' WHERE id = 1; SELECT pg_sleep(2); COMMIT;" \
    > "$LOG_DIR/conc_a.log" 2>&1 &
A_PID=$!

sleep 0.5

echo "Сессия B: пытается обновить ту же строку и ждёт..."
psql_cmd -c "BEGIN; UPDATE course_conc.t SET value = 'session-B' WHERE id = 1; COMMIT;" \
    > "$LOG_DIR/conc_b.log" 2>&1 &
B_PID=$!

if ! wait "$A_PID"; then
    echo "Сессия A завершилась с ошибкой:" >&2
    cat "$LOG_DIR/conc_a.log" >&2
    exit 1
fi

if ! wait "$B_PID"; then
    echo "Сессия B завершилась с ошибкой:" >&2
    cat "$LOG_DIR/conc_b.log" >&2
    exit 1
fi

psql_cmd <<'SQL'
DO $$
DECLARE
    v_hist_count int;
    v_current    text;
    v_gaps       int;
BEGIN
    SELECT count(*) INTO v_hist_count FROM course_conc.t_history;
    IF v_hist_count <> 2 THEN
        RAISE EXCEPTION 'Ожидалось 2 архивные версии, получено %', v_hist_count;
    END IF;

    SELECT value INTO v_current FROM course_conc.t WHERE id = 1;
    IF v_current <> 'session-B' THEN
        RAISE EXCEPTION 'Неожиданное текущее значение: %', v_current;
    END IF;

    SELECT count(*) INTO v_gaps
      FROM (
            SELECT valid_from,
                   lag(valid_to) OVER (ORDER BY valid_from) AS prev_to
              FROM course_conc.t_history
           ) s
     WHERE prev_to IS NOT NULL
       AND prev_to <> valid_from;

    IF v_gaps <> 0 THEN
        RAISE EXCEPTION 'Найдены разрывы или пересечения периодов';
    END IF;

    IF EXISTS (
        SELECT 1 FROM course_conc.t_history
         WHERE valid_to <= valid_from
    ) THEN
        RAISE EXCEPTION 'Найден период нулевой или отрицательной длины';
    END IF;

    RAISE NOTICE 'Конкурентные обновления: история согласована (% архивные версии)',
        v_hist_count;
END;
$$;
SQL

echo "Тест конкурентных обновлений пройден."
