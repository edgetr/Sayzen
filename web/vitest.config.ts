import { defineConfig } from "vitest/config";

// The shared notes' server functions (web/convex) against Convex's test backend, and the pages' side of keeping their
// copies (src/lib/shared.test.ts): `npm run test:convex`.
export default defineConfig({
  test: {
    include: ["convex/**/*.test.ts", "src/**/*.test.ts"],
    environment: "edge-runtime",
    server: { deps: { inline: ["convex-test"] } },
  },
});
