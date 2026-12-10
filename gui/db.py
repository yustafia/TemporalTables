"""Запросы GUI к PostgreSQL."""

import json
from datetime import date, timedelta
from typing import Any

import psycopg
from flask import current_app, g
from psycopg import sql
from psycopg.rows import dict_row


class GuiError(Exception):
    """Ошибка, которую можно показать пользователю."""


def get_conn():
    """Одно соединение на HTTP-запрос."""
    if "db_conn" not in g:
        cfg = current_app.config
        try:
            g.db_conn = psycopg.connect(
                host=cfg["PGHOST"],
                port=cfg["PGPORT"],
                dbname=cfg["PGDATABASE"],
                user=cfg["PGUSER"],
                password=cfg["PGPASSWORD"],
                row_factory=dict_row,
                autocommit=True,
            )
        except psycopg.Error as exc:
            raise GuiError(f"Не удалось подключиться к PostgreSQL: {exc}") from exc
    return g.db_conn


def close_conn(exc=None):
    conn = g.pop("db_conn", None)
    if conn is not None:
        conn.close()


def query(statement: Any, params: Any = None):
    try:
        return get_conn().execute(statement, params)
    except psycopg.Error as exc:
        raise GuiError(str(exc).strip() or "Ошибка запроса") from exc


def primary_keys(schema: str, table: str) -> list[str]:
    rows = query(
        """
        SELECT k.column_name
          FROM information_schema.table_constraints tc
          JOIN information_schema.key_column_usage k
            ON k.constraint_schema = tc.constraint_schema
           AND k.constraint_name = tc.constraint_name
         WHERE tc.constraint_type = 'PRIMARY KEY'
           AND tc.table_schema = %s
           AND tc.table_name = %s
         ORDER BY k.ordinal_position
        """,
        (schema, table),
    ).fetchall()
    return [row["column_name"] for row in rows]


def is_versioned(schema: str, table: str) -> bool:
    row = query(
        """
        SELECT EXISTS (
            SELECT 1 FROM information_schema.views
             WHERE table_schema = %s AND table_name = %s
        ) AS ok
        """,
        (schema, table + "_versions"),
    ).fetchone()
    return bool(row and row["ok"])


def list_tables() -> list[dict]:
    rows = query(
        """
        SELECT table_schema AS schema_name, table_name
          FROM information_schema.tables
         WHERE table_type = 'BASE TABLE'
           AND table_schema NOT IN ('pg_catalog', 'information_schema', 'versioning')
           AND table_schema NOT LIKE 'pg\\_%'
         ORDER BY table_schema, table_name
        """
    ).fetchall()

    for row in rows:
        schema, table = row["schema_name"], row["table_name"]
        row["pk_columns"] = primary_keys(schema, table)
        row["has_pk"] = bool(row["pk_columns"])
        row["is_versioned"] = is_versioned(schema, table)
        row["is_history"] = (
            table.endswith("_history")
            and is_versioned(schema, table.removesuffix("_history"))
        )
    return rows


def get_table(schema: str, table: str) -> dict:
    row = query(
        """
        SELECT table_schema AS schema_name, table_name
          FROM information_schema.tables
         WHERE table_type = 'BASE TABLE'
           AND table_schema = %s AND table_name = %s
        """,
        (schema, table),
    ).fetchone()
    if row is None:
        raise GuiError(f"Таблица {schema}.{table} не найдена")

    row["pk_columns"] = primary_keys(schema, table)
    row["has_pk"] = bool(row["pk_columns"])
    row["columns"] = query(
        """
        SELECT column_name AS name,
               data_type AS type,
               udt_name,
               (is_nullable = 'YES') AS nullable,
               column_default AS default_value,
               (is_identity = 'YES') AS is_identity,
               (is_generated = 'YES') AS is_generated,
               character_maximum_length AS max_length,
               ordinal_position
          FROM information_schema.columns
         WHERE table_schema = %s AND table_name = %s
         ORDER BY ordinal_position
        """,
        (schema, table),
    ).fetchall()
    row["is_versioned"] = is_versioned(schema, table)
    row["is_history"] = (
        table.endswith("_history")
        and is_versioned(schema, table.removesuffix("_history"))
    )
    return row


def editable_columns(info: dict) -> list[dict]:
    """Столбцы, которые можно менять через GUI.

    Служебный ``valid_from``, identity- и generated-столбцы не редактируются.
    """
    return [
        column
        for column in info["columns"]
        if column["name"] != "valid_from"
        and not column["is_identity"]
        and not column["is_generated"]
    ]



def _where(pk_columns: list[str], values: dict[str, str] | None):
    """WHERE по заполненным полям первичного ключа."""
    parts, params = [], []
    for column in pk_columns:
        value = (values or {}).get(column)
        if value:
            parts.append(sql.SQL("{} = %s").format(sql.Identifier(column)))
            params.append(value)
    if not parts:
        return sql.SQL(""), params
    return sql.SQL(" WHERE ") + sql.SQL(" AND ").join(parts), params


