import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import App from "./App";
// Ordre important : index.css (variables et composants de base) avant App.css (mise en page et pages)
import "./index.css";
import "./App.css";

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <App />
  </StrictMode>,
);
