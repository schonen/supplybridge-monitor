# Raccourcis d'exploitation. Utilisation : make <cible>   (nécessite make ; sinon copier la commande)
.PHONY: up down logs build migrate test fmt-check alert-mode-prod

up:            ## Démarre toute la plateforme
	docker compose up -d --build

down:          ## Arrête la plateforme (les données Grafana sont conservées)
	docker compose down

logs:          ## Suit les journaux de tous les services
	docker compose logs -f --tail=100

migrate:       ## Applique les migrations SQL en attente
	docker compose --profile tools run --rm migrate

test:          ## Tests du backend
	cd backend && python -m pytest -q

alert-mode-prod: ## Règles d'alerte Grafana -> données de Production
	python scripts/tools/set_alert_mode.py
	docker compose restart grafana
