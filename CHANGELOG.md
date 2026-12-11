# Journal de la refonte

Version 1.0.0 : reprise complète de l'archive `supervision-m3-portail`.

## Corrections de défauts constatés

| Défaut | Correction |
|---|---|
| Mot de passe d'application Gmail et adresse écrits en clair dans `docker-compose.yml` ; vraies valeurs dans les `.env.example` | Supprimés ; toute la configuration vient de `.env` (voir SECURITY.md) |
| La connexion de l'interface était **décorative** : l'API n'exigeait qu'une clé placée dans `localStorage` par l'utilisateur | Connexion réelle : l'API délivre un jeton signé à durée limitée, vérifié sur chaque route ; rôles lecture / administrateur |
| Jeton de session passé dans l'URL, sessions stockées en mémoire sans signature | Jeton dans l'en-tête `Authorization`, signé (JWT HS256) ; limitation des tentatives de connexion |
| **E-mail ré-envoyé à chaque analyse** : le détecteur comptait les anomalies critiques *trouvées* et non les *nouvelles* | Seules les anomalies réellement insérées déclenchent un message |
| Alertes envoyées uniquement à l'expéditeur lui-même, serveur Gmail figé, contenu non échappé dans le HTML | SMTP configurable (hôte, port, chiffrement, identifiants facultatifs), liste de destinataires, contenu échappé, panne SMTP sans effet sur la détection |
| Le compte `grafana_ro` ne pouvait pas lire `v_anomalies` ni `v_flow_health` alors que des alertes les interrogent | Migration 012 corrigée |
| Aucun point de contact ni politique de notification Grafana : les alertes ne partaient nulle part | `notifications.yml` provisionné ; SMTP de Grafana relié au `.env` |
| Migration `002` supprimait des données (`DELETE ... 'Historique'`) | Instruction retirée (sans effet sur une base neuve, dangereuse sur une base réelle) |
| `Dockerfile` et `README.md` vides ; `docker-compose.yml` sans API ni interface | Réécrits ; plateforme complète orchestrée |
| 3 tests déjà en échec dans l'archive reçue (signature obsolète) | Tests réécrits ; 53 réussis, 12 d'intégration conditionnés à une base de test |
| Icône du site pointant vers un fichier inexistant ; dépendance `axios` inutilisée ; `sqlalchemy`, `python-dotenv` inutilisés ; `pydantic-settings` déclaré mais ignoré | Corrigés ou retirés |
| Filtre de gravité exacte absent de l'API (l'interface parcourait toutes les pages) | Paramètre `severity` ajouté |
| Mode « Synthetique » codé en dur dans l'interface ; URL de Grafana et identifiants de dashboards en dur | Sélecteur de mode ; configuration d'exécution via `.env` |

## Nouveautés

- Service `detector` : analyse automatique périodique (règles + z-score + Isolation Forest) avec alertes e-mail.
- Interface réorganisée : vue d'ensemble, anomalies (détail, clôture, réouverture), détection, tableaux de bord ; thème clair/sombre.
- Nginx comme point d'entrée unique (interface, `/api`, `/grafana`), en-têtes de sécurité et CSP.
- Migrations SQL numérotées avec suivi (`scripts/db/migrate.sh`), mode « baseline » pour les bases existantes.
- Outil `scripts/tools/set_alert_mode.py` (alertes Grafana sur Production).
- Documentation : README, DEPLOYMENT, SECURITY, ARCHITECTURE.

## Retiré

- Environnements virtuels, `node_modules`, caches, journaux, `data/` (données de test et clés), historique Git d'origine.
- Fichiers vides ou obsolètes : ancien `Dockerfile` vide, `install-task.ps1` vide, lanceur `.bat` vide, `transfers-overview.json`
  (dashboard vide, non provisionné), images et icônes de gabarit non utilisées, journal d'exécution `Transfert-RF.log`.

## Volontairement non modifié

- Scripts PowerShell de collecte (`scripts/*.ps1`) : ils tournent sur la machine Windows de production et n'ont pas pu
  être exécutés ici ; les réécrire sans pouvoir les tester aurait été un risque.
- Contenu des tableaux de bord Grafana et des règles d'alerte (hors mode), copiés tels quels.
- Algorithmes de détection : seuls les commentaires, la journalisation et les messages ont été revus.
