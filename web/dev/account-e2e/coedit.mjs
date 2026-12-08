// Development only: two people co-editing one shared note through Sayzen's native relay, for the account's end-to-end
// test (Tests/SayzenTests/AccountEndToEndTests.swift), which runs this with `node coedit.mjs <deployment URL> <bob's email>`.
//
// The test is the engine here: this script's Convex clients use a WebSocket that goes over standard input and output to
// the test's ConvexRelay (the same messages the page's relaySocket.ts sends), and ask it for token placeholders; the
// test opens the real connections and swaps the placeholders for each person's id_token. Each person edits with
// prosemirror-collab over the shared note's sync functions, as the Notes editor's sync extension does.
//
// Lines out: {op: "open" | "send" | "close" | "token" | "native" | "done", …}. Lines in: {op: "opened" | "event" |
// "token" | "native", …}.
import { createInterface } from "node:readline";
import { getSchema } from "@tiptap/core";
import { TaskItem, TaskList } from "@tiptap/extension-list";
import { Table, TableCell, TableHeader, TableRow } from "@tiptap/extension-table";
import StarterKit from "@tiptap/starter-kit";
import { EditorState } from "@tiptap/pm/state";
import { Step } from "@tiptap/pm/transform";
import { collab, getVersion, receiveTransaction, sendableSteps } from "prosemirror-collab";
import { ConvexClient } from "convex/browser";
import { makeFunctionReference } from "convex/server";

const [deployment, bobEmail] = process.argv.slice(2);
// web/src/screens/notes/schema.ts, written out (this script runs without a TypeScript step).
const schema = getSchema([StarterKit.configure({ heading: { levels: [1, 2, 3] }, underline: false, link: { openOnClick: false, autolink: true, linkOnPaste: true, HTMLAttributes: { target: null, rel: null } } }),
  TaskList, TaskItem.configure({ nested: true }), Table.configure({ resizable: false }), TableRow, TableHeader, TableCell]);
const query = name => makeFunctionReference(name);
const log = [];
const note = text => { log.push(text); process.stderr.write(`[coedit] ${text}\n`); };

// The engine at the other end of standard input and output.
let next = 1;
const waiting = new Map();
const sockets = new Map();
const out = message => process.stdout.write(JSON.stringify(message) + "\n");
const ask = message => new Promise((resolve, reject) => { const req = next++; waiting.set(req, { resolve, reject }); out({ ...message, req }); });
createInterface({ input: process.stdin }).on("line", line => {
  const message = JSON.parse(line);
  if (message.op === "event") { sockets.get(message.socket)?.receive(message); return; }
  const request = waiting.get(message.req);
  if (!request) return;
  waiting.delete(message.req);
  if (message.error) request.reject(Object.assign(new Error(message.error), { code: message.code })); else request.resolve(message);
});

/** relaySocket.ts, over the pipe, for one person. */
const socketFor = user => class RelaySocket {
  constructor(url) {
    this.readyState = 0; this.queue = Promise.resolve();
    ask({ op: "open", user, url }).then(({ socket }) => {
      this.socket = socket; sockets.set(socket, this);
      for (const event of this.early ?? []) this.receive(event);
    }, error => this.closed(1006, error.message));
  }
  send(data) { const socket = this.socket; this.queue = this.queue.then(() => out({ op: "send", user, socket, data })); }
  close(code = 1000) {
    if (this.readyState >= 2) return;
    this.readyState = 2; out({ op: "close", user, socket: this.socket });
    setTimeout(() => this.closed(code, ""), 0);
  }
  receive(event) {
    if (this.socket === undefined) { (this.early ??= []).push(event); return; }
    if (event.type === "open" && this.readyState === 0) { this.readyState = 1; this.onopen?.({}); }
    else if (event.type === "message" && this.readyState === 1) this.onmessage?.({ data: event.data });
    else if (event.type === "close") this.closed(event.code ?? 1006, event.reason ?? "");
  }
  closed(code, reason) { if (this.readyState === 3) return; this.readyState = 3; sockets.delete(this.socket); this.onclose?.({ code, reason, wasClean: code === 1000 }); }
};

function client(user) {
  const convex = new ConvexClient(deployment, { webSocketConstructor: socketFor(user), unsavedChangesWarning: false, logger: false });
  const ready = new Promise((resolve, reject) => {
    convex.setAuth(async ({ forceRefreshToken }) => (await ask({ op: "token", user, force: forceRefreshToken })).token,
      ok => (ok ? resolve() : reject(new Error(`${user}: the server refused the sign-in`))));
  });
  return { user, convex, ready };
}

/** One person's editor: an EditorState with prosemirror-collab, synced through the note's sync functions. */
async function editor(person, id) {
  const snapshot = await person.convex.query(query("prosemirror:getSnapshot"), { id });
  let state = EditorState.create({ doc: schema.nodeFromJSON(JSON.parse(snapshot.content)), plugins: [collab({ version: snapshot.version, clientID: person.user })] });
  const pull = async () => {
    const { steps, clientIds } = await person.convex.query(query("prosemirror:getSteps"), { id, version: getVersion(state) });
    if (steps.length) state = state.apply(receiveTransaction(state, steps.map(step => Step.fromJSON(schema, JSON.parse(step))), clientIds));
  };
  const push = async () => {
    for (let attempt = 0; attempt < 10; attempt++) {
      const sendable = sendableSteps(state);
      if (!sendable) return;
      const result = await person.convex.mutation(query("prosemirror:submitSteps"), { id, version: sendable.version, clientId: person.user, steps: sendable.steps.map(step => JSON.stringify(step.toJSON())) });
      if (result.status === "synced") {
        state = state.apply(receiveTransaction(state, sendable.steps, sendable.steps.map(() => person.user)));
        return;
      }
      state = state.apply(receiveTransaction(state, result.steps.map(step => Step.fromJSON(schema, JSON.parse(step))), result.clientIds));
    }
    throw new Error(`${person.user} couldn't sync`);
  };
  return {
    get state() { return state; },
    edit(change) { state = state.apply(change(state.tr, state)); },
    pull, push,
    text: () => state.doc.textContent,
  };
}

