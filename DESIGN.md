# Pigeon — Design Doc

A minimalist, keyboard-first Gmail client. Superhuman feel, $0 to run, open-sourceable.
Client-only: no server, all data local.

> Name: **Pigeon** (working title was "vibemail"). Domain: **heypigeon.app**.
> One bird carrying your mail — personal tool, not an Outlook replacement.

## Why

Superhuman is great but expensive. Its magic is not the features — it's that every
action is instant. That comes from local-first architecture: the whole mailbox lives
in a local DB, the UI never waits for the network. That's the one thing Pigeon
must get right. Everything else is optional.

## Goals (v1)

- **2+ Gmail accounts** from day one, unified inbox (per-account filter a keystroke away).
- **Instant everything**: open, archive, search — 0ms perceived, network happens in background.
- **Keyboard-first**: j/k navigate, e archive, enter open, / search, cmd+k palette, 1/2/0 account switch.
- **Minimalist UI**: an email list that looks like a beautiful todo list. References:
  Google Inbox, Newton Mail, Superhuman, Things 3.
- Read, triage (archive, mark read/unread, trash), search. Compose/reply in v1.1.

## Non-goals (v1)

- Generic IMAP (Gmail API only — IMAP is where email clients go to die).
- Compose/send (v1.1: `messages.send` is easy once reading works).
- Snooze, send-later, snippets, read receipts, split inbox, calendar.
- Server infrastructure of any kind. AI included: calls go straight from the app to
  the provider with the user's own API key.
- AI in v1 core (it lands in M3, after reading/triage feel right).

## Architecture

```text
┌───────────────────────────── Tauri 2 app ─────────────────────────────┐
│                                                                        │
│  Rust core                                    Web frontend (Svelte)    │
│  ┌──────────────────────────────┐             ┌─────────────────────┐  │
│  │ auth: OAuth 2 PKCE           │  Tauri IPC  │ thread list         │  │
│  │   loopback flow, per account │◄───────────►│ thread view         │  │
│  │   tokens → OS keychain       │  (commands  │ command palette     │  │
│  │ sync: per-account loop       │   + events) │ keyboard controller │  │
│  │   backfill + history deltas  │             └─────────────────────┘  │
│  │ store: SQLite + FTS5         │                                      │
│  └──────────────────────────────┘                                      │
│                     │                                                  │
└─────────────────────┼──────────────────────────────────────────────────┘
                      ▼
               Gmail REST API (per account)
```

- **Tauri 2** — chosen over Electron (lighter) and native Swift (slower iteration)
  for the desktop. The iOS app is a native SwiftUI shell over the same Rust core
  (see iOS section) — the Svelte UI stays desktop-only.
- **Rust core** owns all state: OAuth, sync, SQLite. The frontend is a dumb, fast view.
- **Svelte** frontend — lean output, fits the minimalist ethos.
- UI reads via Tauri commands (query SQLite), receives change events (new mail, sync
  status) via Tauri events. UI **never** talks to Gmail directly.

### Optimistic mutations

Archive/read/trash apply to SQLite immediately, UI updates instantly, and the Gmail
API call is queued (outbox table, retried with backoff). This is the entire "feels
instant" trick. Conflicts are resolved by last-writer-wins; Gmail's history feed
corrects drift.

## Multi-account (2 from day one)

- `accounts` table; every message/thread row carries `account_id`.
- One independent sync loop per account (failure in one never blocks the other).
- Unified inbox = a query across accounts, sorted by date. Filter to one account with
  `1` / `2`; `0` = unified. Account badge (colored dot) on each row in unified view.
- Compose-later note: replies must send from the receiving account by default.

## Auth

- OAuth 2 **PKCE loopback** flow (native-app flow, no client secret): open browser,
  Google consent, redirect to `http://127.0.0.1:<port>`, exchange code locally.
- Refresh tokens in the **OS keychain** (Keychain on macOS/iOS), never in SQLite.
- Scopes: `gmail.modify` (read + label changes; superset needed for archive).
  v1.1 adds `gmail.send`.
- Open-source distribution wrinkle: users bring their own Google OAuth client ID
  (documented 5-minute setup), or the project ships a shared client ID and goes
  through Google verification later. v1: bring-your-own, it's for Peter first.

## Sync engine

Per account:

