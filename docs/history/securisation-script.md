# Securisation du script de transfert RF

## Version 1 (production, obsolete)

Le script original `Transfert-RF.ps1` presentait plusieurs failles :

| Faille | Description | Impact |
|--------|-------------|--------|
| F1 | Identifiants en clair dans le script | Fuite possible par lecture du script |
| F2 | Mot de passe dans l''URL WinSCP | Visible dans les logs WinSCP |
| F5 | Retry illimite ($maxRetries = 0) | Boucle silencieuse en cas de panne |
| F6 | Lanceur .bat sans `exit /b` | Code de sortie non transmis |
| F7 | Logs sans rotation (933 Mo) | Saturation du disque |

## Version 2 (securisee)

Le nouveau script `Transfert-RF.v2.ps1` corrige ces points :

| Faille | Correction | Implementation |
|--------|-----------|----------------|
| F1 | Identifiants externalises | `Get-Secrets.ps1` (DPAPI) |
| F2 | Mot de passe hors URL | Variable d''environnement `WINSCP_PASSWORD` |
| F4 | Checksum SHA-256 | `Get-FileHash -Algorithm SHA256` avant envoi |
| F5 | Seuil d''alerte | `$maxRetriesPerFile = 10` + evenement JSONL |
| F6 | Code de sortie | `exit /b %ERRORLEVEL%` dans le .bat |
| F7 | Rotation des logs | `Rotate-LogIfNeeded` (10 Mo, ZIP archive) |

## Nouveautes

### Emission d''evenements structures (JSONL)

Chaque transfert emet un evenement dans `data/logs/events.jsonl`.
Ce fichier sera ingere par le backend FastAPI en Phase 2.

Exemple d''evenement :

    {"timestamp":"2026-10-05T15:30:00.000Z","status":"succes","file_name":"RF_xxx.PDF","file_size":12125,"checksum":"a1b2c3...","duration_ms":3500,"attempt":1,"mode":"Test"}

### Mode Test vs Production

Le script accepte un parametre `-Mode` :

- `-Mode Test` : serveur FTPS local (Docker), dossier `data/fake-share/`
- `-Mode Production` : portail Azure, dossier `\\sabcweb101\...`

## Test local

    # 1. Demarrer le serveur FTPS de test
    docker compose -f docker-compose.test.yml up -d

    # 2. Creer un secret de test
    .\scripts\Setup-Secrets.ps1 -TargetName "ftps-test.cred"
    # Entrer : testuser / testpass

    # 3. Lancer le transfert en mode Test
    .\scripts\Transfert-RF.v2.ps1 -Mode Test

## Deploiement en production

1. Creer le secret de production : `.\scripts\Setup-Secrets.ps1 -TargetName "ftps.cred"` avec les vrais identifiants.
2. Adapter le chemin `SourcePath` dans la config `Production` du script.
3. Modifier le `.bat` : `set MODE=Production`.
4. Remplacer l''ancien script dans la tache planifiee.
5. Valider sur un dossier de test (avec autorisation ecrite).

## References

- Decisions D7-D11 (docs/decisions.md)
- Audit F1-F7 (docs/audit-securite.md)
- OWASP Secrets Management Cheat Sheet
- NIST SP 800-53 IA-5, AC-6
