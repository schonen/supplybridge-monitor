/** types.ts : formes des données renvoyées par l'API (miroir des schémas Pydantic du backend). */

export type Severity = "low" | "medium" | "high" | "critical";
export type Role = "read" | "admin";

export interface Page<T> {
  items: T[];
  total: number;
  limit: number;
  offset: number;
}

export interface LoginResult {
  access_token: string;
  expires_at: string;
  user: string;
  role: Role;
}

export interface Anomaly {
  anomaly_id: number;
  mode: string;
  flow: string;
  anomaly_type: string;
  rule_name: string;
  severity: Severity;
  severity_rank: number;
  score: number | null;
  description: string | null;
  detected_at: string;
  event_ts: string;
  event_local_ts: string | null;
  run_id: string;
  file_name: string | null;
  resolved: boolean;
  resolved_at: string | null;
  resolved_by: string | null;
  resolution_note: string | null;
  details: Record<string, unknown> | null;
}

export interface SummaryItem {
  flow: string;
  severity: Severity;
  n: number;
}

export interface DailyItem {
  day_local: string;
  flow: string;
  severity: Severity;
  n: number;
  n_open: number;
}

export interface FlowHealth {
  mode: string;
  flow: string;
  last_event_ts: string | null;
  last_run_end_ts: string | null;
  hours_since_last_run: number | null;
  runs_7d: number;
  runs_not_ok_7d: number;
  anomalies_open: number;
  anomalies_open_high: number;
}

export interface DetectionRun {
  id: number;
  started_at: string;
  mode: string;
  flow: string;
  n_events: number | null;
  n_rules: number | null;
  n_zscore: number | null;
  n_ml: number | null;
  n_inserted: number | null;
  duration_ms: number | null;
}
