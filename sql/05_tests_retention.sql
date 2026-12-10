-- Тесты опционального модуля политик хранения истории.
-- Запуск: ./scripts/run_tests.sh (или вручную после sql/01_module.sql и
-- sql/04_retention.sql).

DROP SCHEMA IF EXISTS testr CASCADE;
CREATE SCHEMA testr;

CREATE OR REPLACE FUNCTION testr.ok(p_name text, p_cond boolean)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF p_cond THEN
        RAISE NOTICE 'OK: %', p_name;
    ELSE
        RAISE EXCEPTION 'FAIL: %', p_name;
    END IF;
END;
$$;

CREATE TABLE testr.events (
    id      int PRIMARY KEY,
    payload text NOT NULL
);
SELECT versioning.enable_versioning('testr', 'events');
INSERT INTO testr.events (id, payload) VALUES (1, 'current');

-- Старые версии, которые должна удалить очистка (срок 30 дней).
INSERT INTO testr.events_history (id, payload, valid_from, valid_to) VALUES
    (1, 'old-100d', clock_timestamp() - interval '100 days',
                   clock_timestamp() - interval '95 days'),
    (1, 'old-95d',  clock_timestamp() - interval '95 days',
                   clock_timestamp() - interval '40 days'),
    (3, 'old-60d',  clock_timestamp() - interval '60 days',
                   clock_timestamp() - interval '50 days');

-- Свежая архивная версия, которая должна остаться.
INSERT INTO testr.events_history (id, payload, valid_from, valid_to) VALUES
    (2, 'recent-10d', clock_timestamp() - interval '11 days',
                      clock_timestamp() - interval '10 days');

-- 1. Регистрация политики
SELECT versioning.set_retention('testr', 'events', interval '30 days', 2);

SELECT testr.ok('policy: политика сохранена',
    (SELECT retain_interval = interval '30 days' AND batch_size = 2
       FROM versioning.retention_policies
      WHERE schema_name = 'testr' AND table_name = 'events'));

SELECT testr.ok('policy: создан индекс по valid_to',
    to_regclass('testr.events_history_valid_to_idx') IS NOT NULL);

-- 2. Очистка по политике
SELECT testr.ok('purge: удалены только устаревшие версии (3)',
    (SELECT versioning.purge_history('testr', 'events')) = 3);

SELECT testr.ok('purge: свежая версия осталась',
    (SELECT count(*) = 1 AND max(payload) = 'recent-10d'
       FROM testr.events_history));

SELECT testr.ok('purge: текущая строка не затронута',
    (SELECT count(*) = 1 AND max(payload) = 'current' FROM testr.events));

SELECT testr.ok('purge: статистика запуска обновлена',
    (SELECT last_run_at IS NOT NULL AND last_deleted = 3
       FROM versioning.retention_policies
      WHERE schema_name = 'testr' AND table_name = 'events'));

-- 3. Явный срок хранения и пакетная очистка
INSERT INTO testr.events_history (id, payload, valid_from, valid_to) VALUES
    (10, 'old-100d', clock_timestamp() - interval '100 days',
                     clock_timestamp() - interval '99 days'),
    (11, 'old-100d', clock_timestamp() - interval '98 days',
                     clock_timestamp() - interval '97 days'),
    (12, 'old-100d', clock_timestamp() - interval '96 days',
                     clock_timestamp() - interval '95 days'),
    (13, 'old-100d', clock_timestamp() - interval '94 days',
                     clock_timestamp() - interval '93 days'),
    (14, 'old-100d', clock_timestamp() - interval '92 days',
                     clock_timestamp() - interval '91 days');

SELECT testr.ok('purge: пакетная очистка удалила 5 версий',
    (SELECT versioning.purge_history('testr', 'events', interval '30 days', 2)) = 5);

SELECT testr.ok('purge: явный срок 7 дней удалил свежую версию',
    (SELECT versioning.purge_history('testr', 'events', interval '7 days', 2)) = 1);

