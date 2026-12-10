# Учебный модуль версионирования данных для PostgreSQL

Курсовой проект: модуль для хранения истории изменений строк в PostgreSQL и
простой веб-интерфейс для просмотра версий.

Модуль автоматически сохраняет старые состояния строк при `UPDATE` и `DELETE`,
позволяет смотреть данные «на момент времени» и «за интервал», защищает историю
от прямых изменений обычной ролью. Дополнительно реализована опциональная
политика хранения с очисткой устаревших версий (вручную или через `pg_cron`).

Проверено на PostgreSQL 18.x (18.3–18.7).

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
- Опционально: `versioning.set_retention(...)` и `versioning.purge_history(...)`
  удаляют завершённые версии старше заданного срока; `pg_cron` может запускать
  очистку по расписанию.

Периоды хранения полуоткрытые: `[valid_from, valid_to)`. У текущей версии
`valid_to` в представлении = `NULL`.

## Структура

```text
sql/
  00_create_test_db.sql  отдельная БД temporal_tests для Docker Compose
  00_enable_pg_cron.sql  включение pg_cron в основной БД
  01_module.sql      модуль (схема versioning + enable_versioning + триггеры)
  02_demo.sql        демонстрационные данные (схема demo)
  03_tests.sql       функциональные тесты
  04_retention.sql   политики хранения и очистка (опционально)
  05_tests_retention.sql  тесты политик хранения
  06_benchmark.sql   нагрузочная проверка (INSERT/UPDATE/временные запросы)
  07_demo_roles.sql  демонстрационные роли demo_reader/demo_writer/demo_admin
gui/
  access.py          проверка ролей и прав
  app.py             веб-интерфейс (Flask)
  db.py              запросы к PostgreSQL
  tests_runner.py    запуск SQL-тестов из веб-интерфейса
  templates/         HTML-шаблоны
  static/            стили и JS
scripts/
  run_sql.sh         выполнить SQL-файл в контейнере
  run_tests.sh       установить модуль и запустить тесты
  test_concurrency.sh  проверка конкурентных обновлений
  run_gui.sh         запуск GUI
Dockerfile           образ GUI для Docker Compose
Dockerfile.postgres  PostgreSQL + pg_cron для Docker Compose
docker-compose.yml   PostgreSQL + GUI одной командой
Makefile             команды make up/test/down/reset
```

## Быстрый запуск: Docker Compose

Все сервисы поднимаются одной командой:

```bash
docker compose up --build -d
# или
make up
```

Будут запущены:

- PostgreSQL 18 на `localhost:5432` (пользователь `postgres`, пароль `password`);
- GUI на `http://127.0.0.1:5000`.

При первом запуске автоматически выполняются `sql/00_create_test_db.sql`,
`sql/00_enable_pg_cron.sql`, `sql/01_module.sql`, `sql/02_demo.sql`,
`sql/04_retention.sql` и `sql/07_demo_roles.sql`.

Образ PostgreSQL в Compose собирается из `Dockerfile.postgres`: в него
установлен `pg_cron`, а `shared_preload_libraries=pg_cron` задан в
`docker-compose.yml`. Поэтому расписание очистки работает сразу, без ручной
настройки.

Полезные команды:

```bash
make logs         # логи контейнеров
make psql         # psql внутри контейнера БД
make test         # функциональные тесты + тесты политики хранения
make concurrency  # проверка конкурентных обновлений
make benchmark    # нагрузочная проверка
make demo         # пересоздать демо-данные
make roles        # создать демонстрационные роли доступа
make down         # остановить контейнеры, данные сохраняются
make reset        # удалить volume с данными и запустить всё заново
```

Тесты также можно запускать прямо в GUI: вкладка **«Тесты»** в шапке.
Тесты выполняются в отдельной БД `temporal_tests`, поэтому демо-данные не
затрагиваются.

При обновлении со старой версии Compose, где `pg_cron` ещё не был установлен,
расширение создастся автоматически при следующем `docker compose up`: для этого
в compose есть одноразовый сервис `cron-init`.

Порты и пароль можно изменить через `.env` (пример — `.env.example`):

```bash
cp .env.example .env
```

Пароль задаётся при первой инициализации БД. Если изменить его после первого
запуска, нужен `make reset` (он удаляет данные) либо ручная смена пароля в
PostgreSQL.

Если порт `5432` или `5000` уже занят, задайте другие значения в `.env`.
Если контейнер с именем `my_postgres` уже существует, удалите его
(`docker rm -f my_postgres`) или измените `container_name` в compose-файле.

## Ручной запуск (без Compose)

По умолчанию используется Docker-контейнер `my_postgres`.

