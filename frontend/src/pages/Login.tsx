import { type FormEvent, useEffect, useState } from "react";
import { Navigate, useNavigate } from "react-router-dom";
import { Spinner } from "../components/StateViews";
import { useAuth } from "../hooks/useAuth";

const APP_NAME = "SupplyBridge Monitor";

/** Clé de stockage de l'identifiant mémorisé par « Se souvenir de moi ». Le mot de passe n'est jamais conservé. */
const REMEMBER_KEY = "supplybridge.login.id";

function readRememberedLogin(): string {
  try {
    return localStorage.getItem(REMEMBER_KEY) ?? "";
  } catch {
    return ""; // stockage indisponible (navigation privée stricte) : on ne mémorise simplement rien
  }
}

function writeRememberedLogin(value: string | null): void {
  try {
    if (value) localStorage.setItem(REMEMBER_KEY, value);
    else localStorage.removeItem(REMEMBER_KEY);
  } catch {
    /* sans conséquence : l'identifiant sera simplement à retaper */
  }
}

/**
 * Écran de connexion.
 *
 * L'identifiant et le mot de passe sont vérifiés par l'API, qui répond par un jeton de session : aucun secret
 * n'est conservé dans le navigateur. « Se souvenir de moi » ne mémorise que l'identifiant, pour préremplir le
 * champ à la visite suivante.
 */
export default function LoginPage() {
  const { user, login } = useAuth();
  const navigate = useNavigate();

  const [loginId, setLoginId] = useState(readRememberedLogin);
  const [prefilled] = useState(() => loginId !== ""); // sert à placer le curseur sur le bon champ à l'ouverture
  const [password, setPassword] = useState("");
  const [showPassword, setShowPassword] = useState(false);
  const [remember, setRemember] = useState(prefilled);
  const [error, setError] = useState<string | null>(null);
  const [info, setInfo] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);

  // Le formulaire peut être envoyé quand les deux champs sont renseignés
  const canSubmit = loginId.trim() !== "" && password !== "";

  useEffect(() => {
    const previous = document.title;
    document.title = `Connexion · ${APP_NAME}`;
    return () => {
      document.title = previous;
    };
  }, []);

  // Déjà connecté : inutile de montrer le formulaire
  if (user) return <Navigate to="/" replace />;

  async function onSubmit(e: FormEvent) {
    e.preventDefault();
    setError(null);
    setInfo(null);

    // Garde-fou : la touche Entrée peut soumettre le formulaire alors que le bouton est inactif
    if (!canSubmit) return;
    const id = loginId.trim();

    setLoading(true);
    try {
      await login(id, password);
      writeRememberedLogin(remember ? id : null);
      navigate("/", { replace: true });
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    } finally {
      setLoading(false);
    }
  }

  return (
    <div className="lg-page">
      <h1 className="lg-brand">{APP_NAME}</h1>

      <main className="lg-card">
        <h2 className="lg-title">Connectez-vous</h2>
        <p className="lg-subtitle">Accédez à la supervision des flux et du portail fournisseur.</p>

        <form onSubmit={onSubmit} noValidate>
          <div className="lg-group">
            <label className="lg-label" htmlFor="lg-identifier">
              Identifiant
            </label>
            <input
              id="lg-identifier"
              className="lg-input"
              type="text"
              autoComplete="username"
              placeholder="Entrez votre identifiant"
              value={loginId}
              onChange={(e) => setLoginId(e.target.value)}
              autoFocus={!prefilled}
            />
          </div>

          <div className="lg-group">
            <label className="lg-label" htmlFor="lg-password">
              Mot de passe
            </label>
            <div className="lg-field">
              <input
                id="lg-password"
                className="lg-input lg-input--password"
                type={showPassword ? "text" : "password"}
                autoComplete="current-password"
                placeholder="Entrez votre mot de passe"
                value={password}
                onChange={(e) => setPassword(e.target.value)}
                autoFocus={prefilled}
              />
              <button
                type="button"
                className="lg-eye"
                onClick={() => setShowPassword((v) => !v)}
                title={showPassword ? "Masquer le mot de passe" : "Afficher le mot de passe"}
                aria-label={showPassword ? "Masquer le mot de passe" : "Afficher le mot de passe"}
                aria-pressed={showPassword}
              >
                {showPassword ? (
                  <svg viewBox="0 0 24 24" aria-hidden="true">
                    <path d="M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19m-6.72-1.07a3 3 0 1 1-4.24-4.24" />
                    <line x1="1" y1="1" x2="23" y2="23" />
                  </svg>
                ) : (
                  <svg viewBox="0 0 24 24" aria-hidden="true">
                    <path d="M1 12s4-8 11-8 11 8 11 8-4 8-11 8-11-8-11-8z" />
                    <circle cx="12" cy="12" r="3" />
                  </svg>
                )}
              </button>
            </div>
          </div>

          <div className="lg-options">
            <label className="lg-remember">
              <input type="checkbox" checked={remember} onChange={(e) => setRemember(e.target.checked)} />
              Se souvenir de moi
            </label>
            {/* Pas de réinitialisation en libre-service : les comptes sont gérés par l'administrateur */}
            <button
              type="button"
              className="lg-forgot"
              onClick={() =>
                setInfo(
                  "La réinitialisation du mot de passe est assurée par votre administrateur. Contactez-le pour obtenir un nouveau mot de passe.",
                )
              }
            >
              Mot de passe oublié ?
            </button>
          </div>

          {error && (
            <div className="lg-error" role="alert">
              {error}
            </div>
          )}
          {info && (
            <div className="lg-info" role="status">
              {info}
            </div>
          )}

          <button type="submit" className={`lg-submit${canSubmit ? " is-ready" : ""}`} disabled={!canSubmit || loading}>
            {loading ? (
              <>
                <Spinner /> Connexion en cours…
              </>
            ) : (
              "Se connecter"
            )}
          </button>
        </form>
      </main>

      <footer className="lg-footer">
        <img src="/logo-sabc.png" alt="Boissons du Cameroun" />
      </footer>
    </div>
  );
}