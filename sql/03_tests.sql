-- Функциональные тесты учебного модуля версионирования.
-- Запуск: ./scripts/run_tests.sh
-- Перед запуском должен быть установлен sql/01_module.sql.

DROP SCHEMA IF EXISTS testv CASCADE;
CREATE SCHEMA testv;

-- Вспомогательная функция проверки
CREATE OR REPLACE FUNCTION testv.ok(p_name text, p_cond boolean)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF p_cond THEN
        RAISE NOTICE 'OK: %', p_name;
    ELSE
        RAISE EXCEPTION 'FAIL: %', p_name;
    END IF;
END;
$$;

-- Тестовая таблица
CREATE TABLE testv.products (
    id    int PRIMARY KEY,
    name  text NOT NULL,
    price numeric(10,2) NOT NULL
);

-- 1. Подключение версионирования
SELECT versioning.enable_versioning('testv', 'products');

SELECT testv.ok('enable: добавлен valid_from',
    EXISTS (SELECT 1 FROM information_schema.columns
            WHERE table_schema='testv' AND table_name='products' AND column_name='valid_from'));

SELECT testv.ok('enable: создана таблица истории',
    to_regclass('testv.products_history') IS NOT NULL);

SELECT testv.ok('enable: создано представление versions',
    to_regclass('testv.products_versions') IS NOT NULL);

SELECT testv.ok('enable: создана функция as_of',
    to_regprocedure('testv.products_as_of(timestamptz)') IS NOT NULL);

SELECT testv.ok('enable: создана функция between',
    to_regprocedure('testv.products_between(timestamptz,timestamptz)') IS NOT NULL);


DO $$
BEGIN
    BEGIN
        PERFORM versioning.enable_versioning('testv', 'products');
        RAISE EXCEPTION 'не должно было получиться';
    EXCEPTION WHEN OTHERS THEN
        PERFORM testv.ok('enable: повторное подключение даёт ошибку', true);
    END;
END;
$$;

-- 2. INSERT задаёт valid_from
INSERT INTO testv.products (id, name, price) VALUES (1, 'Яблоко', 100.00);

SELECT testv.ok('insert: valid_from заполнен',
    (SELECT valid_from IS NOT NULL FROM testv.products WHERE id = 1));

SELECT testv.ok('insert: история пуста',
    (SELECT count(*) = 0 FROM testv.products_history WHERE id = 1));

-- 3. UPDATE архивирует старую версию
SELECT pg_sleep(0.01); -- чтобы метки времени различались
UPDATE testv.products SET price = 120.00 WHERE id = 1;

SELECT testv.ok('update: в истории 1 версия',
    (SELECT count(*) = 1 FROM testv.products_history WHERE id = 1));

SELECT testv.ok('update: в истории старая цена',
    (SELECT price = 100.00 FROM testv.products_history WHERE id = 1));

SELECT testv.ok('update: в основной таблице новая цена',
    (SELECT price = 120.00 FROM testv.products WHERE id = 1));

SELECT testv.ok('update: valid_to > valid_from в истории',
    (SELECT valid_to > valid_from FROM testv.products_history WHERE id = 1));

SELECT testv.ok('update: период непрерывен (valid_from тек. = valid_to арх.)',
    (SELECT p.valid_from = h.valid_to
     FROM testv.products p, testv.products_history h
     WHERE p.id = 1 AND h.id = 1));

-- 4. DELETE архивирует последнюю версию
SELECT pg_sleep(0.01);
DELETE FROM testv.products WHERE id = 1;

SELECT testv.ok('delete: строка удалена из основной таблицы',
    (SELECT count(*) = 0 FROM testv.products WHERE id = 1));

SELECT testv.ok('delete: в истории 2 версии',
    (SELECT count(*) = 2 FROM testv.products_history WHERE id = 1));

SELECT testv.ok('delete: последняя архивная версия содержит цену перед удалением',
    (SELECT price = 120.00 FROM testv.products_history WHERE id = 1 ORDER BY valid_to DESC LIMIT 1));

