
## 2026-10-06 - Matrice de tests d'echec validee (environnement propre)

### Preparation

- Conteneur FTP supprime avec son volume (down -v).
- Logs effaces (data\logs\*).
- Base PostgreSQL recreee : DROP VIEW/TABLE CASCADE puis schema.sql.

### Test 1 - Nominal

- Volume FTP avant : vide (juste . et ..).
- Code de sortie : 0.
- Volume FTP apres : 4 fichiers (43, 43, 43, 24 octets).
- Duree 1er fichier : 5 191 ms (ouverture de session WinSCP).
- Duree suivants : 124, 116, 127 ms (session reutilisee).
- Total run : 5 776 ms.
- Marqueur : 2026-10-05.
- Evenements : 1 run_start, 4 file_attempt (succes), 1 run_end (ok).

### Test 2 - Serveur arrete

- 3 tentatives par fichier (MaxAttempts 3).
- Attente croissante : 1 s puis 2 s.
- Disjoncteur declenche apres 3 abandons consecutifs.
- Code de sortie : 3.
- Dossiers-RF.txt : absent (dossier non marque).

### Test 3 - Secret absent via .bat

- Secret renomme en .bak.
- Lancement via Lancer-Transfert-RF.v2.bat.
- Code de sortie : 2.
- Erreur : "Fichier de secrets introuvable".
- F6 demontre : le .bat transmet bien le code de sortie.

### Test 4 - Retention

- Faux log winscp-20200101-000000.log, LastWriteTime = J-100.
- Code de sortie : 0.
- Vieux log supprime : Test-Path = False.

### Lecon

Un test qui ne peut pas echouer ne prouve rien. Les 4 scenarios couvrent :
- Le chemin nominal (succes complet).
- La panne du serveur (disjoncteur).
- L erreur d initialisation (secret absent).
- La rotation des logs (retention).

Chaque scenario a une preuve observable et independante (fichiers sur le serveur, code de sortie, presence/absence de marqueur).

## 2026-10-12 - Separation reel/synthetique + calcul des durees

### Migration 002_mode_synthetique.sql

- Ajout du mode `Synthetique` a la contrainte CHECK de transfer_events.
- Suppression des 18 405 evenements `Historique` (fictifs).
- Modification de `export_historique.py` et `ingest.sql` pour accepter `Synthetique`.

### Calcul des durees

Le script `export_historique.py` calcule maintenant :
- La duree des runs : `timestamp(run_end) - timestamp(run_start)`.
- La duree des tentatives : `timestamp(echec/succes) - timestamp(tentative)`.

### Resultats

- 18 405 evenements `Synthetique` importes, 0 au second passage (idempotence).
- Duree des runs : min=2s, max=3h, avg=31min (90 runs).
- Duree des tentatives : ~7s (echec), ~8s (succes).

### Dashboards

- Variable `mode` : ajout de `Synthetique`.
- Panel "Duree moyenne d'un run" fonctionnel.
- Tous les panels filtrent correctement par mode.

### Lecon

Un pipeline ETL doit extraire TOUTES les informations disponibles, meme
celles qui ne sont pas explicitement dans la source. La duree etait
reconstructible a partir des timestamps, et elle est utile pour la
detection d'anomalies de lenteur.
