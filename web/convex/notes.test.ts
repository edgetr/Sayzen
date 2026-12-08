/// <reference types="vite/client" />
// Who may read and change a shared note, run against Convex's own test backend (convex-test): `npm run test:convex`.
import prosemirrorSync from "@convex-dev/prosemirror-sync/test";
import { convexTest } from "convex-test";
import { expect, test } from "vitest";
import { api } from "./_generated/api";
import schema from "./schema";

const modules = import.meta.glob("./**/*.ts");
const issuer = "https://clerk.example.dev";

function setup() {
  const t = convexTest(schema, modules);
  prosemirrorSync.register(t);
  const as = (name: string, verified = true) => t.withIdentity({ issuer, subject: `user_${name}`, tokenIdentifier: `${issuer}|user_${name}`, email: `${name}@example.com`, emailVerified: verified, name });
  return { t, alice: as("alice"), bob: as("bob"), carol: as("carol"), mallory: as("mallory"), unverifiedBob: as("bob", false) };
}
const code = async (work: Promise<unknown>) => {
  try { await work; return "ok"; } catch (error) { return (error as { data?: { code?: string } }).data?.code ?? String(error); }
};

test("parallel list hydration keeps each note's role, version, invitations and presence scoped", async () => {
  const { t, alice, bob, carol, mallory } = setup();
  for (const who of [alice, bob, carol, mallory]) await who.mutation(api.users.ensure, {});
  const ids: string[] = [];
  for (let index = 0; index < 6; index++) {
    const { id } = await alice.mutation(api.notes.share, { title: `Note ${index}`, kind: "note", markdown: "first" });
    ids.push(id);
    await alice.mutation(api.notes.invite, { id, email: "bob@example.com", role: index % 2 ? "viewer" : "editor" });
    const invitation = (await bob.query(api.invitations.mine, {})).find(item => item.note.id === id)!;
    await bob.mutation(api.invitations.accept, { id: invitation.id });
    await alice.mutation(api.notes.invite, { id, email: "carol@example.com", role: "viewer" });
    await alice.mutation(api.notes.appendText, { id, markdown: `second ${index}` });
    await bob.mutation(api.notes.here, { id });
    await t.run(async ctx => { await ctx.db.patch(ctx.db.normalizeId("notes", id)!, { updatedAt: index }); });
  }
  const owner = (await alice.query(api.notes.list, {}))!;
  const guest = (await bob.query(api.notes.list, {}))!;
  expect(owner.map(note => note.id)).toEqual([...ids].reverse());
  expect(owner.every(note => note.role === "owner" && note.members === 2 && note.invited === 1 && note.version === 2)).toBe(true);
  expect(guest.map(note => note.id)).toEqual([...ids].reverse());
  expect(guest.map(note => note.role)).toEqual(["viewer", "editor", "viewer", "editor", "viewer", "editor"]);
  expect(guest.every(note => note.invited === 0 && note.version === 2)).toBe(true);
  const detail = await alice.query(api.notes.get, { id: ids[0] });
  expect(detail.members.map(member => member.role)).toEqual(["owner", "editor"]);
  expect(detail.here.map(who => who.email)).toEqual(["bob@example.com"]);
  expect((await carol.query(api.invitations.mine, {})).map(item => item.note.id).sort()).toEqual([...ids].sort());
  expect(await mallory.query(api.notes.list, {})).toEqual([]);
});

test("signed out sees nothing and can change nothing", async () => {
  const { t, alice } = setup();
  await alice.mutation(api.users.ensure, {});
  const { id } = await alice.mutation(api.notes.share, { title: "Plan", kind: "note", markdown: "# Plan" });
  expect(await t.query(api.notes.list, {})).toBeNull();
  expect(await code(t.query(api.notes.content, { id }))).toBe("signed_out");
  expect(await code(t.mutation(api.notes.share, { title: "x", kind: "note", markdown: "" }))).toBe("signed_out");
  expect(await code(t.query(api.prosemirror.getSnapshot, { id }))).toBe("signed_out");
});

