# Changelog

All notable changes to PlayerStore will be documented in this file.

This project follows [Semantic Versioning](https://semver.org/).

## Unreleased

### Added

- Client prediction. `ClientStore:predict(rule, options?)` shows a change before the server has made it: `rule` takes the data and returns the writes the change makes (as `trySetMany` takes them), or `nil` when it can't be made. The client store shows the server's data with every pending rule replayed over it, so `get`, `listen` and `bind` all see the guess in the same step and a server write under a guess shows at once. It returns a guess with `id`, `isPending()` and `cancel()`; a guess also ends after `options.timeout` seconds (default 5), with a warning.
- `ServerStore:settle(player, id, callback?)` answers a prediction: the public writes the callback makes to that player reach the client in one message with the id, so the guess is dropped in the same step as the data that replaces it. No writes is a refusal. An id that isn't a number leaves the writes replicating as before.
- Exports the `Rule`, `PredictOptions` and `Guess` types.

Stores that never call `predict` or `settle` behave as before. While a guess is pending, client listeners fire only for paths whose shown value changed, and tables on changed paths are replaced, not edited in place.

## [0.7.0] - 2026-12-16

### Added

- `viewAsync(userId)` returns a copy of any user's data, online or not, migrated, reconciled and validated as a load would be but in the copy alone. It takes no session and writes nothing, so a server that holds the user is undisturbed. It returns `nil` with a reason: only `"Not found"` means the user has no save; the others are `"Store destroyed"`, `"ProfileStore is closing"`, or why the save couldn't be read.

## [0.6.0] - 2026-11-26

### Added

- `sendAsync(message)` sends a message straight to the recipient's queue, for operator tools that hold no sender session: it needs the `mailbox` option, checks the message as `outboxUpdate` and the outbox write do, writes no outbox and yields until ProfileStore stores it, retrying data store errors, so an outage keeps it yielding. It returns `true` once stored, and `false` with a reason for a body the data store can't hold, when ProfileStore is closing or when the store was destroyed before the call. The send is not exactly-once, but the receiver applies an id once, so a caller that needs a deadline wraps the call and resends the same id. Its envelope's `from` is the new `PlayerStore.OPERATOR_SENDER` (`0`), so a handler can tell an operator's message from a player's.
- `PlayerStore.validateWrite(schema, path, value)` is exported, as its documentation already showed.

## [0.5.0] - 2026-11-24

### Added

- A mailbox for effects between players: pass `mailbox = { inbox, outbox }`, naming two root fields declared as `private(map {})`. `outboxUpdate(message)` returns the write that queues a message, to put in the same `trySetMany` as the decision; PlayerStore sends it with ProfileStore's `MessageAsync` once it is saved and deletes it after the send commits. `onMessage(kind, handler)` applies each message id exactly once: the handler's plan, an inbox mark and any replies land in one write, with ProfileStore's queue removal in the same save. Handlers must not yield; messages they defer, and unknown kinds, are retried and never dropped (`retryMessages(player)`). Handlers receive a frozen copy of the data, and a plan must name `updates` or `send` (`{ updates = {} }` consumes a message on purpose). Each outbox entry carries a nonce, and the relay sends an entry only when Data and the last save hold the same write of it. Exports the `Outgoing`, `MessageMeta`, `MessageResult` and `MessageHandler` types. Without `mailbox`, a store registers no message handler.
- Queuing a message requests a save, so it is sent within a save's time rather than at the sender's next autosave.
- Tracked writes to a player are refused while one of its message handlers runs: a handler returns its writes in the plan, so a handler that writes and then defers can't apply its effect again on every retry.
- Message bodies reach handlers frozen, like `data`, so a handler that edits a body and defers can't apply a changed message on retry.
- `wipeData(player, keep?)` also keeps the root fields named in `keep`, such as receipt marks that bind outbox entries.

### Changed

- `confirmSavedAsync` follows the captured session instead of the Player. It no longer returns `"Session ended"` when the Player leaves or the session is released: it waits for the release save. It asks for another save every 5 seconds until the predicate holds, once per profile however many confirmations wait on it, and returns `"Session lost"` after a steal and `"Not in final save"` when the release landed without the predicate. Only `true` is a fact.
- `_ReleaseToken` is a reserved root, like `_DataVersion`: the release stamps it into the final save, and it stays in the profile's data after the next load. Schemas may not declare it and it never replicates.
- `wipeData` keeps the mailbox roots.
- A load waiting for the same user's previous session on this server now kicks when the acquisition deadline passes, as other failed loads do.

### Fixed

- A same-server rejoin no longer discards the previous session's final save. `loadAsync` waited only until the old session ended, which ProfileStore signals before the final write; if that write failed once and the user rejoined during its backoff, the new session took the lock and every retry of the old write was refused. It now waits until the release write has landed, or until a read of the key shows the old session can never write again. Removing a key, or restoring an older version of it, while its session is live keeps that user out of the server that held it until the key's load count catches up, or until that server restarts if the key stays missing.

### Upgrading from 0.4.2

- Don't match `"Session ended"`; treat any `false` from `confirmSavedAsync` as unconfirmed. A confirmation in flight when the Player leaves returns once the release save lands, and runs to its timeout only when that save is slow or failing. One whose predicate stays false asks for a save every 5 seconds until its timeout.
- `_ReleaseToken` now appears in saved data. Tools that copy, diff or import whole saves should skip it, as they do `_DataVersion`. Rolling back to 0.4.2 is safe: it loads a save carrying the root and ignores it.
- A same-server rejoin can wait for the previous release, and kicks at the 120-second deadline.
- Nothing else is needed without `mailbox`.
- With `mailbox`: register handlers before loading players; keep both roots in any tool that replaces saved data; pass receipt roots to `wipeData`'s `keep`; and validate a message's recipient before the deciding write.

## [0.4.2] - 2026-09-29

### Added

- `ServerStore:onBeforeRelease(callback)` runs synchronously inside `unloadAsync` and `Destroy`, before ownership is cleared, so games can settle buffered values into the final save. Writes to the releasing session succeed even when the Player is already unparented, which is the norm for `PlayerRemoving` handlers under deferred signal behavior. Returns a disconnect function. ProfileStore-initiated releases do not run it.

## [0.4.1] - 2026-09-29

### Fixed

- Increase the server session-acquisition deadline and default `waitForData` timeout from 30 to 120 seconds, matching ProfileStore's default timeout and allowing its stale-session recovery to complete after a server crash. Departure, unload and destruction still cancel pending loads; explicit wait timeouts are unchanged.

Client `waitUntilLoaded` still defaults to 30 seconds. A later snapshot can complete loading after that wait times out.

## [0.4.0] - 2026-09-28

Breaking changes from 0.3.0:

- `setMany` / `trySetMany` reject duplicate and ancestor/descendant paths. Submit one complete parent replacement or disjoint leaf updates.
- Tracked writes copy submitted tables; input mutation and shared references no longer affect stored values. Reads still borrow live tables. Failed batches roll back earlier writes even when a destination is frozen.
- Schemas and tracked writes reject values that cannot persist reliably: non-finite numbers, invalid UTF-8, metatables, cycles, sparse/mixed tables and non-string dictionary keys. Paths are nonempty string segments separated by `/`; arrays are whole-value replacements. `_DataVersion` is reserved.
- Every successful load reconciles missing defaults **after** migrations. Existing maps preserve deleted entries; only absent maps receive defaults. Remove consumer reconciliation wrappers; they otherwise change the shape migrations see. Malformed/future versions fail closed. Failed migrations never install partial edits.
- Install matching server/client versions together: clients now request their initial snapshot. Only declared public root fields replicate; move any required legacy fields into the schema.
- Waits are bounded by default (30 seconds). Check the boolean from `waitUntilLoaded` and the optional result of `waitForData`.
- Store lookups and tracked writes refuse inactive sessions; stale Player/profile callbacks cannot affect replacement owners. Concurrent loads for one Player share failure and cancellation as well as success. Games still explicitly load and unload players.
- `confirmSavedAsync` replaces consumer access to `_profiles` for save confirmation. A successful write is not a durable acknowledgement.
- `onSave` returns a disconnect function. Store `Destroy` is terminal and disconnects hooks before release; settle game buffers first.
- Lune tests now exercise production modules and return a failing exit status. Studio integration uses ProfileStore.Mock and fails when required companion scripts are missing.

Review the upgrade requirements above and test each consumer before adopting v0.4.0.

## [0.3.0] - 2026-08-17

### Added

- `ServerStore:trySet()` and `trySetMany()` return `(boolean, string?)` instead of raising, including `"Data not loaded"` when no profile is present

## [0.2.0] - 2026-07-17

### Added

- Atomic `ObservableTable:setMany()` writes with ordered updates, rollback on failure, coalesced listeners, and end-to-end batched client replication
- Exported `Signal<T>` type

### Changed

- Nested `private()` markers are now rejected at schema creation, preventing private descendants from leaking when a public parent table is replicated
- Fixed-structure table replacements now validate their complete subtree; validation paths also emit targeted MicroProfiler markers
- Replacing a `map()` field now preserves its required table type while dynamic child values remain unrestricted
- Observer dispatch now uses a path trie, avoiding global listener scans and repeated ancestor-path construction

### Fixed

- Replacing a parent table now notifies registered descendant listeners, including when their resolved value becomes `nil`
- Profiles already at the latest migration version are now structurally validated when loaded
- Schema defaults are now cloned recursively for ProfileStore templates, client stores, and data wipes, preventing shared nested table references
- Processed schema templates are now recursively frozen to prevent accidental nested default mutation

## [0.1.4] - 2026-02-21

### Added

- Automatic write validation: all `observe():set()` calls are now validated against the schema, catching invalid paths and type mismatches immediately

### Fixed

- Root `applyUpdate` (initial client data load) now fires all registered sub-path listeners, fixing `bind()` and `listen()` callbacks set up before data arrives

## [0.1.3] - 2026-02-21

### Changed

- Extracted `Validation.luau` from ServerStore into its own module
- Added validation unit tests covering missing keys, type mismatches, map path skipping, and deep nesting

## [0.1.2] - 2026-02-21

### Changed

- `profileStore` config field now typed as `{ New: (storeId, template) -> any }` instead of `any`
- Added runtime validation that `profileStore` is provided and has a `.New()` method

## [0.1.1] - 2026-02-21

Fixed build config for the project.

## [0.1.0] - 2026-02-21

Initial release.

### Added

- Schema definition with `schema()`, `map()`, and `private()` markers
- `ServerStore` with ProfileStore integration, automatic replication, and private path filtering
- `ClientStore` with read-only ObservableTable access and `waitUntilLoaded`
- `ObservableTable` with hierarchical path-based change tracking (`get`, `set`, `listen`, `bind`)
- Migration system using ordered function lists with automatic versioning
- Structural validation on load (skipping `map` paths)
- Default session-end kick behavior with `onSessionEnd` override
- `onSave` hook for pre-save callbacks
- `wipeData` for resetting player data to template defaults
