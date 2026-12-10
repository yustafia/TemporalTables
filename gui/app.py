"""Простой веб-интерфейс для модуля версионирования PostgreSQL."""

import os
from datetime import datetime, timedelta, timezone

from flask import Flask, flash, redirect, render_template, request, url_for

if __package__:
    from . import access, db, tests_runner
else:
    import access
    import db
    import tests_runner

app = Flask(__name__)
app.config.update(
    SECRET_KEY="dev",
    PGHOST=os.getenv("PGHOST", "localhost"),
    PGPORT=int(os.getenv("PGPORT", "5432")),
    PGDATABASE=os.getenv("PGDATABASE", "postgres"),
    PGUSER=os.getenv("PGUSER", "postgres"),
    PGPASSWORD=os.getenv("PGPASSWORD", "password"),
    PGTESTDATABASE=os.getenv("PGTESTDATABASE", "temporal_tests"),
)
app.teardown_appcontext(db.close_conn)


def parse_dt(value, name):
    """Преобразует строку из datetime-local в timestamptz (UTC)."""
    if not value:
        raise db.GuiError(f"Нужно указать: {name}")
    try:
        dt = datetime.fromisoformat(value)
    except ValueError:
        raise db.GuiError(f"Неправильная дата: {value}")
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def fmt_dt(value):
    if value is None:
        return "NULL"
    if not isinstance(value, datetime):
        return str(value)
    if value.tzinfo is None:
        value = value.replace(tzinfo=timezone.utc)
    return value.astimezone(timezone.utc).strftime("%Y-%m-%d %H:%M:%S.%f")[:-3] + " UTC"


def fmt_cell(value):
    if value is None:
        return "NULL"
    if isinstance(value, datetime):
        return fmt_dt(value)
    return str(value)


def fmt_bytes(value):
    if value is None:
        return "—"
    try:
        size = float(value)
    except (TypeError, ValueError):
        return str(value)
    units = ("Б", "КБ", "МБ", "ГБ", "ТБ", "ПБ")
    index = 0
    while size >= 1024 and index < len(units) - 1:
        size /= 1024
        index += 1
    if index == 0:
        return f"{int(size)} {units[index]}"
    return f"{size:.1f} {units[index]}"


def fmt_interval(value):
    if value is None:
        return "—"
    if not isinstance(value, timedelta):
        return str(value)
    total = int(value.total_seconds())
    days, rest = divmod(total, 86400)
    hours, rest = divmod(rest, 3600)
    minutes = rest // 60
    parts = []
    if days:
        parts.append(f"{days} дн.")
    if hours:
        parts.append(f"{hours} ч.")
    if minutes and not days:
        parts.append(f"{minutes} мин.")
    return " ".join(parts) or f"{total} с"


app.jinja_env.filters["dt"] = fmt_dt
app.jinja_env.filters["cell"] = fmt_cell
app.jinja_env.filters["bytesize"] = fmt_bytes
app.jinja_env.filters["interval"] = fmt_interval


def parse_pk(pk_columns, source):
    """Собирает значения первичного ключа из request.args/request.form."""
    pk = {}
    for i, column in enumerate(pk_columns):
        value = str(source.get(f"pk_{i}", "")).strip()
        if value:
            pk[column] = value
    return pk


def collect_values(columns, form):
    """Поля формы: пустое значение пропускается, галочка NULL задаёт NULL."""
    values = {}
    for column in columns:
        name = column["name"]
        if form.get(f"null_{name}"):
            values[name] = None
            continue
        raw = form.get(f"col_{name}", "")
        if raw != "":
            values[name] = raw
    return values


def form_columns(info, include_pk):
    """Столбцы для формы добавления/изменения."""
    editable = db.editable_columns(info)
    if include_pk:
        return editable
    pk = set(info["pk_columns"])
    return [column for column in editable if column["name"] not in pk]