test("only members read; only owners and editors write; only the owner manages people", async () => {
  const { alice, bob, carol, mallory } = setup();
  for (const who of [alice, bob, carol, mallory]) await who.mutation(api.users.ensure, {});
  const { id } = await alice.mutation(api.notes.share, { title: "Plan", kind: "note", markdown: "# Plan\n\n- [ ] ship" });
  expect((await alice.query(api.notes.content, { id })).markdown).toContain("- [ ] ship");

  // Someone else can't read it, its text, or its sync — an id says nothing (not_found, as if it didn't exist).
  expect(await code(mallory.query(api.notes.get, { id }))).toBe("not_found");
  expect(await code(mallory.query(api.notes.content, { id }))).toBe("not_found");
  expect(await code(mallory.query(api.prosemirror.getSnapshot, { id }))).toBe("not_found");
  expect(await code(mallory.mutation(api.prosemirror.submitSteps, { id, version: 1, clientId: "x", steps: [] }))).toBe("not_found");
  expect(await code(mallory.mutation(api.notes.replaceText, { id, markdown: "pwned", version: 1 }))).toBe("not_found");
  expect(await code(mallory.mutation(api.notes.appendText, { id, markdown: "pwned" }))).toBe("not_found");
  expect(await code(mallory.mutation(api.notes.invite, { id, email: "mallory@example.com", role: "editor" }))).toBe("not_found");
  expect(await mallory.query(api.notes.list, {})).toEqual([]);

  // Invitations wait for the verified email they were sent to.
  await alice.mutation(api.notes.invite, { id, email: "Bob@Example.com", role: "editor" });
  await alice.mutation(api.notes.invite, { id, email: "carol@example.com", role: "viewer" });
  expect(await code(alice.mutation(api.notes.invite, { id, email: "alice@example.com", role: "viewer" }))).toBe("self");
  expect(await code(alice.mutation(api.notes.invite, { id, email: "not an email", role: "viewer" }))).toBe("invalid_email");
  expect(await mallory.query(api.invitations.mine, {})).toEqual([]);
  const [invitation] = await bob.query(api.invitations.mine, {});
  expect(invitation.note.title).toBe("Plan");
  expect(await code(mallory.mutation(api.invitations.accept, { id: invitation.id }))).toBe("not_found");
  await bob.mutation(api.invitations.accept, { id: invitation.id });
  const [carols] = await carol.query(api.invitations.mine, {});
  await carol.mutation(api.invitations.accept, { id: carols.id });
  expect(await code(alice.mutation(api.notes.invite, { id, email: "bob@example.com", role: "viewer" }))).toBe("already_member");

  // An editor writes; a viewer reads only; neither manages people.
  const edited = await bob.mutation(api.notes.replaceText, { id, markdown: "# Plan\n\n- [x] ship", version: 1 });
  expect(edited.version).toBe(2);
  expect((await carol.query(api.notes.content, { id })).markdown).toContain("- [x] ship");
  expect(await code(carol.mutation(api.notes.replaceText, { id, markdown: "no", version: 2 }))).toBe("forbidden");
  expect(await code(carol.mutation(api.notes.appendText, { id, markdown: "no" }))).toBe("forbidden");
  expect(await code(carol.mutation(api.prosemirror.submitSteps, { id, version: 2, clientId: "c", steps: [] }))).toBe("forbidden");
  expect(await code(carol.mutation(api.notes.rename, { id, title: "Mine" }))).toBe("forbidden");
  expect(await code(bob.mutation(api.notes.invite, { id, email: "mallory@example.com", role: "editor" }))).toBe("forbidden");
  expect(await code(bob.mutation(api.notes.unshare, { id }))).toBe("forbidden");
  const details = await bob.query(api.notes.get, { id });
  expect(details.members.map(member => member.role)).toEqual(["owner", "editor", "viewer"]);
  expect(details.invitations).toEqual([]); // only the owner sees open invitations

  // Removed, Carol loses access at once.
  const carolId = details.members.find(member => member.role === "viewer")!.id;
  await alice.mutation(api.notes.removeMember, { id, user: carolId });
  expect(await code(carol.query(api.notes.content, { id }))).toBe("not_found");
  // Bob leaves; Alice stops sharing: the note, its text and its people are gone from the server.
  await bob.mutation(api.notes.leave, { id });
  expect(await bob.query(api.notes.list, {})).toEqual([]);
  expect(await code(alice.mutation(api.notes.leave, { id }))).toBe("forbidden");
  await alice.mutation(api.notes.unshare, { id });
  expect(await alice.query(api.notes.list, {})).toEqual([]);
  expect(await code(alice.query(api.prosemirror.getSnapshot, { id }))).toBe("not_found");
});

