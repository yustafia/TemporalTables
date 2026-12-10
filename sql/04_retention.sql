-- Опциональный модуль политик хранения истории.
-- Устанавливается после sql/01_module.sql:
--   ./scripts/run_sql.sh sql/04_retention.sql
--
-- Политика задаёт срок хранения завершённых версий. Устаревшей считается
-- версия, у которой valid_to < now() - retain_interval. Текущие строки и
-- версии внутри окна хранения не изменяются.
--
-- Автоматический запуск по расписанию возможен через pg_cron. Для этого
-- расширение должно быть установлено в БД и загружено через
-- shared_preload_libraries:
--   CREATE EXTENSION IF NOT EXISTS pg_cron;
--   SELECT versioning.schedule_retention('demo', 'orders', '0 3 * * *', '90 days');
--
-- Ручной запуск:
--   SELECT versioning.purge_history('demo', 'orders');
--   SELECT * FROM versioning.purge_all();

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'versioning') THEN
        RAISE EXCEPTION 'Схема versioning не найдена. Сначала выполните sql/01_module.sql';
    END IF;
END;
$$;

-- Реестр политик хранения: одна политика на версионируемую таблицу.
CREATE TABLE IF NOT EXISTS versioning.retention_policies (
    schema_name     text        NOT NULL,
    table_name      text        NOT NULL,
    retain_interval interval    NOT NULL CHECK (retain_interval > interval '0'),
    batch_size      integer     NOT NULL DEFAULT 10000 CHECK (batch_size > 0),
    cron_schedule   text,
    cron_job_id     bigint,
    last_run_at     timestamptz,
    last_deleted    bigint,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (schema_name, table_name)
);

-- Политики и функции очистки — административные объекты.
REVOKE ALL ON versioning.retention_policies FROM PUBLIC;

-- Проверяет, что таблица существует и версионирование для неё включено.
-- Возвращает regclass таблицы истории.
CREATE OR REPLACE FUNCTION versioning._retention_history(p_schema text, p_table text)
RETURNS regclass
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_table   regclass;
    v_history regclass;
BEGIN
    IF p_schema IS NULL OR p_table IS NULL
       OR btrim(p_schema) = '' OR btrim(p_table) = '' THEN
        RAISE EXCEPTION 'Схема и таблица должны быть заданы';
    END IF;

    v_table := to_regclass(format('%I.%I', p_schema, p_table));
    IF v_table IS NULL THEN
        RAISE EXCEPTION 'Таблица %.% не найдена', p_schema, p_table;
    END IF;

    IF NOT EXISTS (
        SELECT 1
          FROM pg_trigger
         WHERE tgrelid = v_table
           AND tgname = 'versioning_row_trigger'
           AND NOT tgisinternal
    ) THEN
        RAISE EXCEPTION 'Версионирование для %.% не включено', p_schema, p_table;
    END IF;

    v_history := to_regclass(format('%I.%I', p_schema, p_table || '_history'));
    IF v_history IS NULL THEN
        RAISE EXCEPTION 'Таблица истории %.% не найдена', p_schema, p_table || '_history';
    END IF;

    RETURN v_history;
END;
$$;

