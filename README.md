# Учебный модуль версионирования данных для PostgreSQL

Курсовой проект: модуль для хранения истории изменений строк в PostgreSQL и
простой веб-интерфейс для просмотра версий.

Модуль автоматически сохраняет старые состояния строк при `UPDATE` и `DELETE`,
позволяет смотреть данные «на момент времени» и «за интервал», а также защищает
историю от прямых изменений обычной ролью.

Проверено на PostgreSQL 18.3.

## Что делает модуль

- `versioning.enable_versioning(schema, table)` подключает версионирование к таблице.
- В основную таблицу добавляется `valid_from timestamptz`.
- Создаётся таблица истории `<table>_history` с полями `valid_from` и `valid_to`.
- Триггеры автоматически:
  - при `INSERT` ставят `valid_from`;
  - при `UPDATE` записывают старую версию в историю и начинают новую;
  - при `DELETE` записывают удалённую версию в историю.
- Создаётся представление `<table>_versions` (текущие + архивные версии).
- Создаются функции:
  - `<table>_as_of(timestamptz)` — состояние на момент времени;
  - `<table>_between(t1, t2)` — версии, действовавшие в интервале.
- `versioning.rollback_to(schema, table, pk_json, at)` — откат строки к состоянию на момент времени.

Периоды хранения полуоткрытые: `[valid_from, valid_to)`. У текущей версии
`valid_to` в представлении = `NULL`.

## Структура

```text
sql/
  01_module.sql      модуль (схема versioning + enable_versioning + триггеры)
  02_demo.sql        демонстрационные данные (схема demo)
  03_tests.sql       функциональные тесты
gui/
  app.py             веб-интерфейс (Flask)
  db.py              запросы к PostgreSQL
  templates/         HTML-шаблоны
  static/            стили и JS
scripts/
  run_sql.sh         выполнить SQL-файл в контейнере
  run_tests.sh       установить модуль и запустить тесты
  test_concurrency.sh  проверка конкурентных обновлений
  run_gui.sh         запуск GUI
```

## Быстрый запуск

По умолчанию используется Docker-контейнер `my_postgres`.

```bash
# установить модуль
./scripts/run_sql.sh sql/01_module.sql

# создать демо-данные
./scripts/run_sql.sh sql/02_demo.sql

# запустить тесты
./scripts/run_tests.sh

# проверка конкурентных обновлений
./scripts/test_concurrency.sh

# запустить GUI (http://127.0.0.1:5000)
./scripts/run_gui.sh
```

## Пример SQL

```sql
SELECT versioning.enable_versioning('public', 'orders');

-- обычная работа с таблицей
INSERT INTO public.orders(id, status) VALUES (1, 'new');
UPDATE public.orders SET status = 'paid' WHERE id = 1;

-- полная история
SELECT * FROM public.orders_versions ORDER BY id, valid_from;

-- состояние на момент времени
SELECT * FROM public.orders_as_of('2026-12-09 10:00:00+00');

-- версии за интервал
SELECT * FROM public.orders_between('2026-12-09 00:00:00+00', '2026-12-09 23:59:59+00');

-- откат к состоянию на момент времени
SELECT versioning.rollback_to('public', 'orders', '{"id": 1}', '2026-12-09 10:00:00+00');
```

## Защита истории

Таблица истории защищена от прямых изменений обычных ролей:

```sql
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.orders_history FROM PUBLIC;
GRANT SELECT ON public.orders_history TO app_user;
GRANT SELECT ON public.orders_versions TO app_user;
GRANT EXECUTE ON FUNCTION public.orders_as_of(timestamptz) TO app_user;
GRANT EXECUTE ON FUNCTION public.orders_between(timestamptz, timestamptz) TO app_user;
```

Сама запись в историю выполняется триггером `SECURITY DEFINER`, поэтому
приложению не нужны права на INSERT в историю.

## Ограничения

- У таблицы должен быть первичный ключ.
- Для защиты от пересечения периодов используется ограничение `EXCLUDE` (`btree_gist`).
- Временные метки берутся через `clock_timestamp()` (системное время).
- Это учебная версия: нет отключения версионирования, очистки архива и реестра.