test("an unverified email gets no invitations", async () => {
  const { alice, unverifiedBob } = setup();
  await alice.mutation(api.users.ensure, {});
  await unverifiedBob.mutation(api.users.ensure, {});
  const { id } = await alice.mutation(api.notes.share, { title: "Plan", kind: "note", markdown: "x" });
  const { id: invitation } = await alice.mutation(api.notes.invite, { id, email: "bob@example.com", role: "editor" });
  expect(await unverifiedBob.query(api.invitations.mine, {})).toEqual([]);
  expect(await code(unverifiedBob.mutation(api.invitations.accept, { id: invitation }))).toBe("not_found");
});

test("a meeting's transcript is shared only when the owner includes it", async () => {
  const { alice, bob } = setup();
  await alice.mutation(api.users.ensure, {}); await bob.mutation(api.users.ensure, {});
  const { id } = await alice.mutation(api.notes.share, { title: "Review", kind: "meeting", markdown: "## Summary", meeting: { serviceName: "Zoom", startedAt: 1, durationMs: 60_000 } });
  await alice.mutation(api.notes.invite, { id, email: "bob@example.com", role: "viewer" });
  const [invitation] = await bob.query(api.invitations.mine, {});
  await bob.mutation(api.invitations.accept, { id: invitation.id });
  expect((await bob.query(api.notes.content, { id })).meeting?.transcript).toBeUndefined();
  expect(await code(bob.mutation(api.notes.setTranscript, { id, transcript: [] }))).toBe("forbidden");
  await alice.mutation(api.notes.setTranscript, { id, transcript: [{ speaker: "you", start: 1, end: 2, text: "Hello" }] });
  expect((await bob.query(api.notes.content, { id })).meeting?.transcript?.[0].text).toBe("Hello");
  await alice.mutation(api.notes.setTranscript, { id, transcript: null });
  expect((await bob.query(api.notes.content, { id })).meeting?.transcript).toBeUndefined();
});

test("Sayzen's edit is the smallest change, and the text round-trips as Markdown", async () => {
  const { alice } = setup();
  await alice.mutation(api.users.ensure, {});
  const markdown = "# Plan\n\nSome **bold** and [a link](https://example.com).\n\n- [ ] one\n- [ ] two\n\n| a | b |\n| --- | --- |\n| 1 | 2 |\n";
  const { id } = await alice.mutation(api.notes.share, { title: "Plan", kind: "note", markdown });
  const before = await alice.query(api.notes.content, { id });
  const appended = await alice.mutation(api.notes.replaceText, { id, markdown: before.markdown.trimEnd() + "\n\nAdded by Sayzen.", version: before.version });
  expect(appended.markdown).toContain("Added by Sayzen.");
  expect(appended.markdown).toContain("[a link](https://example.com)");
  expect(appended.version).toBe(2); // one step
  const same = await alice.mutation(api.notes.replaceText, { id, markdown: appended.markdown, version: 2 });
  expect(same.version).toBe(2); // nothing changed, nothing sent
});

/** Bob types into the shared note through its sync (as his editor does): one step after everything there is now. */
async function typeAtEnd(who: ReturnType<typeof setup>["bob"], id: string, text: string) {
  const { schema, parseMarkdown } = await import("./markdown");
  const { Transform } = await import("@tiptap/pm/transform");
  const snapshot = await who.query(api.prosemirror.getSnapshot, { id });
  const content = await who.query(api.notes.content, { id });
  const doc = parseMarkdown(content.markdown);
  const tr = new Transform(doc).insert(doc.content.size, schema.nodes.paragraph.create(null, schema.text(text)));
  expect(snapshot).toBeTruthy();
  const result = await who.mutation(api.prosemirror.submitSteps, { id, version: content.version, clientId: "bob", steps: tr.steps.map(step => JSON.stringify(step.toJSON())) });
  expect(result.status).toBe("synced");
}

async function sharedWithBob() {
  const { alice, bob } = setup();
  await alice.mutation(api.users.ensure, {}); await bob.mutation(api.users.ensure, {});
  const { id } = await alice.mutation(api.notes.share, { title: "Plan", kind: "note", markdown: "# Plan\n\nStart here." });
  await alice.mutation(api.notes.invite, { id, email: "bob@example.com", role: "editor" });
  const [invitation] = await bob.query(api.invitations.mine, {});
  await bob.mutation(api.invitations.accept, { id: invitation.id });
  return { alice, bob, id };
}

