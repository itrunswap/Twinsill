import react from "@vitejs/plugin-react";
import { defineConfig } from "vite";

export default defineConfig({
  plugins: [react()],
  server: {
    host: "127.0.0.1",
    port: 5174,
    strictPort: true,
    proxy: {
      "/ops/api": {
        target: process.env.VITE_OPS_API_TARGET || "http://127.0.0.1:54002",
        // Keep the browser's Origin for the signaling server's origin check.
        changeOrigin: false,
      },
    },
  },
});
