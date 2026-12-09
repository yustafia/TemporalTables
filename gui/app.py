"""Простой веб-интерфейс для модуля версионирования PostgreSQL."""

import os
from datetime import datetime, timedelta, timezone

from flask import Flask, flash, redirect, render_template, request, url_for

if __package__:
    from . import db
else:
    import db

app = Flask(__name__)
app.config.update(
    SECRET_KEY="dev",
    PGHOST=os.getenv("PGHOST", "localhost"),
    PGPORT=int(os.getenv("PGPORT", "5432")),
    PGDATABASE=os.getenv("PGDATABASE", "postgres"),
    PGUSER=os.getenv("PGUSER", "postgres"),
    PGPASSWORD=os.getenv("PGPASSWORD", "password"),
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


app.jinja_env.filters["dt"] = fmt_dt
app.jinja_env.filters["cell"] = fmt_cell


@app.get("/")
def index():
    tables = db.list_tables()
    versioned = [t for t in tables if t["is_versioned"]]
    available = [t for t in tables if (not t["is_versioned"]) and (not t["is_history"])]
    return render_template("index.html", versioned=versioned, available=available)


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
    pk = {}
    for i, col in enumerate(pk_cols):
        v = request.args.get(f"pk_{i}", "").strip()
        if v:
            pk[col] = v

    def record_url(row):
        params = {f"pk_{i}": row[col] for i, col in enumerate(pk_cols)}
        return url_for("record_view", schema=schema, table=table, **params)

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
        "columns": info["columns"],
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
    except Exception as e:
        ctx["error"] = str(e)

    return render_template("table.html", **ctx)


@app.get("/table/<schema>/<table>/record")
def record_view(schema, table):
    info = db.get_table(schema, table)
    pk_cols = info["pk_columns"]
    pk = {}
    for i, col in enumerate(pk_cols):
        v = request.args.get(f"pk_{i}", "").strip()
        if v:
            pk[col] = v
    if len(pk) != len(pk_cols):
        flash("Нужно указать все поля первичного ключа", "err")
        return redirect(url_for("table_view", schema=schema, table=table))

    versions = db.fetch_versions(schema, table, pk_cols, pk)
    columns = info["columns"] + [{"name": "valid_to", "type": "timestamptz"}]
    return render_template("record.html", schema=schema, table=table, info=info, pk=pk, versions=versions, columns=columns)



@app.errorhandler(Exception)
def any_error(e):
    # Для учебного проекта показываем текст ошибки на странице.
    return render_template("error.html", message=str(e)), 500


if __name__ == "__main__":
    app.run(host=os.getenv("GUI_HOST", "127.0.0.1"), port=int(os.getenv("GUI_PORT", "5000")), debug=True)