def build_timeline(versions, columns):
    """Готовит данные для визуальной шкалы версий одной записи."""
    if not versions:
        return []

    now = datetime.now(timezone.utc)
    starts = [v["valid_from"] for v in versions if v["valid_from"] is not None]
    if not starts:
        return []
    first = min(starts)
    last = max([v["valid_to"] or now for v in versions] + [now])
    total = max((last - first).total_seconds(), 1.0)

    palette = [
        "#4e79a7", "#59a14f", "#e15759", "#f28e2b", "#76b7b2",
        "#edc948", "#b07aa1", "#ff9da7", "#9c755f", "#bab0ac",
    ]
    skip = {"valid_from", "valid_to"}
    timeline = []
    previous = None

    for index, version in enumerate(versions):
        valid_from = version["valid_from"]
        valid_to = version["valid_to"]
        end = valid_to or now
        duration = max((end - valid_from).total_seconds(), 1.0)
        is_current = valid_to is None

        changes = []
        if previous is not None:
            for column in columns:
                name = column["name"]
                if name in skip:
                    continue
                old_value = previous.get(name)
                new_value = version.get(name)
                if old_value != new_value:
                    changes.append({
                        "name": name,
                        "old": old_value,
                        "new": new_value,
                    })

        timeline.append({
            "index": index + 1,
            "from": valid_from,
            "to": valid_to,
            "weight": max(duration / total * 100, 1.0),
            "current": is_current,
            "color": "#2e8b57" if is_current else palette[index % len(palette)],
            "changes": changes,
        })
        previous = version

    return timeline



@app.context_processor
def inject_navigation():
    try:
        tables = [t for t in db.list_tables() if t["is_versioned"]]
    except Exception:
        tables = []
    view_args = request.view_args or {}
    return {
        "nav_tables": tables,
        "nav_schema": view_args.get("schema"),
        "nav_table": view_args.get("table"),
    }


@app.get("/open")
def open_table():
    """Переход к таблице из выпадающего списка в шапке."""
    raw = request.args.get("table", "")
    if "." not in raw:
        return redirect(url_for("index"))
    schema, table = raw.split(".", 1)
    return redirect(url_for("table_view", schema=schema, table=table))


@app.get("/")
def index():
    tables = db.list_tables()
    versioned = [t for t in tables if t["is_versioned"]]
    available = [t for t in tables if (not t["is_versioned"]) and (not t["is_history"])]
    return render_template("index.html", versioned=versioned, available=available)


@app.get("/tests")
def tests_page():
    return render_template(
        "tests.html",
        suites=tests_runner.suite_cards(),
        result=None,
        test_database=app.config["PGTESTDATABASE"],
    )


@app.post("/tests/run/<suite>")
def tests_run(suite):
    try:
        result = tests_runner.run_suite(suite, app.config)
    except Exception as exc:
        result = {
            "suite": suite,
            "title": tests_runner.SUITES.get(suite, {}).get("title", suite),
            "description": "",
            "database": app.config["PGTESTDATABASE"],
            "ok": False,
            "duration": 0,
            "steps": [],
            "ok_count": 0,
            "fail_count": 0,
            "error": str(exc),
        }
    return render_template(
        "tests.html",
        suites=tests_runner.suite_cards(),
        result=result,
        test_database=app.config["PGTESTDATABASE"],
    )


# ---------- Роли и доступ ----------

def _sample_pk(info: dict) -> dict:
    pk_cols = info["pk_columns"]
    pk = {column: None for column in pk_cols}
    if not pk_cols:
        return pk
    schema = info["schema_name"]
    table = info["table_name"]
    try:
        rows, _ = db.fetch_current(schema, table, pk_cols, {}, 1)
        if rows:
            for column in pk_cols:
                pk[column] = rows[0].get(column)
    except Exception:
        pass
    return pk


def _update_column(info: dict) -> str:
    pk = set(info["pk_columns"])
    for column in info["columns"]:
        name = column["name"]
        if name in pk or name == "valid_from":
            continue
        if column["is_identity"] or column["is_generated"]:
            continue
        return name
    if info["pk_columns"]:
        return info["pk_columns"][0]
    return info["columns"][0]["name"]