test("Sayzen's addition goes after what a collaborator wrote since its copy was made", async () => {
  const { alice, bob, id } = await sharedWithBob();
  // Alice's copy on her Mac: the text at version 1.
  const copy = await alice.query(api.notes.content, { id });
  // Bob types after it, before Alice's copy follows.
  await typeAtEnd(bob, id, "Bob's newer line.");

  // The old way: a whole text built from the stale copy plus the addition. It would have removed Bob's line, and is
  // now refused because the shared text has moved on since that copy.
  const lost = copy.markdown.trimEnd() + "\n\nAdded by Sayzen.";
  const { parseMarkdown, replaceTransform, toMarkdown } = await import("./markdown");
  const current = parseMarkdown((await bob.query(api.notes.content, { id })).markdown);
  expect(toMarkdown(replaceTransform(current, parseMarkdown(lost))!.doc)).not.toContain("Bob's newer line."); // the lost update
  expect(await code(alice.mutation(api.notes.replaceText, { id, markdown: lost, version: copy.version }))).toBe("stale");
  expect((await bob.query(api.notes.content, { id })).markdown).toContain("Bob's newer line.");

  // The append itself goes in against the current text: both lines stay, Bob's first.
  const appended = await alice.mutation(api.notes.appendText, { id, markdown: "Added by Sayzen." });
  expect(appended.markdown).toContain("Bob's newer line.");
  expect(appended.markdown.indexOf("Bob's newer line.")).toBeLessThan(appended.markdown.indexOf("Added by Sayzen."));
  expect(appended.version).toBe(3);
  const now = await bob.query(api.notes.content, { id });
  expect(now.markdown).toBe(appended.markdown);

  // A full replacement made from the current version goes through.
  const edited = await alice.mutation(api.notes.replaceText, { id, markdown: now.markdown.replace("Start here.", "Start now."), version: now.version });
  expect(edited.markdown).toContain("Start now."); expect(edited.markdown).toContain("Bob's newer line.");
  // Into an empty note, the addition takes the empty paragraph's place; nothing to add is refused.
  const { id: empty } = await alice.mutation(api.notes.share, { title: "Empty", kind: "note", markdown: "" });
  expect((await alice.mutation(api.notes.appendText, { id: empty, markdown: "First line." })).markdown.trim()).toBe("First line.");
  expect(await code(alice.mutation(api.notes.appendText, { id: empty, markdown: "  " }))).toBe("invalid");
});

test("text a shared note can't hold whole is refused, never shared without it", async () => {
  const { alice } = setup();
  await alice.mutation(api.users.ensure, {});
  // A picture inside a paragraph used to become its words alone ("Critical chart"), its address gone.
  const picture = "# Report\n\nThe ![Critical chart](https://example.com/chart.png) is below.";
  expect(await code(alice.mutation(api.notes.share, { title: "Report", kind: "note", markdown: picture }))).toBe("lossy");
  const alone = "# Report\n\n![Critical chart](https://example.com/chart.png)";
  expect(await code(alice.mutation(api.notes.share, { title: "Report", kind: "note", markdown: alone }))).toBe("lossy");
  expect(await alice.query(api.notes.list, {})).toEqual([]);
  // Links and bare addresses survive and are shared.
  const { id } = await alice.mutation(api.notes.share, { title: "Report", kind: "note", markdown: "See [the chart](https://example.com/chart.png) and https://example.com/raw.\n\n- [ ] check" });
  const content = await alice.query(api.notes.content, { id });
  expect(content.markdown).toContain("https://example.com/chart.png");
  expect(content.markdown).toContain("https://example.com/raw");
  // Sayzen's edits can't slip a picture in either.
  expect(await code(alice.mutation(api.notes.appendText, { id, markdown: picture }))).toBe("lossy");
  expect(await code(alice.mutation(api.notes.replaceText, { id, markdown: picture, version: content.version }))).toBe("lossy");
});