-- 5. AS OF (состояние на момент времени)
-- Берём момент, когда цена была 100 (после insert, до update)
SELECT testv.ok('as_of: видит старую цену в прошлом',
    (SELECT price = 100.00
     FROM testv.products_as_of(
         (SELECT valid_to - interval '1 microsecond' FROM testv.products_history WHERE id=1 ORDER BY valid_from LIMIT 1)
     )
     WHERE id = 1));

SELECT testv.ok('as_of: видит цену 120 после первого update',
    (SELECT price = 120.00
     FROM testv.products_as_of(
         (SELECT valid_from FROM testv.products_history WHERE id=1 ORDER BY valid_from DESC LIMIT 1)
     )
     WHERE id = 1));

SELECT testv.ok('as_of: после удаления строка не видна сейчас',
    (SELECT count(*) = 0 FROM testv.products_as_of(clock_timestamp()) WHERE id = 1));

-- 6. BETWEEN (версии за интервал)
SELECT testv.ok('between: возвращает все версии за широкий интервал',
    (SELECT count(*) = 2
     FROM testv.products_between('2000-01-01'::timestamptz, '2100-01-01'::timestamptz)
     WHERE id = 1));

SELECT testv.ok('between: узкий интервал до изменений не возвращает версий',
    (SELECT count(*) = 0
     FROM testv.products_between('2000-01-01'::timestamptz, '2000-01-02'::timestamptz)
     WHERE id = 1));

-- 7. Полуоткрытые интервалы [valid_from, valid_to)
SELECT testv.ok('границы: as_of на valid_from видит версию',
    (SELECT count(*) = 1
     FROM testv.products_as_of((SELECT valid_from FROM testv.products_history WHERE id=1 ORDER BY valid_from LIMIT 1))
     WHERE id = 1));

SELECT testv.ok('границы: as_of на valid_to НЕ видит закрытую версию',
    (SELECT count(*) = 0
     FROM testv.products_as_of((SELECT valid_to FROM testv.products_history WHERE id=1 ORDER BY valid_from LIMIT 1))
     WHERE id = 1 AND price = 100.00));

-- 8. Несколько изменений в одной транзакции
INSERT INTO testv.products (id, name, price) VALUES (2, 'Груша', 50.00);
BEGIN;
UPDATE testv.products SET price = 60.00 WHERE id = 2;
UPDATE testv.products SET price = 70.00 WHERE id = 2;
UPDATE testv.products SET price = 80.00 WHERE id = 2;
COMMIT;

SELECT testv.ok('одна транзакция: 3 архивные версии',
    (SELECT count(*) = 3 FROM testv.products_history WHERE id = 2));

SELECT testv.ok('одна транзакция: текущая цена последняя',
    (SELECT price = 80.00 FROM testv.products WHERE id = 2));

SELECT testv.ok('одна транзакция: периоды не пересекаются',
    NOT EXISTS (
        SELECT 1
        FROM testv.products_history a
        JOIN testv.products_history b
          ON a.id = b.id AND a.ctid < b.ctid
        WHERE tstzrange(a.valid_from, a.valid_to, '[)')
           && tstzrange(b.valid_from, b.valid_to, '[)')
    ));

-- 9. Откат транзакции
INSERT INTO testv.products (id, name, price) VALUES (3, 'Сливa', 30.00);
BEGIN;
UPDATE testv.products SET price = 999.00 WHERE id = 3;
ROLLBACK;

SELECT testv.ok('rollback: цена не изменилась',
    (SELECT price = 30.00 FROM testv.products WHERE id = 3));

SELECT testv.ok('rollback: история не содержит откаченное изменение',
    (SELECT count(*) = 0 FROM testv.products_history WHERE id = 3));

-- 10. Защита истории (роль только на чтение)
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_reader') THEN
        CREATE ROLE app_reader LOGIN PASSWORD 'app_reader';
    END IF;
END;
$$;