1. **Backfill**: `threads.list` newest-first (INBOX first, then All Mail), fetch with
   `format=metadata` for list rendering + separately fetch bodies lazily or in a
   low-priority queue. Last 90 days first, older pages later. Store the profile's
   `historyId` **before** starting backfill.
2. **Delta loop**: poll `history.list(startHistoryId)` every ~30s (and on app focus).
   Apply message added/deleted/label-changed. Cheap: empty response when nothing new.
3. **Recovery**: if `historyId` is too old (Gmail 404s), re-run backfill. Idempotent
   upserts make this safe.
4. **Outbox drain**: apply queued local mutations (`messages.batchModify`) with
   exponential backoff; on success remove from outbox.

### Push notifications (new-mail latency)

Three tiers — the first two need no server, the third is the one optional one:

1. **v1 — polling**: `history.list` every ~30s + immediately on app focus/wake.
   One cheap request per account; empty response when nothing new. For a mail client
   this is indistinguishable from push in practice.
2. **v1.x — real push, still serverless**: Gmail `users.watch` publishes to a
   Cloud **Pub/Sub topic**, and the desktop client consumes it via a **streaming
   pull subscription** — no public webhook, no server. Works because bring-your-own
   OAuth client already means the user has their own GCP project; the topic lives
   there. Costs: topic setup in the onboarding doc, `watch` renewal every 7 days
   (piggyback on the sync loop), Pub/Sub scope. Slot behind a `PushChannel` port
   with the poller as default adapter.
