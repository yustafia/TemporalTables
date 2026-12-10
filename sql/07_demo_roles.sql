-- Демонстрационные роли для страницы «Роли и доступ».
-- Роли NOLOGIN: GUI переключается на них через SET ROLE от имени postgres.
--
--   demo_reader — только чтение;
--   demo_writer — чтение и изменение данных, но не истории;
--   demo_admin  — полный доступ к demo и служебным функциям versioning.
--
-- Скрипт можно запускать повторно.

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'demo_reader') THEN
        CREATE ROLE demo_reader NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'demo_writer') THEN
        CREATE ROLE demo_writer NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'demo_admin') THEN
        CREATE ROLE demo_admin NOLOGIN;
    END IF;
END;
$$;

GRANT USAGE ON SCHEMA demo TO demo_reader, demo_writer, demo_admin;

-- Чтение: текущие таблицы, история и представление versions.
GRANT SELECT ON ALL TABLES IN SCHEMA demo TO demo_reader, demo_writer, demo_admin;

-- Временные функции as_of/between.
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA demo TO demo_reader, demo_writer;

-- Приложение может менять только основные таблицы.
DO $$
DECLARE
    r record;
BEGIN
    FOR r IN
        SELECT schemaname, tablename
          FROM pg_tables
         WHERE schemaname = 'demo'
    LOOP
        EXECUTE format(
            'GRANT SELECT, INSERT, UPDATE, DELETE ON %I.%I TO demo_writer',
            r.schemaname, r.tablename
        );
    END LOOP;
END;
$$;

-- Но не историю: её пишет только SECURITY DEFINER-триггер.
DO $$
DECLARE
    r record;
BEGIN
    FOR r IN
        SELECT schemaname, tablename
          FROM pg_tables
         WHERE schemaname = 'demo'
           AND tablename LIKE '%\_history' ESCAPE '\'
    LOOP
        EXECUTE format(
            'REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON %I.%I FROM demo_writer',
            r.schemaname, r.tablename
        );
    END LOOP;
END;
$$;

-- Администратор demo: полный доступ к данным и функциям демо-схемы.
GRANT ALL ON SCHEMA demo TO demo_admin;
DO $$
DECLARE
    r record;
BEGIN
    FOR r IN
        SELECT schemaname, tablename
          FROM pg_tables
         WHERE schemaname = 'demo'
    LOOP
        EXECUTE format(
            'GRANT ALL ON %I.%I TO demo_admin',
            r.schemaname, r.tablename
        );
    END LOOP;
END;
$$;
GRANT ALL ON ALL FUNCTIONS IN SCHEMA demo TO demo_admin;

-- Служебные функции versioning доступны только администратору.
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA versioning FROM demo_reader, demo_writer;
GRANT USAGE ON SCHEMA versioning TO demo_admin;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA versioning TO demo_admin;
GRANT SELECT ON versioning.retention_policies TO demo_admin;

DO $$
BEGIN
    RAISE NOTICE 'Демонстрационные роли готовы: demo_reader, demo_writer, demo_admin';
END;
$$;
