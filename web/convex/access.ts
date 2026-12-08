import { ConvexError } from "convex/values";
import type { Doc, Id } from "./_generated/dataModel";
import type { MutationCtx, QueryCtx } from "./_generated/server";

export type Role = "owner" | "editor" | "viewer";
export const writers: Role[] = ["owner", "editor"];
export const everyone: Role[] = ["owner", "editor", "viewer"];

export const limits = {
  title: 200,
  markdown: 400_000,
  /** Members and open invitations together, per note. */
  people: 50,
  /** Notes one person shares. */
  owned: 1_000,
  transcriptTurns: 5_000,
  transcriptText: 400_000,
};

/** A failure the page words by its `code` (i18n notes.share.errors.<code>). */
export function fail(code: string, message: string): never {
  throw new ConvexError({ code, message });
}

/** The verified email of the sign-in, lowercased; null when it isn't verified. */
export function verifiedEmail(identity: { email?: string; emailVerified?: boolean }): string | null {
  return identity.email && identity.emailVerified === true ? identity.email.trim().toLowerCase() : null;
}

/** The person signed in, when they have been seen (`users:ensure`); null when signed out. */
export async function currentUser(ctx: QueryCtx): Promise<Doc<"users"> | null> {
  const identity = await ctx.auth.getUserIdentity();
  if (!identity) return null;
  return await ctx.db.query("users").withIndex("by_token", q => q.eq("tokenIdentifier", identity.tokenIdentifier)).unique();
}

/** The person signed in, recorded (or brought up to date) from their sign-in. */
export async function ensureUser(ctx: MutationCtx): Promise<Doc<"users">> {
  const identity = await ctx.auth.getUserIdentity();
  if (!identity) fail("signed_out", "Sign in to share notes.");
  const email = verifiedEmail(identity);
  const name = identity.name?.trim() || identity.givenName?.trim() || null;
  const existing = await ctx.db.query("users").withIndex("by_token", q => q.eq("tokenIdentifier", identity.tokenIdentifier)).unique();
  if (existing) {
    if (existing.email !== email || existing.name !== name) await ctx.db.patch(existing._id, { email, name });
    return { ...existing, email, name };
  }
  const id = await ctx.db.insert("users", { tokenIdentifier: identity.tokenIdentifier, email, name });
  return (await ctx.db.get(id))!;
}

export async function requireUser(ctx: QueryCtx): Promise<Doc<"users">> {
  const user = await currentUser(ctx);
  if (!user) fail("signed_out", "Sign in to share notes.");
  return user;
}

/** The note's id from a string the page or the sync sends; null when it isn't one. */
export function noteId(ctx: QueryCtx, raw: string): Id<"notes"> | null {
  return ctx.db.normalizeId("notes", raw);
}

export async function membership(ctx: QueryCtx, note: Id<"notes">, user: Id<"users">) {
  return await ctx.db.query("members").withIndex("by_note_user", q => q.eq("note", note).eq("user", user)).unique();
}

/** The note and the person's place in it, when their role is one of `roles`. A note they can't open is "not found",
 *  the same as one that doesn't exist, so ids tell nobody anything. */
export async function requireRole(ctx: QueryCtx, raw: string, roles: Role[]) {
  const user = await requireUser(ctx);
  const id = noteId(ctx, raw);
  const note = id && await ctx.db.get(id);
  const member = note && await membership(ctx, note._id, user._id);
  if (!note || !member) fail("not_found", "This shared note isn't there, or it isn't shared with you.");
  if (!roles.includes(member.role)) fail("forbidden", member.role === "viewer" ? "This note is shared with you to read." : "Only the note's owner can do that.");
  return { user, note, member };
}

export function validTitle(raw: string): string {
  const title = raw.replace(/\s+/g, " ").trim();
  if (title.length > limits.title) fail("invalid", `A title has at most ${limits.title} characters.`);
  return title;
}

export function validEmail(raw: string): string {
  const email = raw.trim().toLowerCase();
  if (email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) fail("invalid_email", "That isn't an email address.");
  return email;
}

/** Who someone is, as members see them. */
export function person(user: Doc<"users">) {
  return { id: user._id, name: user.name, email: user.email };
}