test("including or removing a transcript gives every copy a new revision", async () => {
  const { alice } = setup();
  await alice.mutation(api.users.ensure, {});
  const { id } = await alice.mutation(api.notes.share, { title: "Review", kind: "meeting", markdown: "## Summary", meeting: { serviceName: "Zoom", startedAt: 1, durationMs: 60_000 } });
  const revision = async () => (await alice.query(api.notes.list, {}))![0].revision;
  expect(await revision()).toBe(0);
  const version = (await alice.query(api.notes.list, {}))![0].version;
  await alice.mutation(api.notes.setTranscript, { id, transcript: [{ speaker: "you", start: 1, end: 2, text: "Hello" }] });
  expect(await revision()).toBe(1);
  await alice.mutation(api.notes.setTranscript, { id, transcript: null });
  expect(await revision()).toBe(2);
  expect((await alice.query(api.notes.content, { id })).revision).toBe(2);
  // The text's version doesn't move: without the revision, copies would never know.
  expect((await alice.query(api.notes.list, {}))![0].version).toBe(version);
});

/** Alice's note with Bob as an editor and Carol as a viewer; Mallory is signed in and has nothing to do with it. */
async function sharedWithBobAndCarol() {
  const { t, alice, bob, carol, mallory } = setup();
  for (const who of [alice, bob, carol, mallory]) await who.mutation(api.users.ensure, {});
  const { id } = await alice.mutation(api.notes.share, { title: "Plan", kind: "note", markdown: "# Plan\n\nStart here." });
  for (const [who, email, role] of [[bob, "bob@example.com", "editor"], [carol, "carol@example.com", "viewer"]] as const) {
    await alice.mutation(api.notes.invite, { id, email, role });
    const [invitation] = await who.query(api.invitations.mine, {});
    await who.mutation(api.invitations.accept, { id: invitation.id });
  }
  const members = (await alice.query(api.notes.get, { id })).members;
  const idOf = (role: string) => members.find(member => member.role === role)!.id;
  return { t, alice, bob, carol, mallory, id, aliceId: idOf("owner"), bobId: idOf("editor"), carolId: idOf("viewer") };
}

test("only the owner changes a role, and the change takes effect at once", async () => {
  const { alice, bob, carol, mallory, id, aliceId, bobId, carolId } = await sharedWithBobAndCarol();
  // Nobody but the owner: not an editor, not a viewer (not even for themselves), not a stranger.
  expect(await code(bob.mutation(api.notes.setRole, { id, user: carolId, role: "editor" }))).toBe("forbidden");
  expect(await code(carol.mutation(api.notes.setRole, { id, user: carolId, role: "editor" }))).toBe("forbidden");
  expect(await code(mallory.mutation(api.notes.setRole, { id, user: bobId, role: "viewer" }))).toBe("not_found");
  expect((await alice.query(api.notes.get, { id })).members.map(member => member.role)).toEqual(["owner", "editor", "viewer"]);
  // The owner stays the owner, and someone who doesn't have the note can't be given a role in it.
  expect(await code(alice.mutation(api.notes.setRole, { id, user: aliceId, role: "viewer" }))).toBe("forbidden");
  const stranger = (await mallory.query(api.users.me, {}))!.id;
  expect(await code(alice.mutation(api.notes.setRole, { id, user: stranger, role: "editor" }))).toBe("not_found");

  // An editor made a viewer loses writing with the next call: Sayzen's edits, the title, and the sync's own writes.
  const before = await bob.query(api.notes.content, { id });
  await bob.mutation(api.notes.appendText, { id, markdown: "Bob wrote this." });
  await alice.mutation(api.notes.setRole, { id, user: bobId, role: "viewer" });
  const text = await bob.query(api.notes.content, { id });
  expect(text.markdown).toContain("Bob wrote this.");
  expect(text.version).toBe(before.version + 1);
  expect(await code(bob.mutation(api.notes.appendText, { id, markdown: "no" }))).toBe("forbidden");
  expect(await code(bob.mutation(api.notes.replaceText, { id, markdown: "no", version: text.version }))).toBe("forbidden");
  expect(await code(bob.mutation(api.notes.rename, { id, title: "Bob's" }))).toBe("forbidden");
  expect(await code(bob.mutation(api.prosemirror.submitSteps, { id, version: text.version, clientId: "bob", steps: [] }))).toBe("forbidden");
  expect((await bob.query(api.notes.list, {}))![0].role).toBe("viewer");
  expect((await alice.query(api.notes.content, { id })).markdown).toBe(text.markdown);
  // A viewer made an editor gains it the same way.
  await alice.mutation(api.notes.setRole, { id, user: carolId, role: "editor" });
  expect((await carol.mutation(api.notes.appendText, { id, markdown: "Carol wrote this." })).markdown).toContain("Carol wrote this.");
});

