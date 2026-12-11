-- 013_anomalies_notified.sql : suivi des alertes e-mail (« boîte d'envoi » des anomalies)
--   notified_at IS NULL      alerte encore à envoyer (ou à retenter)
--   notified_at renseignée   alerte envoyée, ou volontairement écartée (sous le seuil, trop ancienne, --reset)
-- Les anomalies DÉJÀ présentes sont considérées comme traitées : pas de rafale d'e-mails à la mise à jour.
\set ON_ERROR_STOP on
BEGIN;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                   WHERE table_schema = 'public' AND table_name = 'anomalies' AND column_name = 'notified_at') THEN
        ALTER TABLE anomalies ADD COLUMN notified_at timestamptz;
        UPDATE anomalies SET notified_at = now();
    END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_anomalies_a_notifier ON anomalies (mode, detected_at) WHERE notified_at IS NULL;

-- Le compte de l'API et du détecteur ne peut modifier que les colonnes de clôture : on ajoute celle-ci
GRANT UPDATE (notified_at) ON anomalies TO supervision_api;

COMMIT;