def _render_access(role, schema, table, table_pair=None,
                   results=None, results_error=None):
    versioned = [t for t in db.list_tables() if t["is_versioned"]]
    roles = access.role_cards()

    if table_pair:
        if "." in table_pair:
            schema, table = table_pair.split(".", 1)
        else:
            schema, table = table_pair, ""

    if not schema or not table:
        if versioned:
            schema = schema or versioned[0]["schema_name"]
            table = table or versioned[0]["table_name"]
        else:
            schema, table = "", ""

    known_names = {card["name"] for card in roles}
    if not role:
        preferred = "demo_reader" if "demo_reader" in known_names else None
        role = preferred or "postgres"

    selected = next(
        (t for t in versioned
         if t["schema_name"] == schema and t["table_name"] == table),
        None,
    )

    matrix = []
    matrix_error = None
    if selected:
        try:
            matrix = access.privilege_matrix(role, schema, table)
        except Exception as exc:
            matrix_error = str(exc)

    role_title = next(
        (card["title"] for card in roles if card["name"] == role), role
    )
    return render_template(
        "access.html",
        versioned=versioned,
        roles=roles,
        role=role,
        role_title=role_title,
        schema=schema,
        table=table,
        table_pair=f"{schema}.{table}" if schema and table else "",
        selected=selected,
        matrix=matrix,
        matrix_error=matrix_error,
        results=results,
        results_error=results_error,
        actions=access.ACTIONS,
    )


@app.get("/access")
def access_page():
    return _render_access(
        request.args.get("role"),
        request.args.get("schema"),
        request.args.get("table"),
        table_pair=request.args.get("table_pair"),
    )


@app.post("/access/check")
def access_check():
    role = request.form.get("role", "demo_reader").strip()
    schema = request.form.get("schema", "").strip()
    table = request.form.get("table", "").strip()
    results = None
    results_error = None
    try:
        info = db.get_table(schema, table)
        pk_values = _sample_pk(info)
        results = access.run_checks(
            role,
            schema,
            table,
            info["pk_columns"],
            pk_values,
            _update_column(info),
        )
    except Exception as exc:
        results_error = str(exc)

    return _render_access(
        role, schema, table, results=results, results_error=results_error
    )



@app.post("/enable")
def enable():
    schema = request.form["schema"]
    table = request.form["table"]
    try:
        db.enable_versioning(schema, table)
        flash(f"Версионирование включено: {schema}.{table}", "ok")
    except Exception as e:
        flash(str(e), "err")
    return redirect(url_for("index"))


