// Development only: the optional account and shared notes (WebCoordinator+Account.swift, web/convex, docs/ACCOUNT.md).
// Engine commands: account_status, account_sign_in, account_cancel_sign_in, account_sign_out, account_token,
// notes_link_shared, notes_unlink_shared, notes_sync_shared; event account-changed. The relay (account_relay_*) isn't
// simulated: instead window.__SAYZEN_SHARED_MOCK__ stands in for the sharing server's functions, in memory, with the
// shapes of web/convex/notes.ts and invitations.ts. A shared note is edited as a local one here (no co-editing).
// ?account=in: signed in. ?account=shared: signed in, "Notes launch plan" shared with Mert, a note Selin shared with
// you, a meeting Selin shared with you to read (window.__mock.state.sharedServer.includeTranscript("s-standup") plays
// her including its transcript), and an invitation from Ana. ?account=expired: the sign-in ended. ?account=fail: the server refuses the sign-in.
// ?account=off: this build has no account configured. Without ?account: signed out (Sign in works after 1.5 s).
(() => {
  const params = new URLSearchParams(location.search);
  const mode = params.get("account") ?? "";
  const mock = window.__mock;
  const you ={ id: "u-you", name: "Ege Süren", email: "ege@example.com" };
  const people = {
    "u-you": you,
    "u-mert": { id: "u-mert", name: "Mert Demir", email: "mert@example.com" },
    "u-selin": { id: "u-selin", name: "Selin Kaya", email: "selin@example.com" },
    "u-ana": { id: "u-ana", name: "Ana Lima", email: "ana@example.com" },
  };
  // ?account=relay (the end-to-end test, web/dev/account-e2e/ui.mjs): the real sharing server through the test's
  // native relay, which it installs as window.__SAYZEN_RELAY__ = {user: {email, name, user_id, convex_url}, invoke}.
  const relay = mode === "relay" ? window.__SAYZEN_RELAY__ : null;
  const deployment = relay?.user.convex_url ?? "https://example-dev-123.convex.cloud";
  const account = {
    configured: mode !== "off", signed_in: ["in", "shared", "fail"].includes(mode) || !!relay, signing_in: false, expired: mode === "expired",
    email: relay?.user.email ?? you.email, name: relay?.user.name ?? you.name, user_id: relay?.user.user_id ?? "user_mock_you", convex_url: deployment,
  };
  const status = () => ({ ...account, ...(account.signed_in ? {} : { email: null, name: null, user_id: null }), convex_url: account.configured ? deployment : null });
  const changed = () => mock.emit("account-changed", status());

  // The sharing server, in memory.
  const server = { notes: new Map(), members: [], invitations: [], presence: [] };
  const watchers = new Set();
  const notify = () => { for (const watcher of watchers) watcher(); };
  const fail = (code, message) => { throw { code, message }; };
  // web/convex/notes.ts validMarkdown: a picture the editor can't hold is refused, never shared without it.
  const lossless = markdown => { if (/!\[[^\]]*\]\([^)]*\)/.test(markdown ?? "")) fail("lossy", "This text has something a shared note can't hold yet (a picture, for one), so it would be lost. Take it out first."); };
  const role = (note, user) => server.members.find(member => member.note === note && member.user === user)?.role;
  const need = (id, roles) => {
    const note = server.notes.get(id), mine = note && role(id, you.id);
    if (!note || !mine) fail("not_found", "This shared note isn't there, or it isn't shared with you.");
    if (!roles.includes(mine)) fail("forbidden", "Only the note's owner can do that.");
    return note;
  };
  const notesStore = () => mock.state.notes;
  let next = 1;
  const id = prefix => `${prefix}${next++}`;

  const functions = {
    "users:ensure": () => ({ ...you }),
    "notes:list": () => account.signed_in ? server.members.filter(member => member.user === you.id).map(member => {
      const note = server.notes.get(member.note);
      return { id: note.id, title: note.title, kind: note.kind, role: member.role, owner: people[note.owner], members: server.members.filter(item => item.note === note.id).length,
        invited: member.role === "owner" ? server.invitations.filter(item => item.note === note.id).length : 0, version: note.version, revision: note.revision ?? 0, createdAt: note.createdAt, updatedAt: note.updatedAt };
    }).sort((a, b) => b.updatedAt - a.updatedAt) : null,
    "notes:get": ({ id }) => {
      const note = need(id, ["owner", "editor", "viewer"]);
      const mine = role(id, you.id);
      return {
        id, title: note.title, kind: note.kind, role: mine, transcriptShared: !!note.meeting?.transcript, createdAt: note.createdAt, updatedAt: note.updatedAt,
        members: server.members.filter(item => item.note === id).map(item => ({ ...people[item.user], role: item.role, you: item.user === you.id })),
        invitations: mine === "owner" ? server.invitations.filter(item => item.note === id).map(({ id, email, role, createdAt }) => ({ id, email, role, createdAt })) : [],
        here: server.presence.filter(item => item.note === id && item.user !== you.id).map(item => ({ ...people[item.user], at: item.at })),
      };
    },
    "notes:content": ({ id }) => {
      const note = need(id, ["owner", "editor", "viewer"]);
      return { id, title: note.title, kind: note.kind, version: note.version, revision: note.revision ?? 0, markdown: note.markdown, meeting: note.meeting ?? null, updatedAt: note.updatedAt };
    },
    "notes:share": ({ title, kind, markdown, meeting }) => {
      lossless(markdown);
      const note = { id: id("s-"), title, kind, markdown, meeting, owner: you.id, version: 1, createdAt: Date.now(), updatedAt: Date.now() };
      server.notes.set(note.id, note);
      server.members.push({ note: note.id, user: you.id, role: "owner" });
      return { id: note.id, version: 1 };
    },
    "notes:rename": ({ id, title }) => { const note = need(id, ["owner", "editor"]); note.title = title; note.updatedAt = Date.now(); return null; },
    "notes:replaceText": ({ id, markdown, version, title }) => {
      const note = need(id, ["owner", "editor"]); lossless(markdown);
      if (version !== note.version) fail("stale", "This shared note changed after that text was read.");
      note.markdown = markdown; if (title !== undefined) note.title = title; note.version += 1; note.updatedAt = Date.now();
      return { version: note.version, markdown };
    },
    "notes:appendText": ({ id, markdown }) => {
      const note = need(id, ["owner", "editor"]); lossless(markdown);
      note.markdown = `${note.markdown.trimEnd()}\n\n${markdown.trim()}`; note.version += 1; note.updatedAt = Date.now();
      return { version: note.version, markdown: note.markdown };
    },
    "notes:setTranscript": ({ id, transcript }) => {
      const note = need(id, ["owner"]); note.meeting = { ...note.meeting, transcript: transcript ?? undefined };
      note.revision = (note.revision ?? 0) + 1; note.updatedAt = Date.now(); return null;
    },
    "notes:invite": ({ id: note, email, role: invited }) => {
      need(note, ["owner"]);
      const address = String(email).trim().toLowerCase();
      if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(address)) fail("invalid_email", "That isn't an email address.");
      if (address === you.email) fail("self", "That's you.");
      if (server.members.some(member => member.note === note && people[member.user]?.email === address)) fail("already_member", "They already have this note.");
      const existing = server.invitations.find(item => item.note === note && item.email === address);
      if (existing) { existing.role = invited; return { id: existing.id }; }
      const invitation = { id: id("i-"), note, email: address, role: invited, invitedBy: you.id, createdAt: Date.now() };
      server.invitations.push(invitation);
      // Someone the mock knows accepts a moment later, so the dialog shows a member joining.
      const person = Object.values(people).find(item => item.email === address);
      if (person) setTimeout(() => {
        server.invitations = server.invitations.filter(item => item.id !== invitation.id);
        server.members.push({ note, user: person.id, role: invited }); notify();
      }, 2500);
      return { id: invitation.id };
    },
    "notes:cancelInvitation": ({ id: note, invitation }) => { need(note, ["owner"]); server.invitations = server.invitations.filter(item => item.id !== invitation); return null; },
    "notes:setRole": ({ id: note, user, role: next }) => {
      need(note, ["owner"]);
      const member = server.members.find(item => item.note === note && item.user === user);
      if (!member || member.role === "owner") fail("forbidden", "The owner stays the owner.");
      member.role = next; return null;
    },
    "notes:removeMember": ({ id: note, user }) => {
      need(note, ["owner"]);
      if (server.members.some(item => item.note === note && item.user === user && item.role === "owner")) fail("forbidden", "The owner stays the owner.");
      server.members = server.members.filter(item => !(item.note === note && item.user === user));
      server.presence = server.presence.filter(item => !(item.note === note && item.user === user));
      return null;
    },
    "notes:leave": ({ id: note }) => { need(note, ["editor", "viewer"]); server.members = server.members.filter(item => !(item.note === note && item.user === you.id)); return null; },
    "notes:unshare": ({ id: note }) => {
      need(note, ["owner"]);
      server.notes.delete(note);
      server.members = server.members.filter(item => item.note !== note);
      server.invitations = server.invitations.filter(item => item.note !== note);
      return null;
    },
    "notes:here": () => null,
    "notes:away": () => null,
    "invitations:mine": () => server.invitations.filter(item => item.email === you.email).map(item => {
      const note = server.notes.get(item.note);
      return { id: item.id, note: { id: note.id, title: note.title, kind: note.kind }, from: people[item.invitedBy], role: item.role, createdAt: item.createdAt };
    }),
    "invitations:accept": ({ id: invitation }) => {
      const found = server.invitations.find(item => item.id === invitation && item.email === you.email);
      if (!found) fail("not_found", "This invitation was withdrawn.");
      server.invitations = server.invitations.filter(item => item.id !== invitation);
      server.members.push({ note: found.note, user: you.id, role: found.role });
      return { id: found.note };
    },
    "invitations:decline": ({ id: invitation }) => { server.invitations = server.invitations.filter(item => !(item.id === invitation && item.email === you.email)); return null; },
  };
  const run = (path, args) => {
    const handler = functions[path];
    if (!handler) fail("server", `${path} isn't simulated.`);
    return JSON.parse(JSON.stringify(handler(args ?? {}) ?? null));
  };
  const later = value => new Promise(resolve => setTimeout(() => resolve(value), mock.delay));
  if (!relay) window.__SAYZEN_SHARED_MOCK__ = {
    convex: null,
    watch(path, args, update) {
      const read = () => { try { update(run(path, args)); } catch (error) { update(undefined, error); } };
      const watcher = () => setTimeout(read, 30);
      watchers.add(watcher); watcher();
      return () => watchers.delete(watcher);
    },
    query: (path, args) => later(null).then(() => run(path, args)),
    mutation: (path, args) => later(null).then(() => {
      if (path === "users:ensure" && mode === "fail") fail("signed_out", "The server refused the sign-in.");
      const value = run(path, args); notify(); return value;
    }),
  };
  // A shared note's text saved here reaches the simulated server, as the synced editor would send it.
  mock.state.onNoteSaved = n => {
    const link = n.shared, note = link && server.notes.get(link.id);
    if (!note || !["owner", "editor"].includes(role(link.id, you.id))) return;
    if (note.markdown !== n.body || note.title !== n.title) {
      note.markdown = n.body; note.title = n.title; note.version += 1; note.updatedAt = Date.now();
      link.version = note.version; notify();
    }
  };

  // ?account=shared: one note of yours shared with Mert, one Selin shared with you, and Ana's invitation.
  if (mode === "shared") {
    const plan = notesStore()?.find("n-plan");
    if (plan) {
      server.notes.set("s-plan", { id: "s-plan", title: plan.title, kind: "note", markdown: plan.body, owner: you.id, version: 3, createdAt: Date.now() - 86_400_000, updatedAt: Date.now() - 3_600_000 });
      server.members.push({ note: "s-plan", user: you.id, role: "owner" }, { note: "s-plan", user: "u-mert", role: "editor" });
      server.presence.push({ note: "s-plan", user: "u-mert", at: Date.now() });
      plan.shared = { id: "s-plan", role: "owner", account: account.user_id, deployment, version: 3, owner_name: you.name, owner_email: you.email, linked_at: Date.now() - 86_400_000 };
    }
    server.notes.set("s-sprint", { id: "s-sprint", title: "Sprint 14 retro", kind: "note", owner: "u-selin", version: 7, createdAt: Date.now() - 2 * 86_400_000, updatedAt: Date.now() - 600_000,
      markdown: "## What went well\n\n- The island's meeting states shipped on time\n\n## What to change\n\n- [ ] Review pull requests within a day\n- [ ] Write the release notes as we go" });
    server.members.push({ note: "s-sprint", user: "u-selin", role: "owner" }, { note: "s-sprint", user: you.id, role: "editor" });
    server.notes.set("s-roadmap", { id: "s-roadmap", title: "Q1 roadmap", kind: "note", owner: "u-ana", version: 2, createdAt: Date.now() - 3_600_000, updatedAt: Date.now() - 3_600_000, markdown: "## Q1\n\n- Windows release\n- Shared notes" });
    server.members.push({ note: "s-roadmap", user: "u-ana", role: "owner" });
    server.invitations.push({ id: "i-roadmap", note: "s-roadmap", email: you.email, role: "viewer", invitedBy: "u-ana", createdAt: Date.now() - 1_800_000 });
    server.notes.set("s-standup", { id: "s-standup", title: "Monday standup", kind: "meeting", owner: "u-selin", version: 2, revision: 0, createdAt: Date.now() - 7_200_000, updatedAt: Date.now() - 7_000_000,
      markdown: "## Summary\n\n- Windows build is green\n- Shared notes go out this week", meeting: { serviceName: "Google Meet", startedAt: Date.now() - 7_200_000, durationMs: 15 * 60_000 } });
    server.members.push({ note: "s-standup", user: "u-selin", role: "owner" }, { note: "s-standup", user: you.id, role: "viewer" });
  }
  // For the scenes: the owner (someone else) includes a meeting's transcript, as notes:setTranscript does.
  mock.state.sharedServer = {
    read: id => JSON.parse(JSON.stringify(server.notes.get(id) ?? null)),
    includeTranscript: id => {
      const note = server.notes.get(id);
      // "you" is the owner's own microphone: on a copy it is theirs, never the person's.
      note.meeting = { ...note.meeting, transcript: [{ speaker: "you", start: 0, end: 2, text: "Morning, quick one today." }, { speaker: "them", start: 2, end: 9, text: "The Windows build is green." }] };
      note.revision = (note.revision ?? 0) + 1; note.updatedAt = Date.now(); notify();
    },
    // The owner (someone else) stops sharing, as notes:unshare does: the person's copy is unlinked and stays.
    stopSharing: id => {
      server.notes.delete(id); server.members = server.members.filter(item => item.note !== id); notify();
    },
  };

  const link = (args, store) => {
    if (!account.signed_in) throw { message: "Sign in to Sayzen's account first (Settings › Account).", kind: "account", code: "account_signed_out" };
    if (!["owner", "editor", "viewer"].includes(args.role)) throw { message: "That isn't a role.", kind: "notes", code: "invalid" };
    return { id: args.shared_id, role: args.role, account: account.user_id, deployment, version: args.version ?? 0, revision: args.revision ?? 0, owner_name: args.owner_name ?? null, owner_email: args.owner_email ?? null, linked_at: Date.now(), ...store };
  };
  let signing = null;
  mock.register({
    account_status: () => status(),
    account_sign_in: () => {
      if (!account.configured) throw { message: "This build of Sayzen has no account set up.", kind: "account", code: "account_not_configured" };
      account.signing_in = true; changed();
      return new Promise(resolve => {
        signing = { resolve };
        setTimeout(() => {
          if (!signing) return;
          signing = null; Object.assign(account, { signing_in: false, signed_in: true, expired: false }); changed(); resolve(status());
        }, 1500);
      });
    },
    // Cancelled by the person: the sign-in under way answers with the account as it is now, not with a failure
    // (WebCoordinator+Account.swift), so nothing is reported as having gone wrong.
    account_cancel_sign_in: () => {
      const waiting = signing; signing = null;
      account.signing_in = false; changed(); waiting?.resolve(status()); return status();
    },
    account_sign_out: () => { Object.assign(account, { signed_in: false, signing_in: false, expired: false }); changed(); return status(); },
    account_token: ({ force }) => relay ? relay.invoke("token", { force: !!force })
      : { token: account.signed_in ? "eyJhbGciOiJub25lIiwidHlwIjoic2F5emVuLXBsYWNlaG9sZGVyIn0.e30.placeholder" : null },
    ...(relay ? {
      account_relay_open: ({ url }) => relay.invoke("open", { url }),
      account_relay_send: ({ socket, data }) => relay.invoke("send", { socket, data }),
      account_relay_close: ({ socket }) => relay.invoke("close", { socket }),
    } : {}),
    notes_link_shared: args => {
      const { find, payload, changed: noteChanged } = notesStore();
      const n = find(args.id); n.shared = link(args); n.versions = []; noteChanged(n.id, "sharing"); return payload(n);
    },
    notes_unlink_shared: ({ id }) => {
      const { find, payload, changed: noteChanged } = notesStore();
      // A copy of someone else's note keeps who shared it (NotesStore.setShared).
      const n = find(id);
      if (n.shared && n.shared.role !== "owner") n.shared_by = { ...(n.shared.owner_name ? { name: n.shared.owner_name } : {}), ...(n.shared.owner_email ? { email: n.shared.owner_email } : {}) };
      n.shared = null; noteChanged(n.id, "sharing"); return payload(n);
    },
    notes_sync_shared: args => {
      const { state, note, payload, changed: noteChanged } = notesStore();
      let n = state.notes.find(item => item.shared?.id === args.shared_id && item.shared?.account === account.user_id);
      if (!n) {
        // Two copies can be made in the same millisecond. Someone else's note is never kept as one Sayzen took.
        const kind = args.role === "owner" ? args.kind ?? "note" : args.kind === "meeting" ? "meeting" : "note";
        n = note(`n-${Date.now()}-${next++}`, args.title ?? "", args.markdown ?? "", kind, 0);
        n.created_at = n.updated_at = Date.now(); n.shared = link(args); state.notes.push(n);
      } else {
        const newer = (args.version ?? 0) >= n.shared.version;
        if (n.title !== args.title || (newer && n.body !== args.markdown)) n.updated_at = Date.now();
        n.title = args.title; if (newer) n.body = args.markdown;
        const newerDetails = (args.revision ?? 0) >= (n.shared.revision ?? 0);
        n.shared = link(args, { version: Math.max(args.version ?? 0, n.shared.version), revision: Math.max(args.revision ?? 0, n.shared.revision ?? 0), linked_at: n.shared.linked_at });
        if (!newerDetails) { noteChanged(n.id, "shared"); return payload(n); }
      }
      if (n.kind === "meeting" && n.shared.role !== "owner" && args.meeting) n.meeting = { version: 1, shared: true, ...args.meeting };
      noteChanged(n.id, "shared"); return payload(n);
    },
    ...(relay ? {} : { account_relay_open: () => { throw { message: "The dev engine has no relay: shared notes use window.__SAYZEN_SHARED_MOCK__.", kind: "account", code: "account_relay_refused" }; } }),
  });
})();
