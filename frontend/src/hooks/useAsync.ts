/**
 * useAsync.ts : charge des données asynchrones et expose { data, error, loading, reload }.
 *
 * Évite de répéter dans chaque page le schéma « chargement / erreur / résultat ». `updatedAt` est l'heure du dernier
 * chargement réussi.
 *  - `key` : texte qui identifie la requête (ex. le mode et les filtres). Quand il change, les données sont rechargées.
 *  - Une réponse tardive d'une requête déjà remplacée est ignorée (changement de filtre rapide).
 */
import { useCallback, useEffect, useRef, useState } from "react";

export function useAsync<T>(loader: () => Promise<T>, key: string) {
  const loaderRef = useRef(loader);
  const [tick, setTick] = useState(0);
  const [state, setState] = useState<{ data: T | null; error: string | null; loading: boolean; updatedAt: Date | null }>({
    data: null,
    error: null,
    loading: true,
    updatedAt: null,
  });

  useEffect(() => {
    loaderRef.current = loader;
  });

  useEffect(() => {
    let cancelled = false;
    loaderRef.current()
      .then((data) => !cancelled && setState({ data, error: null, loading: false, updatedAt: new Date() }))
      .catch((e: unknown) =>
        !cancelled && setState((s) => ({ ...s, error: e instanceof Error ? e.message : String(e), loading: false })));
    return () => {
      cancelled = true;
    };
  }, [key, tick]);

  // Référence stable : peut figurer sans risque dans les dépendances d'un effet (minuteur d'actualisation)
  const reload = useCallback(() => {
    setState((s) => ({ ...s, loading: true, error: null }));
    setTick((t) => t + 1);
  }, []);
  return { ...state, reload };
}
