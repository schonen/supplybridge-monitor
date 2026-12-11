
| D7 | 2026-10-05 | Gestion des secrets via fichier chiffre AES-256 + ACL | Windows Credential Manager complexe a automatiser ; Azure Key Vault trop lourd pour le perimetre ; fichier chiffre = portable, lisible en script, auditable |
| D8 | 2026-10-05 | Les evenements sont ecrits en JSONL local avant envoi a l'API | Resilience : si l'API est indisponible, le transfert continue et les evenements sont rejoues plus tard |
| D9 | 2026-10-05 | Le checksum SHA-256 est calcule avant envoi | Detecter toute alteration du fichier pendant le transfert |

| D10 | 2026-10-05 | Hook pre-commit affine pour eviter les faux positifs | Le hook initial bloquait du code legitime (Docker YAML, lecture de secrets, documentation). Nouveau hook cible uniquement les vraies fuites : assignation FTP en clair, cle privee SSH, token API. |
| D11 | 2026-10-05 | Le nom de compte Azure (sabcazupfap101) est documente, pas bloque | Ce n'est pas un secret (le mot de passe l'est). Documenter le nom permet la tracabilite de l'audit (F3). |

| D12 | 2026-10-06 | PostgreSQL natif Windows (pas Docker) | PostgreSQL 18 deja installe sur le poste de dev. Evite un conflit de port 5432 et une duplication inutile. Docker reste utilise pour Grafana et le serveur FTP de test. |
| D13 | 2026-10-06 | Ports Docker exposes sur 127.0.0.1 uniquement | Eviter que le serveur FTP de test (testuser/testpass) soit accessible depuis le reseau local. |

| D18 | 2026-10-06 | Matrice de tests d''echec : 4 scenarios obligatoires | Un test qui ne peut pas echouer ne prouve rien. Les 4 scenarios (nominal, serveur arrete, secret absent, retention) couvrent les chemins critiques. |
| D19 | 2026-10-06 | En dev : reconstruire la base. En prod : migrations versionnees | CREATE TABLE IF NOT EXISTS ne migre pas une table existante. En dev les donnees sont jetables. En prod on utilise Alembic/Flyway. |
| D20 | 2026-10-06 | Table anomalies supprimee du schema v2 | On ne connait pas encore les colonnes produites par le module de detection. A redessiner en Phase 4. |
| D21 | 2026-10-06 | Import par lot (\\copy + ingest.sql) au lieu d''un INSERT par ligne | Performance : 1 processus psql au lieu de N. Robustesse : transaction atomique, table tampon, pg_input_is_valid. |
| D22 | 2026-10-06 | PGCLIENTENCODING=UTF8 force dans Ingest-Events.ps1 | Sous Windows, psql lit avec la page de code de la console. Sans ce forcage, les accents seraient corrompus. |

| D23 | 2026-10-06 | backend/sql/ (renomme depuis backend/db) | Eviter la confusion avec backend/app/db/ (Python). Le dossier backend/sql/ contient les fichiers SQL purs (schema.sql, ingest.sql), qui sont la source de verite du schema. |
| D24 | 2026-10-06 | Grafana avant FastAPI (Phase 3 avant 2.5) | Grafana est un livrable explicite du cahier des charges. Il lit directement PostgreSQL, sans besoin de FastAPI. Le backend sera utile en Phase 4 pour exposer les anomalies. |
| D25 | 2026-10-06 | name: supervision-test dans docker-compose.test.yml | Eviter le conflit de nom de projet entre les deux compose (docker-compose.yml et docker-compose.test.yml). |
| D26 | 2026-10-06 | schema.sql est la source de verite du schema | Les modeles SQLAlchemy (si utilises) le refletent, pas l'inverse. Sans cette regle, on aura deux definitions qui divergeront. |
