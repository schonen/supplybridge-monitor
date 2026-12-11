# Architecture

## Vue d'ensemble

Cinq briques, chacune avec une responsabilité unique :

| Brique | Techno | Responsabilité |
|---|---|---|
| Collecte | PowerShell (Windows) | Envoyer les fichiers, écrire un journal d'événements, le charger en base |
| Base | PostgreSQL 16+ | Source de vérité : événements, anomalies, traces des détections, vues de lecture |
| API | FastAPI (Python) | Exposer les données et les actions (clôturer, lancer une détection) avec contrôle d'accès |
| Détecteur | Python (scikit-learn) | Trouver les anomalies et alerter par e-mail |
| Présentation | React + nginx, Grafana | Interface de suivi, tableaux de bord, analyse décisionnelle |

## Flux de données

1. Les scripts de collecte écrivent des **événements** (`run_start`, `file_attempt`, `file_abandoned`, `run_end`)
   dans `transfer_events`, étiquetés par **mode** (Production, Test, Historique, Synthetique) et **flux** (RF, FACTURES...).
2. Le **détecteur** lit ces événements, un couple (mode, flux) à la fois, applique trois méthodes puis écrit dans
   `anomalies` (sans doublon : index uniques + `ON CONFLICT DO NOTHING`) et trace l'exécution dans `ml_runs`.
3. Seules les anomalies **réellement insérées** (donc nouvelles) et assez graves déclenchent un e-mail.
4. L'**API** lit les vues (`v_anomalies`, `v_flow_health`, `v_runs`...) et écrit uniquement la clôture / réouverture.
5. **Grafana** lit la base avec un compte en lecture seule.

## Détection : pourquoi trois méthodes

| Méthode | Force | Limite |
|---|---|---|
| Règles métier | Explicables, immédiates, aucune donnée d'apprentissage | Seuils à calibrer à la main |
| Z-score | S'adapte au flux, simple à justifier | Suppose une distribution régulière ; sensible aux valeurs extrêmes |
| Isolation Forest | Repère les combinaisons inhabituelles sans seuil | Moins explicable (une explication par mesures dominantes est fournie), exige de l'historique |

Le détecteur ne remplace pas le jugement humain : chaque anomalie est examinée puis clôturée avec une cause.

## Authentification

```mermaid
sequenceDiagram
    participant N as Navigateur
    participant W as nginx
    participant A as API
    N->>W: POST /api/v1/auth/login (identifiant, mot de passe)
    W->>A: relais (+ X-Forwarded-For)
    A-->>N: jeton signé, rôle, expiration
    N->>W: GET /api/v1/anomalies (Authorization: Bearer ...)
    W->>A: relais
    A->>A: vérifie signature, expiration, rôle
    A-->>N: données
```

Les clients automatiques (scripts, passerelles) utilisent l'en-tête `X-API-Key` avec une clé de lecture ou d'administration.

## Décisions de conception

- **Même origine** : nginx relaie `/api` et `/grafana` ; pas de CORS en production, un seul port exposé.
- **Pas d'ORM** : les vues SQL sont la couche de lecture ; toutes les requêtes sont paramétrées.
- **Migrations versionnées et rejouables** plutôt que création automatique du schéma au démarrage de l'API.
- **Configuration à l'exécution** : l'interface lit `/config.js`, produit au démarrage du conteneur depuis `.env` ; changer l'URL de Grafana ne demande pas de reconstruire l'image.
- **Un seul worker d'API** : la limitation des connexions et le verrou de détection sont en mémoire.

L'historique des décisions de la phase de développement initiale est conservé dans `docs/history/`.
