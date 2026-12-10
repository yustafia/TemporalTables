"""Запуск SQL-тестов из веб-интерфейса.

Тесты выполняются клиентом ``psql`` в отдельной базе (по умолчанию
``temporal_tests``), поэтому демонстрационные данные не затрагиваются.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import time
from pathlib import Path

import psycopg
from psycopg import sql

ROOT = Path(__file__).resolve().parent.parent


class TestRunnerError(Exception):
    """Ошибка запуска тестов, которую можно показать пользователю."""


SUITES: dict[str, dict] = {
    "functional": {
        "title": "Функциональные тесты",
        "description": "Модуль версионирования, триггеры, AS OF/BETWEEN, защита истории.",
        "files": ["sql/01_module.sql", "sql/03_tests.sql"],
    },
    "retention": {
        "title": "Тесты политики хранения",
        "description": "Политики, пакетная очистка, права и расписание pg_cron.",
        "files": [
            "sql/01_module.sql",
            "sql/04_retention.sql",
            "sql/05_tests_retention.sql",
        ],
    },
    "benchmark": {
        "title": "Нагрузочная проверка",
        "description": "INSERT/UPDATE, планы AS OF/BETWEEN и размер архива.",
        "files": ["sql/01_module.sql", "sql/06_benchmark.sql"],
    },
    "all": {
        "title": "Все тесты",
        "description": "Функциональные тесты и тесты политики хранения подряд.",
        "files": [
            "sql/01_module.sql",
            "sql/03_tests.sql",
            "sql/04_retention.sql",
            "sql/05_tests_retention.sql",
        ],
    },
}


def _clip(text: str, limit: int = 40000) -> str:
    """Оставляет начало и конец вывода, чтобы ошибки не терялись."""
    if len(text) <= limit:
        return text
    head = text[:2000]
    tail = text[-(limit - 2000):]
    return f"{head}\n… вывод обрезан …\n{tail}"


def _psql_bin() -> str:
    explicit = os.getenv("PSQL_BIN")
    if explicit:
        return explicit
    found = shutil.which("psql")
    if not found:
        raise TestRunnerError(
            "Не найден psql. Установите postgresql-client или задайте PSQL_BIN."
        )
    return found


def _ensure_test_db(cfg) -> str:
    dbname = cfg.get("PGTESTDATABASE", "temporal_tests")
    try:
        conn = psycopg.connect(
            host=cfg["PGHOST"],
            port=cfg["PGPORT"],
            dbname=cfg["PGDATABASE"],
            user=cfg["PGUSER"],
            password=cfg["PGPASSWORD"],
            autocommit=True,
        )
    except psycopg.Error as exc:
        raise TestRunnerError(f"Не удалось подключиться к PostgreSQL: {exc}") from exc

    try:
        exists = conn.execute(
            "SELECT 1 FROM pg_database WHERE datname = %s", (dbname,)
        ).fetchone()
        if not exists:
            conn.execute(
                sql.SQL("CREATE DATABASE {}").format(sql.Identifier(dbname))
            )
    finally:
        conn.close()
    return dbname


def _run_file(psql: str, path: Path, env: dict, timeout: int) -> dict:
    started = time.monotonic()
    try:
        proc = subprocess.run(
            [
                psql,
                "-X",
                "-v", "ON_ERROR_STOP=1",
                "-P", "pager=off",
                "-f", str(path),
            ],
            capture_output=True,
            text=True,
            timeout=timeout,
            env=env,
        )
        output = (proc.stdout or "") + (proc.stderr or "")
        ok = proc.returncode == 0
        error = "" if ok else f"psql завершился с кодом {proc.returncode}"
    except subprocess.TimeoutExpired as exc:
        output = (exc.stdout or "") + (exc.stderr or "")
        if isinstance(output, bytes):
            output = output.decode(errors="replace")
        ok = False
        error = f"Превышено время выполнения ({timeout} с)"
    except OSError as exc:
        output = ""
        ok = False
        error = f"Не удалось запустить psql: {exc}"

    output = _clip(output)
    return {
        "file": path.name,
        "ok": ok,
        "error": error,
        "duration": round(time.monotonic() - started, 3),
        "output": output,
        "ok_count": output.count("OK:"),
        "fail_count": output.count("FAIL:"),
    }


def run_suite(name: str, cfg) -> dict:
    suite = SUITES.get(name)
    if suite is None:
        raise TestRunnerError(f"Неизвестный набор тестов: {name}")

    psql = _psql_bin()
    dbname = _ensure_test_db(cfg)
    env = os.environ.copy()
    env.update(
        PGHOST=str(cfg["PGHOST"]),
        PGPORT=str(cfg["PGPORT"]),
        PGDATABASE=dbname,
        PGUSER=str(cfg["PGUSER"]),
        PGPASSWORD=str(cfg["PGPASSWORD"]),
    )

    started = time.monotonic()
    steps = []
    ok = True
    for relative in suite["files"]:
        path = ROOT / relative
        if not path.exists():
            steps.append({
                "file": relative,
                "ok": False,
                "error": "Файл не найден",
                "duration": 0,
                "output": "",
                "ok_count": 0,
                "fail_count": 0,
            })
            ok = False
            break

        step = _run_file(psql, path, env, timeout=300)
        steps.append(step)
        if not step["ok"]:
            ok = False
            break

    return {
        "suite": name,
        "title": suite["title"],
        "description": suite["description"],
        "database": dbname,
        "ok": ok,
        "duration": round(time.monotonic() - started, 3),
        "steps": steps,
        "ok_count": sum(s["ok_count"] for s in steps),
        "fail_count": sum(s["fail_count"] for s in steps),
    }


def suite_cards() -> list[dict]:
    return [
        {
            "name": name,
            "title": suite["title"],
            "description": suite["description"],
            "files": suite["files"],
        }
        for name, suite in SUITES.items()
    ]
