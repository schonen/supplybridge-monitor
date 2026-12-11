/**
 * Traduction des données techniques d'une anomalie en libellés lisibles par un opérateur.
 *
 * Le détecteur enregistre, pour chaque anomalie, un objet « details » (seuils, valeurs mesurées, références).
 * Ce module le transforme en lignes « libellé / valeur » : l'opérateur ne voit jamais le JSON brut.
 * Une clé inconnue reste affichable (son nom est mis en forme) ; une donnée imbriquée inconnue est ignorée.
 */
import type { Anomaly } from "../types";
import { formatDuration, formatNumber } from "./format";

/** Libellé du type de détecteur ayant produit l'anomalie. */
export function detectorLabel(type: string): string {
  switch (type) {
    case "regle":
      return "Règle métier";
    case "zscore":
      return "Statistique (z-score)";
    case "isolation_forest":
      return "Apprentissage automatique";
    default:
      return type;
  }
}

const RULE_LABELS: Record<string, string> = {
  retry_excessif: "Tentatives d'envoi excessives",
  degradation_nocturne: "Dégradation nocturne",
  pic_semaine: "Pic d'échecs en semaine",
  run_incomplet: "Exécution incomplète",
  volume_bas: "Volume anormalement bas",
  export_volume_haut: "Volume d'export anormalement élevé",
  zscore_taux_echec_run: "Taux d'échec inhabituel",
  zscore_duree_run: "Durée d'exécution inhabituelle",
  zscore_duree_mediane_run: "Tentatives anormalement lentes",
};

/** Libellé lisible d'une règle ; le nom technique reste affiché en complément dans la fiche. */
export function ruleLabel(name: string): string {
  if (RULE_LABELS[name]) return RULE_LABELS[name];
  if (name.startsWith("isolation_forest")) return "Combinaison de mesures rare";
  return humanize(name);
}

/** « taux_echec_run » -> « Taux echec run » : dernier recours pour une clé sans libellé. */
function humanize(key: string): string {
  const text = key.replace(/_/g, " ").trim();
  return text.charAt(0).toUpperCase() + text.slice(1);
}

const KEY_LABELS: Record<string, string> = {
  file_name: "Fichier",
  fichier: "Fichier",
  max_attempt: "Tentatives pour ce fichier",
  abouti: "Fichier finalement transmis",
  seuil: "Seuil de déclenchement",
  echecs: "Tentatives en échec",
  total: "Tentatives au total",
  taux_pct: "Taux d'échec constaté",
  moyenne_pct: "Taux d'échec habituel",
  seuil_pct: "Seuil d'alerte",
  fenetre_h: "Fenêtre horaire surveillée",
  fuseau: "Fuseau horaire",
  jour: "Jour de l'exécution",
  status: "Statut de l'exécution",
  exit_code: "Code de sortie",
  files_ok: "Fichiers transmis",
  files_failed: "Fichiers en échec",
  files_total: "Fichiers attendus",
  manquants: "Fichiers non traités",
  mediane: "Volume médian de référence",
  ratio_seuil: "Seuil d'alerte",
  runs_de_reference: "Exécutions de référence",
  lignes: "Lignes exportées",
  mediane_creneau: "Médiane du créneau horaire",
  facteur: "Écart par rapport à la médiane",
  heure_locale: "Créneau horaire",
  seuil_facteur: "Facteur d'alerte",
  ecart_type: "Écart-type",
  seuil_z: "Seuil du z-score",
  duree_ms: "Durée de l'exécution",
  moyenne_ms: "Durée habituelle",
  ecart_type_ms: "Écart-type de la durée",
  mediane_ms: "Durée médiane d'une tentative",
  tentatives: "Tentatives analysées",
  profil: "Profil de mesures",
  rang: "Rang de rareté",
  observations: "Observations comparées",
  score_min: "Score minimal retenu",
  fraction_max: "Part maximale signalée",
  arbres: "Arbres du modèle",
  fiabilite: "Fiabilité du modèle",
};

