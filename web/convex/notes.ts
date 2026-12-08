import type { Node } from "@tiptap/pm/model";
import { v } from "convex/values";
import { components } from "./_generated/api";
import type { Doc, Id } from "./_generated/dataModel";
import { mutation, query, type MutationCtx, type QueryCtx } from "./_generated/server";
import { currentUser, ensureUser, everyone, fail, limits, membership, person, requireRole, validEmail, validTitle, writers } from "./access";
import { appendTransform, losesInSharing, parseMarkdown, replaceTransform, schema, toMarkdown } from "./markdown";
import { prosemirrorSync } from "./prosemirror";
import { mapConcurrent } from "./asyncWork";

const role = v.union(v.literal("editor"), v.literal("viewer"));
const turn = v.object({ speaker: v.string(), start: v.number(), end: v.number(), text: v.string() });
const meeting = v.object({ serviceName: v.string(), startedAt: v.union(v.number(), v.null()), durationMs: v.union(v.number(), v.null()), transcript: v.optional(v.array(turn)) });

/** The note's text as the shared document, refused when it wouldn't survive whole: something the editor can't hold (a
 *  picture) is never dropped on the way. */
function validMarkdown(markdown: string) {
  if (markdown.length > limits.markdown) fail("invalid", `A note holds at most ${limits.markdown} characters.`);
  let doc: Node | null = null;
  try { doc = parseMarkdown(markdown); } catch { /* refused below */ }
  if (!doc || losesInSharing(markdown, doc)) fail("lossy", "This text has something a shared note can't hold yet (a picture, for one), so it would be lost. Take it out first.");
  return doc;
}

function fitting(doc: Node) {
  const markdown = toMarkdown(doc);
  if (markdown.length > limits.markdown) fail("invalid", `A note holds at most ${limits.markdown} characters.`);
  return markdown;
}

function validMeeting(value: Doc<"notes">["meeting"]) {
  if (!value) return undefined;
  const transcript = value.transcript;
  if (transcript && (transcript.length > limits.transcriptTurns || transcript.reduce((total, item) => total + item.text.length, 0) > limits.transcriptText)) {
    fail("invalid", "This transcript is too long to share.");
  }
  return { ...value, serviceName: value.serviceName.slice(0, 80), transcript: transcript?.map(item => ({ ...item, speaker: item.speaker === "you" ? "you" : "them" })) };
}

async function people(ctx: QueryCtx, note: Id<"notes">) {
  const [members, invitations] = await Promise.all([
    ctx.db.query("members").withIndex("by_note", q => q.eq("note", note)).collect(),
    ctx.db.query("invitations").withIndex("by_note", q => q.eq("note", note)).collect(),
  ]);
  return { members, invitations };
}

async function latestVersion(ctx: QueryCtx, id: string): Promise<number> {
  return (await ctx.runQuery(components.prosemirrorSync.lib.latestVersion, { id })) ?? 0;
}

/** The notes shared with the person and the ones they share, newest first; null when signed out. */
export const list = query({
  args: {},
  handler: async ctx => {
    const user = await currentUser(ctx);
    if (!user) return null;
    const mine = await ctx.db.query("members").withIndex("by_user", q => q.eq("user", user._id)).collect();
    const notes = await mapConcurrent(mine, async member => {
      const note = await ctx.db.get(member.note);
      if (!note) return null;
      const [owner, { members, invitations }, version] = await Promise.all([
        ctx.db.get(note.owner), people(ctx, note._id), latestVersion(ctx, note._id),
      ]);
      return {
        id: note._id, title: note.title, kind: note.kind, role: member.role, owner: owner ? person(owner) : null,
        members: members.length, invited: member.role === "owner" ? invitations.length : 0,
        version, revision: note.revision ?? 0, createdAt: note.createdAt, updatedAt: note.updatedAt,
      };
    });
    return notes.filter(note => note !== null).sort((a, b) => b.updatedAt - a.updatedAt);
  },
});

/** One shared note's people: its members (everyone sees them), open invitations (the owner sees them) and who has it
 *  open (`here`: the time each was last seen; the page counts only the last minute). */
export const get = query({
  args: { id: v.string() },
  handler: async (ctx, { id }) => {
    const { user, note, member } = await requireRole(ctx, id, everyone);
    const [{ members, invitations }, presence] = await Promise.all([
      people(ctx, note._id),
      ctx.db.query("presence").withIndex("by_note", q => q.eq("note", note._id)).collect(),
    ]);
    const [memberPeople, presentPeople] = await Promise.all([
      mapConcurrent(members, async item => {
        const who = await ctx.db.get(item.user);
        return who ? { ...person(who), role: item.role, you: who._id === user._id } : null;
      }),
      mapConcurrent(presence.filter(seen => seen.user !== user._id), async seen => {
        const who = await ctx.db.get(seen.user);
        return who ? { ...person(who), at: seen.at } : null;
      }),
    ]);
    const shown = memberPeople.filter(who => who !== null);
    const order = { owner: 0, editor: 1, viewer: 2 };
    shown.sort((a, b) => order[a.role] - order[b.role] || (a.name ?? a.email ?? "").localeCompare(b.name ?? b.email ?? ""));
    const here = presentPeople.filter(who => who !== null);
    return {
      id: note._id, title: note.title, kind: note.kind, role: member.role, members: shown,
      invitations: member.role === "owner" ? invitations.map(item => ({ id: item._id, email: item.email, role: item.role, createdAt: item.createdAt })) : [],
      here, transcriptShared: !!note.meeting?.transcript, createdAt: note.createdAt, updatedAt: note.updatedAt,
    };
  },
});

