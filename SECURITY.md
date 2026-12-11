# Sécurité

## Actions requises avant la mise en service

L'audit de l'archive d'origine a relevé des informations sensibles. **Considérez-les comme compromises** si l'archive
a été partagée (e-mail, messagerie, clé USB, dépôt) :

| Constat dans l'archive d'origine | Action |
|---|---|
| Un **mot de passe d'application Gmail** et l'adresse associée étaient écrits en clair dans `docker-compose.yml` et dans un fichier `.env.example` | **Révoquer** ce mot de passe d'application dans le compte Google, en créer un nouveau (ou utiliser un relais d'entreprise) |
| Les fichiers `.env.example` (racine et `backend/`) contenaient des **valeurs réelles** (mots de passe Grafana, SMTP) | Changer ces mots de passe ; les nouveaux modèles ne contiennent que des `CHANGER_...` |
| Des clés de chiffrement `*.key` et un secret `*.cred` se trouvaient dans `data/` | Les considérer comme exposées : régénérer avec `scripts/Setup-Secrets.ps1`. Ils ne figurent pas dans la nouvelle archive |
| Le dossier `.git` de l'ancienne archive contient l'historique complet | **Ne pas le réutiliser** : la nouvelle archive est faite pour un `git init` neuf. Vérification limitée : le mot de passe Gmail n'apparaît pas dans l'historique de `docker-compose.yml`, mais les autres fichiers n'ont pas été fouillés exhaustivement |
| Les scripts et la documentation citent des noms internes (application Azure, partage réseau `\\sabcweb101\...`) | Ce ne sont pas des mots de passe, mais ils décrivent votre infrastructure : **utiliser un dépôt GitHub privé** |

Après rotation, mettre les nouvelles valeurs **uniquement** dans `.env`.

## Mesures en place

| Domaine | Mesure |
|---|---|
| Secrets | Aucun secret dans le code ni dans Git ; `.gitignore` bloque `.env`, `*.key`, `*.cred`, `data/` |
| Authentification | Jeton de session signé (HMAC-SHA256) à durée limitée ; plus aucune clé d'API ni mot de passe stocké dans le navigateur ; jeton en en-tête (jamais dans l'URL) |
| Anti force brute | 5 échecs de connexion en 5 minutes par adresse IP, puis blocage (429) |
| Autorisation | Deux rôles (lecture / administrateur) ; l'API vérifie le rôle, l'interface ne fait que masquer les boutons |
| Fermé par défaut | Sans authentification configurée, l'API répond 503 au lieu de s'ouvrir |
| Base de données | Comptes distincts et à moindre privilège : API (écriture limitée aux anomalies), Grafana et Power BI (lecture seule) ; requêtes paramétrées partout ; tri par liste blanche |
| Conteneurs | API exécutée sans privilèges root ; l'API et Grafana ne publient aucun port ; l'API et le détecteur ne reçoivent ni les mots de passe de Grafana ni celui du compte propriétaire de la base |
| Web | En-têtes de sécurité et CSP stricte (seuls Grafana et Power BI peuvent être intégrés) ; CORS limité au développement |
| E-mail | Contenu de la base échappé dans le HTML des alertes ; certificat du serveur SMTP vérifié |

## Limites connues

- Les sessions et le compteur de tentatives sont **en mémoire** : une seule instance d'API est prévue (c'est le déploiement documenté).
- Sans `API_TOKEN_SECRET`, les sessions ne survivent pas à un redémarrage.
- Il n'y a pas de HTTPS dans le dépôt : à fournir par le proxy de l'entreprise (voir DEPLOYMENT.md, section 10).
- La clôture d'anomalie enregistre le nom saisi par l'opérateur, pas l'identité du compte connecté.

## Signaler une vulnérabilité

Informer le responsable technique du projet par un canal interne ; ne pas ouvrir de ticket public.
