-- ============================================================
-- 002_mode_synthetique.sql : sépare les données FICTIVES des données RÉELLES
--
-- Ajoute le mode « Synthetique » aux valeurs autorisées de transfer_events.mode. Les données générées par
-- scripts/historique/make_fake_log.py se chargent dans ce mode et ne se mélangent jamais au réel.
--
-- Note : une version antérieure de cette migration supprimait aussi les lignes du mode « Historique ». Cette
-- suppression a été retirée : sans objet sur une installation neuve, et destructrice sur une base contenant un vrai
-- historique. Si d'anciennes données fictives sont encore rangées en « Historique », les supprimer à la main.
-- ============================================================
\set ON_ERROR_STOP on
BEGIN;

ALTER TABLE transfer_events DROP CONSTRAINT IF EXISTS transfer_events_mode_check;
ALTER TABLE transfer_events ADD CONSTRAINT transfer_events_mode_check
    CHECK (mode IN ('Test', 'Production', 'Historique', 'Synthetique'));

COMMIT;
