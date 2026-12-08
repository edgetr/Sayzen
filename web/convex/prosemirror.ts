import { ProsemirrorSync } from "@convex-dev/prosemirror-sync";
import { components } from "./_generated/api";
import type { DataModel } from "./_generated/dataModel";
import { everyone, requireRole, writers } from "./access";

/** A shared note's text, synced between everyone who has it open. The document's id is the note's id. */
export const prosemirrorSync = new ProsemirrorSync<string>(components.prosemirrorSync);

export const { getSnapshot, submitSnapshot, latestVersion, getSteps, submitSteps } = prosemirrorSync.syncApi<DataModel>({
  // Members read; owners and editors write. Every call is checked, so a removed member stops syncing at once.
  checkRead: async (ctx, id) => { await requireRole(ctx, id, everyone); },
  checkWrite: async (ctx, id) => {
    const { note } = await requireRole(ctx, id, writers);
    const now = Date.now();
    // At most once a second, so a burst of typing doesn't rewrite the row for every step.
    if (now - note.updatedAt > 1_000) await ctx.db.patch(note._id, { updatedAt: now });
  },
});