test("only the owner removes a member", async () => {
  const { alice, bob, carol, mallory, id, aliceId, bobId, carolId } = await sharedWithBobAndCarol();
  expect(await code(bob.mutation(api.notes.removeMember, { id, user: carolId }))).toBe("forbidden");
  expect(await code(carol.mutation(api.notes.removeMember, { id, user: bobId }))).toBe("forbidden");
  expect(await code(carol.mutation(api.notes.removeMember, { id, user: carolId }))).toBe("forbidden"); // leaving is notes.leave
  expect(await code(mallory.mutation(api.notes.removeMember, { id, user: bobId }))).toBe("not_found");
  expect(await code(alice.mutation(api.notes.removeMember, { id, user: aliceId }))).toBe("forbidden");
  expect((await alice.query(api.notes.get, { id })).members).toHaveLength(3);
  expect((await carol.query(api.notes.content, { id })).markdown).toContain("Start here.");
});

test("only the owner withdraws an invitation, and only from that note", async () => {
  const { alice, bob, carol, mallory, id } = await sharedWithBobAndCarol();
  const { id: invitation } = await alice.mutation(api.notes.invite, { id, email: "mallory@example.com", role: "editor" });
  expect(await mallory.query(api.invitations.mine, {})).toHaveLength(1);
  expect(await code(bob.mutation(api.notes.cancelInvitation, { id, invitation }))).toBe("forbidden");
  expect(await code(carol.mutation(api.notes.cancelInvitation, { id, invitation }))).toBe("forbidden");
  expect(await code(mallory.mutation(api.notes.cancelInvitation, { id, invitation }))).toBe("not_found");
  // The owner of another note can't withdraw it through theirs.
  const { id: other } = await bob.mutation(api.notes.share, { title: "Bob's", kind: "note", markdown: "x" });
  await bob.mutation(api.notes.cancelInvitation, { id: other, invitation });
  expect(await mallory.query(api.invitations.mine, {})).toHaveLength(1);

  await alice.mutation(api.notes.cancelInvitation, { id, invitation });
  expect(await mallory.query(api.invitations.mine, {})).toEqual([]);
  expect((await alice.query(api.notes.get, { id })).invitations).toEqual([]);
  // Withdrawn, it can't be accepted any more.
  expect(await code(mallory.mutation(api.invitations.accept, { id: invitation }))).toBe("not_found");
  expect(await code(mallory.query(api.notes.content, { id }))).toBe("not_found");
});

test("an invitation is declined only by the person it was sent to", async () => {
  const { t, alice, bob, mallory, unverifiedBob } = setup();
  for (const who of [alice, bob, mallory]) await who.mutation(api.users.ensure, {});
  const { id } = await alice.mutation(api.notes.share, { title: "Plan", kind: "note", markdown: "x" });
  const { id: invitation } = await alice.mutation(api.notes.invite, { id, email: "bob@example.com", role: "editor" });
  // Not someone else, not the owner who sent it, not the same address unverified, and not signed out.
  expect(await code(mallory.mutation(api.invitations.decline, { id: invitation }))).toBe("not_found");
  expect(await code(alice.mutation(api.invitations.decline, { id: invitation }))).toBe("not_found");
  expect(await code(unverifiedBob.mutation(api.invitations.decline, { id: invitation }))).toBe("not_found");
  expect(await code(t.mutation(api.invitations.decline, { id: invitation }))).toBe("signed_out");
  await bob.mutation(api.users.ensure, {}); // the unverified sign-in above cleared the recorded email
  expect(await bob.query(api.invitations.mine, {})).toHaveLength(1);

  await bob.mutation(api.invitations.decline, { id: invitation });
  expect(await bob.query(api.invitations.mine, {})).toEqual([]);
  expect((await alice.query(api.notes.get, { id })).invitations).toEqual([]);
  // Declining gives no access, and a declined invitation can't be accepted afterwards.
  expect(await code(bob.query(api.notes.content, { id }))).toBe("not_found");
  expect(await code(bob.mutation(api.invitations.accept, { id: invitation }))).toBe("not_found");
  expect(await bob.query(api.notes.list, {})).toEqual([]);
});

