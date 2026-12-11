/**
 * api.ts : client HTTP de l'API de supervision.
 *
 * - Toutes les requêtes passent par /api/v1 (relayé par nginx ; le préfixe vient de /config.js).
 * - L'authentification est un jeton de session placé dans « Authorization: Bearer ». Il est conservé dans
 *   sessionStorage (effacé à la fermeture de l'onglet) ; AUCUN mot de passe ni clé d'API n'est stocké dans le navigateur.
 * - Une réponse 401 (jeton expiré ou refusé) déclenche l'événement « auth:expired » : l'interface retourne à la connexion.
 * - Le portail ne présente que les données de production : le filtre « mode » est ajouté ici, une seule fois,
 *   pour toutes les requêtes de lecture.
 */
import { config } from "../lib/config";
import type { Anomaly, DailyItem, DetectionRun, FlowHealth, LoginResult, Page, SummaryItem } from "../types";

const BASE = `${config.apiBaseUrl}/v1`;
const TOKEN_KEY = "supervision.token";

/** Provenance des données exposées par le portail. */
const DATA_MODE = "Production";

export const tokenStore = {
  get: () => sessionStorage.getItem(TOKEN_KEY),
  set: (token: string) => sessionStorage.setItem(TOKEN_KEY, token),
  clear: () => sessionStorage.removeItem(TOKEN_KEY),
};

/** Erreur renvoyée par l'API, avec son code HTTP et un message lisible. */
export class ApiError extends Error {
  readonly status: number;
  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

type Query = Record<string, string | number | boolean | undefined | null>;

function queryString(query?: Query): string {
  const params = new URLSearchParams();
  for (const [key, value] of Object.entries(query ?? {})) {
    if (value !== undefined && value !== null && value !== "") params.set(key, String(value));
  }
  const s = params.toString();
  return s ? `?${s}` : "";
}

/** Transforme la réponse d'erreur de FastAPI (détail texte ou liste de validation) en phrase lisible. */
function errorMessage(status: number, body: unknown): string {
  const detail = (body as { detail?: unknown } | null)?.detail;
  if (typeof detail === "string") return detail;
  if (Array.isArray(detail)) {
    return (
      detail
        .map((d) => (d as { msg?: string }).msg)
        .filter(Boolean)
        .join(" ; ") || `Erreur ${status}`
    );
  }
  return `Erreur ${status}`;
}

async function request<T>(method: string, path: string, options: { query?: Query; body?: unknown } = {}): Promise<T> {
  const headers: Record<string, string> = { Accept: "application/json" };
  const token = tokenStore.get();
  if (token) headers.Authorization = `Bearer ${token}`;
  if (options.body !== undefined) headers["Content-Type"] = "application/json";

  let response: Response;
  try {
    response = await fetch(`${BASE}${path}${queryString(options.query)}`, {
      method,
      headers,
      body: options.body !== undefined ? JSON.stringify(options.body) : undefined,
    });
  } catch {
    throw new ApiError(0, "Serveur injoignable. Vérifiez la connexion réseau.");
  }

  const body = await response.json().catch(() => null);
  if (!response.ok) {
    if (response.status === 401 && path !== "/auth/login") window.dispatchEvent(new Event("auth:expired"));
    throw new ApiError(response.status, errorMessage(response.status, body));
  }
  return body as T;
}

// --- Authentification ---
export const login = (loginId: string, password: string) =>
  request<LoginResult>("POST", "/auth/login", { body: { login_id: loginId, password } });
export const fetchMe = () => request<{ user: string; role: string }>("GET", "/auth/me");

// --- Anomalies ---
export interface AnomalyFilters {
  flow?: string;
  severity?: string;
  resolved?: boolean;
  rule_name?: string;
  sort?: "event_ts" | "detected_at" | "score" | "severity";
  order?: "asc" | "desc";
  limit?: number;
  offset?: number;
}
export const fetchAnomalies = (filters: AnomalyFilters) =>
  request<Page<Anomaly>>("GET", "/anomalies", { query: { ...filters, mode: DATA_MODE } });
export const fetchSummary = () => request<SummaryItem[]>("GET", "/anomalies/summary", { query: { mode: DATA_MODE } });
export const fetchDaily = () => request<DailyItem[]>("GET", "/anomalies/daily", { query: { mode: DATA_MODE } });
export const resolveAnomaly = (id: number, resolvedBy: string, note: string) =>
  request<Anomaly>("POST", `/anomalies/${id}/resolve`, { body: { resolved_by: resolvedBy, note } });
export const reopenAnomaly = (id: number) => request<Anomaly>("POST", `/anomalies/${id}/reopen`);

// --- Santé des flux et détection ---
export const fetchFlows = () => request<FlowHealth[]>("GET", "/flows", { query: { mode: DATA_MODE } });
export const fetchDetectionRuns = (flow = "", limit = 100) =>
  request<DetectionRun[]>("GET", "/detection/runs", { query: { mode: DATA_MODE, flow: flow || undefined, limit } });
export const startDetection = (flow: string) =>
  request<{ status: string }>("POST", "/detection/run", { body: { mode: DATA_MODE, flow } });