-- Задать/изменить политику хранения.
-- p_retention — например, interval '90 days' или '90 days'.
CREATE OR REPLACE FUNCTION versioning.set_retention(
    p_schema text,
    p_table text,
    p_retention interval,
    p_batch_size integer DEFAULT 10000
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_history    regclass;
    v_index_name text;
BEGIN
    IF p_retention IS NULL OR p_retention <= interval '0' THEN
        RAISE EXCEPTION 'Срок хранения должен быть положительным интервалом';
    END IF;
    IF p_batch_size IS NULL OR p_batch_size <= 0 THEN
        RAISE EXCEPTION 'Размер пакета должен быть положительным числом';
    END IF;

    v_history := versioning._retention_history(p_schema, p_table);

    -- Индекс по valid_to ускоряет поиск старых версий при очистке.
    v_index_name := left(p_table || '_history_valid_to_idx', 63);
    EXECUTE format('CREATE INDEX IF NOT EXISTS %I ON %s (valid_to)',
                   v_index_name, v_history);

    INSERT INTO versioning.retention_policies
        (schema_name, table_name, retain_interval, batch_size)
    VALUES
        (p_schema, p_table, p_retention, p_batch_size)
    ON CONFLICT (schema_name, table_name) DO UPDATE
       SET retain_interval = EXCLUDED.retain_interval,
           batch_size      = EXCLUDED.batch_size,
           updated_at      = now();

    RAISE NOTICE 'Политика хранения для %.%: % (пакет % строк)',
        p_schema, p_table, p_retention, p_batch_size;
END;
$$;

-- Удалить завершённые версии, у которых valid_to раньше границы хранения.
-- Если p_retention не задан, берётся из реестра политик.
-- Возвращает число удалённых строк истории.
CREATE OR REPLACE FUNCTION versioning.purge_history(
    p_schema text,
    p_table text,
    p_retention interval DEFAULT NULL,
    p_batch_size integer DEFAULT NULL
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_history   regclass;
    v_retention interval;
    v_batch     integer;
    v_cutoff    timestamptz;
    v_deleted   bigint;
    v_total     bigint := 0;
BEGIN
    v_history := versioning._retention_history(p_schema, p_table);

    IF p_retention IS NULL THEN
        SELECT rp.retain_interval, rp.batch_size
          INTO v_retention, v_batch
          FROM versioning.retention_policies rp
         WHERE rp.schema_name = p_schema
           AND rp.table_name  = p_table;

        IF NOT FOUND THEN
            RAISE EXCEPTION
                'Для %.% не задана политика хранения. Укажите срок явно или вызовите versioning.set_retention()',
                p_schema, p_table;
        END IF;
    ELSE
        v_retention := p_retention;

        IF p_batch_size IS NULL THEN
            SELECT rp.batch_size
              INTO v_batch
              FROM versioning.retention_policies rp
             WHERE rp.schema_name = p_schema
               AND rp.table_name  = p_table;
            v_batch := COALESCE(v_batch, 10000);
        ELSE
            v_batch := p_batch_size;
        END IF;
    END IF;

    IF v_retention IS NULL OR v_retention <= interval '0' THEN
        RAISE EXCEPTION 'Срок хранения должен быть положительным интервалом';
    END IF;
    IF v_batch IS NULL OR v_batch <= 0 THEN
        RAISE EXCEPTION 'Размер пакета должен быть положительным числом';
    END IF;

    v_cutoff := clock_timestamp() - v_retention;

    -- Удаляем пакетами, чтобы не держать длинную блокировку на большой истории.
    LOOP
        EXECUTE format(
            'DELETE FROM %s '
            'WHERE ctid IN ('
            '    SELECT ctid FROM %s '
            '     WHERE valid_to < $1 '
            '     ORDER BY valid_to '
            '     LIMIT $2)',
            v_history, v_history
        ) USING v_cutoff, v_batch;

        GET DIAGNOSTICS v_deleted = ROW_COUNT;
        v_total := v_total + v_deleted;
        EXIT WHEN v_deleted = 0;
    END LOOP;

    UPDATE versioning.retention_policies
       SET last_run_at  = clock_timestamp(),
           last_deleted = v_total,
           updated_at   = now()
     WHERE schema_name = p_schema
       AND table_name  = p_table;

    RETURN v_total;
END;
$$;

-- Очистка по всем зарегистрированным политикам.
CREATE OR REPLACE FUNCTION versioning.purge_all()
RETURNS TABLE(schema_name text, table_name text, deleted_rows bigint)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    r record;
BEGIN
    FOR r IN
        SELECT p.schema_name AS s, p.table_name AS t
          FROM versioning.retention_policies p
         ORDER BY p.schema_name, p.table_name
    LOOP
        BEGIN
            deleted_rows := versioning.purge_history(r.s, r.t);
            schema_name  := r.s;
            table_name   := r.t;
            RETURN NEXT;
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'Не удалось очистить историю %.%: %', r.s, r.t, SQLERRM;
            schema_name  := r.s;
            table_name   := r.t;
            deleted_rows := NULL;
            RETURN NEXT;
        END;
    END LOOP;
END;
$$;

-- Внутренняя функция: создать/пересоздать задачу pg_cron для таблицы.
CREATE OR REPLACE FUNCTION versioning._schedule_cron(
    p_schema text,
    p_table text,
    p_schedule text
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_job_id     bigint;
    v_old_job_id bigint;
    v_job_name   text;
    v_command    text;
BEGIN
    IF p_schedule IS NULL OR btrim(p_schedule) = '' THEN
        RAISE EXCEPTION 'Расписание pg_cron не задано';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
        RAISE EXCEPTION
            'Расширение pg_cron не установлено. Выполните CREATE EXTENSION pg_cron (требуется shared_preload_libraries)';
    END IF;

    SELECT rp.cron_job_id
      INTO v_old_job_id
      FROM versioning.retention_policies rp
     WHERE rp.schema_name = p_schema
       AND rp.table_name  = p_table;

    IF v_old_job_id IS NOT NULL THEN
        BEGIN
            EXECUTE 'SELECT cron.unschedule($1)' USING v_old_job_id;
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'Не удалось снять старую задачу pg_cron %: %',
                v_old_job_id, SQLERRM;
        END;
    END IF;

    v_job_name := left(format('versioning_purge_%s_%s', p_schema, p_table), 63);
    -- Срок и размер пакета не «зашиваются» в команду: функция читает их
    -- из реестра политик при каждом запуске.
    v_command := format('SELECT versioning.purge_history(%L, %L)', p_schema, p_table);

    EXECUTE 'SELECT cron.schedule($1, $2, $3)'
        INTO v_job_id
        USING v_job_name, p_schedule, v_command;

    UPDATE versioning.retention_policies
       SET cron_schedule = p_schedule,
           cron_job_id   = v_job_id,
           updated_at    = now()
     WHERE schema_name = p_schema
       AND table_name  = p_table;

    RETURN v_job_id;
END;
$$;

-- Задать политику и запланировать её выполнение через pg_cron.
CREATE OR REPLACE FUNCTION versioning.schedule_retention(
    p_schema text,
    p_table text,
    p_schedule text,
    p_retention interval,
    p_batch_size integer DEFAULT 10000
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
        RAISE EXCEPTION
            'Расширение pg_cron не установлено. Выполните CREATE EXTENSION pg_cron (требуется shared_preload_libraries)';
    END IF;

    PERFORM versioning.set_retention(p_schema, p_table, p_retention, p_batch_size);
    RETURN versioning._schedule_cron(p_schema, p_table, p_schedule);
END;
$$;

-- Снять задачу pg_cron, сохранив политику хранения.
CREATE OR REPLACE FUNCTION versioning.unschedule_retention(p_schema text, p_table text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_job_id  bigint;
    v_removed boolean := false;
BEGIN
    SELECT rp.cron_job_id
      INTO v_job_id
      FROM versioning.retention_policies rp
     WHERE rp.schema_name = p_schema
       AND rp.table_name  = p_table;

    IF NOT FOUND THEN
        RETURN false;
    END IF;

    IF v_job_id IS NOT NULL THEN
        BEGIN
            IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
                EXECUTE 'SELECT cron.unschedule($1)' USING v_job_id;
                v_removed := true;
            END IF;
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'Не удалось снять задачу pg_cron %: %', v_job_id, SQLERRM;
        END;
    END IF;

    UPDATE versioning.retention_policies
       SET cron_job_id   = NULL,
           cron_schedule = NULL,
           updated_at    = now()
     WHERE schema_name = p_schema
       AND table_name  = p_table;

    RETURN v_removed;
END;
$$;

-- Удалить политику хранения и связанную задачу pg_cron.
CREATE OR REPLACE FUNCTION versioning.remove_retention(p_schema text, p_table text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM versioning.unschedule_retention(p_schema, p_table);

    DELETE FROM versioning.retention_policies
     WHERE schema_name = p_schema
       AND table_name  = p_table;

    IF FOUND THEN
        RAISE NOTICE 'Политика хранения для %.% удалена', p_schema, p_table;
    ELSE
        RAISE NOTICE 'Политика хранения для %.% не найдена', p_schema, p_table;
    END IF;
END;
$$;

-- Состояние политик: настройки, последний запуск, размер архива и самая
-- старая завершённая версия.
CREATE OR REPLACE FUNCTION versioning.retention_status()
RETURNS TABLE(
    schema_name       text,
    table_name        text,
    retain_interval   interval,
    batch_size        integer,
    cron_schedule     text,
    cron_job_id       bigint,
    last_run_at       timestamptz,
    last_deleted      bigint,
    history_size_bytes bigint,
    oldest_valid_to   timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    r         record;
    v_history regclass;
    v_oldest  timestamptz;
BEGIN
    FOR r IN
        SELECT p.*
          FROM versioning.retention_policies p
         ORDER BY p.schema_name, p.table_name
    LOOP
        schema_name  := r.schema_name;
        table_name   := r.table_name;
        retain_interval := r.retain_interval;
        batch_size   := r.batch_size;
        cron_schedule := r.cron_schedule;
        cron_job_id  := r.cron_job_id;
        last_run_at  := r.last_run_at;
        last_deleted := r.last_deleted;

        v_history := to_regclass(format('%I.%I', r.schema_name, r.table_name || '_history'));
        IF v_history IS NULL THEN
            history_size_bytes := NULL;
            oldest_valid_to := NULL;
        ELSE
            history_size_bytes := pg_total_relation_size(v_history);
            EXECUTE format('SELECT min(valid_to) FROM %s', v_history)
                INTO v_oldest;
            oldest_valid_to := v_oldest;
        END IF;

        RETURN NEXT;
    END LOOP;
END;
$$;

-- Административные функции не должны быть доступны прикладным ролям
-- по умолчанию. При необходимости права выдаются явно.
REVOKE ALL ON FUNCTION versioning._retention_history(text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION versioning.set_retention(text, text, interval, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION versioning.purge_history(text, text, interval, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION versioning.purge_all() FROM PUBLIC;
REVOKE ALL ON FUNCTION versioning._schedule_cron(text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION versioning.schedule_retention(text, text, text, interval, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION versioning.unschedule_retention(text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION versioning.remove_retention(text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION versioning.retention_status() FROM PUBLIC;
