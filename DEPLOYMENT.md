# Guide de déploiement et d'exploitation

Ce guide s'adresse à la personne qui installe la plateforme sur le serveur de l'entreprise puis l'exploite.
Il suppose connues les bases de Docker. Chaque section indique ce qui est **automatisé** par le dépôt et ce qui
reste une **action manuelle** propre à votre réseau.

> **Avant toute chose** : lire [SECURITY.md](SECURITY.md) (identifiants à révoquer si l'ancienne archive a circulé).

## Sommaire

- [Guide de déploiement et d'exploitation](#guide-de-déploiement-et-dexploitation)
  - [Sommaire](#sommaire)
  - [1. Prérequis](#1-prérequis)
  - [2. Configuration (`.env`)](#2-configuration-env)
  - [3. Base de données et migrations](#3-base-de-données-et-migrations)
    - [Cas A : PostgreSQL installé sur le serveur (production habituelle)](#cas-a--postgresql-installé-sur-le-serveur-production-habituelle)
    - [Cas B : PostgreSQL embarqué](#cas-b--postgresql-embarqué)
    - [Cas C : base DÉJÀ migrée à la main (installation existante)](#cas-c--base-déjà-migrée-à-la-main-installation-existante)
  - [4. Démarrage](#4-démarrage)
  - [5. Accès : interface, Grafana, Power BI](#5-accès--interface-grafana-power-bi)
    - [Interface de supervision](#interface-de-supervision)
    - [Grafana](#grafana)
    - [Power BI](#power-bi)
  - [6. Alertes par e-mail](#6-alertes-par-e-mail)
    - [Configuration](#configuration)
    - [Tester](#tester)
  - [7. Détection d'anomalies (IA)](#7-détection-danomalies-ia)
    - [Activation](#activation)
    - [À savoir](#à-savoir)
  - [8. Alimentation en données (collecte Windows)](#8-alimentation-en-données-collecte-windows)
  - [9. Configuration spécifique au réseau de l'entreprise](#9-configuration-spécifique-au-réseau-de-lentreprise)
  - [10. HTTPS](#10-https)
  - [11. Exploitation courante](#11-exploitation-courante)
  - [12. Dépannage](#12-dépannage)

---

## 1. Prérequis

| Élément | Version | Remarque |
|---|---|---|
| Docker + Compose v2 | Engine 24+ ou Docker Desktop | `docker compose version` doit répondre |
| PostgreSQL | **16 ou plus** | existant sur le serveur, ou embarqué (profil `with-db`) ; l'ingestion utilise `pg_input_is_valid` (PG 16+) |
| Accès réseau sortant | — | vers le serveur SMTP ; vers Docker Hub / npm / PyPI au moment de la construction des images |
| Port entrant | `WEB_PORT` (8080 par défaut) | **seul** port à ouvrir : l'API et Grafana ne sont pas exposés |

## 2. Configuration (`.env`)

```bash
cp .env.example .env          # Windows : copy .env.example .env
```

Remplacer **toutes** les valeurs `CHANGER_...` par des secrets forts et distincts :

```bash
openssl rand -base64 32       # ou : python -c "import secrets; print(secrets.token_urlsafe(32))"
```

Le fichier `.env.example` décrit chaque variable. Les plus importantes :

| Variable | Rôle |
|---|---|
| `DB_HOST` | `host.docker.internal` (PostgreSQL du serveur), `db` (PostgreSQL embarqué) ou nom d'un serveur dédié |
| `DB_PASSWORD` | mot de passe du compte `supervision_api` (créé par la migration 009) |
| `MIGRATE_DB_USER` / `MIGRATE_DB_PASSWORD` | compte **propriétaire** de la base, utilisé seulement pour les migrations |
| `GRAFANA_DB_PASSWORD`, `POWERBI_DB_PASSWORD` | mots de passe des comptes en lecture seule (migrations 012 et 010) |
| `PORTAL_LOGIN_ID` / `PORTAL_LOGIN_SECRET` | compte administrateur de l'interface |
| `API_TOKEN_SECRET` | signature des sessions (sinon elles sont perdues à chaque redémarrage de l'API) |
| `SMTP_*`, `ALERT_EMAIL_TO` | messagerie et destinataires des alertes (section 6) |
| `GRAFANA_ADMIN_PASSWORD` | mot de passe administrateur de Grafana |

> Le fichier `.env` ne doit jamais être publié (il est dans `.gitignore`). Sur Linux : `chmod 600 .env`.

## 3. Base de données et migrations

Le schéma est géré par les migrations numérotées de `backend/sql/migrations/` (001 à 012), appliquées par
`scripts/db/migrate.sh`, qui mémorise ce qui a déjà été fait (table `schema_migrations`) : on peut le relancer sans risque.

### Cas A : PostgreSQL installé sur le serveur (production habituelle)

1. Créer la base et son propriétaire (une seule fois, en administrateur PostgreSQL) :
   ```sql
   CREATE ROLE supervision LOGIN PASSWORD '<MIGRATE_DB_PASSWORD>';
   CREATE DATABASE supervision OWNER supervision;
   ```
2. **Action réseau manuelle** : autoriser les conteneurs à se connecter.
   - `postgresql.conf` : `listen_addresses = '*'` (ou l'adresse de l'hôte Docker).
   - `pg_hba.conf` : ajouter une ligne pour le réseau Docker, par exemple
     `host  supervision  all  172.16.0.0/12  scram-sha-256`, puis recharger PostgreSQL.
   - Pare-feu de l'hôte : autoriser le port 5432 depuis ce même réseau.
   - Sous Docker Desktop (Windows), `host.docker.internal` fonctionne tel quel ; sous Linux, le fichier
     `docker-compose.yml` le déclare déjà (`extra_hosts: host-gateway`).
3. Appliquer les migrations :
   ```bash
   docker compose --profile tools run --rm migrate
   ```

### Cas B : PostgreSQL embarqué

Dans `.env` : `DB_HOST=db`. Puis :

```bash
docker compose --profile with-db up -d db
docker compose --profile tools run --rm migrate
```

Les données sont dans le volume Docker `pgdata` (à sauvegarder, section 11).

### Cas C : base DÉJÀ migrée à la main (installation existante)

Ne pas rejouer les migrations : les enregistrer comme appliquées sans les exécuter.

```bash
MIGRATE_BASELINE=1 docker compose --profile tools run --rm migrate
```

Appliquer ensuite à la main la correction des droits de Grafana (nouvelle migration 012, voir
`backend/sql/migrations/012_role_grafana.sql`) : l'ancien script ne donnait pas à `grafana_ro` l'accès à
`v_anomalies` et `v_flow_health`, que les alertes Grafana interrogent.

## 4. Démarrage

```bash
docker compose up -d --build
docker compose ps                      # web, api, detector, grafana : « running » (api : « healthy »)
docker compose logs -f api detector    # premiers messages de démarrage
```

Vérifications :

| Test | Résultat attendu |
|---|---|
| `curl http://localhost:8080/healthz` | `ok` (nginx) |
| `docker compose exec api python -c "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:8000/health/db').read())"` | `"status":"ok"` ; `"degraded"` = migrations manquantes |

Arrêt : `docker compose down` (les volumes sont conservés).

## 5. Accès : interface, Grafana, Power BI

### Interface de supervision

`http://<serveur>:<WEB_PORT>` → connexion avec `PORTAL_LOGIN_ID` / `PORTAL_LOGIN_SECRET`.

| Page | Contenu |
|---|---|
| Vue d'ensemble | anomalies ouvertes par gravité, état de chaque flux |
| Anomalies | liste filtrable ; détail ; clôture (opérateur + cause obligatoires) et réouverture |
| Détection | lancement manuel d'une analyse, historique des analyses |
| Tableaux de bord | Grafana intégré (et Power BI si configuré) |

Le sélecteur **Mode** (en haut à droite) choisit les données affichées : Production, Test, Historique, Synthetique.

Un second compte **lecture seule** s'obtient en renseignant `PORTAL_READONLY_ID` / `PORTAL_READONLY_SECRET`.

### Grafana

`http://<serveur>:<WEB_PORT>/grafana/` → compte `GRAFANA_ADMIN_USER` / `GRAFANA_ADMIN_PASSWORD`.

- La source de données et les 7 tableaux de bord sont **provisionnés** (rien à importer).
- Chaque tableau de bord possède un sélecteur **mode** (en haut). Il est sur `Synthetique` par défaut pour Factures, OA et
  Référentiels : choisir `Production` pour voir les données réelles.
- **Mise en production des alertes** : les règles sont livrées sur le mode `Synthetique` (données de recette).
  Pour surveiller le réel :
  ```bash
  python scripts/tools/set_alert_mode.py
  docker compose restart grafana
  ```
- Les tableaux de bord de l'interface demandent une session Grafana. Pour qu'ils s'affichent sans compte Grafana
  (lecture seule), mettre `GRAFANA_ANONYMOUS_VIEWER=true` dans `.env` : à n'activer que si l'accès à l'interface
  est lui-même restreint au réseau interne.

### Power BI

Le dépôt fournit la **couche de données** ; le rapport `.pbix` est celui de l'entreprise.

1. Compte PostgreSQL dédié `powerbi_ro` (migration 010) : lecture seule, 5 connexions maximum, ne voit pas les
   événements bruts. Vues à utiliser : `v_pbi_runs`, `v_pbi_files`, `v_pbi_anomalies`, `v_pbi_flow_health` (migration 011).
2. **Power BI Desktop** : *Obtenir les données → PostgreSQL* → serveur `<hôte>:5432`, base `supervision`,
   identifiants `powerbi_ro` / `POWERBI_DB_PASSWORD`.
3. **Power BI Service (cloud)** : la base étant interne, installer une **passerelle de données locale**
   (*On-premises data gateway*) sur un poste ou serveur qui atteint PostgreSQL, puis déclarer la source dans le service.
   *Action manuelle, propre à votre tenant Microsoft.*
4. Pour afficher le rapport dans l'interface : *Fichier → Incorporer → Site web*, copier l'URL dans
   `POWERBI_EMBED_URL` (`.env`), puis `docker compose up -d web`. L'onglet Power BI apparaît ; la connexion Microsoft
   des utilisateurs reste gérée par Power BI.

## 6. Alertes par e-mail

Deux mécanismes, qui partagent le **même serveur SMTP** et les **mêmes destinataires** (`.env`) :

| Source | Déclencheur | Contenu |
|---|---|---|
| Détecteur (API) | **nouvelles** anomalies de gravité ≥ `ALERT_MIN_SEVERITY` | un récapitulatif par analyse |
| Grafana | règles d'alerte (run en erreur, fichier abandonné, retries excessifs, silence d'un flux) | un message par groupe d'alertes |

### Configuration

Dans `.env` :

```ini
SMTP_HOST=smtp.entreprise.local     # relais interne (le plus simple) ou smtp.office365.com
SMTP_PORT=25
SMTP_SECURITY=none                  # none | starttls | ssl
SMTP_USER=                          # vide si le relais accepte les envois par adresse IP
SMTP_PASSWORD=
SMTP_FROM=supervision@entreprise.local
ALERT_EMAIL_TO=equipe-it@entreprise.local, responsable@entreprise.local
GRAFANA_SMTP_STARTTLS=NoStartTLS    # cohérent avec SMTP_SECURITY=none
```

Puis `docker compose up -d`.

### Tester

```bash
# Détecteur : envoie un message de test
docker compose exec detector python -m app.services.notification_service
```

Pour Grafana : *Alerting → Contact points → supervision-email → Test*.
**À vérifier au premier démarrage** : l'adresse affichée doit être votre `ALERT_EMAIL_TO`. Si elle apparaît sous la
forme `${ALERT_EMAIL_TO}`, l'interpolation de variable n'a pas eu lieu avec votre version de Grafana : saisir l'adresse
directement dans `grafana/provisioning/alerting/notifications.yml`.

> Un compte Gmail personnel avec mot de passe d'application peut servir en test (`smtp.gmail.com`, 587, `starttls`),
> mais pas en production : utiliser un relais d'entreprise ou une boîte de service dédiée.

## 7. Détection d'anomalies (IA)

Trois méthodes complémentaires, orchestrées par `backend/app/ml/detector.py` :

1. **Règles métier** : seuils fixes explicables (11 tentatives pour un fichier, run en erreur, volume anormalement bas...).
2. **Z-score** : écart statistique par rapport au comportement habituel du flux.
3. **Isolation Forest** : apprentissage automatique non supervisé, repère les combinaisons rares de mesures.

### Activation

- **Automatique** : le service `detector` analyse les modes de `DETECTION_MODES` toutes les
  `DETECTION_INTERVAL_MINUTES` minutes. Rien d'autre à faire. Suivre : `docker compose logs -f detector`.
- **Manuelle (interface)** : page *Détection* → *Lancer* (compte administrateur).
- **Ligne de commande** :
  ```bash
  docker compose exec detector python -m app.ml.detector --mode Production --flow ALL
  docker compose exec detector python -m app.ml.detector --mode Production --flow RF --dry-run   # sans écriture
  ```
- Désactiver l'Isolation Forest : `DETECTION_USE_ML=false`.

### À savoir

- Il faut un **minimum d'historique** : 30 runs pour le z-score, 40 observations pour l'Isolation Forest. Avant cela,
  le flux concerné est ignoré (message dans le journal), seules les règles s'appliquent.
- Les seuils des règles sont **provisoires** : à recalibrer sur l'historique réel avec
  `backend/sql/calibration_anomalies.sql` et `python -m app.ml.statistics` (voir les commentaires de `rules.py`).
- Une anomalie déjà signalée n'est **jamais** ré-envoyée par e-mail : seules les nouvelles déclenchent un message.
- Mesure de qualité sur données fictives : `python -m app.ml.evaluate` (rappel et précision).

## 8. Alimentation en données (collecte Windows)

Le serveur Windows qui exécute les transferts (scripts PowerShell du dossier `scripts/`) **n'a pas été modifié** :
ces scripts s'exécutent sur la machine de collecte, hors Docker, et n'ont pas pu être testés dans le cadre de la
refonte. Rappel du circuit :

1. `Transfert-RF.v2.ps1` / `Transfert-SSIS.ps1` envoient les fichiers et écrivent un journal d'événements (`.jsonl`).
2. `Ingest-Events.ps1` charge ces événements dans PostgreSQL (`backend/sql/ingest.sql`).
3. Le détecteur et Grafana lisent la base.

Les identifiants de collecte (FTPS, Kudu) restent chiffrés par DPAPI sur la machine Windows (`Setup-Secrets.ps1`).
Planification : tâche planifiée Windows (voir `scripts/Lancer-Transfert-RF.v2.bat`).

## 9. Configuration spécifique au réseau de l'entreprise

À traiter **manuellement**, selon votre infrastructure (aucune de ces actions ne peut être automatisée depuis le dépôt) :

| Sujet | Action |
|---|---|
| Nom DNS | Créer un enregistrement (ex. `supervision.entreprise.local`) vers le serveur ; renseigner `GRAFANA_ROOT_URL=http://supervision.entreprise.local/grafana/` |
| Pare-feu entrant | Ouvrir **uniquement** `WEB_PORT` (ou 443, section 10) vers les postes autorisés |
| Pare-feu PostgreSQL | Autoriser le réseau Docker vers le port 5432 de la base ; aucune ouverture vers Internet |
| `pg_hba.conf` | Une ligne `scram-sha-256` par réseau/compte, limitée à la base `supervision` |
| SMTP | Faire autoriser l'adresse IP du serveur sur le relais (si envoi sans authentification) ; ouvrir le port 25/587/465 sortant |
| Proxy d'entreprise | Les conteneurs n'ont besoin d'Internet qu'à la construction ; si un proxy est imposé, le déclarer dans la configuration Docker (`~/.docker/config.json`, section `proxies`) |
| Power BI | Passerelle de données locale + droits du tenant Microsoft (section 5) |
| Synchronisation horaire | Serveur à l'heure (NTP) : les horodatages des alertes et la validité des sessions en dépendent |
| Sauvegardes | Intégrer la base et le volume Grafana à la politique de sauvegarde (section 11) |

## 10. HTTPS

L'interface transmet un mot de passe : **en production, la servir en HTTPS**. Deux approches :

- **Recommandé** : placer devant le conteneur `web` le reverse proxy ou le répartiteur de charge de l'entreprise
  (certificat géré par l'équipe infrastructure) et ne publier `WEB_PORT` qu'à ce proxy. Transmettre
  `X-Forwarded-For` (déjà fait par nginx) et `X-Forwarded-Proto`.
- **Direct** : monter un certificat dans le conteneur `web`. Ajouter à `frontend/docker/nginx.conf`
  un second `server { listen 443 ssl; ssl_certificate ...; ssl_certificate_key ...; }` reprenant les mêmes
  `location`, monter le dossier du certificat (`volumes:`) et publier le port 443 dans `docker-compose.yml`.
  Adapter `GRAFANA_ROOT_URL` en `https://`.

## 11. Exploitation courante

| Tâche | Commande |
|---|---|
| Journaux d'un service | `docker compose logs -f --tail=200 api` |
| Mettre à jour le code | `git pull && docker compose up -d --build` puis `docker compose --profile tools run --rm migrate` |
| Redémarrer un service | `docker compose restart api` |
| Sauvegarde de la base | `pg_dump -Fc -h <hôte> -U supervision supervision > supervision-$(date +%F).dump` |
| Sauvegarde de Grafana | volume `grafana-data` (les dashboards et alertes sont déjà dans Git) |
| Changer un mot de passe d'interface ou de clé | modifier `.env`, puis `docker compose up -d` |
| Changer le mot de passe d'un compte PostgreSQL | `ALTER ROLE supervision_api PASSWORD '...'` **et** la valeur correspondante dans `.env` |

Les migrations des rôles ne modifient pas un mot de passe existant : la rotation se fait avec `ALTER ROLE`.

## 12. Dépannage

| Symptôme | Cause probable | Action |
|---|---|---|
| `docker compose up` : « définir DB_PASSWORD dans .env » | `.env` absent ou incomplet | Copier `.env.example`, renseigner les valeurs |
| Connexion à l'interface : « Connexion non configurée » (503) | `PORTAL_LOGIN_*` vides | Renseigner `.env`, `docker compose up -d` |
| « Trop de tentatives échouées » (429) | 5 échecs en 5 min depuis la même adresse | Attendre 5 minutes (ou redémarrer `api`) |
| Déconnexion à chaque redémarrage | `API_TOKEN_SECRET` vide | Le définir |
| `/health/db` répond 503 | Base injoignable depuis le conteneur | `pg_hba.conf`, pare-feu, `DB_HOST` (section 3) |
| `/health/db` répond `degraded` | Migrations manquantes | `docker compose --profile tools run --rm migrate` |
| Grafana : « permission denied for view v_anomalies » | Migration 012 non appliquée | Section 3, cas C |
| Panneaux Grafana vides en production | Variable **mode** du tableau de bord sur `Synthetique` (valeur par défaut des tableaux Factures, OA et Référentiels) | Choisir `Production` dans le sélecteur « mode » en haut du tableau de bord ; pour les alertes, `set_alert_mode.py` (section 5) |
| Cadre Grafana vide dans l'interface | `GRAFANA_ROOT_URL` incorrect | Vérifier l'URL (se termine par `/grafana/`), redémarrer `grafana` |
| Aucun e-mail du détecteur | SMTP ou destinataires manquants | Journal `detector`/`api` (avertissement explicite), test de la section 6 |
| Aucune anomalie malgré des événements | Historique insuffisant ou tous les flux ignorés | Lire le journal `detector` ; lancer `--dry-run` |
