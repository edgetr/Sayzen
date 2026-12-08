# Local Wispr Flow import

Sayzen can import dictionary words and snippets from a local Wispr Flow profile (`~/Library/Application Support/Wispr Flow/flow.sqlite`). The import makes no provider or account network calls. Availability and preview only read the source; import changes Sayzen's own data only, and the Wispr Flow database is never written.

The source is read with these queries (`Sources/Sayzen/LocalMigration.swift`):

| Query | Purpose |
| --- | --- |
| `SELECT phrase, replacement, isSnippet, isDeleted FROM Dictionary LIMIT 0` | Schema check |
| `SELECT phrase, replacement FROM Dictionary WHERE isSnippet = 0 AND isDeleted = 0 AND phrase != 'undefined undefined'` | Dictionary words |
| `SELECT phrase, replacement FROM Dictionary WHERE isSnippet = 1 AND isDeleted = 0 AND replacement IS NOT NULL AND replacement != ''` | Snippets |

Commands: `check_wisprflow_available` → `{available, dictionary_count, snippets_count}`; `get_wisprflow_preview` → `{dictionary:[{phrase, replacement?}], snippets:[{trigger, content}]}`; `import_wisprflow {dictionaryPhrases: string[], snippetTriggers: string[]}` → counts and warnings (below). The dictionary holds at most 100 terms the person added; an imported word counts as one of them. Project names Sayzen adds itself (up to 200) come on top and don't count.

## Runtime behavior

`check_wisprflow_available` reads the exact selectors and returns their decoded entry counts; missing profile yields `available:false` and zero counts. `get_wisprflow_preview` returns the source phrase/replacement and trigger/content arrays. Missing, unreadable, busy, or unsupported source files produce typed migration errors. Invalid decoded rows are skipped with warnings.

All source reads run in a detached worker. Cancellation is checked before and during iteration, passed to SQLite's progress handler, and checked again before any main-actor import transaction. A read transaction keeps the dictionary and snippets preview consistent. SQLite is opened with `SQLITE_OPEN_READONLY`; source files are never migrated, checkpointed, or edited by Sayzen.

`import_wisprflow` loads a fresh preview, then imports only the selected source phrase and trigger keys. A nonempty dictionary replacement becomes the canonical word and its source phrase becomes an alias. A source word without a replacement becomes a canonical-only dictionary term. Canonical words also create self-mappings in the runtime vocabulary so case correction works without aliases. Local normalized aliases cannot be assigned to another canonical word. Repeated imports preserve existing IDs; existing snippet triggers retain local content. The existing 100-term cap is preserved. No additional arbitrary source-entry cap is imposed.

The result includes `dictionary_imported`, `snippets_imported`, `dictionary_skipped`, `dictionary_skipped_full`, `snippets_skipped`, and `warnings`. Entries removed from the source since selection are skipped with a warning. Sayzen's frontend/settings persistence is one rollback transaction; a local write failure reports failure and restores previous local state. Source bytes remain unchanged.

## Queued screen requests

`take_open_screen` returns and clears the most recently requested screen (for example `settings` or `settings/ai`, see `web/src/app/navigation.tsx`), or null. The engine emits the payload-free `open-screen-requested` event whenever it queues one; the main window reads the queue when it mounts and on that event.

## Validation boundary

`LocalMigrationTests` creates and deletes only owned temporary SQLite fixtures. Tests cover the exact query filters, missing/unsupported schema, source-byte preservation, selected import, canonical-only and alias runtime correction, duplicate/local-conflict handling, the 100-term cap on hand-written terms, settings-write rollback, cancellation, and queued screen consumption. Generic backend startup fixtures explicitly inject an absent temporary migration path. No development test opens this user's Wispr Flow profile.