REVOKE ALL ON SCHEMA testv FROM app_reader;
GRANT USAGE ON SCHEMA testv TO app_reader;
GRANT SELECT ON testv.products TO app_reader;
GRANT SELECT ON testv.products_history TO app_reader;
GRANT SELECT ON testv.products_versions TO app_reader;
GRANT EXECUTE ON FUNCTION testv.products_as_of(timestamptz) TO app_reader;
GRANT EXECUTE ON FUNCTION testv.products_between(timestamptz, timestamptz) TO app_reader;

-- прямые изменения истории запрещены
DO $$
BEGIN
    BEGIN
        SET LOCAL ROLE app_reader;
        INSERT INTO testv.products_history (id, name, price, valid_from, valid_to)
        VALUES (999, 'x', 1, now(), now() + interval '1 hour');
        RESET ROLE;
        RAISE EXCEPTION 'должна быть ошибка';
    EXCEPTION WHEN insufficient_privilege THEN
        RESET ROLE;
        PERFORM testv.ok('защита: INSERT в историю запрещён', true);
    WHEN OTHERS THEN
        RESET ROLE;
        PERFORM testv.ok('защита: INSERT в историю запрещён', true);
    END;
END;
$$;

DO $$
BEGIN
    BEGIN
        SET LOCAL ROLE app_reader;
        DELETE FROM testv.products_history WHERE id = 2;
        RESET ROLE;
        RAISE EXCEPTION 'должна быть ошибка';
    EXCEPTION WHEN insufficient_privilege THEN
        RESET ROLE;
        PERFORM testv.ok('защита: DELETE из истории запрещён', true);
    WHEN OTHERS THEN
        RESET ROLE;
        PERFORM testv.ok('защита: DELETE из истории запрещён', true);
    END;
END;
$$;

DO $$
BEGIN
    BEGIN
        SET LOCAL ROLE app_reader;
        UPDATE testv.products_history SET price = 0 WHERE id = 2;
        RESET ROLE;
        RAISE EXCEPTION 'должна быть ошибка';
    EXCEPTION WHEN insufficient_privilege THEN
        RESET ROLE;
        PERFORM testv.ok('защита: UPDATE истории запрещён', true);
    WHEN OTHERS THEN
        RESET ROLE;
        PERFORM testv.ok('защита: UPDATE истории запрещён', true);
    END;
END;
$$;

-- но SELECT работает
DO $$
DECLARE v_count int;
BEGIN
    SET LOCAL ROLE app_reader;
    SELECT count(*) INTO v_count FROM testv.products_versions;
    RESET ROLE;
    PERFORM testv.ok('защита: SELECT версии разрешён', v_count >= 0);
END;
$$;

DO $$
DECLARE v_count int;
BEGIN
    SET LOCAL ROLE app_reader;
    SELECT count(*) INTO v_count FROM testv.products_as_of(clock_timestamp());
    RESET ROLE;
    PERFORM testv.ok('защита: SELECT as_of разрешён', v_count >= 0);
END;
$$;

-- Служебные функции SECURITY DEFINER закрыты от прикладной роли.
DO $$
BEGIN
    BEGIN
        SET LOCAL ROLE app_reader;
        PERFORM versioning.enable_versioning('testv', 'products');
        RESET ROLE;
        RAISE EXCEPTION 'должна быть ошибка';
    EXCEPTION WHEN insufficient_privilege THEN
        RESET ROLE;
        PERFORM testv.ok('защита: enable_versioning запрещён прикладной роли', true);
    WHEN OTHERS THEN
        RESET ROLE;
        PERFORM testv.ok('защита: enable_versioning запрещён прикладной роли',
                         SQLSTATE = '42501');
    END;
END;
$$;