def fetch_current(schema: str, table: str, pk_columns: list[str],
                  pk_values: dict[str, str] | None, limit: int):
    relation = sql.Identifier(schema, table)
    where, params = _where(pk_columns, pk_values)

    total = query(
        sql.SQL("SELECT count(*) AS total FROM {}").format(relation) + where,
        params,
    ).fetchone()["total"]

    # Сортировка по PK, чтобы строки шли в стабильном порядке
    order = sql.SQL("")
    if pk_columns:
        order = sql.SQL(" ORDER BY ") + sql.SQL(", ").join(
            sql.Identifier(c) for c in pk_columns
        )

    rows = query(
        sql.SQL("SELECT * FROM {}").format(relation)
        + where + order + sql.SQL(" LIMIT %s"),
        [*params, limit],
    ).fetchall()
    return rows, total


def fetch_history(schema: str, table: str, pk_columns: list[str],
                  pk_values: dict[str, str] | None, limit: int):
    relation = sql.Identifier(schema, table + "_history")
    where, params = _where(pk_columns, pk_values)

    total = query(
        sql.SQL("SELECT count(*) AS total FROM {}").format(relation) + where,
        params,
    ).fetchone()["total"]

    # Сначала самые свежие архивные версии
    order = sql.SQL(" ORDER BY valid_from DESC")
    if pk_columns:
        order += sql.SQL(", ") + sql.SQL(", ").join(
            sql.Identifier(c) for c in pk_columns
        )

    rows = query(
        sql.SQL("SELECT * FROM {}").format(relation)
        + where + order + sql.SQL(" LIMIT %s"),
        [*params, limit],
    ).fetchall()
    return rows, total


def fetch_as_of(schema: str, table: str, at: Any, pk_columns: list[str],
                pk_values: dict[str, str] | None, limit: int):
    function = sql.Identifier(schema, table + "_as_of")
    where, params = _where(pk_columns, pk_values)

    total = query(
        sql.SQL("SELECT count(*) AS total FROM {}(%s) AS v").format(function)
        + where,
        [at, *params],
    ).fetchone()["total"]

    order = sql.SQL(" ORDER BY ")
    if pk_columns:
        order += sql.SQL(", ").join(
            sql.Identifier("v", c) for c in pk_columns
        ) + sql.SQL(", v.valid_from")
    else:
        order += sql.SQL("v.valid_from")

    rows = query(
        sql.SQL("SELECT * FROM {}(%s) AS v").format(function)
        + where + order + sql.SQL(" LIMIT %s"),
        [at, *params, limit],
    ).fetchall()
    return rows, total


def fetch_between(schema: str, table: str, start: Any, end: Any,
                  pk_columns: list[str], pk_values: dict[str, str] | None,
                  limit: int):
    function = sql.Identifier(schema, table + "_between")
    where, params = _where(pk_columns, pk_values)

    total = query(
        sql.SQL("SELECT count(*) AS total FROM {}(%s, %s) AS v").format(function)
        + where,
        [start, end, *params],
    ).fetchone()["total"]

    order = sql.SQL(" ORDER BY ")
    if pk_columns:
        order += sql.SQL(", ").join(
            sql.Identifier("v", c) for c in pk_columns
        ) + sql.SQL(", v.valid_from")
    else:
        order += sql.SQL("v.valid_from")

    rows = query(
        sql.SQL("SELECT * FROM {}(%s, %s) AS v").format(function)
        + where + order + sql.SQL(" LIMIT %s"),
        [start, end, *params, limit],
    ).fetchall()
    return rows, total


def fetch_versions(schema: str, table: str, pk_columns: list[str],
                   pk_values: dict[str, str]) -> list[dict]:
    view = sql.Identifier(schema, table + "_versions")
    where, params = _where(pk_columns, pk_values)
    if not where:
        raise GuiError("Не заданы значения первичного ключа")

    return query(
        sql.SQL("SELECT * FROM {}").format(view)
        + where + sql.SQL(" ORDER BY valid_from"),
        params,
    ).fetchall()


def fetch_current_row(schema: str, table: str, pk_columns: list[str],
                      pk_values: dict[str, str]) -> dict:
    relation = sql.Identifier(schema, table)
    where, params = _where(pk_columns, pk_values)
    if not where or len(pk_values) != len(pk_columns):
        raise GuiError("Нужно указать все поля первичного ключа")

    row = query(
        sql.SQL("SELECT * FROM {}").format(relation) + where,
        params,
    ).fetchone()
    if row is None:
        raise GuiError("Строка не найдена")
    return row


def insert_row(schema: str, table: str, values: dict[str, Any]):
    if not values:
        raise GuiError("Нет значений для добавления")

    relation = sql.Identifier(schema, table)
    columns = list(values)
    query(
        sql.SQL("INSERT INTO {} ({}) VALUES ({})").format(
            relation,
            sql.SQL(", ").join(sql.Identifier(c) for c in columns),
            sql.SQL(", ").join(sql.SQL("%s") for _ in columns),
        ),
        [values[c] for c in columns],
    )


