"""
domain.py : vocabulaire métier partagé par l'API et le détecteur.

Ces constantes sont la SEULE source de vérité pour :
  - les modes de fonctionnement (d'où viennent les données) ;
  - les flux supervisés (quel transfert est observé) ;
  - les niveaux de gravité des anomalies.

Elles doivent rester alignées avec les contraintes CHECK du schéma SQL (backend/sql/migrations).
"""

# Mode = provenance des événements.
#   Production   : vrais transferts de l'entreprise
#   Test         : exécutions de recette (serveur de simulation)
#   Historique   : journaux passés rechargés (données réelles anciennes)
#   Synthetique  : données FICTIVES générées pour calibrer les détecteurs, jamais mélangées au réel
MODES = ("Test", "Production", "Historique", "Synthetique")

# Flux fonctionnels supervisés.
#   RF                  documents de virement fournisseur, envoyés par script PowerShell
#   FACTURES, OA_HEADS, OA_LINES, FOURNISSEURS, OPERATEURS
#                       exports CSV produits par le package SSIS
#   OA_PDF              ordres d'achat au format PDF (flux « oa »), envoyés par script PowerShell
#   FACTURES_PHYSIQUES  factures fournisseurs au format TIF, envoyées par script PowerShell
FLOWS = ("RF", "OA_PDF", "FACTURES", "FACTURES_PHYSIQUES", "OA_HEADS", "OA_LINES", "FOURNISSEURS", "OPERATEURS")
DEFAULT_FLOW = "RF"

# Valeur spéciale acceptée par le détecteur : analyser tous les flux ayant des événements.
ALL_FLOWS = "ALL"
FLOWS_WITH_ALL = FLOWS + (ALL_FLOWS,)

# Gravités, de la plus faible à la plus forte, et leur rang numérique (utile pour trier et filtrer ">= x").
SEVERITIES = ("low", "medium", "high", "critical")
SEVERITY_RANK = {name: rank for rank, name in enumerate(SEVERITIES, start=1)}
