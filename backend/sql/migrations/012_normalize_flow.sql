-- 014_normalize_flow.sql : vocabulaire fermé des flux, appliqué à l'ingestion
--
-- Quatre flux distincts, sept codes :
--   RF                  PDF   virements fournisseurs
--   OA_PDF              PDF   ordres d'achat
--   FACTURES_PHYSIQUES  TIF   factures fournisseurs (documents)
--   FACTURES, OA_HEADS, OA_LINES, FOURNISSEURS, OPERATEURS   CSV   exports SSIS (5 fichiers par lot)
--
-- Anciens noms acceptés le temps de la mise à jour des scripts : OA -> OA_PDF, FA -> FACTURES_PHYSIQUES.
-- Tout le reste (flux absent, chaîne « A,B,C », faute de frappe) devient INCONNU : il reste visible, mais n'est
-- jamais rangé par erreur dans un vrai flux (l'ancien défaut classait tout en RF).
CREATE OR REPLACE FUNCTION normalize_flow(raw text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE upper(btrim(coalesce(raw, '')))
        WHEN 'RF'                 THEN 'RF'
        WHEN 'OA_PDF'             THEN 'OA_PDF'
        WHEN 'OA'                 THEN 'OA_PDF'
        WHEN 'FACTURES_PHYSIQUES' THEN 'FACTURES_PHYSIQUES'
        WHEN 'FA'                 THEN 'FACTURES_PHYSIQUES'
        WHEN 'FACTURES'           THEN 'FACTURES'
        WHEN 'OA_HEADS'           THEN 'OA_HEADS'
        WHEN 'OA_LINES'           THEN 'OA_LINES'
        WHEN 'FOURNISSEURS'       THEN 'FOURNISSEURS'
        WHEN 'OPERATEURS'         THEN 'OPERATEURS'
        ELSE 'INCONNU'
    END
$$;