/** The note as it is now (its latest snapshot and every step since), in Markdown: what each member's own copy keeps. */
export const content = query({
  args: { id: v.string() },
  handler: async (ctx, { id }) => {
    const { note } = await requireRole(ctx, id, everyone);
    // getDoc only reads (runQuery); a query's context has it.
    const { doc, version } = await prosemirrorSync.getDoc(ctx as unknown as MutationCtx, note._id, schema);
    return { id: note._id, title: note.title, kind: note.kind, version, revision: note.revision ?? 0, markdown: toMarkdown(doc), meeting: note.meeting ?? null, updatedAt: note.updatedAt };
  },
});

/** Shares a note: the person becomes its owner and the server gets its title and text. A meeting's transcript comes
 *  only when the owner chose to include it. */
export const share = mutation({
  args: { title: v.string(), kind: v.string(), markdown: v.string(), meeting: v.optional(meeting) },
  handler: async (ctx, args) => {
    const user = await ensureUser(ctx);
    const owned = await ctx.db.query("notes").withIndex("by_owner", q => q.eq("owner", user._id)).take(limits.owned + 1);
    if (owned.length >= limits.owned) fail("limit", `You can share at most ${limits.owned} notes.`);
    const doc = validMarkdown(args.markdown);
    const now = Date.now();
    const kind = ["note", "meeting", "sayzen"].includes(args.kind) ? args.kind : "note";
    const id = await ctx.db.insert("notes", { title: validTitle(args.title), kind, owner: user._id, createdAt: now, updatedAt: now, meeting: kind === "meeting" ? validMeeting(args.meeting) : undefined });
    await ctx.db.insert("members", { note: id, user: user._id, role: "owner", addedAt: now });
    await prosemirrorSync.create(ctx, id, doc.toJSON());
    return { id, version: 1 };
  },
});

export const rename = mutation({
  args: { id: v.string(), title: v.string() },
  handler: async (ctx, { id, title }) => {
    const { note } = await requireRole(ctx, id, writers);
    const next = validTitle(title);
    if (next !== note.title) await ctx.db.patch(note._id, { title: next, updatedAt: Date.now() });
    return null;
  },
});

/** Sayzen's own edit (notes_edit): the whole new text, made from the text at `version`. Refused (`stale`) when the
 *  shared text has moved on since, so a full replacement never removes what someone wrote after it was read; Sayzen
 *  then reads the note again. Otherwise the smallest change, applied as steps, so open editors take it in like anyone's
 *  typing. */
export const replaceText = mutation({
  args: { id: v.string(), markdown: v.string(), version: v.number(), title: v.optional(v.string()) },
  handler: async (ctx, args) => {
    const { note } = await requireRole(ctx, args.id, writers);
    const next = validMarkdown(args.markdown);
    if (await latestVersion(ctx, note._id) !== args.version) fail("stale", "This shared note changed after that text was read.");
    const doc = await prosemirrorSync.transform(ctx, note._id, schema, current => replaceTransform(current, next), { clientId: "sayzen" });
    const patch: Partial<Doc<"notes">> = { updatedAt: Date.now() };
    if (args.title !== undefined) patch.title = validTitle(args.title);
    await ctx.db.patch(note._id, patch);
    return { version: await latestVersion(ctx, note._id), markdown: toMarkdown(doc) };
  },
});

/** Sayzen's own addition (notes_append): after the end of the shared text as it is now, in the same transaction, so
 *  whatever anyone wrote meanwhile stays. */
export const appendText = mutation({
  args: { id: v.string(), markdown: v.string() },
  handler: async (ctx, args) => {
    const { note } = await requireRole(ctx, args.id, writers);
    const addition = validMarkdown(args.markdown);
    if (addition.textContent.trim() === "" && addition.childCount <= 1) fail("invalid", "There's nothing to add.");
    const doc = await prosemirrorSync.transform(ctx, note._id, schema, current => appendTransform(current, addition), { clientId: "sayzen" });
    // Too long, and the whole mutation (the steps too) is rolled back.
    const markdown = fitting(doc);
    await ctx.db.patch(note._id, { updatedAt: Date.now() });
    return { version: await latestVersion(ctx, note._id), markdown };
  },
});

