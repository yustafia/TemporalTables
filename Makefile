COMPOSE ?= docker compose

.DEFAULT_GOAL := help

.PHONY: help up down reset logs psql wait-db test concurrency benchmark demo retention roles

help:
	@echo "Доступные команды:"
	@echo "  make up           собрать и запустить PostgreSQL + GUI"
	@echo "  make down         остановить контейнеры (данные сохраняются)"
	@echo "  make reset        удалить данные и запустить всё заново"
	@echo "  make logs         смотреть логи контейнеров"
	@echo "  make psql         открыть psql в контейнере БД"
	@echo "  make test         functional-тесты + тесты политики хранения"
	@echo "  make concurrency  проверка конкурентных обновлений"
	@echo "  make benchmark    нагрузочная проверка"
	@echo "  make demo         пересоздать демо-данные"
	@echo "  make retention    установить модуль политик хранения"
	@echo "  make roles        создать демонстрационные роли доступа"

up:
	$(COMPOSE) up --build -d
	@echo ""
	@echo "GUI:        http://127.0.0.1:$$($(COMPOSE) port gui 5000 | sed 's/.*://')"
	@echo "PostgreSQL: localhost:$$($(COMPOSE) port db 5432 | sed 's/.*://') (postgres/postgres)"

wait-db:
	@echo "Ожидание готовности PostgreSQL..."
	@until [ "$$(docker inspect -f '{{.State.Health.Status}}' my_postgres 2>/dev/null)" = "healthy" ]; do sleep 1; done

down:
	$(COMPOSE) down

reset:
	$(COMPOSE) down -v
	$(COMPOSE) up --build -d

logs:
	$(COMPOSE) logs -f

psql:
	docker exec -it my_postgres psql -U postgres -d postgres

test: up
	$(MAKE) wait-db
	@docker exec my_postgres psql -U postgres -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = 'temporal_tests'" | grep -q 1 || docker exec my_postgres createdb -U postgres temporal_tests
	PGDATABASE=temporal_tests ./scripts/run_tests.sh

concurrency: up
	$(MAKE) wait-db
	./scripts/test_concurrency.sh

benchmark: up
	$(MAKE) wait-db
	./scripts/run_sql.sh sql/06_benchmark.sql

demo:
	./scripts/run_sql.sh sql/02_demo.sql

retention:
	./scripts/run_sql.sh sql/04_retention.sql

roles:
	./scripts/run_sql.sh sql/07_demo_roles.sql