@app.get("/table/<schema>/<table>")
def table_view(schema, table):
    info = db.get_table(schema, table)
    if not info["is_versioned"]:
        flash("Сначала включите версионирование для этой таблицы", "err")
        return redirect(url_for("index"))

    tab = request.args.get("tab", "current")
    pk_cols = info["pk_columns"]

    # значения фильтра по PK
    pk = parse_pk(pk_cols, request.args)

    def record_url(row):
        params = {
            f"pk_{i}": row[col]
            for i, col in enumerate(pk_cols)
            if row[col] is not None
        }
        return url_for("record_view", schema=schema, table=table, **params)

    def edit_url(row):
        params = {
            f"pk_{i}": row[col]
            for i, col in enumerate(pk_cols)
            if row[col] is not None
        }
        return url_for("row_edit", schema=schema, table=table, **params)

    ctx = {
        "info": info, "schema": schema, "table": table, "tab": tab,
        "pk_cols": pk_cols, "pk": pk,
        "now": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S"),
        "hour_ago": (datetime.now(timezone.utc) - timedelta(hours=1)).strftime("%Y-%m-%dT%H:%M:%S"),
        "rows": [], "error": None, "total": 0,
        "at": request.args.get("at", ""),
        "dt_from": request.args.get("from", ""),
        "dt_to": request.args.get("to", ""),
        "record_url": record_url,
        "edit_url": edit_url,
        "delete_url": url_for("row_delete", schema=schema, table=table),
        "columns": info["columns"],
        "insert_columns": db.editable_columns(info),
        "update_columns": form_columns(info, include_pk=False),
        "editable": tab == "current",
        "retention": None,
        "retention_error": None,
        "retention_days": 90,
        "retention_batch": 10000,
        "retention_cron": "",
        "stats": None,
        "activity": [],
        "activity_max": 1,
    }

    try:
        if tab == "current":
            ctx["rows"], ctx["total"] = db.fetch_current(schema, table, pk_cols, pk, 100)
            ctx["columns"] = info["columns"]
        elif tab == "history":
            ctx["rows"], ctx["total"] = db.fetch_history(schema, table, pk_cols, pk, 100)
            ctx["columns"] = info["columns"] + [{"name": "valid_to", "type": "timestamptz"}]
        elif tab == "as_of":
            at = request.args.get("at", "")
            ctx["columns"] = info["columns"] + [{"name": "valid_to", "type": "timestamptz"}]
            if at:
                ctx["rows"], ctx["total"] = db.fetch_as_of(schema, table, parse_dt(at, "момент времени"), pk_cols, pk, 200)
        elif tab == "between":
            dfrom = request.args.get("from", "")
            dto = request.args.get("to", "")
            ctx["columns"] = info["columns"] + [{"name": "valid_to", "type": "timestamptz"}]
            if dfrom or dto:
                start = parse_dt(dfrom, "начало интервала")
                end = parse_dt(dto, "конец интервала")
                if start >= end:
                    raise db.GuiError("Начало должно быть меньше конца")
                ctx["rows"], ctx["total"] = db.fetch_between(schema, table, start, end, pk_cols, pk, 200)
        elif tab == "activity":
            ctx["stats"] = db.table_stats(schema, table)
            ctx["activity"] = db.table_activity(schema, table, 30)
            ctx["activity_max"] = max(
                [item["count"] for item in ctx["activity"]] + [1]
            )
        elif tab == "retention":
            try:
                retention = db.retention_status(schema, table)
                ctx["retention"] = retention
                if retention:
                    ctx["retention_days"] = round(
                        retention["retain_interval"].total_seconds() / 86400, 2
                    )
                    ctx["retention_batch"] = retention["batch_size"]
                    ctx["retention_cron"] = retention["cron_schedule"] or ""
            except Exception as e:
                ctx["retention_error"] = str(e)
    except Exception as e:
        ctx["error"] = str(e)

    return render_template("table.html", **ctx)


@app.post("/table/<schema>/<table>/retention")
def retention_action(schema, table):
    action = request.form.get("action", "")
    try:
        if action == "save":
            try:
                days = int(request.form.get("days", "").strip())
            except ValueError:
                raise db.GuiError("Срок хранения должен быть целым числом дней")
            try:
                batch_size = int(request.form.get("batch_size", "").strip() or "10000")
            except ValueError:
                raise db.GuiError("Размер пакета должен быть целым числом")
            cron = request.form.get("cron_schedule", "").strip() or None

            db.set_retention(schema, table, days, batch_size, cron)
            if cron:
                flash("Политика хранения сохранена и запланирована через pg_cron", "ok")
            else:
                flash("Политика хранения сохранена", "ok")

        elif action == "purge":
            deleted = db.purge_history(schema, table)
            flash(f"Очистка выполнена. Удалено версий: {deleted}", "ok")

        elif action == "remove":
            db.remove_retention(schema, table)
            flash("Политика хранения удалена", "ok")

        else:
            raise db.GuiError("Неизвестное действие")
    except Exception as e:
        flash(str(e), "err")

    return redirect(url_for("table_view", schema=schema, table=table, tab="retention"))


@app.post("/table/<schema>/<table>/rollback")
def rollback_action(schema, table):
    info = db.get_table(schema, table)
    pk_cols = info["pk_columns"]
    pk = parse_pk(pk_cols, request.form)
    at_raw = request.form.get("at", "")
    try:
        at = parse_dt(at_raw, "момент версии")
        db.rollback_to(schema, table, pk, at)
        flash("Строка откачена к выбранной версии. Текущее состояние сохранено в истории.", "ok")
    except Exception as exc:
        flash(str(exc), "err")

    params = {f"pk_{i}": pk[col] for i, col in enumerate(pk_cols) if col in pk}
    return redirect(url_for("record_view", schema=schema, table=table, **params))


