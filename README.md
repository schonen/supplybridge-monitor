# SupplyBridge Monitor

Plateforme de supervision des transferts de fichiers entre **Infor M3** et le **Portail Fournisseur** : collecte des
événements, détection automatique d'anomalies (règles métier, statistiques, apprentissage automatique), alertes par
e-mail, tableaux de bord **Grafana** et **Power BI**, interface web de suivi et de clôture des incidents.

## Ce que fait le système

| Besoin | Réponse |
|---|---|
| Savoir si les transferts (virements RF, exports SSIS) fonctionnent | Vue d'ensemble : état de chaque flux, retard du dernier run, échecs sur 7 jours |
| Être prévenu d'un incident | E-mail récapitulatif des **nouvelles** anomalies critiques + alertes Grafana |
| Repérer le comportement anormal sans seuil écrit à la main | Isolation Forest (apprentissage automatique) en complément des règles et du z-score |
| Tracer le traitement d'un incident | Clôture avec opérateur et cause obligatoires, réouverture, historique |
| Analyser et partager | Tableaux de bord Grafana intégrés, vues SQL dédiées à Power BI |

## Architecture

```mermaid
flowchart LR
    subgraph Windows["Serveur Windows (collecte)"]
        PS["Scripts PowerShell<br/>transfert RF, exports SSIS"]
    end
    subgraph Docker["Docker Compose"]
        WEB["web (nginx)<br/>interface React + reverse proxy"]
        API["api (FastAPI)"]
        DET["detector<br/>règles + z-score + Isolation Forest"]
        GRA["grafana<br/>dashboards + alertes"]
    end
    PG[("PostgreSQL")]
    PBI["Power BI"]
    SMTP["Serveur SMTP"]

    PS -- "événements JSONL (Ingest-Events.ps1)" --> PG
    WEB -- "/api" --> API
    WEB -- "/grafana" --> GRA
    API --> PG
    DET --> PG
    GRA -- "grafana_ro (lecture seule)" --> PG
    PBI -- "powerbi_ro (vues v_pbi_*)" --> PG
    DET -- "alertes critiques" --> SMTP
    GRA -- "alertes Grafana" --> SMTP
    User(("Utilisateur")) -- "HTTP(S)" --> WEB
```

Le navigateur ne parle qu'au conteneur `web` : l'interface, l'API (`/api`) et Grafana (`/grafana`) partagent la même
origine. Il n'y a donc ni CORS à configurer, ni port d'API ou de Grafana à exposer.

Détails : [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Structure du dépôt

```
.
├── docker-compose.yml        orchestration (web, api, detector, grafana, + db et migrate en option)
├── .env.example              modèle de configuration (copier en .env, jamais publié)
├── DEPLOYMENT.md             guide de déploiement et d'exploitation
├── SECURITY.md               points de sécurité et actions requises
├── backend/                  API FastAPI + détecteur d'anomalies
│   ├── app/
│   │   ├── core/             configuration, sécurité (jetons, clés), journalisation, vocabulaire métier
│   │   ├── api/              routes HTTP (auth, anomalies, événements, détection, santé)
│   │   ├── services/         logique métier (requêtes, notifications e-mail, verrou de détection)
│   │   ├── db/               pool PostgreSQL, vérification du schéma
│   │   ├── ml/               détection : règles, z-score, Isolation Forest, planificateur
│   │   ├── models/ schemas/  énumérations et formes de données validées (Pydantic)
│   ├── sql/migrations/       schéma, vues, comptes PostgreSQL (001 à 012)
│   └── tests/                tests automatisés
├── frontend/                 interface React + TypeScript (Vite), Dockerfile, configuration nginx
├── grafana/                  dashboards (JSON), source de données et alertes provisionnées
├── scripts/                  collecte Windows (PowerShell), migration SQL, outils
└── docs/                     historique du projet (décisions, journal, audits)
```

## Démarrage rapide

Prérequis : Docker avec Compose v2, un PostgreSQL 16+ (existant, ou embarqué via `--profile with-db`).

```bash
cp .env.example .env                       # puis remplacer toutes les valeurs CHANGER_...
docker compose --profile tools run --rm migrate    # crée le schéma et les comptes de base
docker compose up -d --build
```

Interface : `http://<serveur>:8080` (port réglable par `WEB_PORT`). La procédure complète, les alertes e-mail,
Grafana, Power BI et la configuration réseau sont dans **[DEPLOYMENT.md](DEPLOYMENT.md)**.

## Développement local

```bash
# Backend (Python 3.12)
cd backend
python -m venv .venv && . .venv/bin/activate        # Windows : .venv\Scripts\activate
pip install -r requirements-dev.txt
cp .env.example .env                                # authentification coupée, développement uniquement
uvicorn app.main:app --reload                       # http://127.0.0.1:8000/docs
python -m pytest -q

# Frontend (Node 22)
cd frontend
npm ci
npm run dev                                         # http://localhost:5173 (relaie /api et /grafana)
npm run lint && npm run build
```

Les tests `test_api_db.py` exigent une base PostgreSQL migrée ; ils sont ignorés automatiquement si elle est absente
(voir l'en-tête de `backend/tests/test_api_db.py` : variable `API_TEST_DB=1`, base de test, compte propriétaire).

## Sécurité en bref

- Aucun secret dans le dépôt : tout vient de `.env` (ignoré par Git).
- Connexion à l'interface par jeton signé à durée limitée ; limitation des tentatives ; comptes administrateur / lecture.
- Comptes PostgreSQL dédiés en moindre privilège (API, Grafana, Power BI).
- Conteneurs applicatifs non-root ; l'API et Grafana ne sont jamais exposés directement.

Voir [SECURITY.md](SECURITY.md).

## Licence

À définir par le propriétaire du dépôt avant toute diffusion publique.
