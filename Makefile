help:
	@echo ""
	@echo "DevBoard commands:"
	@echo "  make setup   create your .env file (first time only)"
	@echo "  make up      build and start everything"
	@echo "  make down    stop everything"
	@echo "  make logs    watch the logs"
	@echo "  make ps      show what is running"
	@echo "  make reset   wipe the database and start fresh"
	@echo "  make smoke   quick check that everything works"
	@echo ""
	@echo "Cloud (AWS), run from WSL or Linux. Pass flags with ARGS=, e.g. make configure ARGS=--dry-run"
	@echo "  make configure     point the repo at your fork and region (Argo CD URLs, secret store)"
	@echo "  make preflight     check config, git and your AWS login before deploying"
	@echo "  make deploy        install Envoy Gateway, the platform apps and DevBoard"
	@echo "  make cluster-down  tear everything down in the order that stops the billing"
	@echo ""

setup:
	@test -f .env || cp .env.example .env
	@echo ".env is ready"

up: setup
	docker compose up --build

down:
	docker compose down

logs:
	docker compose logs -f

ps:
	docker compose ps

reset:
	docker compose down -v
	docker compose up --build

smoke:
	@echo "backend health:"
	curl -s http://localhost:8081/health
	@echo ""
	@echo "frontend page:"
	curl -s -o /dev/null -w "  HTTP %{http_code}\n" http://localhost:8080/
	@echo "tasks from the database:"
	curl -s "http://localhost:8080/api/tasks?project_id=1"
	@echo ""

configure:
	bash scripts/configure.sh $(ARGS)

preflight:
	bash scripts/preflight.sh $(ARGS)

deploy:
	bash scripts/deploy.sh

cluster-down:
	bash scripts/cluster-down.sh

.PHONY: help setup up down logs ps reset smoke configure preflight deploy cluster-down
