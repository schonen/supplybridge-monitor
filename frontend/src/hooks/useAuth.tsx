/**
 * useAuth.tsx : état de connexion partagé par toute l'interface (contexte React).
 *
 * - `login` échange identifiant + mot de passe contre un jeton (voir services/api.ts).
 * - Au chargement, un jeton déjà présent dans la session est vérifié auprès de l'API (/auth/me).
 * - Si l'API répond 401 à n'importe quelle requête, l'événement « auth:expired » ramène à l'écran de connexion.
 */
import { createContext, type ReactNode, useCallback, useContext, useEffect, useMemo, useState } from "react";
import { fetchMe, login as apiLogin, tokenStore } from "../services/api";
import type { Role } from "../types";

interface AuthState {
  user: string | null;
  role: Role | null;
  /** Vrai tant que la validité d'un jeton existant est en cours de vérification. */
  checking: boolean;
  isAdmin: boolean;
  login: (loginId: string, password: string) => Promise<void>;
  logout: () => void;
}

const AuthContext = createContext<AuthState | null>(null);

export function AuthProvider({ children }: { children: ReactNode }) {
  const [user, setUser] = useState<string | null>(null);
  const [role, setRole] = useState<Role | null>(null);
  const [checking, setChecking] = useState<boolean>(() => tokenStore.get() !== null);

  const logout = useCallback(() => {
    tokenStore.clear();
    setUser(null);
    setRole(null);
  }, []);

  // Reprise de session : on interroge l'API plutôt que de faire confiance au contenu du navigateur.
  useEffect(() => {
    if (!tokenStore.get()) return;
    fetchMe()
      .then((me) => {
        setUser(me.user);
        setRole(me.role as Role);
      })
      .catch(() => tokenStore.clear())
      .finally(() => setChecking(false));
  }, []);

  useEffect(() => {
    window.addEventListener("auth:expired", logout);
    return () => window.removeEventListener("auth:expired", logout);
  }, [logout]);

  const login = useCallback(async (loginId: string, password: string) => {
    const result = await apiLogin(loginId, password);
    tokenStore.set(result.access_token);
    setUser(result.user);
    setRole(result.role);
  }, []);

  const value = useMemo<AuthState>(
    () => ({ user, role, checking, isAdmin: role === "admin", login, logout }),
    [user, role, checking, login, logout],
  );
  return <AuthContext.Provider value={value}>{children}</AuthContext.Provider>;
}

// eslint-disable-next-line react-refresh/only-export-components
export function useAuth(): AuthState {
  const ctx = useContext(AuthContext);
  if (!ctx) throw new Error("useAuth doit être utilisé dans <AuthProvider>");
  return ctx;
}
