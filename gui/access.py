"""Демонстрация ролей и проверка прав доступа."""

from __future__ import annotations

import json
from datetime import datetime, timedelta, timezone

import psycopg
from flask import current_app
from psycopg import sql

ROLE_CARDS = [
    {
        "name": "demo_reader",
        "title": "Читатель",
        "description": "Только просмотр текущих данных, истории и временных функций.",
    },
    {
        "name": "demo_writer",
        "title": "Приложение",
        "description": "Может менять текущие данные, но не историю и служебные функции.",
    },
    {
        "name": "demo_admin",
        "title": "Администратор",
        "description": "Полный доступ к демо-схеме и служебным функциям versioning.",
    },
    {
        "name": "postgres",
        "title": "Суперадминистратор БД",
        "description": "Суперпользователь PostgreSQL.",
    },
]

ACTIONS = [
    ("select_main", "Прочитать текущие данные"),
    ("select_history", "Прочитать архив"),
    ("select_versions", "Прочитать объединённое представление"),
    ("exec_as_of", "Вызвать AS OF"),
    ("exec_between", "Вызвать BETWEEN"),
    ("update_main", "Изменить текущую строку"),
    ("delete_main", "Удалить текущую строку"),
    ("update_history", "Изменить архив напрямую"),
    ("rollback_to", "Откатить строку"),
    ("enable_versioning", "Включить версионирование"),
]


def _ident(name: str) -> str:
    """Кавычки для имени объекта в тексте, который принимает regclass/function."""
    return '"' + name.replace('"', '""') + '"'


def _regclass(schema: str, table: str) -> str:
    return _ident(schema) + "." + _ident(table)


def _function(schema: str, name: str, args: str = "") -> str:
    return _regclass(schema, name) + "(" + args + ")"


def _connect(autocommit: bool = True):
    cfg = current_app.config
    return psycopg.connect(
        host=cfg["PGHOST"],
        port=cfg["PGPORT"],
        dbname=cfg["PGDATABASE"],
        user=cfg["PGUSER"],
        password=cfg["PGPASSWORD"],
        autocommit=autocommit,
    )


def role_cards() -> list[dict]:
    names = [card["name"] for card in ROLE_CARDS]
    existing = set()
    superusers = set()
    conn = None
    try:
        conn = _connect()
        rows = conn.execute(
            "SELECT rolname, rolsuper FROM pg_roles WHERE rolname = ANY(%s)",
            (names,),
        ).fetchall()
        existing = {row[0] for row in rows}
        superusers = {row[0] for row in rows if row[1]}
    except psycopg.Error:
        pass
    finally:
        if conn is not None:
            conn.close()

    cards = []
    for card in ROLE_CARDS:
        item = dict(card)
        item["exists"] = card["name"] in existing
        item["superuser"] = card["name"] in superusers
        cards.append(item)
    return cards


def _scalar(statement: str, params) -> bool:
    conn = _connect()
    try:
        return conn.execute(statement, params).fetchone()[0]
    finally:
        conn.close()


def _has_schema(role: str, schema: str, privilege: str = "USAGE") -> bool:
    return bool(_scalar(
        "SELECT has_schema_privilege(%s, %s, %s)", (role, schema, privilege)
    ))


def _has_table(role: str, relation: str, privilege: str) -> bool:
    return bool(_scalar(
        "SELECT has_table_privilege(%s, %s, %s)", (role, relation, privilege)
    ))


def _has_function(role: str, function: str, privilege: str = "EXECUTE") -> bool:
    return bool(_scalar(
        "SELECT has_function_privilege(%s, %s, %s)", (role, function, privilege)
    ))


def _check(label: str, allowed: bool, hint: str = "") -> dict:
    return {"label": label, "allowed": bool(allowed), "hint": hint}


def privilege_matrix(role: str, schema: str, table: str) -> list[dict]:
    relation = _regclass(schema, table)
    history = _regclass(schema, table + "_history")
    versions = _regclass(schema, table + "_versions")
    as_of = _function(schema, table + "_as_of", "timestamptz")
    between = _function(schema, table + "_between", "timestamptz, timestamptz")

    enable = _function("versioning", "enable_versioning", "text, text")
    rollback = _function("versioning", "rollback_to", "text, text, jsonb, timestamptz")
    purge = _function("versioning", "purge_history", "text, text, interval, integer")

    return [
        _check("USAGE на схему", _has_schema(role, schema), "доступ к объектам схемы"),
        _check("SELECT: текущие данные", _has_table(role, relation, "SELECT")),
        _check("INSERT: текущие данные", _has_table(role, relation, "INSERT")),
        _check("UPDATE: текущие данные", _has_table(role, relation, "UPDATE")),
        _check("DELETE: текущие данные", _has_table(role, relation, "DELETE")),
        _check("SELECT: архив", _has_table(role, history, "SELECT")),
        _check(
            "INSERT: архив напрямую",
            _has_table(role, history, "INSERT"),
            "у обычных ролей отозвано",
        ),
        _check(
            "UPDATE: архив напрямую",
            _has_table(role, history, "UPDATE"),
            "у обычных ролей отозвано",
        ),
        _check(
            "DELETE: архив напрямую",
            _has_table(role, history, "DELETE"),
            "у обычных ролей отозвано",
        ),
        _check("SELECT: versions", _has_table(role, versions, "SELECT")),
        _check("EXECUTE: as_of", _has_function(role, as_of)),
        _check("EXECUTE: between", _has_function(role, between)),
        _check(
            "EXECUTE: rollback_to",
            _has_function(role, rollback),
            "откат делает SECURITY DEFINER-функция, но доступ к ней отдельный",
        ),
        _check("EXECUTE: enable_versioning", _has_function(role, enable)),
        _check("EXECUTE: purge_history", _has_function(role, purge)),
    ]