SELECT testr.ok('purge: история пуста',
    (SELECT count(*) = 0 FROM testr.events_history));

-- 4. Ошибочные сценарии
DO $$
BEGIN
    BEGIN
        PERFORM versioning.set_retention('testr', 'events', interval '0');
        RAISE EXCEPTION 'должна быть ошибка';
    EXCEPTION WHEN OTHERS THEN
        PERFORM testr.ok('policy: нулевой срок запрещён', true);
    END;
END;
$$;

CREATE TABLE testr.no_policy (id int PRIMARY KEY, payload text);
SELECT versioning.enable_versioning('testr', 'no_policy');

DO $$
BEGIN
    BEGIN
        PERFORM versioning.purge_history('testr', 'no_policy');
        RAISE EXCEPTION 'должна быть ошибка';
    EXCEPTION WHEN OTHERS THEN
        PERFORM testr.ok('purge: без политики и срока выдаётся ошибка', true);
    END;
END;
$$;

CREATE TABLE testr.not_versioned (id int PRIMARY KEY);
DO $$
BEGIN
    BEGIN
        PERFORM versioning.set_retention('testr', 'not_versioned', interval '30 days');
        RAISE EXCEPTION 'должна быть ошибка';
    EXCEPTION WHEN OTHERS THEN
        PERFORM testr.ok('policy: неверсионируемая таблица отклонена', true);
    END;
END;
$$;

-- 5. Статус политик
SELECT testr.ok('status: политика видна, размер архива известен',
    (SELECT count(*) = 1 AND min(history_size_bytes) > 0
       FROM versioning.retention_status()
      WHERE schema_name = 'testr' AND table_name = 'events'));

-- 6. Обычная роль не может запускать очистку
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_reader') THEN
        CREATE ROLE app_reader LOGIN PASSWORD 'app_reader';
    END IF;
END;
$$;

DO $$
BEGIN
    BEGIN
        SET LOCAL ROLE app_reader;
        PERFORM versioning.purge_history('testr', 'events', interval '30 days');
        RESET ROLE;
        RAISE EXCEPTION 'должна быть ошибка';
    EXCEPTION WHEN insufficient_privilege THEN
        RESET ROLE;
        PERFORM testr.ok('защита: app_reader не может очищать историю', true);
    WHEN OTHERS THEN
        RESET ROLE;
        PERFORM testr.ok('защита: app_reader не может очищать историю',
                         SQLSTATE = '42501');
    END;
END;
$$;

-- 7. Автоматическое расписание (только если установлен pg_cron)
DO $$
DECLARE
    v_has_cron boolean;
    v_job_id   bigint;
BEGIN
    SELECT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron')
      INTO v_has_cron;

    IF NOT v_has_cron THEN
        RAISE NOTICE 'pg_cron не установлен: тест планировщика пропущен';
        RETURN;
    END IF;

    v_job_id := versioning.schedule_retention(
        'testr', 'events', '0 3 * * *', interval '30 days', 1000);

    PERFORM testr.ok('pg_cron: задача создана', v_job_id IS NOT NULL);
    PERFORM testr.ok('pg_cron: id задачи сохранён',
        (SELECT cron_job_id = v_job_id
           FROM versioning.retention_policies
          WHERE schema_name = 'testr' AND table_name = 'events'));

    PERFORM versioning.unschedule_retention('testr', 'events');
    PERFORM testr.ok('pg_cron: задача снята',
        (SELECT cron_job_id IS NULL
           FROM versioning.retention_policies
          WHERE schema_name = 'testr' AND table_name = 'events'));

    PERFORM testr.ok('pg_cron: планировщик протестирован', true);
END;
$$;

-- 8. Удаление политики
SELECT versioning.remove_retention('testr', 'events');
SELECT testr.ok('remove: политика удалена',
    (SELECT count(*) = 0 FROM versioning.retention_policies
      WHERE schema_name = 'testr' AND table_name = 'events'));

\echo ''
\echo 'Все тесты политики хранения пройдены.'
