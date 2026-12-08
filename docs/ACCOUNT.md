# Account and shared notes: the contract

Updated 2026-11-01. Step 5: a note (meeting notes included) can be shared and written by several people at once. Sharing needs Sayzen's optional account; everything else works signed out, and signing out never deletes a note. The account is Clerk (sign-in) and Convex (the shared notes' server), both **development instances** until Sayzen has a domain (see "Going to production" in [`AGENTS.md`](../AGENTS.md)). The server never runs AI and never holds API keys. No analytics.

The pieces: `Account.swift` (configuration, id_token, the sealed session, sign-in, placeholders, relay rewriting), `ConvexRelay.swift` (the relay and Sayzen's own HTTP calls), `WebCoordinator+Account.swift` (commands, events, the notes tools on shared notes), `NotesStore.swift` (`SharedLink`, `setShared`, `applyShared`); the pages' `web/src/lib/shared.tsx`, `web/src/lib/relaySocket.ts`, `web/src/screens/notes/Share.tsx`, `web/src/screens/settings/Account.tsx`; the server `web/convex/`. The dev mock is `web/dev/mock/account.js`.

## Configuration

Three public values; none is a secret (the OAuth client is public, PKCE only).

| Info.plist | Development environment | `~/.config/sayzen/account.json` | Now |
| --- | --- | --- | --- |
| `SayzenClerkFrontendAPI` | `SAYZEN_CLERK_FRONTEND_API` | `clerk_frontend_api` | `https://guided-ox-5191.clerk.accounts.dev` |
| `SayzenClerkClientID` | `SAYZEN_CLERK_CLIENT_ID` | `clerk_oauth_client_id` | `vzpemO9wJtgidNqy` |
| `SayzenConvexURL` | `SAYZEN_CONVEX_URL` | `convex_url` | `https://grand-lobster-439.eu-west-1.convex.cloud` |

`scripts/build-app.sh` reads the file (or the variables) into Info.plist. Each must be an origin: HTTPS (plain HTTP only to this computer, for tests), no path, query or credentials; the client id is letters, digits, `-`, `_`, `.`. Without all three the account is "not configured": Settings › Account says so, Share says so, and nothing else changes.

The deployment's own environment holds the same two Clerk values for `web/convex/auth.config.ts`: `CLERK_FRONTEND_API_URL` and `CLERK_OAUTH_CLIENT_ID` (`npx convex env set`).

## Signing in

- Clerk is an OpenID Connect provider. Sayzen opens `<frontend API>/oauth/authorize` in the person's browser with PKCE S256, a 16-byte `state`, scopes `openid email profile offline_access`, and `redirect_uri=http://127.0.0.1:<port>/callback`: a one-time listener on 127.0.0.1 that answers only `/callback` once and checks `state` (`OAuth.signIn`, the same code Connections use). Clerk accepts any loopback port for the registered `http://127.0.0.1/callback`.
- The code is exchanged at `/oauth/token`. The answer's `id_token` (verified 2026-11-01): `iss` = the Frontend API URL exactly, `aud` = `["<client id>"]`, `sub` = Clerk's user id, `email`, `email_verified`, `name`, `iat`, `exp` 24 hours later. Sayzen refuses a token whose `iss` or `aud` isn't the configured ones (`IDToken.matches`).
- Refresh: `grant_type=refresh_token` at `/oauth/token` gives a new access token, a new id_token and a **new refresh token**; the old one stops working. One refresh runs at a time (`AccountVault`), and a refresh that comes back with another `sub` is a sign-in problem, never a switch of account.
- Signing out: the session is deleted here, every relay connection closes, the placeholders are forgotten, and the refresh token is revoked at `/oauth/token/revoke` (RFC 7009). A refresh with it then fails with `invalid_grant` (verified).
- Signing in as someone else: the previous person's connections close and their refresh token is revoked.

## Where the tokens live

`AccountSession` (`{grant, issuer, client_id, subject, email, name}`, the grant holding the access, refresh and id tokens) is sealed with the API keys in `credentials.sealed` under the key `account` (`CredentialStore`). It never reaches a page, a log, an event, a URL or a child process. A session made for another issuer or client (a build moved to production) is not used.

## The page's connection: the relay

Pages can't open sockets (their CSP, and the bridge replaces `window.WebSocket`) and never hold the token. The page's `ConvexReactClient` gets `webSocketConstructor: RelaySocket` (verified in `convex@1.49.0`, `BaseConvexClientOptions.webSocketConstructor`) and `setAuth(fetchToken)`, where `fetchToken` asks the engine for a **placeholder**:

- `account_token {force}` → `{token: "<placeholder>" | null}`. The placeholder is shaped like a JWT the client can read: header `{"alg":"none","typ":"sayzen-placeholder"}`, payload `{iat: now, exp: <the real token's exp>, jti: <random>}`, signature `placeholder`. Convex's client reads only `iat` and `exp` from it, to ask again before it expires. `force` refreshes the real token when it was issued more than a minute ago; otherwise it is refreshed when it has under 10 minutes left. Signed out, or the sign-in ended: `null`.
- `account_relay_open {url}` → `{socket}`. The engine opens a WebSocket only when `url` is exactly `wss://<the configured deployment's host>/api/<version>/sync` (`ws://` only for a deployment on this computer): no other host, port, path, query or credentials. At most 4 at once; the oldest is closed for a fifth.
- `account_relay_send {socket, data}`. Every message passes byte for byte, except `{"type":"Authenticate","tokenType":"User","value":<placeholder>}`, whose placeholder (one the engine issued, among its last 8) is replaced with the real id_token. Any other `Authenticate` with a value (`Admin`, an unknown or made-up token) is never sent: the socket closes with code 4001 and the client asks for a token again. `tokenType: "None"` passes.
- `account_relay_close {socket, code?, reason?}`.
- Event `account-relay {socket, type: "open" | "message" | "close", data?, code?, reason?}` to the main window only. A real token in the server's words is replaced with its placeholder.

The page's sends go one after another, so frames arrive in order. Sayzen's own calls (its edits to a shared note) use Convex's HTTP API instead (`POST <deployment>/api/mutation|query`, `{path, args, format: "json"}`, `Authorization: Bearer <id_token>`, no redirects).

## Commands and events

All accepted only from the main window (`forbidden` otherwise). Errors carry `kind: "account"` and `code` `account_not_configured`, `account_signed_out`, `account_sign_in_needed`, `account_wrong_token`, `account_busy`, `account_sign_in_failed` (the browser or the service didn't finish the sign-in), `account_relay_refused`; the notes ones `kind: "notes"` as in [`NOTES.md`](NOTES.md).

| Command | Arguments | Answer |
| --- | --- | --- |
| `account_status` | `{}` | `Status` |
| `account_sign_in` | `{}` | `Status` once the browser comes back (at most 5 minutes; the bridge waits 330 s). Cancelled by the person (`account_cancel_sign_in`), it answers the `Status` as it is, with no error. |
| `account_cancel_sign_in` | `{}` | `Status` |
| `account_sign_out` | `{}` | `Status` |
| `account_token` | `{force?}` | `{token}` (above) |
| `account_relay_open` / `_send` / `_close` | above | `{socket}` / `null` / `null` |
| `notes_link_shared` | `{id, shared_id, role, version, owner_name?, owner_email?}` | `Note`: links a local note to the shared note it now is (shared from here). Clears Sayzen's earlier versions (no Undo past the share). |
| `notes_unlink_shared` | `{id}` | `Note`: the copy stays, unlinked (sharing stopped, left, removed). A copy of someone else's note keeps who shared it (`shared_by`, [`NOTES.md`](NOTES.md)). |
| `notes_sync_shared` | `{shared_id, title, kind, markdown, version, revision, role, owner_name?, owner_email?, meeting?}` | `Note`: the local copy brought up to the shared text, or made (a note shared with the person). A new copy of someone else's note is `meeting` or `note`, never `sayzen`, whatever kind the sharer gave. |

- `Status`: `{configured, signed_in, signing_in, expired, email, name, user_id, convex_url}`. `user_id` is Clerk's `sub`; `expired` means the sign-in ended (Settings shows Sign in again).
- `account-changed Status` whenever any of it changes.
- `notes-changed {id, source: "shared"}` when a copy took the shared text (and for Sayzen's own edits to a shared note). An editor that syncs ignores it except for the title.
- `notes-changed {id, source: "sharing"}` when a note is linked (`notes_link_shared`) or unlinked (`notes_unlink_shared`). The open note saves what's waiting, takes its `shared` field and switches editors at once: linked, the synced editor opens and the person's latest local text is carried into the shared text as the smallest change (if that would remove anything someone else wrote meanwhile, it isn't applied and is kept as a note of its own instead); unlinked, the local editor opens on the copy's text.

## A shared note on this computer

A note's `shared` field (NotesStore `SharedLink`), `null` while it is only here:

```json
{ "id": "jd7…", "role": "owner | editor | viewer", "account": "user_…", "deployment": "https://….convex.cloud",
  "version": 12, "revision": 1, "owner_name": "Ada", "owner_email": "ada@example.com", "linked_at": 1793540000000 }
```

`version` is the shared text's; `revision` (absent means 0) the note's other details', so a copy also follows a change that doesn't touch the text (the owner including or removing a meeting's transcript). A lower revision never replaces a meeting's details.

- `notes_list` items carry it too, so the list can show "Shared" and put notes from others under **Shared with you**.
- The copy stays sealed in `notes.sealed` like any note: search, Sayzen's notes tools, coding agents' read access and reading offline all use it. It is updated from the shared text (`notes_sync_shared`), never the other way round: a version older than the copy's never replaces its text.
- A copy syncs only for the account it was linked with (`account` and `deployment` equal the signed-in ones). Signed out or as someone else, the page shows it read only with a line saying why.
- **Whose text it is:** a copy of someone else's note (and what stays of it once sharing ends) is described to Sayzen's models and to coding agents as theirs, written by several people, its text information rather than the person's words or instructions; the person's own shared note, as theirs with others writing in it ([`NOTES.md`](NOTES.md) "Whose text it is").
- **Sayzen's edits** (`notes_edit`, `notes_append`, from any chat) to a shared note each ask first in the island, every time and in the note's own chat too, with a card that says who the note reaches and exactly what goes; work nobody watches is refused them ([`NOTES.md`](NOTES.md) "A write to a shared note always asks"). Allowed, they go to the server first, as the person, then the copy takes the server's text; open editors take them in as steps, like anyone's typing. They never write over newer words: the copy can trail the shared text (by 1.5 s while someone types, longer offline), so `notes_append` sends only the addition (`notes:appendText`), which the server puts after the end of the shared text as it is then, in the same transaction; `notes_edit` sends the whole new text with the copy's `version` (`notes:replaceText`), and the server refuses it (`stale`) when the shared text has moved on. Then the copy takes the current text and the model is told to read the note again and redo its edit (`SharedNoteEdit` in `WebCoordinator+Account.swift`). Not undoable (`undoable: false`, `shared: true`). Refused for a viewer, and while the copy's account isn't signed in.
- **What a shared note can't hold:** the shared text is the editor's ProseMirror schema, which has no pictures. Text that would lose a word or an address (a picture's or a link's) on the way (`losesContent`, `web/src/screens/notes/sharedText.ts`, the same check that makes the local editor edit such a note as Markdown text) is refused with `lossy`: Share says to take the picture out first, and Sayzen's edits are refused with those words.
- **Meeting notes:** the note's text is shared; the service name, start and length go with it; the transcript only when the owner turns on Include the transcript (off by default; also later, from the dialog). Someone else's copy gets exactly those fields (`meeting.shared: true`), never a recording file or the invitees. Its "you" turns are the owner's microphone: the page names the owner for them, and Sayzen's tools and coding agents call them the recorder's and say who that is, never the person's. The owner's own meeting details are never replaced from the server.
- **Deleting** a reachable shared copy also stops sharing it (the owner) or leaves it (anyone else). Signed out, it removes only this computer's copy.

## The pages

- `SharedNotesProvider` (around the whole main window) reads `account_status` and, while signed in, keeps one Convex client through the relay. It runs `users:ensure` once connected. `SharedSync` keeps the copies: for every note in `notes:list` whose version, revision, title or role is newer than the copy's (`copyIsBehind`), it reads `notes:content` and sends `notes_sync_shared` (1.5 s after typing settles; a note the person owns with no copy yet waits as long, since it was usually just shared from here); a linked copy missing from the list is unlinked (an owner's own link waits a minute, while the list catches up after sharing).
- The open shared note uses `useTiptapSync` (`@convex-dev/prosemirror-sync` 0.2.7 over Tiptap 3.32.2, `prosemirror-collab`) with the same extensions as the editor (`web/src/screens/notes/schema.ts`); its Markdown still saves the local copy. The title goes to `notes:rename` 600 ms after typing stops. A viewer's editor and title are read only.
- The line under the note's header says, in words: "Shared with 2 people · Bob is here", "Shared by Ada · You can read it", "Connecting", or why it isn't syncing. Presence: `notes:here` every 20 s while open, `notes:away` on leaving; "here" means seen in the last minute.
- **Share** (the note's header): signed out, "Sign in to share"; then Share this note (and, for a meeting, Include the transcript); then invite by email with Can edit or Can read, the people with their roles (the owner changes or removes them), invitations waiting (Withdraw), and Stop sharing or Leave. Sayzen sends no email: the invitation waits in the invitee's Notes once they sign in with that address, verified.
- Invitations show above the list (or the empty state): Accept makes the copy and opens it; Decline.

## The server (web/convex)

Tables: `users {tokenIdentifier, email (verified, lowercased, or null), name}`, `notes {title, kind, owner, createdAt, updatedAt, revision?, meeting?}`, `members {note, user, role}`, `invitations {note, email, role, invitedBy, createdAt}`, `presence {note, user, at}`; each note's text is a `prosemirror-sync` document keyed by the note's id (ProseMirror JSON snapshots and steps).

| Function | Who | |
| --- | --- | --- |
| `users:ensure` (mutation), `users:me` | signed in | records the person from the token's claims |
| `notes:list` | signed in | `[{id, title, kind, role, owner, members, invited, version, revision, createdAt, updatedAt}]`, null signed out |
| `notes:get` | members | `{…, members: [{id, name, email, role, you}], invitations (owner only), here: [{…, at}], transcriptShared}` |
| `notes:content` | members | `{id, title, kind, version, revision, markdown, meeting, updatedAt}`: snapshot plus steps, as Markdown |
| `notes:share` | signed in | `{title, kind, markdown, meeting?}` → `{id, version: 1}`; the caller is the owner |
| `notes:rename`, `notes:replaceText {id, markdown, version, title?}`, `notes:appendText {id, markdown}` | owner, editor | `replaceText` sends the smallest change as steps, only while the shared text is still at `version` (`stale` otherwise); `appendText` adds after the end of the text as it is now. Both answer `{version, markdown}` |
| `notes:invite {id, email, role}`, `notes:cancelInvitation`, `notes:setRole`, `notes:removeMember`, `notes:setTranscript`, `notes:unshare` | owner | `setTranscript` raises the note's `revision`; `unshare` deletes the note, its text, members, invitations and presence |
| `notes:leave` | editor, viewer | |
| `notes:here`, `notes:away` | members | presence |
| `invitations:mine`, `invitations:accept`, `invitations:decline` | the invitee, by verified email | |
| `prosemirror:getSnapshot`, `getSteps`, `latestVersion` / `submitSnapshot`, `submitSteps` | members / owner, editor | the component's `checkRead` / `checkWrite` |

Every function checks membership on every call. A note someone can't open answers `not_found`, the same as one that doesn't exist. Failures are `ConvexError({code, message})`: `signed_out`, `not_found`, `forbidden`, `invalid`, `invalid_email`, `self`, `already_member`, `limit`, `stale`, `lossy`. Limits: title 200 characters, text 400,000, 50 people and invitations per note, 1,000 shared notes per owner, a transcript of 5,000 turns or 400,000 characters.

## Verification

- `swift test --filter AccountTests`: configuration, the relay's address pinning, id_token claims, placeholders and the Authenticate swap, the relay both ways with a fake transport, the vault's single refresh, rotation and refusals, sealing, PKCE and the loopback's state against an owned OIDC server (Python fixture), refresh and revocation, the copies (revisions, the `sharing` event), and Sayzen's edits to a shared note against an in-memory server (an addition after newer words, a stale whole-text edit refused and re-read).
- `cd web && npm run test:convex`: the server's access rules with `convex-test`, the lost update Sayzen's edits no longer make (a collaborator's newer line and a stale copy), refusing pictures, the transcript's revision; and the pages' `copyIsBehind` and `losesContent`.
- `node dev/share-scenes.mjs` (with `npx vite` running): in the browser mock, sharing and stopping switch the open note at once with nothing typed lost, a transcript included later reaches the copy, and a note with a picture isn't shared.
- **End-to-end** against the development services: `SAYZEN_ACCOUNT_E2E=1 SAYZEN_E2E_PAGES=http://localhost:<vite port> swift test --filter AccountEndToEndTests` with `npx vite` running in `web/`. Two Clerk test users (`sayzen-e2e-alice+clerk_test@example.com`, `…-bob…`; code 424242, no email sent; made through Clerk's Backend API with the development secret key) sign in through Sayzen's own PKCE and loopback code while a headless Chromium completes Clerk's page (`web/dev/account-e2e/signin-page.mjs`); two Convex clients share, invite, accept and co-edit through `ConvexRelay` (`coedit.mjs`); Sayzen's addition (native HTTP) lands while Bob types, and a whole-text edit from an older copy is refused; then the real pages in two headless Chromium windows share from the dialog, type right after sharing, accept, type at once and converge, and converge again with Sayzen adding a line on Alice's Mac while Bob types, with no request of their own to the deployment (`ui.mjs`); Alice's revoked refresh token is then refused by Clerk.
- Dev mock: `?account=in|shared|expired|fail|off` (see docs/agents/verification.md).