```bash
# установить модуль
./scripts/run_sql.sh sql/01_module.sql

# создать демо-данные
./scripts/run_sql.sh sql/02_demo.sql

# опционально: установить модуль политик хранения
./scripts/run_sql.sh sql/04_retention.sql

# запустить тесты (включая тесты политик хранения)
./scripts/run_tests.sh

# проверка конкурентных обновлений
./scripts/test_concurrency.sh

# нагрузочная проверка (создаёт схему bench)
./scripts/run_sql.sh sql/06_benchmark.sql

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

## Веб-интерфейс

GUI работает на `http://127.0.0.1:5000` и умеет:

- переключаться между версионируемыми таблицами через выпадающий список в шапке;
- показывать текущие строки, архив, состояние на момент времени и версии за интервал;
- добавлять, изменять и удалять строки (все изменения автоматически попадают в историю);
- показывать **ленту изменений**: столбцы по дням и статистику архива;
- показывать **визуальную шкалу версий** одной записи: ширина сегмента
  пропорциональна времени жизни версии, а под таблицей видно, какие поля
  изменились;
- откатывать запись к предыдущему состоянию кнопкой «Откатить сюда»;
- показывать **роли и доступ**: что разрешено `demo_reader`, `demo_writer`,
  `demo_admin` и суперадминистратору; проверки выполняются в транзакции
  `SET LOCAL ROLE` с `ROLLBACK`, данные не меняются;
- задавать политику хранения и запускать очистку вручную;
- запускать функциональные тесты, тесты политики хранения и нагрузочную
  проверку кнопкой на вкладке **«Тесты»**.

При изменении строки через GUI старая версия записывается в историю тем же
триггером, что и при обычном `UPDATE`. Удаление через GUI — это `DELETE`,
поэтому удалённая версия тоже остаётся в архиве.

## Политика хранения (опционально)

Очистка устаревших версий подключается отдельным скриптом:

```bash
./scripts/run_sql.sh sql/04_retention.sql
```

Политика задаёт срок хранения завершённых версий. Удаляются только строки
истории, у которых `valid_to < now() - срок`; текущие строки и версии внутри
окна хранения не затрагиваются. Очистка выполняется пакетами, чтобы не держать
длинную блокировку на большой таблице истории.

```sql
-- хранить завершённые версии 90 дней
SELECT versioning.set_retention('public', 'orders', interval '90 days');

-- ручная очистка по сохранённой политике
SELECT versioning.purge_history('public', 'orders');

-- все политики и статистика
SELECT * FROM versioning.retention_status();

-- очистка по всем политикам
SELECT * FROM versioning.purge_all();

-- удалить политику
SELECT versioning.remove_retention('public', 'orders');
```

Автоматический запуск выполняется через `pg_cron`. В Docker Compose `pg_cron`
уже установлен и загружен, поэтому достаточно вызвать `schedule_retention`.
Для ручной установки без Compose расширение должно быть установлено и загружено
через `shared_preload_libraries`:

```sql
CREATE EXTENSION IF NOT EXISTS pg_cron;

-- каждый день в 03:00 очищать версии старше 90 дней
SELECT versioning.schedule_retention(
    'public', 'orders', '0 3 * * *', interval '90 days');

-- снять расписание, сохранив политику
SELECT versioning.unschedule_retention('public', 'orders');
```

В GUI у каждой версионируемой таблицы есть вкладка «Хранение»: там можно
задать срок, размер пакета и расписание, а также запустить очистку вручную.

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

Служебные функции (`enable_versioning`, `rollback_to`, функции очистки)
выполняются с правами владельца модуля и по умолчанию закрыты от `PUBLIC`.
Прикладным ролям выдаются только нужные им права на чтение и временные
функции. Единственное штатное удаление из истории — `versioning.purge_history()`
(выполняется как `SECURITY DEFINER` и доступно только администратору). Удаление
старых версий необратимо, поэтому срок хранения должен быть согласован с
требованиями к аудиту.

## Ограничения

- У таблицы должен быть первичный ключ.
- Для защиты от пересечения периодов используется ограничение `EXCLUDE` (`btree_gist`).
- Временные метки берутся через `clock_timestamp()` (системное время).
- Политика хранения подключается отдельным скриптом. В Docker Compose `pg_cron`
  уже включён; вне Compose его нужно установить отдельно (расширение не входит
  в стандартную поставку PostgreSQL).
- Тесты в GUI выполняются в БД `temporal_tests`. `pg_cron` устанавливается только
  в основную БД `postgres` (так устроено расширение), поэтому в тестовой БД
  ветка планировщика пропускается; ручное расписание проверяется в основной БД.
- `TRUNCATE` основной таблицы не перехватывается; для архивирования удалений
  используйте `DELETE`.
- Таблица истории создаётся по структуре основной таблицы на момент включения.
  После добавления столбцов в основную таблицу историю нужно мигрировать вручную.
- Это учебная версия: нет отключения версионирования.