def _where(pk_columns: list[str], pk_values: dict | None):
    parts = []
    params = []
    for column in pk_columns:
        parts.append(sql.SQL("{} = %s").format(sql.Identifier(column)))
        params.append((pk_values or {}).get(column))
    if not parts:
        return sql.SQL(" WHERE false"), params
    return sql.SQL(" WHERE ") + sql.SQL(" AND ").join(parts), params


def _build_action(
    action: str,
    schema: str,
    table: str,
    pk_columns: list[str],
    pk_values: dict,
    update_column: str,
):
    relation = sql.Identifier(schema, table)
    history = sql.Identifier(schema, table + "_history")
    versions = sql.Identifier(schema, table + "_versions")
    as_of = sql.Identifier(schema, table + "_as_of")
    between = sql.Identifier(schema, table + "_between")
    now = datetime.now(timezone.utc)
    where, where_params = _where(pk_columns, pk_values)

    if action == "select_main":
        return sql.SQL("SELECT 1 FROM {} LIMIT 1").format(relation), []
    if action == "select_history":
        return sql.SQL("SELECT 1 FROM {} LIMIT 1").format(history), []
    if action == "select_versions":
        return sql.SQL("SELECT 1 FROM {} LIMIT 1").format(versions), []
    if action == "exec_as_of":
        return sql.SQL("SELECT * FROM {}(%s) LIMIT 1").format(as_of), [now]
    if action == "exec_between":
        return (
            sql.SQL("SELECT * FROM {}(%s, %s) LIMIT 1").format(between),
            [now - timedelta(hours=1), now + timedelta(hours=1)],
        )
    if action == "update_main":
        return (
            sql.SQL("UPDATE {} SET {} = {}").format(
                relation,
                sql.Identifier(update_column),
                sql.Identifier(update_column),
            )
            + where,
            where_params,
        )
    if action == "delete_main":
        return sql.SQL("DELETE FROM {}").format(relation) + where, where_params
    if action == "update_history":
        return sql.SQL("UPDATE {} SET valid_to = valid_to WHERE false").format(history), []
    if action == "rollback_to":
        pk_json = json.dumps(pk_values or {}, ensure_ascii=False, default=str)
        return (
            sql.SQL("SELECT versioning.rollback_to(%s, %s, %s::jsonb, %s)"),
            [schema, table, pk_json, now],
        )
    if action == "enable_versioning":
        return sql.SQL("SELECT versioning.enable_versioning(%s, %s)"), [schema, table]

    raise ValueError(f"Неизвестное действие: {action}")


def attempt(
    role: str,
    action: str,
    schema: str,
    table: str,
    pk_columns: list[str],
    pk_values: dict,
    update_column: str,
) -> dict:
    """Пробует действие от имени роли; всегда откатывает транзакцию."""
    labels = dict(ACTIONS)
    label = labels.get(action, action)
    conn = _connect(autocommit=False)
    try:
        conn.execute(sql.SQL("SET LOCAL ROLE {}").format(sql.Identifier(role)))
        statement, params = _build_action(
            action, schema, table, pk_columns, pk_values, update_column
        )
        conn.execute(statement, params)
        conn.rollback()
        return {
            "label": label,
            "status": "allowed",
            "allowed": True,
            "message": "Разрешено. После проверки транзакция откачена.",
        }
    except psycopg.Error as exc:
        conn.rollback()
        message = (exc.diag.message_primary or str(exc)).strip()
        denied = exc.sqlstate == "42501"

        if not denied and action in {"enable_versioning", "rollback_to"}:
            return {
                "label": label,
                "status": "allowed",
                "allowed": True,
                "message": f"Функция доступна, но операция не прошла по другой причине: {message}",
            }

        return {
            "label": label,
            "status": "denied" if denied else "error",
            "allowed": False,
            "message": message or "Ошибка PostgreSQL",
        }
    except Exception as exc:
        conn.rollback()
        return {
            "label": label,
            "status": "error",
            "allowed": False,
            "message": str(exc),
        }
    finally:
        conn.close()


def run_checks(
    role: str,
    schema: str,
    table: str,
    pk_columns: list[str],
    pk_values: dict,
    update_column: str,
) -> list[dict]:
    return [
        attempt(role, action, schema, table, pk_columns, pk_values, update_column)
        for action, _label in ACTIONS
    ]
