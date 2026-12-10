-- Модуль системного версионирования данных (учебная версия).
-- Подключение: SELECT versioning.enable_versioning('schema', 'table');
-- Для таблицы создаются:
--   <table>.valid_from          - начало текущей версии
--   <table>_history             - архив завершённых версий
--   <table>_versions            - текущее + архив
--   <table>_as_of(timestamptz)  - состояние на момент времени
--   <table>_between(t1, t2)     - версии за интервал
--
-- Требования: PostgreSQL 14+, расширение btree_gist, первичный ключ у таблицы.

CREATE EXTENSION IF NOT EXISTS btree_gist;
DROP SCHEMA IF EXISTS versioning CASCADE;
CREATE SCHEMA versioning;

-- Универсальная функция триггера. Имя таблицы истории передаётся
-- через TG_ARGV[0] как строка вида schema.table.
CREATE OR REPLACE FUNCTION versioning.versioning_trigger()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_history regclass := to_regclass(TG_ARGV[0]);
    v_now timestamptz := clock_timestamp();
    v_end timestamptz;
BEGIN
    IF v_history IS NULL THEN
        RAISE EXCEPTION 'Таблица истории % не найдена', TG_ARGV[0];
    END IF;

    IF TG_OP = 'INSERT' THEN
        -- Новая строка: фиксируем начало периода.
        NEW.valid_from := v_now;
        RETURN NEW;

    ELSIF TG_OP = 'UPDATE' THEN
        IF OLD.valid_from IS NULL THEN
            RAISE EXCEPTION 'У строки нет valid_from (таблица %)', TG_TABLE_NAME;
        END IF;

        -- Конец старой версии / начало новой.
        v_end := GREATEST(v_now, OLD.valid_from + interval '1 microsecond');

        -- Архивируем старое состояние.
        EXECUTE format('INSERT INTO %s SELECT ($1).*, $2', v_history)
        USING OLD, v_end;

        NEW.valid_from := v_end;
        RETURN NEW;

    ELSIF TG_OP = 'DELETE' THEN
        IF OLD.valid_from IS NULL THEN
            RAISE EXCEPTION 'У строки нет valid_from (таблица %)', TG_TABLE_NAME;
        END IF;

        v_end := GREATEST(v_now, OLD.valid_from + interval '1 microsecond');

        EXECUTE format('INSERT INTO %s SELECT ($1).*, $2', v_history)
        USING OLD, v_end;

        RETURN OLD;
    END IF;

    RETURN NULL;
END;
$$;

