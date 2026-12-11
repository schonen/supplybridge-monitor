import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

// Serveur de développement : `npm run dev` -> http://localhost:5173
// Les appels /api et /grafana sont relayés via Nginx (port 8080), exactement comme en production.
// Cela évite les problèmes de CORS et permet d'utiliser les mêmes URL relatives partout.
export default defineConfig({
  plugins: [react()],
  server: {
    port: 5173,
    proxy: {
      // On passe par Nginx (8080) car l'API n'est pas exposée sur le port 8000 en local
      "/api": { 
        target: "http://localhost:8080", 
        changeOrigin: true 
      },
      // On passe par Nginx (8080) qui sait parler à Grafana (3000)
      "/grafana": { 
        target: "http://localhost:8080", 
        changeOrigin: true, 
        ws: true // Conserve le support des WebSockets pour le temps réel de Grafana
      },
    },
  },
});