@app.get("/table/<schema>/<table>/record")
def record_view(schema, table):
    info = db.get_table(schema, table)
    pk_cols = info["pk_columns"]
    pk = parse_pk(pk_cols, request.args)
    if len(pk) != len(pk_cols):
        flash("Нужно указать все поля первичного ключа", "err")
        return redirect(url_for("table_view", schema=schema, table=table))

    versions = db.fetch_versions(schema, table, pk_cols, pk)
    columns = info["columns"] + [{"name": "valid_to", "type": "timestamptz"}]
    timeline = build_timeline(versions, info["columns"])
    return render_template(
        "record.html",
        schema=schema,
        table=table,
        info=info,
        pk=pk,
        versions=versions,
        columns=columns,
        timeline=timeline,
    )


@app.get("/table/<schema>/<table>/edit")
def row_edit(schema, table):
    info = db.get_table(schema, table)
    pk_cols = info["pk_columns"]
    pk = parse_pk(pk_cols, request.args)
    if len(pk) != len(pk_cols):
        flash("Нужно указать все поля первичного ключа", "err")
        return redirect(url_for("table_view", schema=schema, table=table, tab="current"))

    try:
        row = db.fetch_current_row(schema, table, pk_cols, pk)
    except Exception as exc:
        flash(str(exc), "err")
        return redirect(url_for("table_view", schema=schema, table=table, tab="current"))

    return render_template(
        "edit.html",
        schema=schema,
        table=table,
        info=info,
        pk=pk,
        pk_cols=pk_cols,
        row=row,
        columns=form_columns(info, include_pk=False),
    )

@app.post("/table/<schema>/<table>/edit")
def row_update(schema, table):
    info = db.get_table(schema, table)
    pk_cols = info["pk_columns"]
    pk = parse_pk(pk_cols, request.form)
    try:
        current = db.fetch_current_row(schema, table, pk_cols, pk)
        values = collect_values(form_columns(info, include_pk=False), request.form)
        changed = {}
        for name, value in values.items():
            old = current.get(name)
            if old is None and value is None:
                continue
            if old is not None and value is not None and str(old) == str(value):
                continue
            changed[name] = value

        if not changed:
            flash("Изменений нет", "ok")
        else:
            db.update_row(schema, table, pk_cols, pk, changed)
            flash("Строка изменена, старая версия записана в историю", "ok")
    except Exception as exc:
        flash(str(exc), "err")
    return redirect(url_for("table_view", schema=schema, table=table, tab="current"))


@app.post("/table/<schema>/<table>/delete")
def row_delete(schema, table):
    info = db.get_table(schema, table)
    pk_cols = info["pk_columns"]
    pk = parse_pk(pk_cols, request.form)
    try:
        db.delete_row(schema, table, pk_cols, pk)
        flash("Строка удалена, версия записана в историю", "ok")
    except Exception as exc:
        flash(str(exc), "err")
    return redirect(url_for("table_view", schema=schema, table=table, tab="current"))


@app.post("/table/<schema>/<table>/insert")
def row_insert(schema, table):
    info = db.get_table(schema, table)
    try:
        values = collect_values(form_columns(info, include_pk=True), request.form)
        db.insert_row(schema, table, values)
        flash("Строка добавлена", "ok")
    except Exception as exc:
        flash(str(exc), "err")
    return redirect(url_for("table_view", schema=schema, table=table, tab="current"))




@app.errorhandler(Exception)
def any_error(e):
    # Для учебного проекта показываем текст ошибки на странице.
    return render_template("error.html", message=str(e)), 500


if __name__ == "__main__":
    app.run(
        host=os.getenv("GUI_HOST", "127.0.0.1"),
        port=int(os.getenv("GUI_PORT", "5000")),
        debug=os.getenv("GUI_DEBUG", "1") == "1",
    )
