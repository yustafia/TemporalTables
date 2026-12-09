"""Запросы GUI к PostgreSQL."""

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
    row["columns"] = query(
        """
        SELECT column_name AS name, data_type AS type
          FROM information_schema.columns
         WHERE table_schema = %s AND table_name = %s
         ORDER BY ordinal_position
        """,
        (schema, table),
    ).fetchall()
    row["is_versioned"] = is_versioned(schema, table)
    return row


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


def enable_versioning(schema: str, table: str):
    query("SELECT versioning.enable_versioning(%s, %s)", (schema, table))
