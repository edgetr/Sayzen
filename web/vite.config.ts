import { defineConfig, type Plugin } from "vite";
import react from "@vitejs/plugin-react";
import tailwindcss from "@tailwindcss/vite";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const repo = path.resolve(__dirname, "..");
// The app writes its bridge address and a fresh token here each time it starts with SAYZEN_DEV_BRIDGE=1.
function bridgeHandoff(): { url: string; token: string } {
  try {
    const file = path.join(os.homedir(), "Library/Application Support/Sayzen/dev-bridge.json");
    const value = JSON.parse(fs.readFileSync(file, "utf8"));
    return { url: process.env.SAYZEN_DEV_BRIDGE_URL ?? value.url, token: String(value.token ?? "") };
  } catch {
    return { url: process.env.SAYZEN_DEV_BRIDGE_URL ?? "http://127.0.0.1:47800", token: "" };
  }
}

// `npm run dev` serves the pages two ways:
//   /, /voice.html, /island.html, /toast.html — against the real app, started with SAYZEN_DEV_BRIDGE=1 (dev/bridge-client.js)
//   /dev/*.html                   — against the simulated engine in dev/mock, no app needed
// In the app, native code injects public/sayzen-bridge.js instead.
function devEngine(): Plugin {
  return {
    name: "sayzen-dev-engine",
    apply: "serve",
    transformIndexHtml(_html, context) {
      if (context.path.startsWith("/dev/")) return [];
      const bridge = bridgeHandoff();
      const surface = context.path.includes("island") ? "command-modal" : context.path.includes("voice") ? "overlay" : context.path.includes("toast") ? "toast" : "main";
      return [
        { tag: "script", children: `window.__SAYZEN_DEV_BRIDGE__=${JSON.stringify(bridge.url)};window.__SAYZEN_DEV_TOKEN__=${JSON.stringify(bridge.token)};window.__SAYZEN_SURFACE__=${JSON.stringify(surface)};window.__SAYZEN_ALLOW_NETWORK__=true;`, injectTo: "head-prepend" },
        { tag: "script", attrs: { src: "/dev/bridge-client.js" }, injectTo: "head-prepend" },
        { tag: "script", attrs: { src: "/sayzen-bridge.js" }, injectTo: "head-prepend" },
      ];
    },
  };
}

// Built pages load only bundled files and reach the engine through the injected bridge, never the network.
const contentSecurityPolicy = "default-src 'self' data: blob:; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; connect-src 'self'; media-src 'self' data: blob:; object-src 'none'; base-uri 'self'; form-action 'none'";
function securityPolicy(): Plugin {
  return {
    name: "sayzen-content-security-policy",
    apply: "build",
    transformIndexHtml() {
      return [{ tag: "meta", attrs: { "http-equiv": "Content-Security-Policy", content: contentSecurityPolicy }, injectTo: "head-prepend" }];
    },
  };
}

export default defineConfig(({ command }) => ({
  // The app serves these pages from Resources/Web/app; the dev server serves them from the root.
  base: command === "build" ? "/app/" : "/",
  plugins: [react(), tailwindcss(), devEngine(), securityPolicy()],
  resolve: { alias: { "@": path.resolve(__dirname, "src"), "@i18n": path.join(repo, "i18n") } },
  server: { port: 5173, strictPort: true, fs: { allow: [repo] } },
  build: {
    // The app serves every page from Resources/Web/app.
    outDir: path.join(repo, "Resources/Web/app"),
    emptyOutDir: true,
    rollupOptions: {
      input: {
        main: path.join(__dirname, "index.html"),
        voice: path.join(__dirname, "voice.html"),
        island: path.join(__dirname, "island.html"),
        toast: path.join(__dirname, "toast.html"),
      },
    },
  },
}));
