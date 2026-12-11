/**
 * Configuration d'exécution de l'interface.
 *
 * Les valeurs viennent de `window.__APP_CONFIG__`, défini par /config.js. En production ce fichier est produit au
 * démarrage du conteneur web à partir du .env (voir frontend/docker/40-runtime-config.sh) : changer l'adresse de
 * l'API ne demande donc aucune recompilation.
 */
export interface AppConfig {
  /** Adresse de l'API M3 vue du navigateur. */
  apiBaseUrl: string;
}

declare global {
  interface Window {
    __APP_CONFIG__?: Partial<AppConfig>;
  }
}

const defaults: AppConfig = {
  apiBaseUrl: "/api",
};

export const config: AppConfig = {
  ...defaults,
  ...(window.__APP_CONFIG__ ?? {}),
};

/**
 * Flux supervisés (valeurs acceptées par l'API).
 *   RF, OA_PDF, FACTURES_PHYSIQUES : documents transférés par les routines PowerShell (PDF, PDF, TIF)
 *   FACTURES, OA_HEADS, OA_LINES, FOURNISSEURS, OPERATEURS : exports CSV produits par SSIS
 * « OA_PDF » est le code du flux « oa » (ordres d'achat au format PDF).
 */
export const FLOWS = [
  "RF",
  "OA_PDF",
  "FACTURES_PHYSIQUES",
  "FACTURES",
  "OA_HEADS",
  "OA_LINES",
  "FOURNISSEURS",
  "OPERATEURS",
] as const;