const failure = error => ({ op: "done", ok: false, error: String(error?.data?.code ?? error?.message ?? error), log });
try {
  const alice = client("alice"), bob = client("bob");
  await Promise.all([alice.ready, bob.ready]);
  const me = await alice.convex.mutation(query("users:ensure"), {});
  await bob.convex.mutation(query("users:ensure"), {});
  note(`signed in through the relay as ${me.email}`);

  const title = `End-to-end ${new Date().toISOString()}`;
  const { id } = await alice.convex.mutation(query("notes:share"), { title, kind: "note", markdown: "# Plan\n\nStart here." });
  note(`alice shared ${id}`);
  // Bob can't see it before he is invited.
  const before = await bob.convex.query(query("notes:content"), { id }).then(() => "read", error => error?.data?.code ?? String(error));
  note(`bob before the invitation: ${before}`);
  await alice.convex.mutation(query("notes:invite"), { id, email: bobEmail, role: "editor" });
  const invitations = await bob.convex.query(query("invitations:mine"), {});
  const invitation = invitations.find(item => item.note.id === id);
  if (!invitation) throw new Error("bob got no invitation");
  await bob.convex.mutation(query("invitations:accept"), { id: invitation.id });
  note(`bob accepted ${invitation.id}`);

  // Both edit at once from the same version, then sync: prosemirror-collab rebases one onto the other.
  const a = await editor(alice, id), b = await editor(bob, id);
  a.edit((tr, state) => tr.insertText("Alice was here. ", state.doc.child(0).nodeSize + 1));
  b.edit((tr, state) => tr.insert(state.doc.content.size, schema.nodes.paragraph.create(null, schema.text("Bob too."))));
  await Promise.all([a.push(), b.push()]);
  for (let round = 0; round < 5; round++) { await a.pull(); await b.pull(); await a.push(); await b.push(); }
  note(`alice sees: ${a.text()}`); note(`bob sees: ${b.text()}`);
  const converged = a.state.doc.eq(b.state.doc) && getVersion(a.state) === getVersion(b.state);

  // Alice's Mac keeps a copy of the text as it is now; then Bob types while Sayzen (notes_append on Alice's Mac, the
  // native HTTP path) adds a line, at once. The addition goes after whatever the shared text is then: Bob's line stays.
  const content = await alice.convex.query(query("notes:content"), { id });
  b.edit((tr, state) => tr.insert(state.doc.content.size, schema.nodes.paragraph.create(null, schema.text("Bob typed while Sayzen wrote."))));
  const [native] = await Promise.all([
    ask({ op: "native", user: "alice", path: "notes:appendText", args: { id, markdown: "Sayzen added this." } }),
    b.push(),
  ]);
  for (let round = 0; round < 3; round++) { await b.pull(); await b.push(); }
  note(`bob after Sayzen's addition: ${b.text()}`);
  const sayzenSeen = b.text().includes("Sayzen added this.") && b.text().includes("Bob typed while Sayzen wrote.");
  // A whole new text made from Alice's copy (older than Bob's line) is refused, never written over his words.
  const stale = await ask({ op: "native", user: "alice", path: "notes:replaceText", args: { id, markdown: content.markdown.trimEnd() + "\n\nRewritten from an old copy.", version: content.version } })
    .then(() => "written", error => error.code ?? error.message);
  note(`Sayzen's whole-text edit from an old copy: ${stale}`);
  const final = await bob.convex.query(query("notes:content"), { id });
  // Bob's Mac keeps its own copy (notes_sync_shared): the test fetches the text natively and stores it.
  const copy = await ask({ op: "native", user: "bob", copy: true, path: "notes:content", args: { id } });

  // Removed, bob can no longer read or write.
  const bobId = (await alice.convex.query(query("notes:get"), { id })).members.find(member => !member.you).id;
  await alice.convex.mutation(query("notes:removeMember"), { id, user: bobId });
  const after = await bob.convex.query(query("prosemirror:getSnapshot"), { id }).then(() => "read", error => error?.data?.code ?? String(error));
  b.edit((tr, state) => tr.insertText("!", state.doc.content.size - 1));
  const write = await b.push().then(() => "wrote", error => error?.data?.code ?? String(error));
  note(`bob after removal: read ${after}, write ${write}`);
  await alice.convex.mutation(query("notes:unshare"), { id });
  await Promise.all([alice.convex.close(), bob.convex.close()]);
  out({ op: "done", ok: true, id, title, converged, sayzenSeen, stale, before, after, write, version: native.result?.version, markdown: final.markdown, finalVersion: final.version, copy: copy.result, log });
} catch (error) {
  out(failure(error));
}
setTimeout(() => process.exit(0), 200);