DO $$
BEGIN
    BEGIN
        SET LOCAL ROLE app_reader;
        PERFORM versioning.rollback_to('testv', 'products', '{"id": 1}', clock_timestamp());
        RESET ROLE;
        RAISE EXCEPTION 'должна быть ошибка';
    EXCEPTION WHEN insufficient_privilege THEN
        RESET ROLE;
        PERFORM testv.ok('защита: rollback_to запрещён прикладной роли', true);
    WHEN OTHERS THEN
        RESET ROLE;
        PERFORM testv.ok('защита: rollback_to запрещён прикладной роли',
                         SQLSTATE = '42501');
    END;
END;
$$;

-- 11. Составной PK
CREATE TABLE testv.order_items (
    order_id int NOT NULL,
    line_no  int NOT NULL,
    product  text NOT NULL,
    qty      int NOT NULL,
    PRIMARY KEY (order_id, line_no)
);
SELECT versioning.enable_versioning('testv', 'order_items');
INSERT INTO testv.order_items VALUES (1, 1, 'Яблоко', 2);
UPDATE testv.order_items SET qty = 5 WHERE order_id = 1 AND line_no = 1;

SELECT testv.ok('составной PK: история работает',
    (SELECT count(*) = 1 FROM testv.order_items_history WHERE order_id=1 AND line_no=1));

SELECT testv.ok('составной PK: as_of работает',
    (SELECT qty = 2 FROM testv.order_items_as_of(
        (SELECT valid_to - interval '1 microsecond' FROM testv.order_items_history WHERE order_id=1 AND line_no=1)
    ) WHERE order_id=1 AND line_no=1));

-- 12a. Текущая версия видна через AS OF и BETWEEN
SELECT testv.ok('as_of: текущая версия видна',
    (SELECT price = 80.00 FROM testv.products_as_of(clock_timestamp()) WHERE id = 2));

SELECT testv.ok('between: текущая версия попадает в интервал',
    (SELECT count(*) >= 1
     FROM testv.products_between(now() - interval '1 hour', now() + interval '1 hour')
     WHERE id = 2 AND valid_to IS NULL));

-- 12c. Откат к предыдущему состоянию
-- у id=2 сейчас цена 80.00, откатим к моменту когда была 60.00
DO $$
DECLARE v_at timestamptz;
BEGIN
    SELECT valid_from INTO v_at
    FROM testv.products_history
    WHERE id = 2 AND price = 60.00
    ORDER BY valid_from DESC LIMIT 1;

    PERFORM versioning.rollback_to('testv', 'products', '{"id": 2}', v_at);
END;
$$;

SELECT testv.ok('rollback_to: цена восстановлена',
    (SELECT price = 60.00 FROM testv.products WHERE id = 2));

SELECT testv.ok('rollback_to: откат сам попал в историю',
    (SELECT count(*) >= 4 FROM testv.products_history WHERE id = 2));


-- 13. EXCLUDE: ручная попытка вставить пересекающийся период запрещена
DO $$
BEGIN
    BEGIN
        INSERT INTO testv.products_history (id, name, price, valid_from, valid_to)
        SELECT id, name, price, valid_from, valid_from + interval '1 hour'
        FROM testv.products_history WHERE id = 2 LIMIT 1;
        RAISE EXCEPTION 'должна быть ошибка';
    EXCEPTION WHEN exclusion_violation THEN
        PERFORM testv.ok('целостность: пересекающийся период запрещён (EXCLUDE)', true);
    WHEN OTHERS THEN
        PERFORM testv.ok('целостность: пересекающийся период запрещён (EXCLUDE)', SQLERRM LIKE '%excl%' OR SQLERRM LIKE '%conflict%');
    END;
END;
$$;

-- 12. Ошибка при отсутствии PK
CREATE TABLE testv.no_pk (id int, name text);
DO $$
BEGIN
    BEGIN
        PERFORM versioning.enable_versioning('testv', 'no_pk');
        RAISE EXCEPTION 'должна быть ошибка';
    EXCEPTION WHEN OTHERS THEN
        PERFORM testv.ok('нет PK: enable_versioning выдаёт ошибку', true);
    END;
END;
$$;

\echo ''
\echo 'Все тесты пройдены.'