def update_row(schema: str, table: str, pk_columns: list[str],
               pk_values: dict[str, str], values: dict[str, Any]) -> int:
    if not values:
        raise GuiError("Нет изменений: заполните хотя бы одно поле")

    relation = sql.Identifier(schema, table)
    where, where_params = _where(pk_columns, pk_values)
    if not where or len(pk_values) != len(pk_columns):
        raise GuiError("Нужно указать все поля первичного ключа")

    cursor = query(
        sql.SQL("UPDATE {} SET {}").format(
            relation,
            sql.SQL(", ").join(
                sql.SQL("{} = %s").format(sql.Identifier(c)) for c in values
            ),
        ) + where,
        [*values.values(), *where_params],
    )
    if cursor.rowcount == 0:
        raise GuiError("Строка не найдена или значения не изменились")
    return cursor.rowcount


def delete_row(schema: str, table: str, pk_columns: list[str],
               pk_values: dict[str, str]) -> int:
    relation = sql.Identifier(schema, table)
    where, params = _where(pk_columns, pk_values)
    if not where or len(pk_values) != len(pk_columns):
        raise GuiError("Нужно указать все поля первичного ключа")

    cursor = query(
        sql.SQL("DELETE FROM {}").format(relation) + where,
        params,
    )
    if cursor.rowcount == 0:
        raise GuiError("Строка не найдена")
    return cursor.rowcount


def table_stats(schema: str, table: str) -> dict:
    """Количество строк, объём и границы архива."""
    current = query(
        sql.SQL("SELECT count(*) AS total FROM {}").format(
            sql.Identifier(schema, table)
        )
    ).fetchone()["total"]

    history_relation = sql.Identifier(schema, table + "_history")
    history = query(
        sql.SQL(
            "SELECT count(*) AS total, "
            "       min(valid_from) AS oldest, "
            "       max(valid_to) AS newest, "
            "       pg_total_relation_size(to_regclass(format('%%I.%%I', %s::text, %s::text))) AS size_bytes "
            "  FROM {}"
        ).format(history_relation),
        (schema, table + "_history"),
    ).fetchone()

    return {
        "current_rows": current,
        "history_rows": history["total"],
        "oldest": history["oldest"],
        "newest": history["newest"],
        "size_bytes": history["size_bytes"],
    }


def table_activity(schema: str, table: str, days: int = 30) -> list[dict]:
    """Сколько версий попало в архив по дням за последние ``days`` дней."""
    rows = query(
        sql.SQL(
            "SELECT (valid_to AT TIME ZONE 'UTC')::date AS day, "
            "       count(*) AS changes "
            "  FROM {} "
            " WHERE valid_to >= now() - make_interval(days => %s) "
            " GROUP BY 1 ORDER BY 1"
        ).format(sql.Identifier(schema, table + "_history")),
        (days,),
    ).fetchall()
    counts = {row["day"]: row["changes"] for row in rows}
    today = date.today()
    start = today - timedelta(days=days - 1)
    return [
        {"day": start + timedelta(days=i),
         "count": counts.get(start + timedelta(days=i), 0)}
        for i in range(days)
    ]



def enable_versioning(schema: str, table: str):
    query("SELECT versioning.enable_versioning(%s, %s)", (schema, table))


def rollback_to(schema: str, table: str, pk_values: dict[str, str],
                at) -> None:
    """Откатывает строку к состоянию, актуальному на момент ``at``."""
    query(
        "SELECT versioning.rollback_to(%s, %s, %s::jsonb, %s)",
        (schema, table, json.dumps(pk_values, ensure_ascii=False), at),
    )


# --- Политика хранения истории (опциональный модуль sql/04_retention.sql) ---

def retention_available() -> bool:
    row = query(
        "SELECT to_regprocedure('versioning.retention_status()') IS NOT NULL AS ok"
    ).fetchone()
    return bool(row and row["ok"])


def retention_status(schema: str, table: str) -> dict | None:
    if not retention_available():
        raise GuiError(
            "Модуль политики хранения не установлен. "
            "Выполните ./scripts/run_sql.sh sql/04_retention.sql"
        )
    return query(
        """
        SELECT * FROM versioning.retention_status()
         WHERE schema_name = %s AND table_name = %s
        """,
        (schema, table),
    ).fetchone()


def set_retention(schema: str, table: str, days: int,
                  batch_size: int = 10000,
                  cron_schedule: str | None = None):
    if days <= 0:
        raise GuiError("Срок хранения должен быть больше нуля")
    if batch_size <= 0:
        raise GuiError("Размер пакета должен быть больше нуля")

    interval = timedelta(days=days)
    if cron_schedule:
        query(
            "SELECT versioning.schedule_retention(%s, %s, %s, %s, %s)",
            (schema, table, cron_schedule, interval, batch_size),
        )
    else:
        query(
            "SELECT versioning.set_retention(%s, %s, %s, %s)",
            (schema, table, interval, batch_size),
        )


def remove_retention(schema: str, table: str):
    query("SELECT versioning.remove_retention(%s, %s)", (schema, table))


def purge_history(schema: str, table: str) -> int:
    row = query(
        "SELECT versioning.purge_history(%s, %s) AS deleted",
        (schema, table),
    ).fetchone()
    return int(row["deleted"] or 0)