/** The owner includes a meeting's transcript, or takes it back out. */
export const setTranscript = mutation({
  args: { id: v.string(), transcript: v.union(v.array(turn), v.null()) },
  handler: async (ctx, { id, transcript }) => {
    const { note } = await requireRole(ctx, id, ["owner"]);
    if (note.kind !== "meeting" || !note.meeting) fail("invalid", "Only a meeting note has a transcript.");
    // A new revision, so every member's copy takes the change (the text's version doesn't move).
    await ctx.db.patch(note._id, { meeting: validMeeting({ ...note.meeting, transcript: transcript ?? undefined }), revision: (note.revision ?? 0) + 1, updatedAt: Date.now() });
    return null;
  },
});

export const invite = mutation({
  args: { id: v.string(), email: v.string(), role },
  handler: async (ctx, args) => {
    const { user, note } = await requireRole(ctx, args.id, ["owner"]);
    const email = validEmail(args.email);
    if (email === user.email) fail("self", "That's you.");
    const { members, invitations } = await people(ctx, note._id);
    for (const item of members) {
      const who = await ctx.db.get(item.user);
      if (who?.email === email) fail("already_member", "They already have this note.");
    }
    const existing = invitations.find(item => item.email === email);
    if (existing) { await ctx.db.patch(existing._id, { role: args.role }); return { id: existing._id }; }
    if (members.length + invitations.length >= limits.people) fail("limit", `A note is shared with at most ${limits.people} people.`);
    return { id: await ctx.db.insert("invitations", { note: note._id, email, role: args.role, invitedBy: user._id, createdAt: Date.now() }) };
  },
});

export const cancelInvitation = mutation({
  args: { id: v.string(), invitation: v.id("invitations") },
  handler: async (ctx, args) => {
    const { note } = await requireRole(ctx, args.id, ["owner"]);
    const invitation = await ctx.db.get(args.invitation);
    if (invitation?.note === note._id) await ctx.db.delete(invitation._id);
    return null;
  },
});

export const setRole = mutation({
  args: { id: v.string(), user: v.id("users"), role },
  handler: async (ctx, args) => {
    const { note } = await requireRole(ctx, args.id, ["owner"]);
    const member = await membership(ctx, note._id, args.user);
    if (!member) fail("not_found", "They don't have this note.");
    if (member.role === "owner") fail("forbidden", "The owner stays the owner.");
    await ctx.db.patch(member._id, { role: args.role });
    return null;
  },
});

export const removeMember = mutation({
  args: { id: v.string(), user: v.id("users") },
  handler: async (ctx, args) => {
    const { note } = await requireRole(ctx, args.id, ["owner"]);
    const member = await membership(ctx, note._id, args.user);
    if (!member) return null;
    if (member.role === "owner") fail("forbidden", "The owner stays the owner.");
    await removeFromNote(ctx, note._id, args.user);
    return null;
  },
});

/** Someone the note was shared with gives it back; their own copy stays on their computer. */
export const leave = mutation({
  args: { id: v.string() },
  handler: async (ctx, { id }) => {
    const { user, note, member } = await requireRole(ctx, id, everyone);
    if (member.role === "owner") fail("forbidden", "The owner stops sharing instead.");
    await removeFromNote(ctx, note._id, user._id);
    return null;
  },
});

/** The owner stops sharing: the note, its text, members and invitations leave the server. Everyone keeps the copy on
 *  their own computer. */
export const unshare = mutation({
  args: { id: v.string() },
  handler: async (ctx, { id }) => {
    const { note } = await requireRole(ctx, id, ["owner"]);
    const { members, invitations } = await people(ctx, note._id);
    for (const row of [...members, ...invitations]) await ctx.db.delete(row._id);
    for (const row of await ctx.db.query("presence").withIndex("by_note", q => q.eq("note", note._id)).collect()) await ctx.db.delete(row._id);
    await ctx.runMutation(components.prosemirrorSync.lib.deleteDocument, { id: note._id });
    await ctx.db.delete(note._id);
    return null;
  },
});

/** "I have this note open": members see it in words. The page calls it every 20 s while the note is open. */
export const here = mutation({
  args: { id: v.string() },
  handler: async (ctx, { id }) => {
    const { user, note } = await requireRole(ctx, id, everyone);
    const seen = await ctx.db.query("presence").withIndex("by_note_user", q => q.eq("note", note._id).eq("user", user._id)).unique();
    if (seen) await ctx.db.patch(seen._id, { at: Date.now() });
    else await ctx.db.insert("presence", { note: note._id, user: user._id, at: Date.now() });
    return null;
  },
});

export const away = mutation({
  args: { id: v.string() },
  handler: async (ctx, { id }) => {
    const user = await currentUser(ctx);
    const note = ctx.db.normalizeId("notes", id);
    if (!user || !note) return null;
    const seen = await ctx.db.query("presence").withIndex("by_note_user", q => q.eq("note", note).eq("user", user._id)).unique();
    if (seen) await ctx.db.delete(seen._id);
    return null;
  },
});

async function removeFromNote(ctx: MutationCtx, note: Id<"notes">, user: Id<"users">) {
  const member = await membership(ctx, note, user);
  if (member) await ctx.db.delete(member._id);
  const seen = await ctx.db.query("presence").withIndex("by_note_user", q => q.eq("note", note).eq("user", user)).unique();
  if (seen) await ctx.db.delete(seen._id);
}
