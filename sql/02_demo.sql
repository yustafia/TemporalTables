-- Демонстрационная схема для учебного модуля версионирования.
-- Перед запуском должен быть установлен sql/01_module.sql.

DROP SCHEMA IF EXISTS demo CASCADE;
CREATE SCHEMA demo;

CREATE TABLE demo.customers (
    customer_id int PRIMARY KEY,
    full_name   text NOT NULL,
    email       text NOT NULL UNIQUE,
    status      text NOT NULL DEFAULT 'active'
);

CREATE TABLE demo.orders (
    order_id    int PRIMARY KEY,
    customer_id int NOT NULL REFERENCES demo.customers(customer_id),
    status      text NOT NULL DEFAULT 'new',
    total       numeric(12,2) NOT NULL CHECK (total >= 0)
);

-- Подключаем версионирование
SELECT versioning.enable_versioning('demo', 'customers');
SELECT versioning.enable_versioning('demo', 'orders');

-- Исходные данные
INSERT INTO demo.customers (customer_id, full_name, email) VALUES
    (1, 'Иван Петров',    'ivan@example.com'),
    (2, 'Мария Смирнова', 'maria@example.com');

INSERT INTO demo.orders (order_id, customer_id, status, total) VALUES
    (1001, 1, 'new', 1200.00),
    (1002, 1, 'new',  800.00),
    (1003, 2, 'new', 3400.00);

-- Изменения (каждое попадёт в историю)
UPDATE demo.orders SET status = 'paid'    WHERE order_id = 1001;
UPDATE demo.orders SET status = 'shipped' WHERE order_id = 1001;
UPDATE demo.orders SET total = total + 100 WHERE order_id = 1003;
DELETE FROM demo.orders WHERE order_id = 1002;
UPDATE demo.customers SET status = 'vip' WHERE customer_id = 1;

-- Откат заказа 1001 к состоянию на момент, когда он был 'paid'
SELECT versioning.rollback_to(
    'demo', 'orders', '{"order_id": 1001}',
    (SELECT valid_from FROM demo.orders_history
      WHERE order_id = 1001 AND status = 'paid'
      ORDER BY valid_from DESC LIMIT 1)
);

\echo ''
\echo '=== Текущие данные ==='
SELECT order_id, customer_id, status, total, valid_from FROM demo.orders ORDER BY order_id;

\echo ''
\echo '=== Полная история версий (текущие + архив) ==='
SELECT order_id, status, total, valid_from, valid_to
  FROM demo.orders_versions
 ORDER BY order_id, valid_from;

\echo ''
\echo '=== Состояние на момент времени (до первого изменения) ==='
SELECT order_id, status, total, valid_from, valid_to
  FROM demo.orders_as_of(
           (SELECT min(valid_to) FROM demo.orders_history) - interval '1 microsecond')
 ORDER BY order_id;

\echo ''
\echo '=== Все версии за интервал ==='
SELECT order_id, status, total, valid_from, valid_to
  FROM demo.orders_between(
           (SELECT min(valid_from) FROM demo.orders_history),
           clock_timestamp())
 ORDER BY order_id, valid_from;
