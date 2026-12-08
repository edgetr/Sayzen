import { defineSchema, defineTable } from "convex/server";
import { v } from "convex/values";

/** The shared notes' server holds only what sharing needs: who signed in (from their sign-in), the notes someone chose
 *  to share, who may open each, and invitations by email. A note's text lives in the prosemirror-sync component, keyed
 *  by the note's id. Nothing else of Sayzen's (History, keys, other notes, recordings) ever reaches it. */
export default defineSchema({
  users: defineTable({
    /** `iss|sub` of the sign-in: Convex's own identifier for this person. */
    tokenIdentifier: v.string(),
    /** The sign-in's verified email, lowercased; null when the provider gave none or it isn't verified. */
    email: v.union(v.string(), v.null()),
    name: v.union(v.string(), v.null()),
  })
    .index("by_token", ["tokenIdentifier"])
    .index("by_email", ["email"]),

  notes: defineTable({
    title: v.string(),
    /** "note", "meeting" or "sayzen", as in the local note. */
    kind: v.string(),
    owner: v.id("users"),
    createdAt: v.number(),
    updatedAt: v.number(),
    /** Goes up whenever what each copy keeps besides the text and title changes (a meeting's details, its transcript
     *  included or taken out), so copies know to take it. Absent means 0. */
    revision: v.optional(v.number()),
    /** A meeting note's details, only what the owner chose to share. The transcript is absent unless they included it. */
    meeting: v.optional(
      v.object({
        serviceName: v.string(),
        startedAt: v.union(v.number(), v.null()),
        durationMs: v.union(v.number(), v.null()),
        transcript: v.optional(v.array(v.object({ speaker: v.string(), start: v.number(), end: v.number(), text: v.string() }))),
      }),
    ),
  }).index("by_owner", ["owner"]),

  members: defineTable({
    note: v.id("notes"),
    user: v.id("users"),
    role: v.union(v.literal("owner"), v.literal("editor"), v.literal("viewer")),
    addedAt: v.number(),
  })
    .index("by_note", ["note"])
    .index("by_user", ["user"])
    .index("by_note_user", ["note", "user"]),

  invitations: defineTable({
    note: v.id("notes"),
    /** Lowercased. Accepted only by someone signed in with this email, verified. */
    email: v.string(),
    role: v.union(v.literal("editor"), v.literal("viewer")),
    invitedBy: v.id("users"),
    createdAt: v.number(),
  })
    .index("by_note", ["note"])
    .index("by_email", ["email"])
    .index("by_note_email", ["note", "email"]),

  /** Who has the note open now, to say so in words ("Bob is here"). Rows older than a minute mean nothing. */
  presence: defineTable({
    note: v.id("notes"),
    user: v.id("users"),
    at: v.number(),
  })
    .index("by_note", ["note"])
    .index("by_note_user", ["note", "user"]),
});
