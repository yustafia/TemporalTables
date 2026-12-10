-- Нагрузочная проверка модуля версионирования.
-- Запуск: ./scripts/run_sql.sh sql/06_benchmark.sql
--
-- Скрипт создаёт схему bench, наполняет таблицу и измеряет:
--   * стоимость INSERT и UPDATE (включая запись истории);
--   * планы выполнения временных запросов AS OF и BETWEEN;
--   * объём таблицы истории и использование индексов.
--
-- Повторный запуск пересоздаёт схему bench.

DROP SCHEMA IF EXISTS bench CASCADE;
CREATE SCHEMA bench;

CREATE TABLE bench.orders (
    id         int PRIMARY KEY,
    status     text NOT NULL DEFAULT 'new',
    total      numeric(12,2) NOT NULL DEFAULT 0,
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

SELECT versioning.enable_versioning('bench', 'orders');

\echo ''
\echo '=== INSERT 50000 строк (история не пишется) ==='
\timing on
INSERT INTO bench.orders (id, status, total)
SELECT g, 'new', (g % 1000)::numeric
  FROM generate_series(1, 50000) AS g;
\timing off

\echo ''
\echo '=== UPDATE 10000 строк (пишется 10000 версий истории) ==='
\timing on
UPDATE bench.orders
   SET status = 'paid',
       total = total + 1,
       updated_at = clock_timestamp()
 WHERE id BETWEEN 1 AND 10000;
\timing off

\echo ''
\echo '=== UPDATE 5000 строк (ещё 5000 версий истории) ==='
\timing on
UPDATE bench.orders
   SET status = 'shipped',
       updated_at = clock_timestamp()
 WHERE id BETWEEN 5001 AND 10000;
\timing off

ANALYZE bench.orders;
ANALYZE bench.orders_history;

\echo ''
\echo '=== AS OF: состояние до первого UPDATE ==='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT *
  FROM bench.orders_as_of(
         (SELECT min(valid_to) FROM bench.orders_history) - interval '1 microsecond')
 WHERE id = 42;

\echo ''
\echo '=== BETWEEN: все версии за широкий интервал ==='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT *
  FROM bench.orders_between(
         (SELECT min(valid_from) FROM bench.orders_history),
         clock_timestamp())
 WHERE id = 42;

\echo ''
\echo '=== Объём и состав архива ==='
SELECT count(*) AS history_rows,
       pg_size_pretty(pg_total_relation_size('bench.orders_history')) AS history_size
  FROM bench.orders_history;

SELECT relname,
       indexrelname,
       idx_scan,
       pg_size_pretty(pg_relation_size(indexrelid)) AS index_size
  FROM pg_stat_user_indexes
 WHERE relname IN ('orders', 'orders_history')
 ORDER BY relname, indexrelname;

\echo ''
\echo 'Готово. Схема bench оставлена для ручного изучения.'
