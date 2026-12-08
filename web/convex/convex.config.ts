import { defineApp } from "convex/server";
import prosemirrorSync from "@convex-dev/prosemirror-sync/convex.config.js";

const app = defineApp();
// Each shared note's text, as ProseMirror steps and snapshots (co-editing through prosemirror-collab).
app.use(prosemirrorSync);
export default app;
