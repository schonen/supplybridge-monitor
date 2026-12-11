#!/bin/sh
# Génère /config.js au démarrage du conteneur à partir des variables d'environnement.
# Ainsi le chemin public de l'API se règle dans .env, sans reconstruire l'image.
# Les valeurs sont échappées (guillemets, antislash) pour que le fichier reste du JavaScript valide quoi qu'on saisisse.
set -eu

esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

cat > /usr/share/nginx/html/config.js <<JS
// Fichier généré au démarrage du conteneur (frontend/docker/40-runtime-config.sh) : ne pas modifier à la main.
window.__APP_CONFIG__ = {
  apiBaseUrl: "$(esc "${API_PUBLIC_PATH:-/api}")",
};
JS
echo "config.js généré (API : ${API_PUBLIC_PATH:-/api})"
