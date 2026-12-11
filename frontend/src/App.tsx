import { BrowserRouter, Navigate, Route, Routes } from "react-router-dom";
import { Layout } from "./components/Layout";
import ProtectedRoute from "./components/ProtectedRoute";
import { AuthProvider } from "./hooks/useAuth";
import AnomaliesPage from "./pages/Anomalies";
import ClosedAnomaliesPage from "./pages/ClosedAnomalies";
import Dashboards from "./pages/Dashboards";
import DetectionPage from "./pages/Detection";
import HealthPage from "./pages/Health";
import LoginPage from "./pages/Login";
import ValidationPage from "./pages/Validation";

/**
 * Table des routes. /login est public ; tout le reste exige une session valide et s'affiche dans le cadre Layout
 * (barre haute + menu latéral). La page d'accueil est la liste des anomalies.
 */
export default function App() {
  return (
    <AuthProvider>
      <BrowserRouter>
        <Routes>
          <Route path="/login" element={<LoginPage />} />
          <Route element={<ProtectedRoute />}>
            <Route element={<Layout />}>
              <Route index element={<AnomaliesPage />} />
              <Route path="validation" element={<ValidationPage />} />
              <Route path="cloturees" element={<ClosedAnomaliesPage />} />
              <Route path="health" element={<HealthPage />} />
              <Route path="overview" element={<Navigate to="/health" replace />} />
              <Route path="detection" element={<DetectionPage />} />
              <Route path="dashboards" element={<Dashboards />} />
              <Route path="*" element={<Navigate to="/" replace />} />
            </Route>
          </Route>
        </Routes>
      </BrowserRouter>
    </AuthProvider>
  );
}