-- Подключение версионирования к таблице.
CREATE OR REPLACE FUNCTION versioning.enable_versioning(p_schema text, p_table text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_table regclass;
    v_history_name text := p_table || '_history';
    v_history regclass;
    v_view_name text := p_table || '_versions';
    v_as_of_name text := p_table || '_as_of';
    v_between_name text := p_table || '_between';
    v_pk_cols text[];
    v_pk_list text;
    v_col_list text;
    v_col_list_prefixed_t text;
    v_has_valid_from boolean;
    v_sql text;
BEGIN
    -- Проверки
    v_table := to_regclass(format('%I.%I', p_schema, p_table));
    IF v_table IS NULL THEN
        RAISE EXCEPTION 'Таблица %.% не найдена', p_schema, p_table;
    END IF;

    IF EXISTS (
        SELECT 1 FROM pg_trigger
        WHERE tgrelid = v_table AND tgname = 'versioning_row_trigger'
    ) THEN
        RAISE EXCEPTION 'Версионирование для %.% уже включено', p_schema, p_table;
    END IF;

    SELECT array_agg(a.attname ORDER BY k.n)
      INTO v_pk_cols
      FROM pg_index i
      JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS k(attnum, n) ON true
      JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
     WHERE i.indrelid = v_table AND i.indisprimary;

    IF v_pk_cols IS NULL THEN
        RAISE EXCEPTION 'У таблицы %.% нет первичного ключа (он нужен для версионирования)', p_schema, p_table;
    END IF;

    -- Список обычных столбцов (без valid_from, он добавится отдельно)
    SELECT string_agg(format('%I', a.attname), ', ' ORDER BY a.attnum),
           string_agg(format('t.%I', a.attname), ', ' ORDER BY a.attnum)
      INTO v_col_list, v_col_list_prefixed_t
      FROM pg_attribute a
     WHERE a.attrelid = v_table
       AND a.attnum > 0
       AND NOT a.attisdropped
       AND a.attname <> 'valid_from';

    IF v_col_list IS NULL THEN
        RAISE EXCEPTION 'В таблице %.% нет столбцов', p_schema, p_table;
    END IF;

    SELECT EXISTS (
        SELECT 1 FROM pg_attribute
        WHERE attrelid = v_table AND attname = 'valid_from' AND attnum > 0 AND NOT attisdropped
    ) INTO v_has_valid_from;

    -- 1. Столбец valid_from в основной таблице
    IF NOT v_has_valid_from THEN
        EXECUTE format(
            'ALTER TABLE %I.%I ADD COLUMN valid_from timestamptz NOT NULL DEFAULT clock_timestamp()',
            p_schema, p_table
        );
    ELSE
        -- Если столбец уже был (например, после ручного отключения) — заполняем NULL.
        EXECUTE format(
            'UPDATE %I.%I SET valid_from = clock_timestamp() WHERE valid_from IS NULL',
            p_schema, p_table
        );
        EXECUTE format(
            'ALTER TABLE %I.%I ALTER COLUMN valid_from SET DEFAULT clock_timestamp()',
            p_schema, p_table
        );
        EXECUTE format(
            'ALTER TABLE %I.%I ALTER COLUMN valid_from SET NOT NULL',
            p_schema, p_table
        );
    END IF;

    -- 2. Таблица истории
    EXECUTE format(
        'CREATE TABLE IF NOT EXISTS %I.%I (LIKE %I.%I INCLUDING DEFAULTS)',
        p_schema, v_history_name, p_schema, p_table
    );

    -- valid_to в истории
    IF NOT EXISTS (
        SELECT 1 FROM pg_attribute
        WHERE attrelid = to_regclass(format('%I.%I', p_schema, v_history_name))
          AND attname = 'valid_to' AND attnum > 0 AND NOT attisdropped
    ) THEN
        EXECUTE format(
            'ALTER TABLE %I.%I ADD COLUMN valid_to timestamptz NOT NULL',
            p_schema, v_history_name
        );
    END IF;

    -- CHECK
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = to_regclass(format('%I.%I', p_schema, v_history_name))
          AND conname = v_history_name || '_period_check'
    ) THEN
        EXECUTE format(
            'ALTER TABLE %I.%I ADD CONSTRAINT %I CHECK (valid_to > valid_from)',
            p_schema, v_history_name, v_history_name || '_period_check'
        );
    END IF;

    -- EXCLUDE (нет пересечений периодов для одного PK)
    v_pk_list := (
        SELECT string_agg(format('%I WITH =', col), ', ')
        FROM unnest(v_pk_cols) AS col
    );
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = to_regclass(format('%I.%I', p_schema, v_history_name))
          AND conname = v_history_name || '_no_overlap'
    ) THEN
        EXECUTE format(
            'ALTER TABLE %I.%I ADD CONSTRAINT %I EXCLUDE USING gist (%s, tstzrange(valid_from, valid_to, ''[)'') WITH &&)',
            p_schema, v_history_name, v_history_name || '_no_overlap', v_pk_list
        );
    END IF;

    -- Защита истории: обычным ролям нельзя менять архив напрямую.
    EXECUTE format('REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON %I.%I FROM PUBLIC', p_schema, v_history_name);

    -- 3. Триггеры
    EXECUTE format(
        'CREATE TRIGGER versioning_row_trigger '
        'BEFORE INSERT OR UPDATE OR DELETE ON %I.%I '
        'FOR EACH ROW EXECUTE FUNCTION versioning.versioning_trigger(%L)',
        p_schema, p_table,
        format('%I.%I', p_schema, v_history_name)
    );

    -- 4. Представление (текущие + архив)
    EXECUTE format(
        'CREATE OR REPLACE VIEW %I.%I AS '
        'SELECT %s, t.valid_from, NULL::timestamptz AS valid_to FROM %I.%I t '
        'UNION ALL '
        'SELECT %s, h.valid_from, h.valid_to FROM %I.%I h',
        p_schema, v_view_name,
        v_col_list_prefixed_t, p_schema, p_table,
        replace(v_col_list_prefixed_t, 't.', 'h.'), p_schema, v_history_name
    );

    -- 5. Функция "состояние на момент"
    EXECUTE format(
        'CREATE OR REPLACE FUNCTION %I.%I(p_at timestamptz) '
        'RETURNS SETOF %I.%I '
        'LANGUAGE sql STABLE AS $fn$ '
        'SELECT * FROM %I.%I v '
        'WHERE v.valid_from <= p_at AND (v.valid_to IS NULL OR v.valid_to > p_at) '
        '$fn$',
        p_schema, v_as_of_name,
        p_schema, v_view_name,
        p_schema, v_view_name
    );

    -- 6. Функция "версии за интервал"
    EXECUTE format(
        'CREATE OR REPLACE FUNCTION %I.%I(p_from timestamptz, p_to timestamptz) '
        'RETURNS SETOF %I.%I '
        'LANGUAGE sql STABLE AS $fn$ '
        'SELECT * FROM %I.%I v '
        'WHERE v.valid_from < p_to AND (v.valid_to IS NULL OR v.valid_to > p_from) '
        'ORDER BY v.valid_from '
        '$fn$',
        p_schema, v_between_name,
        p_schema, v_view_name,
        p_schema, v_view_name
    );

    -- По умолчанию функции доступны только владельцу модуля.
    -- Прикладной роли права выдаются явно (см. README).
    EXECUTE format('REVOKE ALL ON FUNCTION %I.%I(timestamptz) FROM PUBLIC',
                   p_schema, v_as_of_name);
    EXECUTE format('REVOKE ALL ON FUNCTION %I.%I(timestamptz, timestamptz) FROM PUBLIC',
                   p_schema, v_between_name);

    RAISE NOTICE 'Версионирование включено для %.%', p_schema, p_table;
