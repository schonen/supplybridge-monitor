#!/bin/sh
# migrate.sh : applique, dans l'ordre, les migrations SQL de backend/sql/migrations qui ne l'ont pas encore été.
#
# Principe : une table `schema_migrations` mémorise les fichiers déjà appliqués ; relancer le script est sans danger.
# Les mots de passe des comptes PostgreSQL dédiés (API, Grafana) sont fournis par l'environnement et
# transmis à psql : ils ne sont écrits dans aucun fichier du dépôt.
#
# Lancement habituel (depuis la racine du projet) :
#     docker compose --profile tools run --rm migrate
#
# Variables lues (fournies par docker-compose depuis .env) :
#     PGHOST PGPORT PGDATABASE PGUSER PGPASSWORD   compte PROPRIÉTAIRE de la base (droit de créer tables et rôles)
#     API_DB_PASSWORD GRAFANA_DB_PASSWORD           mots de passe des rôles créés par les migrations 009 et 012
#     MIGRATIONS_DIR                                dossier des migrations (défaut : /sql/migrations)
#     MIGRATE_BASELINE=1                            base DÉJÀ migrée à la main : marque tout comme appliqué sans rien exécuter
set -eu

DIR="${MIGRATIONS_DIR:-/sql/migrations}"
PSQL="psql -X -v ON_ERROR_STOP=1 -q"

fail() { echo "ERREUR : $*" >&2; exit 1; }

# Mot de passe requis par une migration de rôle (évite un échec obscur au milieu du lot)
require_for() {
    case "$1" in
        009_*) [ -n "${API_DB_PASSWORD:-}" ] || fail "API_DB_PASSWORD est vide (nécessaire pour $1)";;
        012_*) [ -n "${GRAFANA_DB_PASSWORD:-}" ] || fail "GRAFANA_DB_PASSWORD est vide (nécessaire pour $1)";;
    esac
}

$PSQL -c "CREATE TABLE IF NOT EXISTS schema_migrations (
              filename   text PRIMARY KEY,
              applied_at timestamptz NOT NULL DEFAULT now())"

applied=0
for file in "$DIR"/*.sql; do
    name=$(basename "$file")
    done_already=$($PSQL -tA -c "SELECT 1 FROM schema_migrations WHERE filename = '$name'")
    [ "$done_already" = "1" ] && { echo "  déjà appliquée : $name"; continue; }

    if [ "${MIGRATE_BASELINE:-0}" = "1" ]; then
        echo "  marquée sans exécution (baseline) : $name"
    else
        require_for "$name"
        echo "  application : $name"
        $PSQL -v api_password="${API_DB_PASSWORD:-}" \
              -v grafana_password="${GRAFANA_DB_PASSWORD:-}" -f "$file"
    fi
    $PSQL -c "INSERT INTO schema_migrations (filename) VALUES ('$name')"
    applied=$((applied + 1))
done
echo "Terminé : $applied migration(s) traitée(s)."
