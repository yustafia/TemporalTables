FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app

# psql нужен для кнопки «Запустить тесты» в веб-интерфейсе.
RUN apt-get update \
    && apt-get install -y --no-install-recommends postgresql-client \
    && rm -rf /var/lib/apt/lists/*

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY gui ./gui
COPY sql ./sql

EXPOSE 5000

CMD ["python", "gui/app.py"]
