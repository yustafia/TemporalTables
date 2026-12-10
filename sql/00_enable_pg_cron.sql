-- Включает pg_cron в основной БД postgres.
-- Требует, чтобы shared_preload_libraries уже содержал pg_cron
-- (это задаётся в docker-compose.yml через command).
CREATE EXTENSION IF NOT EXISTS pg_cron;