test("only members say they have a note open, and going away removes only their own mark", async () => {
  const { t, alice, bob, carol, mallory, id } = await sharedWithBobAndCarol();
  expect(await code(mallory.mutation(api.notes.here, { id }))).toBe("not_found");
  expect(await code(t.mutation(api.notes.here, { id }))).toBe("signed_out");
  await bob.mutation(api.notes.here, { id });
  await carol.mutation(api.notes.here, { id }); // a viewer reading it counts too
  const here = async () => (await alice.query(api.notes.get, { id })).here.map(who => who.email).sort();
  expect(await here()).toEqual(["bob@example.com", "carol@example.com"]);
  // Nobody is listed to themselves, and a stranger still sees nothing of it.
  expect((await bob.query(api.notes.get, { id })).here.map(who => who.email)).toEqual(["carol@example.com"]);
  expect(await code(mallory.query(api.notes.get, { id }))).toBe("not_found");

  // Away from a stranger, from signed out, or for a note that isn't one, changes nothing and tells nothing.
  expect(await mallory.mutation(api.notes.away, { id })).toBeNull();
  expect(await t.mutation(api.notes.away, { id })).toBeNull();
  expect(await bob.mutation(api.notes.away, { id: "not a note" })).toBeNull();
  expect(await here()).toEqual(["bob@example.com", "carol@example.com"]);
  await bob.mutation(api.notes.away, { id });
  expect(await here()).toEqual(["carol@example.com"]);
});

test("users.me says who is signed in, and nothing before they were seen", async () => {
  const { t, alice, bob } = setup();
  expect(await t.query(api.users.me, {})).toBeNull();
  expect(await alice.query(api.users.me, {})).toBeNull(); // signed in, but users:ensure hasn't run
  const ensured = await alice.mutation(api.users.ensure, {});
  expect(await alice.query(api.users.me, {})).toEqual({ id: ensured.id, name: "alice", email: "alice@example.com" });
  // Each person is told only who they are.
  expect(await bob.query(api.users.me, {})).toBeNull();
  await bob.mutation(api.users.ensure, {});
  expect((await bob.query(api.users.me, {}))!.email).toBe("bob@example.com");
  expect((await alice.query(api.users.me, {}))!.id).toBe(ensured.id);
});

test("the sync reads for members only and writes for owners and editors only", async () => {
  const { t, alice, bob, carol, mallory, id } = await sharedWithBobAndCarol();
  const version = (await alice.query(api.notes.content, { id })).version;
  const snapshot = JSON.stringify({ type: "doc", content: [{ type: "paragraph", content: [{ type: "text", text: "Replaced." }] }] });

  // Someone it isn't shared with, and someone signed out: not its steps, not its version, not a new snapshot.
  for (const [who, refusal] of [[mallory, "not_found"], [t, "signed_out"]] as const) {
    expect(await code(who.query(api.prosemirror.getSteps, { id, version: 0 }))).toBe(refusal);
    expect(await code(who.query(api.prosemirror.latestVersion, { id }))).toBe(refusal);
    expect(await code(who.query(api.prosemirror.getSnapshot, { id }))).toBe(refusal);
    expect(await code(who.mutation(api.prosemirror.submitSnapshot, { id, version: version + 1, content: snapshot }))).toBe(refusal);
    expect(await code(who.mutation(api.prosemirror.submitSteps, { id, version, clientId: "x", steps: [] }))).toBe(refusal);
  }
  // A viewer follows the text but can't write it, as steps or as a snapshot.
  expect(await carol.query(api.prosemirror.latestVersion, { id })).toBe(version);
  expect(await code(carol.query(api.prosemirror.getSteps, { id, version: 0 }))).toBe("ok");
  expect(await code(carol.query(api.prosemirror.getSnapshot, { id }))).toBe("ok");
  expect(await code(carol.mutation(api.prosemirror.submitSnapshot, { id, version: version + 1, content: snapshot }))).toBe("forbidden");
  expect(await code(carol.mutation(api.prosemirror.submitSteps, { id, version, clientId: "carol", steps: [] }))).toBe("forbidden");
  // An editor reads and writes.
  expect(await bob.query(api.prosemirror.latestVersion, { id })).toBe(version);
  await typeAtEnd(bob, id, "Bob's line.");
  expect(await carol.query(api.prosemirror.latestVersion, { id })).toBe(version + 1);
  expect((await carol.query(api.notes.content, { id })).markdown).toContain("Bob's line.");
  // None of the refused writes changed the text.
  expect((await alice.query(api.notes.content, { id })).markdown).not.toContain("Replaced.");
});