/** Mise en forme propre à certaines clés (pourcentages, durées, coches...). */
const FORMATTERS: Record<string, (v: unknown) => string> = {
  taux_pct: (v) => `${formatNumber(Number(v), 1)} %`,
  moyenne_pct: (v) => `${formatNumber(Number(v), 1)} %`,
  seuil_pct: (v) => `${formatNumber(Number(v), 1)} %`,
  ratio_seuil: (v) => `${formatNumber(Number(v) * 100)} % de la médiane`,
  facteur: (v) => `× ${formatNumber(Number(v), 1)}`,
  seuil_facteur: (v) => `× ${formatNumber(Number(v), 1)}`,
  heure_locale: (v) => `${v} h`,
  duree_ms: (v) => formatDuration(Number(v)),
  moyenne_ms: (v) => formatDuration(Number(v)),
  ecart_type_ms: (v) => formatDuration(Number(v)),
  mediane_ms: (v) => formatDuration(Number(v)),
  fenetre_h: (v) => (Array.isArray(v) ? `de ${v[0]} h à ${v[1]} h` : String(v)),
  abouti: (v) => (v ? "Oui" : "Non, abandonné"),
  fiabilite: (v) => (v === "limitee" ? "Limitée (peu d'historique)" : "Normale"),
  profil: (v) => (v === "transfert" ? "Exécution de transfert" : v === "export" ? "Export de fichier" : String(v)),
  fraction_max: (v) => `${formatNumber(Number(v) * 100, 1)} %`,
};

/** Clés prises en charge à part (blocs dédiés) : exclues de la liste « libellé / valeur ». */
const STRUCTURED_KEYS = new Set(["mesures", "plus_ecartees"]);

export interface DetailRow {
  label: string;
  value: string;
}

export interface Measure {
  key: string;
  label: string;
  value: string;
  /** Écart à la normale, en unités robustes (z) ; présent pour les mesures les plus atypiques. */
  deviation?: string;
  outlier: boolean;
}

export interface AnomalyAnalysis {
  rows: DetailRow[];
  measures: Measure[];
}

function formatScalar(key: string, value: unknown): string {
  if (value == null || value === "") return "—";
  const format = FORMATTERS[key];
  if (format) return format(value);
  if (typeof value === "boolean") return value ? "Oui" : "Non";
  if (typeof value === "number") return formatNumber(value, 3);
  return String(value);
}

const MEASURE_LABELS: Record<string, string> = {
  taux_echec: "Taux d'échec",
  log_duree_run: "Durée du run",
  log_fichiers: "Nombre de fichiers",
  mediane_tentative_s: "Durée médiane des tentatives",
  log_max_tentatives: "Maximum de tentatives",
  tentatives_par_fichier: "Tentatives par fichier",
  log_lignes: "Volume (lignes)",
  log_taille: "Taille du fichier",
  ecart_creneau: "Écart au volume habituel du créneau",
  variation_precedent: "Variation vs export précédent",
};

/** Convertit le champ « details » d'une anomalie en lignes et mesures prêtes à afficher. */
export function analyse(anomaly: Anomaly): AnomalyAnalysis {
  const details = anomaly.details ?? {};
  const rows: DetailRow[] = [];

  for (const [key, value] of Object.entries(details)) {
    if (STRUCTURED_KEYS.has(key)) continue;
    // Les objets imbriqués inconnus ne sont jamais affichés tels quels
    if (value !== null && typeof value === "object" && !Array.isArray(value)) continue;
    rows.push({ label: KEY_LABELS[key] ?? humanize(key), value: formatScalar(key, value) });
  }

  const measures: Measure[] = [];
  const values = details["mesures"];
  const outliers = details["plus_ecartees"];
  if (values && typeof values === "object" && !Array.isArray(values)) {
    const deviations = new Map<string, number>();
    if (Array.isArray(outliers)) {
      for (const o of outliers as Array<{ mesure?: string; z_robuste?: number }>) {
        if (o.mesure && typeof o.z_robuste === "number") deviations.set(o.mesure, o.z_robuste);
      }
    }
    for (const [key, value] of Object.entries(values as Record<string, unknown>)) {
      const z = deviations.get(key);
      measures.push({
        key,
        label: MEASURE_LABELS[key] ?? humanize(key),
        value: formatScalar(key, value),
        deviation: z === undefined ? undefined : `écart ${z >= 0 ? "+" : ""}${formatNumber(z, 1)}`,
        outlier: z !== undefined,
      });
    }
    // Les mesures atypiques d'abord
    measures.sort((a, b) => Number(b.outlier) - Number(a.outlier));
  }

  return { rows, measures };
}
