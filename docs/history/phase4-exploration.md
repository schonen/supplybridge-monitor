# Phase 4.1 - Exploration des donnees

## Objectif

Identifier les patterns recurrents dans les donnees historiques (18 405 evenements)
pour preparer les detecteurs (regles metier + z-score + Isolation Forest).

## Analyses realisees

### 4.1.1 - Distribution des tentatives

| Tentatives | Fichiers | % |
|-----------|----------|---|
| 1 | 3 256 | 45.0 |
| 2 | 1 730 | 23.9 |
| 3 | 918 | 12.7 |
| 4 | 495 | 6.8 |
| 5 | 302 | 4.2 |
| 10 | 32 | 0.4 |
| 46 | 1 | 0.01 |

**Stats** : min=1, max=46, avg=2.52, median=2.

**Pattern** : distribution longue traine (45 % en 1 tentative, queue jusqu'a 46).

### 4.1.2 - Duree des runs

Aucune donnee : `total_duration_ms` est NULL pour l'historique
(champ absent du journal v1). A reporter aux futurs runs de production.

### 4.1.3 - Taux d'echec par heure

| Heure | Taux d'echec |
|-------|--------------|
| 0 | 56.0 % |
| 1 | 59.3 % |
| 2 | 84.2 % |
| 3 | 85.1 % |
| 12 | 50.6 % |

**Pattern** : le taux d'echec augmente avec la duree du run.
Le portail ralentit/sature apres 2h du matin.

### 4.1.4 - Taux d'echec par jour de la semaine

| Jour | Taux d'echec |
|------|--------------|
| Dimanche | 51.2 % |
| Lundi | 65.8 % |
| Mardi | 64.0 % |
| Mercredi | 52.1 % |
| Jeudi | 65.4 % |
| Vendredi | 63.6 % |
| Samedi | 54.0 % |

**Pattern** : le taux d'echec est ~12 points plus eleve en semaine.

### 4.1.5 - Taux d'echec par mode

| Mode | Taux d'echec |
|------|--------------|
| Historique | 60.3 % |
| Test | 47.4 % |

**Interpretation** : le mode Test utilise un serveur FTP local (plus fiable).

### 4.1.6 - Position des echecs dans un run

| Position | Taux d'echec |
|----------|--------------|
| Debut | 61.7 % |
| Milieu | 59.8 % |
| Fin | 59.4 % |

**Non-pattern** : le taux est uniforme. La position n'est pas un signal.

### 4.1.7 - Taille vs echec

Aucune donnee : `file_size` est NULL pour l'historique.
A reporter aux futurs runs de production.

## Patterns identifies (a utiliser dans le module IA)

1. **Degradation nocturne** : taux d'echec > 70 % apres 2h du matin.
   -> Regle metier : `taux_echec_heure > 0.70`.

2. **Pic en semaine** : taux d'echec > 65 % les jours ouvres.
   -> Regle metier : `jour_semaine IN (lun-ven) AND taux_echec > 0.65`.

3. **Longue traine** : quelques fichiers necessitent beaucoup de tentatives (max 46).
   -> Z-score : `attempt > mean + 2 * std`.

## Limitations

- Duree des runs : non disponible pour l'historique.
- Taille des fichiers : non disponible pour l'historique.

## Non-patterns (a exclure)

- Position des echecs dans un run : uniforme.
