# Audit des droits d'acces

## Compte d'execution de la tache planifiee

| Element | Valeur | Source |
|---------|--------|--------|
| Compte Windows | SABC\bpcsad01 | Log WinSCP 2026-10-05 |
| Droits sur partage \\sabcweb101\...\RF\ | A documenter | A verifier avec l'IT |
| Droits sur WinSCP.exe | A documenter | A verifier avec l'IT |
| Droits sur E:\SSIS_DEV\TransfertRF\ | A documenter | A verifier avec l'IT |
| Droits sur Planificateur de taches | A documenter | A verifier avec l'IT |

## Acces a Hangfire

| Element | Valeur | Source |
|---------|--------|--------|
| URL Hangfire | A documenter | Etude de l'existant |
| Comptes ayant acces | A documenter | A verifier avec l'IT |
| Actions possibles | Trigger now / Requeue | Etude de l'existant |

## Compte FTP Azure

| Element | Valeur | Source |
|---------|--------|--------|
| Compte | sabcazupfap101\$sabcazupfap101 | Log WinSCP |
| Portee actuelle | Application entiere (F3) | Audit |
| Portee cible | /site/wwwroot/wwwroot/files/rf/ uniquement | Recommandation |
| Rotation du mot de passe | A planifier | Recommandation |

## TODO

- [ ] Verifier les droits effectifs du compte bpcsad01 sur le partage
- [ ] Verifier les droits sur Hangfire
- [ ] Restreindre le compte Azure au seul dossier files/rf
- [ ] Documenter la procedure de rotation du mot de passe FTP
- [ ] Confirmer l'ecriture de F4 (donnees de test en prod)