END;
$$;

-- Откат строки к состоянию, которое было актуально на момент p_at.
-- p_pk передаётся как JSON: '{"id": 1}' или '{"order_id": 1, "line_no": 2}'.
CREATE OR REPLACE FUNCTION versioning.rollback_to(
    p_schema text,
    p_table text,
    p_pk jsonb,
    p_at timestamptz
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_table regclass;
    v_pk_cols text[];
    v_pk_types text[];
    v_data_cols text[];
    v_all_cols text[];
    v_where text;
    v_set text;
    v_exists boolean;
    v_found boolean;
    v_sql text;
    v_col text;
    v_type text;
BEGIN
    v_table := to_regclass(format('%I.%I', p_schema, p_table));
    IF v_table IS NULL THEN
        RAISE EXCEPTION 'Таблица %.% не найдена', p_schema, p_table;
    END IF;

    -- PK columns and types
    SELECT array_agg(a.attname ORDER BY k.n),
           array_agg(format_type(a.atttypid, a.atttypmod) ORDER BY k.n)
      INTO v_pk_cols, v_pk_types
      FROM pg_index i
      JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS k(attnum, n) ON true
      JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
     WHERE i.indrelid = v_table AND i.indisprimary;

    IF v_pk_cols IS NULL THEN
        RAISE EXCEPTION 'У таблицы %.% нет первичного ключа', p_schema, p_table;
    END IF;

    -- all business columns except valid_from
    SELECT array_agg(a.attname ORDER BY a.attnum)
      INTO v_all_cols
      FROM pg_attribute a
     WHERE a.attrelid = v_table
       AND a.attnum > 0 AND NOT a.attisdropped
       AND a.attname <> 'valid_from';

    -- data columns (non-pk)
    SELECT array_agg(col ORDER BY ord)
      INTO v_data_cols
      FROM unnest(v_all_cols) WITH ORDINALITY AS t(col, ord)
     WHERE NOT (col = ANY(v_pk_cols));

    -- WHERE by PK from jsonb
    SELECT string_agg(
        format('%I = ($1->>%L)::%s', col, col, typ),
        ' AND '
    )
      INTO v_where
      FROM unnest(v_pk_cols, v_pk_types) AS t(col, typ);

    -- Check that historical version exists at p_at
    v_sql := format(
        'SELECT EXISTS (SELECT 1 FROM %I.%I WHERE %s AND valid_from <= $2 AND (valid_to IS NULL OR valid_to > $2))',
        p_schema, p_table || '_versions', v_where
    );
    EXECUTE v_sql INTO v_found USING p_pk, p_at;
    IF NOT v_found THEN
        RAISE EXCEPTION 'Не найдена версия %.% для ключа % на момент %', p_schema, p_table, p_pk, p_at;
    END IF;

    -- Check if current row exists
    v_sql := format('SELECT EXISTS (SELECT 1 FROM %I.%I WHERE %s)', p_schema, p_table, v_where);
    EXECUTE v_sql INTO v_exists USING p_pk;

    IF v_exists THEN
        -- UPDATE existing row
        SELECT string_agg(format('%1$I = s.%1$I', col), ', ')
          INTO v_set
          FROM unnest(v_data_cols) AS col;

        IF v_set IS NULL THEN
            RAISE NOTICE 'В таблице %.% нет изменяемых столбцов кроме PK/valid_from', p_schema, p_table;
            RETURN;
        END IF;

        v_sql := format(
            'UPDATE %I.%I t SET %s FROM ('
            '  SELECT %s FROM %I.%I WHERE %s AND valid_from <= $2 AND (valid_to IS NULL OR valid_to > $2) LIMIT 1'
            ') s WHERE %s',
            p_schema, p_table, v_set,
            (SELECT string_agg(format('%I', col), ', ') FROM unnest(v_all_cols) AS col),
            p_schema, p_table || '_versions', v_where,
            (
                SELECT string_agg(format('t.%I = ($1->>%L)::%s', col, col, typ), ' AND ')
                FROM unnest(v_pk_cols, v_pk_types) AS t(col, typ)
            )
        );
        EXECUTE v_sql USING p_pk, p_at;
    ELSE
        -- INSERT row back
        v_sql := format(
            'INSERT INTO %I.%I (%s) '
            'SELECT %s FROM %I.%I WHERE %s AND valid_from <= $2 AND (valid_to IS NULL OR valid_to > $2) LIMIT 1',
            p_schema, p_table,
            (SELECT string_agg(format('%I', col), ', ') FROM unnest(v_all_cols) AS col),
            (SELECT string_agg(format('%I', col), ', ') FROM unnest(v_all_cols) AS col),
            p_schema, p_table || '_versions', v_where
        );
        EXECUTE v_sql USING p_pk, p_at;
    END IF;
END;
$$;

-- Служебные функции выполняются с правами владельца модуля (SECURITY DEFINER),
-- поэтому не должны быть доступны прикладным ролям по умолчанию.
REVOKE ALL ON FUNCTION versioning.versioning_trigger() FROM PUBLIC;
REVOKE ALL ON FUNCTION versioning.enable_versioning(text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION versioning.rollback_to(text, text, jsonb, timestamptz) FROM PUBLIC;
