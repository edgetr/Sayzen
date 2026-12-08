import { v } from "convex/values";
import { mutation, query } from "./_generated/server";
import { currentUser, ensureUser, fail, membership, person, verifiedEmail } from "./access";
import { mapConcurrent } from "./asyncWork";

/** Invitations waiting for the person: those to the email they signed in with, once that email is verified. */
export const mine = query({
  args: {},
  handler: async ctx => {
    const [identity, user] = await Promise.all([ctx.auth.getUserIdentity(), currentUser(ctx)]);
    const email = identity && verifiedEmail(identity);
    if (!user || !email) return [];
    const invitations = await ctx.db.query("invitations").withIndex("by_email", q => q.eq("email", email)).collect();
    const shown = await mapConcurrent(invitations, async invitation => {
      const [note, from, member] = await Promise.all([
        ctx.db.get(invitation.note), ctx.db.get(invitation.invitedBy), membership(ctx, invitation.note, user._id),
      ]);
      if (!note || member) return null;
      return { id: invitation._id, note: { id: note._id, title: note.title, kind: note.kind }, from: from ? person(from) : null, role: invitation.role, createdAt: invitation.createdAt };
    });
    return shown.filter(invitation => invitation !== null).sort((a, b) => b.createdAt - a.createdAt);
  },
});

async function own(ctx: Parameters<typeof ensureUser>[0], raw: string) {
  const user = await ensureUser(ctx);
  const identity = await ctx.auth.getUserIdentity();
  const email = identity && verifiedEmail(identity);
  const id = ctx.db.normalizeId("invitations", raw);
  const invitation = id && await ctx.db.get(id);
  // Someone else's invitation is "not found", like one that was withdrawn.
  if (!invitation || !email || invitation.email !== email) fail("not_found", "This invitation was withdrawn.");
  return { user, invitation };
}

export const accept = mutation({
  args: { id: v.string() },
  handler: async (ctx, { id }) => {
    const { user, invitation } = await own(ctx, id);
    const note = await ctx.db.get(invitation.note);
    if (!note) { await ctx.db.delete(invitation._id); fail("not_found", "This note isn't shared any more."); }
    if (!await membership(ctx, note._id, user._id)) await ctx.db.insert("members", { note: note._id, user: user._id, role: invitation.role, addedAt: Date.now() });
    await ctx.db.delete(invitation._id);
    return { id: note._id };
  },
});

export const decline = mutation({
  args: { id: v.string() },
  handler: async (ctx, { id }) => {
    const { invitation } = await own(ctx, id);
    await ctx.db.delete(invitation._id);
    return null;
  },
});