3. **iOS — the one true server case**: a suspended iOS app can't hold a
   streaming pull; real iOS notifications need APNs, i.e. a tiny relay
   (watch → Pub/Sub → relay → APNs). That relay sees only "account X has history Y"
   metadata, never mail content. Optional, self-hostable, only for iOS users.
   **Built** (issue #16): two Cloud Run functions in the OAuth client's own
   Google Cloud project, everything created by Terraform — `relay/README.md`
   and `terraform/README.md`. A third function, `opens`, is the relay's
   half of read status (`docs/specs/read-status.md`): for accounts with
   read status on it holds a random token per sent message and when it
   was opened, never mail. The apps use it only for an account whose read
   status the user turned on (off by default); for any other account
   nothing is added to outgoing mail and the function is not called —
   with one exception: an account just turned off (or removed) sends one
   request to delete its records, repeated until the relay has answered. When
   an open is recorded the function sends the mailbox's registered
   phones a silent push that says only that (`{content-available: 1,
   opens: 1}`), so they ask at once; the Mac asks on its timer. The core owns the watch lease (`core::push`,
   renewed daily from the sync round); the iOS shell owns the toggle. Note
   for tier 2: `users.watch` itself needs no Pub/Sub scope — only consuming
   the topic from the desktop would.

Desktop notification itself: OS notification via Tauri plugin, from the sync loop
diff (new INBOX message → notify sender + subject; respect per-account mute).

Bodies: store sanitized HTML + plain text. Attachments fetched on demand, cached on
disk. Inline images proxied through the core (privacy: block remote images by
default, per-sender allow).

### Large mailboxes (5+ years, 100k–500k messages)

Scale reality: SQLite is comfortable into the tens of millions of rows — message
*count* is a non-issue. The actual constraints are disk (bodies), backfill time
(API quota), and list rendering. Handled by tiering:

| Tier | What | How much |
| --- | --- | --- |
| Metadata + snippet | **every** message, forever | ~1 KB/msg → a few hundred MB for 500k — keep all |
| Bodies | recent window hot + on-demand for old | zstd-compressed blobs (~3–5× smaller); LRU cache with a configurable cap (default ~5 GB) |
| Attachments | on demand only | LRU disk cache |

- **Progressive backfill**: 90 days first (usable in minutes), then a low-priority
  background walk pages through the full archive — oldest mail arrives over hours,
  app fully usable throughout. Quota math: batched `messages.get` ≈ 50 msgs/s
  sustainable → 100k messages ≈ 30–60 min; 500k ≈ overnight. One-time cost per
  account, checkpointed (`sync_state` stores the backfill cursor) so it resumes
  after quit/crash.
- **Old mail on demand**: opening a 2019 thread without a local body fetches it
  live (~300 ms, spinner in the thread view only), then caches it. Metadata is
  local, so the *list* is always instant.
- **Search over everything**: subject/from/to are FTS-indexed for all 500k (they're
  metadata). Body search covers messages whose body is local; older hits fall
  through to Gmail `q=` merged below local results (see Search section).
- **List rendering**: virtualized list + keyset pagination (`WHERE last_msg_at < ?
  ORDER BY last_msg_at DESC LIMIT 200`), never `OFFSET` — scroll position 400k
  threads deep costs the same as page one.
- **Optional "full archive" mode**: a settings toggle to download + index every body
  locally (full offline search, more disk). Default stays tiered.

### Attachments

Same tiering philosophy: **metadata always, bytes on demand.**

- **Metadata** (filename, MIME type, size, `gmail_attachment_id`) is captured during
  sync into the `attachments` table — costs nothing, enables `has:attachment` /
  `filename:` search (filenames go into the FTS index) and attachment chips in the
  list/thread view without any download.
- **Bytes** are fetched only when the user clicks: `messages.attachments.get` →
  content-addressed file in the disk cache (`cache/attachments/<sha256>`), part of
  the same LRU cap as bodies. Second click is instant.
- **Viewing**: chip click → fetch → open with the OS (Quick Look / default app).
  Inline preview inside the app only for images (they're already sandbox-rendered);
  everything else delegates to the OS — no PDF viewer to write or secure.
- **Saving**: "Save to Downloads" + drag the chip out of the window (Tauri
  drag-out). Filename sanitized (path separators, leading dots stripped); on macOS
  the quarantine attribute stays on so Gatekeeper does its job.
- **Security** (restating from Security section): never auto-open, never execute,
  no preview execution of unknown types.
- **Inline images** (`cid:` parts) are treated as part of the body render, not as
  attachments — fetched with the body, subject to the same remote-image rules.
- **Compose side (v1.1)**: outbox payload references local file paths; upload via
  multipart `messages.send`. Size guard at Gmail's 25 MB limit with a clear error.
- **iOS note**: same model works — cache lives in the app container, `local_path`
  stays relative to the cache root so the DB survives container moves.

## Data model (SQLite)

```sql
accounts   (id, email, display_name, color, history_id, sync_state)
threads    (id, account_id, snippet, subject, last_msg_at, is_read,
            is_inbox, is_archived, msg_count, from_summary)
messages   (id, thread_id, account_id, from_addr, to_addrs, date,
            snippet, body_html, body_text, label_ids, is_read)
labels     (id, account_id, name, type)
attachments(id, message_id, account_id, filename, mime_type, size,
            gmail_attachment_id, local_path)   -- metadata always; bytes on demand
outbox     (id, account_id, kind, payload, attempts, created_at)
mail_fts   (FTS5: subject, from, recipients, body_text)  -- instant local search
```

IDs are Gmail's native IDs, prefixed with account id internally. All writes are
idempotent upserts keyed on (account_id, gmail_id).

### Search

No external search engine — **FTS5 is the search engine**: embedded, BM25-ranked,
millions of rows at millisecond latency, works on iOS, zero moving parts.

- **Index**: `mail_fts(subject, from_addr, recipients, body_text)` — contentless
  table synced by triggers on `messages`; `recipients` is To and Cc. `unicode61`
  tokenizer with `remove_diacritics 2` (Péter matches Peter). Each message keeps
  the subject it was indexed under (`messages.fts_subject`), so an entry is
  removed with the text it was added with even after the thread's subject
  changed. A store from before schema v30 moves to this index after it opens, in
  short background steps (`SqliteStore::reindex_step`); the old index answers
  until the move is done, so opening never waits for it.
- **Search-as-you-type**: last term gets `*` (prefix query); results re-query on
  every keystroke — local, so it's instant. Debounce is unnecessary.
- **Ranking**: `bm25()` with column weights (subject > from > body), blended with
  recency (newer mail wins ties) — the Superhuman trick.
- **Operators**: parse `from:`, `to:`, `label:`, `is:unread`, `has:attachment`,
  `account:` into SQL filters before the FTS match; bare text goes to FTS. Same
  syntax as Gmail so muscle memory transfers.
- **Snippets**: FTS5 `snippet()` for the highlighted preview line in results.
- Fuzzy/typo tolerance: skipped — prefix matching covers the real use case
  ("searching while typing"), add trigram fallback only if it ever hurts.
- Escape hatch: searches older than local backfill can fall through to a
  `MailProvider.search()` call (Gmail `q=`) merged below local results — M4+.

## AI features (BYO key, provider-pluggable, ChatGPT first)

Still no server: the Rust core calls the provider API directly with the **user's own
API key**, stored in the OS keychain next to the OAuth tokens. On iOS the
default needs no key at all: Apple Intelligence on the device answers through
the shell (below), with Apple's Private Cloud Compute and OpenAI as opt-ins.

**Providers are pluggable by design** — OpenAI ships first, more will be added.
Everything AI-facing is written against one core trait, never against OpenAI:

```rust
trait AiProvider {
    fn id(&self) -> &str;                       // "openai", "anthropic", "ollama", ...
    fn models(&self) -> Vec<ModelInfo>;          // selectable models + default
    fn complete(&self, req: CompletionRequest) -> impl Stream<Item = Token>;
}
```

- **Registry**: providers register by id; settings store `(provider_id, model, key
  → keychain)` per configured provider. User can configure several and pick an
  active one (later: per-feature override, e.g. cheap model for summaries).
- Features (summarize, draft, ask) call the active provider through the trait —
  adding a provider later touches one new file, zero feature code.
- Most future providers (Anthropic aside) speak the OpenAI-compatible chat API, so
  implementation #2 is mostly a base-URL + auth-header variant.
- Settings: paste key, pick provider + model (default a `gpt-4o-mini`-class model
  for cost).
- **Shell-side providers (iOS).** Foundation Models is a Swift framework, so the
  iOS shell implements the `AiBackend` foreign trait in `crates/ffi` and
  registers one backend per provider it can run (`apple` on device,
  `apple-cloud` Private Cloud Compute, any Swift package's `LanguageModel`);
  `ForeignAiProvider` wraps each as an `AiProvider`, so feature code never
  learns which side of the bridge answered. The active provider is the
  preferred one (`pref:ai.provider`, synced), then the first of the fallback
  order (`pref:ai.fallback`, default on device → Apple's cloud → OpenAI) that
  can answer; triage classifiers follow the same rule with Jev last. Design:
  [docs/ios-intelligence.md](./docs/ios-intelligence.md).
- **v1 AI set (M3)**:
  - **Summarize thread** (`s` in thread view) — a few factual bullets (key names, dates, amounts in bold) ending with the current status.
  - **Draft reply** — generate a reply draft in the user's tone into the composer;
    user always edits/sends, never auto-send.
  - **Ask AI** via cmd+k — free-form question grounded in the open thread.
- **Privacy rules**: email content leaves the machine **only** on explicit user
  action \u2014 pressing the button, or opting into "Auto-summarize" in Settings
  (off by default), which then runs summaries for inbox groups and the open
  thread without a per-item click. No other AI feature (draft, edit, ask) ever
  runs unattended. State this in the UI the first time.
- Cost is the user's own (pennies at personal volume). Show token/cost estimate in
  settings later, not in v1.

## UI spec (brief for the designer)

**One idea: an inbox that looks and feels like an elegant todo list.**
Archiving an email should feel like checking off a task.

- **Single column list**, generous whitespace, typography does all the work.
  Row: `[account dot] sender — subject · one-line preview · time`. Unread = bold
  sender + subtle accent bar, not a sea of bold.
- **No chrome**: no toolbar, no folder tree, no icon rows. Labels/folders live behind
  the command palette. At most: a thin header (current view name + sync dot) and the list.
- **Thread view**: replaces the list (or slides over on narrow widths), latest message
  expanded, older collapsed to single rows. Esc back. Reading is centered, measure
  ~65ch.
- **Command palette (cmd+k)**: the only menu in the app. Search, go-to-label, actions.
- **States**: empty inbox is a designed moment (Superhuman-style calm, not a shrug).
  Loading = skeleton rows, never spinners in the list.
- **Motion**: archive = row slides out ~150ms; that's nearly the only animation.
- **Theme**: light + dark from day one; system-follows.
- References: Google Inbox (card calm), Newton (typography-only rows), Things 3
  (spacing, restraint), Superhuman (speed cues, palette).

### Keyboard map (v1)

| Key | Action |
| --- | --- |
| j / k, ↓ / ↑ | next / previous thread |
| enter | open thread |
| esc | back / close palette |
| e | archive |
| u | mark read/unread |
| # | trash |
| / | search |
| cmd+k | command palette |
| 0 / 1 / 2 | unified / account 1 / account 2 |
| g i / g a | go inbox / go archive |
| n | need reply (waiting on my answer) |
| h | remind me — moves the thread from the inbox to Scheduled until the reminder is removed, the thread is done or new mail arrives in it; optionally "only if no reply" (follow-up) |
| i | show / hide AI summaries (list: all day groups; thread: the thread summary) |
| ? | keyboard shortcut cheat sheet |

## iOS

**Decision (revised): a native SwiftUI app over the shared Rust core, not a
Tauri iOS build.** Full design, UX spec and milestones in
[docs/ios.md](./docs/ios.md). The short version:

- The core crates (`core`, `adapter-gmail`, `adapter-sqlite`, …) compile for
  iOS unchanged and are exposed to Swift through `crates/ffi` (UniFFI). The
  `Engine` object there is the phone's equivalent of `src-tauri/src/mail.rs`:
  the same operations as the IPC contract, as `async throws` Swift calls.
- The desktop Svelte UI is desktop-shaped (sidebar, rail, keyboard
  controller) — a phone UI is a new view layer either way, so the "shared UI"
  argument for Tauri iOS evaporated, while a web view would have cost the
  native feel (swipes, haptics, Dynamic Type, system sheets) that *is* the
  product.
- What v1 had to keep true still holds and paid off: all logic in Rust, the
  UI a projection, sync stateless between runs. Two iOS-specific seams were
  added: `oauth::AuthRequest` (consent URL + code exchange, redirect-agnostic;
  the loopback flow is a wrapper over it) and an optional `client_secret`
  (Google's iOS OAuth clients have none).
- The shell owns sync cadence on iOS (foreground, pull, `BGAppRefreshTask`);
  the engine exposes `sync_all` and never loops. Reminders are local
  notifications scheduled from `list_scheduled`. New-mail push is the
  optional, self-hosted relay (`relay/`), off by default.
- **Siri and on-device AI** ([docs/ios-intelligence.md](./docs/ios-intelligence.md)):
  every Siri, Shortcuts, Spotlight, widget and Control entry point is an
  App Intent over `AppModel` (the Mail schema domain included); Apple
  Intelligence is the zero-key AI through the `AiBackend` foreign trait;
  iOS 27 adds "Ask my inbox" over the on-device Spotlight index, an agentic
  "triage my inbox" with tools over the engine and one batch confirmation,
  attachment understanding (image input, OCR and barcode tools), the
  `.mail.thread` schema and View Annotations. All of it stays on the device
  or on Apple's servers; nothing here adds a server of ours.

## Cross-device sync (multiple Macs, later iOS)

Still no server. Mail state already syncs through Gmail: read, archive, trash,
labels, pin (a `STARRED` flip). What does **not** is the app-local state, and it
is tiny — a few KB:

| State | Where it lives today | Sync? |
| --- | --- | --- |
| Reminders (`threads.scheduled_at`) — a thread with a reminder (or flagged "needs reply") leaves the inbox list and unread badge for Scheduled (Need reply); both lists hold only mail still in the inbox, and marking it done clears the reminder and the flag. New mail from someone else in such a thread clears both too, so the thread is back in the inbox and the message can't get lost. Once due it notifies and counts toward the Scheduled badge | SQLite, per thread, per account | **yes** — the one that hurts |
| Need reply flag (`threads.needs_reply`) | SQLite, per thread, per account | yes — same path as reminders (`needs_reply:<thread_id>` keys) |
| Follow-up marker (`threads.follow_up_since`) — "remind me if no reply", cleared by the sync loop once someone else writes in the thread | SQLite, per thread, per account | yes — same path (`follow_up:<thread_id>` keys) |
| Account name, color, signature | SQLite `accounts` | yes — `account:<field>` keys on the account's own file |
| Jev triage labels, manual per-thread label edits | SQLite `triage_labels` / `threads` | yes — `triage_label:<id>` (app-wide, random ids) and `thread_triage:<thread_id>` keys; Jev's own results stay local, every device can reclassify |
| Prefs: hidden sidebar folders, label colours, hover actions, pinned list, auto-summarize, AI model, triage on/off, the parcel card's switch and its dismissed parcels (`inbox.dismissed_parcels`: per parcel a digest of its tracking or order number, or its Gmail thread id, and a time — never the number; `docs/specs/parcel-card.md`) | SQLite `prefs` (localStorage is only the first paint) | yes — `pref:<name>` keys, app-wide |
| OAuth refresh tokens, AI / Jev API keys | OS keychain | **no** — each device logs in on its own; keys pasted per device (or iCloud Keychain, below); Settings says so |

### Decision: Google Drive `appDataFolder`, one per connected account

Drive's [application data folder](https://developers.google.com/workspace/drive/api/guides/appdata)
is a hidden, per-OAuth-client folder in the user's own Drive: invisible in the
Drive UI, readable only by our client ID, wiped by the user from Google account
settings. Free, plain REST from the Rust core (same `reqwest`, same tokens, same
per-account sync loop), works identically on macOS, iOS and any future desktop
target.

- **Scope**: add `https://www.googleapis.com/auth/drive.appdata` to the OAuth
  scope set (`crates/adapter-gmail/src/oauth.rs`). Existing users re-consent once.
  Setup doc gains one step: enable the Drive API in the GCP project. The folder
  is per OAuth client, so every device must use the same client ID — already true.
- **Per account, no "anchor" account**: reminders for account A's threads live in
  A's app data folder, as do A's own settings (name, colour, signature). App-wide
  state (triage labels, prefs) rides the *first* account's folder — the
  lexicographically smallest account id, so every device with the same accounts
  picks the same one without coordination. Remove that account and the next one
  takes over: the local labels and prefs are re-recorded under its file on the
  next round (`devsync::seed_app_wide`, the same step that adopts labels and
  prefs predating their sync keys). A device holding only a subset of the
  accounts keeps its own app-wide state — the accepted limit of "no server".
- **One file per device — no write races**: Drive v3 has no `If-Match`
  conditional update, so a single shared file would lose updates. Each device
  writes only its own `state-<device-id>.json`: a map of key → `{value, ts,
  device}`, tombstones included. Merge = newest `ts` per key across all files
  (state-based LWW map: idempotent, no journal, no compaction). Tombstones are
  garbage-collected after 30 days. Two devices at human speed never need more
  than LWW; no CRDT library.
- **Polling** piggybacks the per-account sync loop: one `files.list` over
  `spaces=appDataFolder` (a handful of files, `md5Checksum` per file) and only
  files whose checksum moved are downloaded (`files.get?alt=media`). Same
  request count as `changes.list` at this size, with no page-token state to
  lose. Push right after a local mutation (one small upload). Drive quota
  (325k units/min/user) is irrelevant at this volume.
- **Architecture**: a `SyncTransport` port in `core` (list / download /
  upload of small named files), the Drive adapter next to the Gmail one (same
  OAuth grant and token cache), and `core::devsync` owning the merge. SQLite:
  `sync_kv` is the per-account LWW map, `sync_meta` holds the device id, the
  remote file id and fingerprints. Reminder writes stay optimistic (SQLite
  first, sync later) — same shape as the outbox. Settings → Accounts shows the
  per-account sync state: a rejected grant marks the whole account
  disconnected (toast + desktop notification, Reconnect button in Settings);
  a missing Drive API is enabled outside the app.

### Rejected: Gmail as the metadata store

Gmail has no per-message custom properties. Hidden labels
(`labelListVisibility: labelHide`) work for booleans, but a reminder is a
timestamp — that means minting a label per date. Gmail's own snooze is not
settable via the API (`SNOOZED` is a system label). A JSON "config email" via
`messages.insert` under a hidden label works (Apple Notes over IMAP did this) but
shows up in All Mail and search, and every update is insert-then-delete. Drive's
app data folder is the same idea without the pollution.

### Later, optional: iCloud

Only for Apple-only users who want Google to hold nothing beyond mail, or for
syncing secrets. `tauri-plugin-icloud-kvs` exposes `NSUbiquitousKeyValueStore`
(1 MB, 1024 keys — enough) on macOS + iOS; costs an Apple developer account,
entitlements and a native plugin, and covers Apple devices only. Slot it as a
second `SyncTransport` adapter if it is ever asked for. For the AI key,
`apple-native-keyring-store` (`protected` feature) can mark keychain items
`kSecAttrSynchronizable` so iCloud Keychain moves it between devices without it
ever touching Drive.

## Security

An email client is a high-value target: it holds auth for your whole digital life and
renders untrusted HTML all day. Threat model + mitigations:

### Secrets

- OAuth refresh tokens + AI API keys live in the **OS keychain only** (`SecretStore`
  port) — never SQLite, never config files, never logs. Access tokens stay in memory.
- OAuth uses **PKCE** (code interception on the loopback redirect is useless without
  the verifier) + `state` parameter (CSRF). Loopback listener binds `127.0.0.1`,
  accepts exactly one request, and shuts down.
- Minimal scopes: `gmail.modify` in v1; `gmail.send` added only in M3. Never
  full `https://mail.google.com/` scope.
- Log hygiene rule: domain types implement `Debug` without bodies/addresses; token
  types redact themselves.

### Rendering untrusted mail (the big one)

- **Sanitize in Rust** with `ammonia` before HTML ever reaches a view
  (`core/src/sanitize.rs`): message bodies once, as they enter the store, and a
  draft's body on its way to the composer. Scripts, event handlers, forms, frames,
  objects, `<meta>` / `<base>` / `<link>`, SVG and non-web URL schemes go; what mail
  needs to look like mail stays — tables and their attributes, inline styles and
  `<style>` blocks (scrubbed of `@import`, `expression()`, `position`), classes and
  ids, `cid:` and `data:image` pictures. Links keep their exact http, https and
  mailto address. Bodies stored before the sanitizer existed are cleaned on their
  way out until the thread's next fetch replaces them.
  The one read that does not sanitize is `MailProvider::fetch_source`
  (`docs/specs/message-advanced.md`): a message's HTML as it was sent, fetched when
  the user picks Copy original HTML, for the clipboard only — never stored, never
  logged, never handed to a view.
- The view is the second layer: in the native apps a `WKWebView` with the mail's
  JavaScript off, a strict CSP (`default-src 'none'`: no scripts, frames or forms,
  images only when allowed), and every navigation cancelled and handed to the
  browser (`MessageBodyView`) — which is why a link opens in the default browser.
- The Tauri client rendered inside a **sandboxed iframe** (`sandbox` attr, no
  `allow-scripts`, `allow-same-origin` off) for the same reason.
- **Strict CSP** on the Tauri webview: no inline script, no eval, `connect-src` limited
  to the IPC bridge — mail content can't exfiltrate even if something slips through.
- **Remote images blocked by default** (tracking pixels), per-sender allow. When
  allowed, images are fetched by the Rust core (no cookies, no referrer), not by the
  webview.
- **Links**: click opens the system browser — never in-app navigation. Show the real
  URL on hover; flag mismatched link-text-vs-href (cheap phishing tell).
- Attachments: saved to disk with original name sanitized, never auto-opened, no
  preview execution.

### App surface

- **Tauri IPC allowlist**: only the typed commands the UI needs are exposed; no shell,
  no fs, no arbitrary-URL fetch capability granted to the frontend.
- Webview cannot reach the network except the IPC bridge (CSP above) — all Gmail/AI
  traffic goes through the Rust core.
- SQLite DB at rest: relies on OS disk encryption (FileVault) in v1. SQLCipher is a
  `Store`-adapter swap later if demanded. `ponytail:` accepted — the DB is a cache of
  data Google already holds; keychain holds the actual keys to the kingdom.
- AI: content leaves the machine only on explicit user action (see AI section);
  provider key scoped to that provider via the port boundary.

### Supply chain & distribution

- Cargo dependencies: small whitelist, `cargo audit` in CI, lockfile committed.
- Frontend: minimal npm surface (Svelte + a virtual-list), no analytics, no telemetry
  — ever. Easy promise for an open-source mail client; make it a headline feature.
- Release builds signed + notarized (macOS) once distribution starts (M4).

## Code architecture principles

Goal: every external dependency is **replaceable behind a trait**, every layer is
**upgradable in isolation**. Abstraction lives at the seams that realistically
change — not everywhere (an interface per struct is how codebases die).

### Ports & adapters (hexagonal-lite)

The core is pure domain logic; everything external enters through a port (trait):

```text
            ┌─────────────────────────────┐
  UI ──► │            core (domain)              │ ◄── tests (fake adapters)
         │  sync · triage · search · ai features │
         └───┬──────┬───────┬───────┬─────┘
     ports:  │      │       │       │
      MailProvider  Store  Keychain  AiProvider   (+ Clock, Notifier)
         │          │       │        │
     adapters:      │       │        │
      GmailApi   Sqlite  OsKeychain  OpenAi · (Anthropic · Ollama later)
```

Ports (traits) in v1 — and what each one future-proofs:

| Port | v1 adapter | Replaceable with |
| --- | --- | --- |
| `MailProvider` | Gmail REST | Outlook/Graph, JMAP, IMAP — someday |
| `Store` | SQLite/FTS5 | schema v2, different engine |
| `SecretStore` | OS keychain | iOS keychain, encrypted file fallback |
| `AiProvider` | OpenAI; on iOS also the shell's Apple on-device and Private Cloud Compute backends over `AiBackend` | Anthropic, Ollama, any OpenAI-compatible; on iOS any Swift `LanguageModel` package |
| `AuthFlow` | loopback redirect | iOS custom-URL-scheme redirect |
| `SyncTransport` | Drive `appDataFolder` | iCloud KVS, WebDAV, any blob store |

### Rules

- **Dependencies point inward.** Core depends on traits only; adapters depend on the
  core, never on each other. No `use gmail::*` outside the Gmail adapter — the core
  speaks its own domain types (`Thread`, `Message`, `Mutation`), adapters translate.
- **Workspace crates enforce the boundaries**: `core`, `adapter-gmail`,
  `adapter-sqlite`, `adapter-openai`, `app` (Tauri shell wires everything).
  The compiler polices the architecture — an adapter can't reach into another.
- **UI is a projection.** Svelte renders query results and fires commands; zero
  business logic in the frontend. UI framework is swappable by re-implementing views
  over the same IPC contract (typed command/event schema, versioned).
- **Versioned, migration-only schema** (sqlite migrations from day one). The DB is a
  cache: worst-case recovery is always "drop and re-sync from Gmail".
- **One trait, one responsibility.** New capability on a port = new method with a
  default impl, so existing adapters keep compiling.
- **Fakes over mocks**: each port ships an in-memory fake; core logic (sync
  state-machine, outbox, triage) is tested against fakes, no network in tests.
- **Errors are typed at ports** (`MailError::RateLimited`, `AuthError::Expired`) so
  the core's retry/re-auth policy is provider-agnostic.
- **No abstraction without a second use in sight.** The table above is the whitelist;
  anything else earns a trait only when a real second implementation shows up.

## Milestones

1. **M1 — feels instant**: 1 account. OAuth, 30-day backfill, thread list renders
   from SQLite, j/k/enter/esc, archive (optimistic + outbox). *Go/no-go gate: does
   it feel Superhuman-fast? If not, fix before adding anything.*
2. **M2 — daily-drivable reading**: account #2, unified inbox, delta sync loop,
   search (FTS5), mark read/unread, trash, command palette, dark mode.
3. **M3 — full switch**: compose/reply/forward (`gmail.send`), attachments view,
   notifications, remote-image blocking, **AI: BYO OpenAI key, summarize + draft
   reply + Ask AI**. Cancel Superhuman.
4. **M4+ (unordered)**: snooze (local), cross-device sync (Drive `appDataFolder`), split inbox, more AI providers
   (Anthropic, local/Ollama), AI triage experiments, shared OAuth client + release
   builds, iOS app (native SwiftUI over the Rust core — [docs/ios.md](./docs/ios.md)).

## Risks

- **Gmail API quotas**: generous for personal use (250 quota units/s/user); backfill
  uses batching + `format=metadata` to stay cheap. Low risk for 2 accounts.
- **OAuth verification** for a distributed app with `gmail.modify` = Google review +
  possible security assessment. v1 sidesteps via bring-your-own client ID.
- **HTML email rendering**: XSS and CSS chaos in a webview. Sanitize in Rust
  (ammonia), then render with scripts off under a strict CSP; accept imperfect
  rendering of marketing mail.
- **Webview perf** on huge lists: virtualize the list from day one.
- **iOS**: a second UI to maintain and a Rust cross-compile in the Xcode build.
  Kept small by design (phone-sized UI, zero logic in Swift); see docs/ios.md.

## Stack summary

| Piece | Choice |
| --- | --- |
| Shell | Tauri 2 (desktop) · SwiftUI over `crates/ffi` via UniFFI (iOS) |
| Core | Rust (reqwest, rusqlite, ammonia, keyring) |
| DB | SQLite + FTS5 |
| UI | Svelte + TypeScript |
| Auth | OAuth 2 PKCE loopback, tokens in OS keychain |
| Mail API | Gmail REST v1 (users.threads / messages / history / labels) |
| AI | OpenAI API, BYO key in keychain, provider trait for future backends; iOS: Apple Intelligence on device / Private Cloud Compute through the shell's `AiBackend` |
