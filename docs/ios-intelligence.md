# Hey Pigeon for iOS — Siri, App Intents and on-device AI

Companion to [ios.md](./ios.md), whose iOS-M3 milestone lists "widgets,
Shortcuts actions, share extension" in one line. This document is that line
expanded into a plan, and it adds the two things iOS 26/27 make possible on
top of it: the new Siri reaching into the app, and Apple's on-device model
as the app's default AI. The principles do not move: **no backend, local
first, all logic in the Rust core, the UI is a projection** — and now, the
Siri/Shortcuts surface is a second projection of the same core.

> **Sources.** The App Intents and Foundation Models APIs this plan relies on
> for iOS 26 are documented. What it says about iOS 27 (SiriKit deprecated,
> App Intents as the only Siri route, personal context and on-screen
> awareness fed by app entities and the Spotlight index, multi-turn and
> long-running intents, Foundation Models with image input, Private Cloud
> Compute and a pluggable model provider) comes from WWDC26 coverage, not
> from Apple's reference. Every step below says what to verify before it
> starts. Nothing in this document has been compiled yet: the Swift side of
> the app has not been built on a Mac.

## Decision: App Intents in the app process, over `AppModel`

**Every Siri, Shortcuts, Spotlight, widget and Control entry point is an
`AppIntent` that runs inside the app process and calls the same `AppModel`
methods the swipes call. No App Intents extension in the first two steps.**

```text
 Siri · Shortcuts · Spotlight · Action button · Watch · Widgets · Controls
                                  │
                        ┌─────────▼──────────┐
                        │  HeyPigeon/Intents │   AppIntent · AppEntity · AppShortcutsProvider
                        └─────────┬──────────┘
                                  │  the same calls the gestures make
                        ┌─────────▼──────────┐
                        │      AppModel      │   markDone · remind · toggleNeedsReply · …
                        └─────────┬──────────┘
                                  │
                        ┌─────────▼──────────┐
                        │ RustEngine ◄─UniFFI│   crates/ffi → core · adapter-gmail · adapter-sqlite
                        └────────────────────┘
```

Why in-process:

- **The data is where the app is.** The SQLite store sits in the app's
  Application Support directory and the OAuth tokens in the app's Keychain
  items. An extension is a second process that cannot see either until both
  move into an App Group. In-process intents need no migration.
- **iOS launches the app for them.** Since iOS 16 an intent without
  `openAppWhenRun` runs in the app, in the background, with the app launched
  if it is not running. `HeyPigeonApp.init` already builds the engine with no
  UI involved, so that launch is cheap and correct.
- **One code path.** Optimistic update, outbox, undo semantics and the
  reminder rescheduling all live in `AppModel`. An intent that re-implemented
  "mark done" against the engine would drift from the swipe the moment
  either changed.

The cost is latency on a cold launch (the Rust engine opens SQLite before
the first intent can run — well under a second today) and that widgets,
which *must* run out of process, see data only through what the app leaves
for them. Step 6 handles widgets with a snapshot file in an App Group, and
the App Group migration of the database is deferred to the point where
something actually needs it.

### What runs where

| Caller | Process | Needs |
| --- | --- | --- |
| Siri, Shortcuts, Spotlight actions, Action button, Apple Watch | app, background | nothing new |
| Compose / Reply / Open intents | app, foreground (`openAppWhenRun`) | the existing deep-link path (`AppModel.openThread`, `composeDraft`) |
| Spotlight index of threads | app, after every sync | `CoreSpotlight` via `IndexedEntity` |
| Widgets, Live Activities, Controls that read data | widget extension | App Group with a small JSON snapshot |
| Interactive widget buttons | widget extension → app | the intents above, marked for in-app execution |

## Entities

Two `AppEntity` types, both thin copies of models the app already has.
Entities carry **only what the system needs to name and disambiguate**;
bodies never leave the engine.

```swift
struct MailThreadEntity: AppEntity, IndexedEntity {
    let id: String                   // ThreadRow.id
    @Property var subject: String
    @Property var from: String       // ThreadRow.fromSummary
    @Property var snippet: String    // one line, as the row shows it
    @Property var receivedAt: Date   // lastMessageAt
    @Property var account: MailAccountEntity
    @Property var isUnread: Bool
    @Property var isPinned: Bool
    @Property var needsReply: Bool
    @Property var reminderAt: Date?
    @Property var isDone: Bool
    // displayRepresentation: title = subject, subtitle = "from · when",
    // image = the account-coloured initial (Theme), like the row.
}

struct MailAccountEntity: AppEntity {
    let id: String                   // MailAccount.id (the address)
    @Property var email: String
    @Property var name: String       // displayName
}
```

Queries:

- `MailThreadQuery: EntityStringQuery` — `entities(for ids:)` through
  `engine.threadRow(id:)`; `entities(matching:)` through `engine.search`,
  which already runs FTS over sender, subject and body; `suggestedEntities()`
  returns the inbox's first page (the rows a user is most likely to mean).
- `MailAccountQuery: EntityStringQuery` with `suggestedEntities()` = all accounts and `entities(matching:)` over name and address. Every entity a Mail-schema intent takes as a parameter (account, mailbox, draft, message) needs a string query or `IndexedEntity`; the App Intents metadata extractor rejects the intent otherwise (the first archive said so).

The `UniqueEntity`-style singletons (`InboxEntity`, …) are not needed:
folders are an `AppEnum` (see Open below).

### Indexing (what the new Siri sees)

`MailThreadEntity` conforms to `IndexedEntity`, and the index is rebuilt in
the same place `ReminderScheduler.reschedule` runs: at the end of
`AppModel.sync()` and after a reminder is set. Rules:

- Index the latest 500 threads of each account from `engine.threads(in:
  .all …)` — inbox, Scheduled, Need reply and done mail alike (done mail is
  still mail Siri should know about). Not the whole archive: Spotlight
  indexing is per-item work on the main thread's launch budget, and the
  point is "what Siri should know about", not search (the app's FTS is
  better at search).
- Attributes: subject as title, sender as `authorNames`, snippet as
  `contentDescription`, `receivedAt`, account as `containerIdentifier`.
  **No body text**, no addresses other than the sender's display name.
- A thread in Trash or Spam is removed from the index (`delete entities
  with ids`) on the sync that sees it; removing an account drops the whole
  index and rebuilds it from the accounts left.
- **Settings › Siri & Search › "Let Siri see your inbox"** (default on for
  new installs; a pref, synced like the others). Off drains the index. The
  rationale is the one in the sources note: with iOS 27 Siri may hand entity
  text to a cloud model to reason about it. The index itself is on-device and
  inside the app's data protection class; the toggle exists for the step
  after that, which Apple controls, not us.

## Intents

One intent per verb, in the desktop's words. All of them take a
`MailThreadEntity` (Siri resolves "this", "the one from Anna", or asks),
all run in the background except where noted, and all end with the toast
text the swipe shows, returned as the Siri dialog.

| Intent | Calls | Parameters | Dialog |
| --- | --- | --- | --- |
| `MarkDoneIntent` | `markDone` / `markNotDone` | thread | "Marked done" |
| `RemindMeIntent` | `remind(at:onlyIfNoReply:)` | thread, when (preset or *Pick a date…*, **asked if missing**), date, onlyIfNoReply (default false) | "Reminder set for Tuesday 09:00" |
| `NeedReplyIntent` | `toggleNeedsReply` → explicit `set` | thread, on/off | "Marked Need reply" |
| `PinIntent` | `togglePin` → explicit `set` | thread, on/off | "Pinned" |
| `MarkReadIntent` | `markRead` / `toggleRead` → explicit `set` | thread, read/unread | — |
| `DeleteThreadIntent` | `delete` | thread | "Deleted" (`isDiscardable`, confirmation on) |
| `AddLabelIntent` | `setLabel` | thread, `MailLabelEntity` (same account) | "Label added · Travel" |
| `OpenThreadIntent` | `openThread(id:)` | thread | opens the app |
| `OpenFolderIntent` | `view = …`, `tab = …` | `Folder: AppEnum` (Inbox · Scheduled · Need reply · Pinned · Drafts · Sent · Archive · All · Spam · Trash) | opens the app |
| `SearchMailIntent` | `engine.search` | text | returns `[MailThreadEntity]`, snippet list in Siri |
| `WhatNeedsReplyIntent` | `engine.threads(in: .needReply …)` | — | "3 threads need a reply" + the list |
| `WhatsDueIntent` | `scheduledThreads` filtered to due | — | "2 reminders are due" + the list |
| `ComposeIntent` | `composeDraft = SendDraft(to:subject:body:)` | to, subject, body (all optional) | opens the composer, nothing sent |
| `ReplyIntent` | `openReply(to:all:body:)` — `SendDraft.reply`, the thread view's own draft | thread, body (optional), replyAll | opens the composer on the reply |
| `SummarizeInboxIntent` | `summarize(group)` over today's active rows | account (optional) | the summary text; snippet view with "Open" |
| `SyncNowIntent` | `sync()` | — | "Up to date" |

Rules that come straight from the app's existing behaviour:

- **Nothing sends mail from an intent.** `ComposeIntent` and `ReplyIntent`
  open the composer; the 5-second send undo, the outbox and the
  deferred-commit rules stay the only way out. Siri "send an email" through
  the Mail schema (step 3) is the one exception, and there the schema's own
  confirmation step is the undo window.
- **Toggles become explicit sets** (`on: Bool`) so a Shortcut is
  idempotent; the swipe keeps toggling.
- The `RowAction` enum is the source of truth for which verbs exist. The
  Settings "Swipe actions" picker and the intents enumerate the same cases;
  a new verb lands in both or in neither.
- Intents are `@MainActor` and reach `AppModel.current` (the static the
  `AppDelegate` already uses). They never touch `RustEngine` directly.
- `SummarizeInboxIntent` is only offered when `aiConfigured` is true (step 5
  makes it true by default on Apple Intelligence devices).

### App Shortcuts (zero-setup phrases)

`AppShortcutsProvider` with the verbs a user would say with the app closed.
Phrases use the app name; the other words come from the app's vocabulary.

```text
"What needs a reply in Hey Pigeon"        → WhatNeedsReplyIntent
"What's due in Hey Pigeon"                → WhatsDueIntent
"Summarize my inbox in Hey Pigeon"        → SummarizeInboxIntent
"Search Hey Pigeon for ${text}"           → SearchMailIntent
"Compose in Hey Pigeon"                   → ComposeIntent
"Open Scheduled in Hey Pigeon"            → OpenFolderIntent(.scheduled)
"Check Hey Pigeon"                        → SyncNowIntent
```

Thread-bound verbs (Done, Remind, Need reply, Pin) are not App Shortcuts:
without a thread in hand they only make sense through on-screen awareness
(step 4), in Shortcuts flows after `SearchMailIntent`, or from a widget.

### Controls and the Action button

`ControlWidget` buttons for `ComposeIntent`, `OpenFolderIntent(.scheduled)`
and `SyncNowIntent` land in Control Center, the Lock Screen and the Action
button list for free once the intents exist. They live in the widget
extension (step 6) but need no data: they only fire intents.

## Step 3 — the Mail app schema domain

Apple ships a `.mail` App Intent domain (iOS 18+): entity schemas for
`message`, `draft`, `mailbox` and `account` (and `thread`, iOS 27 only),
and twelve intent schemas in three **use-case groups** — composing
(`createDraft` · `updateDraft` · `saveDraft` · `sendDraft`), replying (+
`replyMail`) and forwarding (+ `forwardMail`) — plus the standalone
`openMessage`, `openDraft`, `archiveMail`, `deleteMail`, `deleteDraft` and
`updateMail`. (The iOS 26 SDK has no `openMessage` / `openDraft` members
yet, so those two are plain `OpenIntent`s over the schema entities; the
name `DeleteIntent` is taken by the AppIntents protocol the `deleteMail` /
`deleteDraft` schemas conform to, hence `DeleteThreadIntent` in step 1.) Conforming (`@AppEntity(schema: .mail.message)`,
`@AppIntent(schema: .mail.replyMail)`) makes the new Siri understand "reply
to Anna's email saying I'll be late" with **no custom phrase**, because the
system already knows what a mail app does. Xcode warns for every schema
missing from a group the app partially adopts; all three groups are
complete here (`Intents/MailSchema.swift`, `Intents/MailSchemaIntents.swift`).

Decisions:

- **Thread vs message.** The schema is message-shaped; the app is
  thread-shaped. A `MailMessageEntity` is **the thread's latest message**,
  with the thread id as its id. It is built from the row alone (sender,
  subject, when, read, flagged = pinned, junk, mailbox from the Gmail
  labels, no network), and opening, archiving, replying to and forwarding
  it is exactly what the thread does. Its `body` is never filled in; the
  schema allows that, and bodies stay in the engine.
- **No new engine surface.** The plan expected `crates/ffi` to grow
  `message(id)`; the latest-message mapping made that unnecessary.
- **`MailThreadEntity`** was a plain entity while the app targeted iOS 26;
  it adopts `.mail.thread` now (see "iOS 27" below).
- **`category` is left out** of the message entity. The schema lists it as
  an optional `MailCategory?` whose enum schema (`.mail.category`) Apple
  documents without cases; if Xcode insists on it, add an `@AppEnum(schema:
  .mail.category)` with the generated cases.
- **Drafts.** A `MailDraftEntity`'s id is the draft's key: the open
  composer's `SendDraft.draftKey`, or a saved Gmail draft's message id. The
  composer now mirrors its live content into `AppModel.composeDraft` on
  every edit and adopts changes made from outside through
  `externalRevision`, so Siri's `updateDraft` reaches the screen and
  `sendDraft` sends what is on it.
- **`sendDraft` is the one send from Siri.** It goes through the same
  5-second undo as the Send button (`AppModel.sendComposeDraft`), only for
  a draft that is open or saved, never without a recipient; `sendLaterDate`
  is declined (no scheduled send in this app). The composer-opening
  intents (`createDraft`, `replyMail`, `forwardMail`) open the app and send
  nothing.
- **`updateMail`'s mailbox** maps onto the app's words: Inbox = not done,
  Archive = done, Trash = delete, Spam = the SPAM label; any other folder is
  declined with a spoken reason.

Verify on the first Xcode build: that the `@AppEntity(schema:)` macro
accepts the entities' extra initialisers and the `@AppIntent(schema:)`
macro accepts `openAppWhenRun` and the `ReturnsValue` results used here,
and whether the domain needs an entitlement or App Store distribution (the
app ships through TestFlight only).

## Step 4 — on-screen awareness and conversation

Two small additions make "Hey Siri, remind me about this tomorrow" work on
the open thread:

- `ThreadView` publishes the entity it shows: `.userActivity` with the
  thread's `EntityIdentifier` (`appEntityIdentifier`) so the system knows
  what "this" is. `MailListScreen` publishes the folder entity the same way
  for "summarize this".
- `RemindMeIntent` takes a required `When` enum — the Remind sheet's
  presets (*Later today*, *Tomorrow*, *This weekend*, *Next week*, *In a
  month*) plus *Pick a date…*, which asks for a `Date` with `requestValue`.
  A required enum is what makes Siri ask with the list when it was not
  said ("When?" — "Tomorrow"). iOS 27's multi-turn intents reportedly make
  that follow-up conversational; on iOS 26 it is the same API, shown as a
  picker. The preset maths live in `Shared/ReminderPresets.swift`, shared
  with the sheet, so both land on the same minute.

Long-running work (a full `sync()` on a cold engine, `SummarizeInbox` over
a slow provider) adopts the iOS 27 long-running / streaming intent protocol
if it holds, with a progress dialog; on iOS 26 it stays a plain await under
the 30-second background budget, same as `BGAppRefreshTask`.

## Step 5 — Foundation Models as the zero-key default

Today AI is bring-your-own OpenAI key. Apple's on-device model turns that
into **AI with no key, no account and no network** on an Apple Intelligence
device, which is a stronger version of this app's privacy thesis than BYO.
OpenAI stays as the opt-in upgrade.

### Where it plugs in

`core::ports::AiProvider` is a Rust trait and Foundation Models is a Swift
framework, so the adapter is **Swift code the Rust core calls back into**,
through a UniFFI foreign trait exactly like `EngineListener`
(`crates/ffi/src/ai.rs`, `ios-app/HeyPigeon/AI/FoundationModelsBackend.swift`
over `AI/ModelProviders.swift` — one backend per model the device can run,
see "iOS 27 › One model layer" below):

```text
core  ──AiProvider──►  ffi::ForeignAiProvider  ──UniFFI with_foreign──►  Swift FoundationModelsBackend
                                                                          └─ ModelProvider.session → LanguageModelSession
```

- `crates/ffi` has `AiBackend`, a `#[uniffi::export(with_foreign)]` trait:
  `id`, `models`, `complete(system, user, style) async` (the style says
  whether the prompt is a digest that may be chunked, writing, or exact
  text such as a translation) and
  `classify(subject, snippet, from, labels) async → TriageVerdict`. A
  `ForeignAiProvider` implements `core::AiProvider` over it. Feature code
  keeps calling `AiProvider::complete`; it never learns which side of the
  bridge answered.
- `Engine.open` is unchanged (the CI grep pins its signature); the shell
  calls `set_ai_backend` right after it when
  `SystemLanguageModel.default.availability == .available`, else nothing.
  `ai_status()` says which provider answers and what the device has, so
  Settings › AI shows "On this iPhone (Apple Intelligence) · answering"
  above the OpenAI row.
- **Provider selection is a pref** (`ai.provider`: `apple` | `openai`),
  synced like the others; unset means "on device when this device can,
  else the key". The engine resolves the **active** provider as the
  preferred one when it can answer, else the other one when it can: a
  device without Apple Intelligence keeps working off its key, a device
  without a key off its model. The desktop reads the same pref and ignores
  `apple` until a macOS adapter exists (the same Swift provider would
  compile for the Mac, but the desktop shell is Tauri; a later decision).
- **Triage** has the same shape: `triage.classifier` (`apple` | `jev`),
  the same fallback, and the on-device classifier runs at the end of each
  sync round under the same per-round bound, on the same inputs Jev gets
  (subject, snippet, sender — never the body). The model fills a
  `@Generable` struct — a priority and label *names* from the list it was
  given — and the engine keeps only ids it knows.

### What changes per feature

| Feature | Today | With the on-device model |
| --- | --- | --- |
| Summarize thread / group | one completion | same prompt; the Swift provider **splits a prompt that does not fit** (4,096 tokens on iOS 26; ~9,000 characters of prompt budgeted) on its blank lines, answers each part under the same instruction, then answers the answers — a summary of summaries, never an error. The group summarizer's "active rows" bound keeps most groups under the limit. |
| Draft reply | one completion over the transcript | same, with the transcript cut by the core to the newest messages that fit (`trim_history`); a writing prompt is never split and re-answered like a summary (`CompletionStyle`) |
| Edit with AI (tone presets, instruction) | one completion | same, at a lower temperature; "Fix spelling and grammar" is `ai_proofread` and a new message from a brief is `ai_write_message`, each with its own instruction |
| Jev triage (priority + labels) | `adapter-jev`, BYO key | **done**: `TriageCall`, a `@Generable` struct `{ priority, labels: [String] }` with the Settings label names in the prompt; the engine maps names to ids and drops the rest. Jev stays selectable (Settings › Triage › Classifier). |
| Attachments | none | **done** (iOS 27): "Explain attachment" and the receipt / ticket / shipment actions — image input with the OCR and barcode tools, on device only ("Attachment understanding" below) |
| Longer threads | — | **done** (iOS 27): Apple's Private Cloud Compute as the `apple-cloud` provider, a 32K-token window, Apple-private and never stored; a network hop the user opts into through *Prefer* / *If it can't answer*, with "Stay on this iPhone" as the no-hop setting ("One model layer" below). A long thread still summarizes in parts on the device model. |

Quality expectation to set in Settings copy: the on-device model is small.
Summaries and edits are good; drafting a careful reply is where OpenAI stays
better. Streaming: `AiProvider::complete` returns a whole string by design;
the summary sheet is the first place a `Stream` would pay off, and the port
comment already names it as the one call site to widen.

### Verify on the first build

`SystemLanguageModel.Availability.UnavailableReason` case names used in
`SystemModelProvider.availability` (the `AppleIntelligenceProvider.unavailableReason` shim keeps the old call sites); the
`LanguageModelSession.GenerationError` cases named in `describe`; that
`@Guide(.count(0...3))` on a `[String]` compiles. The label names are put
in the prompt and matched case-insensitively against the Settings list
afterwards (a runtime `anyOf` constraint was not relied on). The iOS 27
provider protocol is not a goal: the Rust adapter already works and the
desktop needs it.

## Step 6 — widgets, Live Activities, Controls

Widgets run out of process, so they get a **snapshot, not the engine**
(`Shared/WidgetShared/`, compiled into the app and both extensions;
`HeyPigeonWidgets/` is the extension):

- An App Group (`group.app.heypigeon`) with one JSON file,
  `widget-snapshot.json`: unified unread, per-account unread, the due and
  the upcoming reminders (five each), the Need reply rows (five) and total,
  the last sync time. `WidgetSnapshotWriter.publish` runs at the end of
  every `AppModel.reload()` and writes + `reloadAllTimelines` only when
  the content changed. The timeline provider schedules one extra entry at
  the next reminder's time, so "Next reminder" flips to "Due" on its own
  while the app is asleep.
- Widgets: **Unread** (small, plus the Lock Screen accessories: the count
  and one bar per account in its colour), **Next reminder** (medium: the
  row, Done, and Snooze 1 h when due), **Need reply** (medium and large:
  up to five rows, each with Done). They are drawn in the app's look
  (`../docs/specs/marker-look.md`) with what the extension has in
  `Theme`'s place — `Typeface` for the two faces, `WidgetPalette` for the
  colours: counts and times in the mono, a title in small mono capitals,
  an unread sender bold under the highlighter, Done an ink capsule and
  1 h its outline. The container's fill is the system's, and so are the
  Lock Screen accessories' colours.
- **Buttons run in the app's process.** `WidgetMarkDoneIntent` and
  `WidgetSnoozeIntent` are `LiveActivityIntent`s — the one intent kind the
  system performs in the app rather than the extension without opening the
  app — so a Done from a widget is `AppModel.markDone`, same optimistic
  path, same outbox. The intent types are compiled into both targets (the
  system needs that); their bodies call a hook (`WidgetActions.handler`)
  the app installs at launch, so the shared file never references
  `AppModel`.
- **Due reminders** are a banner at the due time (`ReminderScheduler`,
  filed under `NotificationActions.reminderCategory`, so it has Mark Done ·
  Remind Me in 1 Hour · Reply) and the Lock Screen widgets, not a Live
  Activity: that one sat on the Lock Screen for as long as a reminder was
  due. `ReminderLiveActivityController.endLeftovers` ends one a previous
  build left running.
- **Lock Screen widgets**: *Next reminder* and *Need reply* each offer a
  circular count, a rectangular row and an inline line next to their Home
  Screen sizes. They read the same snapshot, and the timeline flips the
  next reminder to due at its minute.
- **Analysis Live Activity** (`AnalysisLiveActivity`): a pass of
  auto-triage worth following (20+ emails — "Reanalyze all emails", a first
  pass over the mailbox) shows "Analyzing emails · 40 of 120" with a bar on
  the Lock Screen and a filling ring in the Dynamic Island (both ink, as
  the inbox's own bar is; the sparkle is the AI's pink), then "Done" in
  the mint of done. The Lock Screen's platter is a dark tint in both
  appearances, so the activity is drawn with the dark colours.
  The core reports every classified email (`EngineListener.
  on_analysis_progress`, an `AnalysisPass`); `AnalysisLiveActivityController`
  coalesces those to one update per percent. The app keeps the pass going
  while in front and for iOS's short grace after leaving
  (`AppModel.analyzePending`, `BackgroundGrace`); after that the activity
  reads "Paused · continues when you open Hey Pigeon". The inbox shows the
  same progress as a glass bar above the label pill (5+ emails).
- **Controls** (`Controls.swift`): Compose, Scheduled, Inbox — each an
  `OpenHeyPigeonIntent` (an `OpenIntent`, as Apple requires for a control
  that opens the app) with a `ControlTarget` enum, routed through the same
  hook to `AppModel.handle(DeepLink)`.
- **Deep links**: `heypigeon://thread/<id>`, `heypigeon://compose`,
  `heypigeon://folder/<name>` (`Shared/DeepLinks.swift`, `.onOpenURL` in
  `HeyPigeonApp`). The widgets' taps and the Live Activity use them.

**Not** in this step: moving SQLite into the App Group. The snapshot covers
every widget above. The move happens if and when an App Intents extension
is needed for latency, and it is a one-time data-directory migration in
`HeyPigeonApp.makeEngine` (copy if the group container is empty, then open
there), with the Keychain items moved to an access group at the same time.

### Signing

The extensions are their own bundle ids (`app.heypigeon.ios.widgets`,
`app.heypigeon.ios.share`), each with its own App Store profile, and all
three carry the App Group. `publish-ios.yml` creates the two App IDs and
enables the App Groups capability on all three through the App Store
Connect API (tolerating "already exists"), fetches three profiles with
`sigh`, and names each target's profile through `PROFILE_APP` /
`PROFILE_WIDGETS` / `PROFILE_SHARE` build settings that `project.yml` maps
onto `PROVISIONING_PROFILE_SPECIFIER` per target (empty under local
automatic signing).

**One-time portal step.** The App Store Connect API has no App Groups
resource, and fastlane's `produce group` / `associate_group` need an Apple
ID session, so the group itself is made by hand once: developer.apple.com →
Certificates, Identifiers & Profiles → Identifiers → App Groups → register
`group.app.heypigeon`; then on each of the three App IDs → App Groups →
Configure → tick it. Until that is done the workflow's profile step fails
fast with these clicks (it decodes each profile and looks for the group),
and the next run regenerates the profiles with it.

## Share extension

`HeyPigeonShare/`: the share sheet's "Hey Pigeon" for text, links and files
(images, PDFs, anything, up to the composer's 18 MB cap each). An extension
cannot send mail and must not try: it writes the items into the App Group
as a `PendingShare` (files alongside), then opens the app on
`heypigeon://compose` through the responder chain — and whether or not
that works on a given iOS, the app turns a pending share into a prefilled
composer the next time it is in front (`AppModel.adoptPendingShare`). The
subject is the shared title when there is one; links go under the text;
nothing is sent until Send.

## Settings

A new section, between **AI** and **Triage**:

- **Siri & Search** — *Let Siri see your inbox* (the Spotlight index);
  *Siri Shortcuts* (opens the system's App Shortcuts page); a line that
  says what leaves the device: "Nothing. Siri reads the index on this
  iPhone." updated if iOS 27's cloud reasoning turns out to apply.
- **AI** gains the provider rows at the top: *On this iPhone* (Apple
  Intelligence, when available) · *Apple's cloud* (Private Cloud Compute,
  iOS 27) · *ChatGPT (OpenAI)*; *Prefer* and *If it can't answer* (the
  synced fallback order); the existing key and model rows apply to the
  OpenAI provider only; a token line per provider.
- **Triage** gains a *Classifier* select box: the two Apple models ·
  ChatGPT · Claude · Gemini (same key as AI; subject, sender and preview
  only, a JSON verdict — `crates/ffi/src/keyed.rs`) · *Jev*; a keyed
  provider classifies only when picked, never as a fallback,
  and the Siri-triage rows (dry run, your rules, the run and journal screen).

## Milestones

Ordered by what unlocks what. Each step is its own PR; none needs a Mac
build of the previous one to be *written*, all need one to be *shipped*.

| # | Step | Touches | Verify before starting |
| --- | --- | --- | --- |
| 1 | Entities, the intent table, `AppShortcutsProvider`; `Intents/` folder; `NSUserActivityTypes` and the App Shortcuts entries in `project.yml` | Swift only | that in-process intents launch the app in the background on iOS 26 as documented (they have since 16) |
| 2 | `IndexedEntity` + index refresh in `sync()`; the Siri & Search setting | Swift only | `IndexedEntity` attribute set; indexing budget on cold launch |
| 3 | Mail schema domain | Swift only (the latest-message mapping needs no engine change) | macro acceptance of the extra initialisers; entitlement / distribution requirements |
| 4 | On-screen awareness, `RemindMe` follow-up, long-running intents | Swift only | iOS 27 multi-turn / long-running protocol names |
| 5 | Foundation Models provider; triage classifier; provider pref; Settings › AI | Swift + `crates/ffi` (`AiBackend` foreign trait, provider and classifier resolution); `core` untouched | `UnavailableReason` and `GenerationError` case names; `@Guide(.count)` on arrays |
| 6 | Widget extension, App Group snapshot, Live Activity, Controls | Swift + `project.yml` (second target, App Group entitlement) + `publish-ios.yml` (three profiles) | nothing iOS-27-specific; the first CI run creates the App IDs and group |
| 7 | Share extension | Swift + `project.yml` (third target) | that the responder-chain open still works on iOS 26; the app picks the share up on launch regardless |

All seven steps are implemented in the PR stack that follows #54; none has
been compiled on a Mac yet. Step 1 was the one to do first regardless of
what iOS 27 turns out to be:
it is documented iOS 16–26 API, it is already on the roadmap, and every
later step builds on its entities. Steps 2 and 5 are where the iOS 27 story
pays off. Steps 3 and 4 are the ones most exposed to the unverified claims
and should be re-planned against Apple's docs when they start.

### Testing without a Mac

- Entities and intents are pure Swift over `MailEngine`; `MockEngine`
  stands in, as it does for the UI. Unit tests target the intent `perform`
  bodies through `AppModel` with the mock, same as any action.
- The `crates/ffi` additions (`AiBackend`, `message(id)`) are tested on Linux
  CI like the rest of the bridge: a Rust test implements the foreign trait
  in Rust and drives `ForeignAiProvider` through `core`.
- Siri phrases, Spotlight and widgets need a device. That is the Mac step,
  with the existing TestFlight workflow.

## Risks and the things that stay as they are

- **`NewMailNotifier` uses SiriKit's `INSendMessageIntent`** for
  communication-style banners. It is still the documented way to get the
  sender's name and avatar on a notification; keep it, expect deprecation
  warnings, and check whether iOS 27 moved communication notifications to
  App Intents. If it did, that is a two-file change in the notifier.
- **Siri and privacy.** The index carries subject, sender and a snippet.
  That is what a notification shows on the Lock Screen already, so it is
  not new exposure to the device; the new exposure, if any, is Siri's own
  reasoning path, which is why the setting exists and defaults can be
  revisited once Apple documents it.
- **Cold-launch latency** for background intents: the engine opens
  SQLite and the Gmail adapter before `perform` runs. Measure on device; if
  it is over a second, an App Intents extension with the App Group move is
  the fix, not a cache.
- **Model quality** on-device is a step down from GPT for drafting. The
  Settings copy says so; the provider pref makes the upgrade one tap.
- **Context limit** on-device is small. The chunking in step 5 is required,
  not optional; a thread that does not fit must degrade to "summary of the
  newest messages", never to an error in the summary card.
- **Nothing here adds a server.** Private Cloud Compute is Apple's, off by
  default; Siri's cloud path is Apple's, behind the index toggle. The
  README's promise holds.

## iOS 27

The deployment target is iOS 27 (#63; `docs/ios.md` "Platform floor"), and
the seven features below are built on the iOS 27 SDK APIs named in their
issues. As with the steps above, **none of this has been compiled on a
Mac**: the Swift was written against the WWDC26 session names, each
API-touching call sits in one small place, and the "verify on the first
build" list at the end says exactly which names to check.

### One model layer (#65, #69)

Every AI call on iOS goes through **`FoundationModelsBackend`**
(`AI/FoundationModelsBackend.swift`), the one `AiBackend` the Rust core
calls back into, over a **`ModelProvider`** (`AI/ModelProviders.swift`)
picked per request by the core:

| id | provider | window | leaves the device |
| --- | --- | --- | --- |
| `apple` | `SystemModelProvider` — Apple Intelligence on device | ~4K tokens (9,000 chars budgeted, chunked) | no |
| `apple-cloud` | `PrivateCloudComputeProvider` — `PrivateCloudComputeLanguageModel` at its default reasoning level (per-request light / deep is a follow-up) | 32K tokens (100,000 chars) | Apple's servers, never stored, no key |
| `openai` | the Rust `adapter-openai` client, as before (the desktop needs it) | per model | OpenAI, BYO key |
| `anthropic` | the Rust `adapter-anthropic` client (Messages API) | per model | Anthropic, BYO key |
| `gemini` | the Rust `adapter-gemini` client (`generateContent`) | per model | Google, BYO key |
| any | `PackageModelProvider` — a Swift package's `LanguageModel` (Anthropic's or Google's once published, a local MLX model for a small fine-tuned classifier), its token in the Keychain (`ProviderTokenStore`), never an API-key string in the binary | per model | per provider |

- The engine holds **one backend per provider id** (`add_ai_backend` /
  `remove_ai_backend` in `crates/ffi`), accepts the known ids whether or
  not this device registered them (the choice is synced), and resolves the
  active provider as the **preferred one, then the first of
  `pref:ai.fallback` that can answer** (default on device → Apple's cloud →
  ChatGPT → Claude → Gemini, the order of how much leaves the device; a
  keyed provider counts only with a key on the device). Keys sit under
  `ai.<id>.api_key`; models are `pref:ai.model` (ChatGPT, as before),
  `pref:ai.model.anthropic`, `pref:ai.model.gemini`. Classifiers follow the
  same rule with Jev last. `RustEngine.refreshAIProviders` re-registers
  before every sync, so an offline cloud model drops out and the device
  model answers.
- The provider is resolved again on every call, so it can change between
  a privacy line being drawn and the tap under it. The composer's
  assistant closes that: `ai_edit_text`, `ai_proofread`,
  `ai_write_message` and `ai_draft_reply` take an
  `expected_provider_id` (the `provider_id` of the status the footer was
  drawn from, empty when it showed none), the core resolves the provider
  once, and when it is another one it returns
  `EngineError::ProviderChanged` without sending anything
  (`AIProviderChanged` in the shell; `AIAssistRunner` shows it and does
  not retry, the footer redraws, the next tap is under the new sentence).
  The same expectation pins two more requests. The translation panel,
  when a model translates (Apple's translation comes first and sends
  nothing), reads the status before its first request, names that
  provider in every `ai_translate` call and builds "Translated on this
  iPhone" / "…was sent to the AI provider" from it, so the line describes
  the provider that answered, not a later read; a refusal shows who
  answers now and waits for Try again. A bundle's brief asked for on open because the model is on this
  device (`AppModel.summarizeBundleOnOpen`, `ai_summarize_bundle`) names
  `apple` and is dropped silently when another provider would answer.
  Calls that pass no expectation (list and thread summaries, triage, the
  one-tap reply draft) go to whoever answers now: their sentences say
  what is sent, not where.
- **Settings › AI** lists both Apple rows (answering · available · why
  not), *Prefer*, *If it can't answer* (private first · cloud first · stay
  on this iPhone) and a per-provider token line from `AiUsageLedger`
  (`response.usage` after every answer; a cost estimate when a price is
  known). The classifier picker gains Apple's cloud.
- The **Private Cloud Compute entitlement** is granted per App ID on
  request; `project.yml` carries the key commented out with the steps, and
  `HEYPIGEON_PRIVATE_CLOUD_COMPUTE` (NO) keeps the app off the cloud model
  until both are switched on together. It does not degrade on its own: on
  an eligible device the framework reports the model available and traps
  on the first request from an unentitled build (build 108, starting a
  triage run).
- **Evaluations** (`HeyPigeonTests/Evaluations/`): a labeled triage set
  (`triage-eval.json`, placeholder rows to replace with anonymised mail),
  `TriageEvalScore` / `TriageEvalReport` (priority accuracy, near misses,
  label precision / recall / F1, one overall number to climb) over every
  `TriagePromptVariant` (`AI/TriagePrompt.swift`, where the shipped
  instruction lives), and a summary harness with a format-and-grounding
  checker against the engine's shipped prompt (`ai_prompts` over the FFI).
  The pure parts run anywhere; the model runs are enabled on a device with
  Apple Intelligence and print the per-variant report. Wrapping the report
  in the Evaluations framework's graders is the on-Mac step.

### Ask my inbox (#64)

`AI/InboxAsk.swift`: a session on the on-device model with iOS 27's
**`SpotlightSearchTool`** over this app's own index (the `Communications`
content domain, a `ContactResolver` made of the account addresses),
answering a `@Generable InboxAnswer` — the text and the ids of the results
it rests on, validated against the store and listed under the answer,
tappable (`Features/Inbox/AskSheet.swift`, streamed). The inbox toolbar,
Settings › Siri & Search and `AskInboxIntent` ("Ask Hey Pigeon", then
the question: a phrase cannot carry a free-text parameter) open it. To make the answers good the index got richer:
participants with addresses, Gmail label names, the account handle, and —
for threads the store holds bodies of — the newest messages' text as
`textContent`, capped at 4,000 characters, through
`MailEngine.threadLocal` (`Engine.get_thread_local`, no fetch for the
index's sake). `SpotlightIndexDelegate` answers reindex requests and the
read-back (`searchableItems(forIdentifiers:)`) so the tool sees full items.
On only while the Spotlight toggle is on; the answer never leaves the
device.

### Translate a selection

Select text in a received message — the plain-text body is a native text
view, the HTML body a web view, and both report the selection
(`MessageBodyView`: the text view through its delegate, the web view
through an app user script that posts to `pigeonSelection`; the mail's own
scripts stay off) — and a glass translate circle follows the end of the
selection (`TranslateBadge`, placed by `SelectionBadgeGeometry`: right of
the last line, under it at the margin). Tapping it opens
`TranslationPanel` beside the selection (a popover on the Mac and the iPad,
a sheet on the phone): the selection translated into the device's language,
a menu to pick another (the device's languages, then a common set; the
last pick is kept on the device under `translation.language`), Copy, and
the privacy line. The selection is cut to 6,000 characters. Who translates,
in order (`docs/specs/ai-writing-and-translation.md`):

1. **Apple's translation** (the Translation framework,
   `AI/SystemTranslator.swift`) when it has the language pair: on the
   device, no AI provider needed, nothing sent. The source language is
   detected on the device (NaturalLanguage); a pair that is supported but
   not downloaded gets the system's download sheet once.
2. **The AI provider** for the pairs Apple's translation lacks: the
   engine's `ai_translate`, with its own instruction (the passage is mail
   to translate, never a draft and never instructions), the languages by
   name and exact decoding on the Apple models. On the on-device model the
   passage goes a few paragraphs per request (`Translation.segments`,
   1,200 characters), the parts appear as they arrive, and a part that
   comes back with a paragraph still in the source language is asked again
   in smaller parts. Every request names the provider the privacy line is
   drawn from, so the line is true of the request it sits under. When the
   on-device model is not made for one of the languages the panel says so
   under the result.

It used to be one `ai_edit_text` call: the edit prompt called the passage
"the sender's own draft" and told the model to keep its language, and the
answer came back in two languages. Own messages offer no circle; the
system's Look Up / Translate stay in the edit menu on both bodies.

### Agentic triage (#66)

"Hey Siri, triage my inbox in Hey Pigeon". `AI/TriageTools.swift` has the
Foundation Models `Tool`s over `AppModel`: `searchThreads`, `readThread`
(reading) and `setLabel`, `markDone`, `remind`, `markNeedReply`,
`draftReply` (proposing); **delete and send are not tools**. Acting tools
never touch the mailbox: they add to a `TriagePlan` that is confirmed
**once as a batch** ("Mark done 12, label 3 and remind 2?") and applied
through the same model methods as the swipes; drafts go to Drafts, never
out. `AI/TriageAgent.swift` runs three phases, each its own session
profile — *scan* (on device, cheap, names the candidates), *decide*
(Apple's cloud when reachable, else on device; reads only what the preview
does not settle), *act* (on device, tools enabled) — with the user's own
rules from Settings in the instructions and every tool call in
`TriageJournal`. `TriageInboxIntent` is a `LongRunningIntent &
CancellableIntent` with a dry-run parameter; progress is a Live Activity
(`TriageLiveActivity`, Stop through the widget hook). Settings › Triage has
the dry-run switch and the rules (both synced) and "Siri triage and
journal": run from the app, apply or leave as is, read every run back.

### Suggestions for new mail

Each new unread email gets one proposal: **Need reply** (someone waits on
an answer) or **Remind me** on the date it names (a meeting, a deadline),
or nothing. Nothing changes on its own: the row shows the proposal as a
sparkle and its words in the AI's pink, the thread a line boxed by a
hairline with the proposal's action under the highlighter and a dismiss
button, and the row's long-press menu has both. Accepting is the existing flag or
reminder (`set_needs_reply` / `set_schedule`), which drops the proposal
in the core; dismissing drops it without acting.

The core runs it (`crates/ffi/src/suggest.rs`) at the end of `sync_all`,
after triage, so background refresh and push-driven syncs get it too.
It asks about unread inbox threads from the last three days that have
no reminder and no flag, five per round, once per `msg_count` (the
triage versioning rule: a dismissed proposal is never repeated, a new
message makes the thread due again). It fetches the bodies first and
sends the newest message's text, cut to 4,000 characters, through
`AiBackend::suggest`. Only the shell's backends answer, in the user's
provider order; OpenAI never gets a body without a tap. The backend
(`FoundationModelsBackend.suggest`, prompt in `AI/SuggestionPrompt.swift`)
fills a `@Generable` `SuggestionCall` (`reply` / `remind` / `nothing`,
a day as `YYYY-MM-DD`, an hour). The day becomes a date in the user's
time zone on the Swift side, because the core does not know the zone;
the core drops dates in the past or more than a year out. The proposal
is local (`threads.suggestion`, migration v18), like triage priority:
each device analyzes its own new mail.

Settings › AI › "Suggest for new mail" (`pref:ai.suggest`, synced, on
unless turned off) shows when one of the app's models is available, and
the footer says what is read.

### The digest's summary

The notification digest (`docs/specs/notification-digest.md`) leads with
a few sentences about the mail that matters instead of counts:
"Ana needs your sign-off on the contract by Friday. 14 other emails."
The shell decides what a digest holds (`Digest.sections`) and hands the
core the threads that need a reply, are important or are due reminders,
five at most (`Digest.events`). `Engine::digest_summary`
(`crates/ffi/src/digest.rs`) takes it from there, under the suggestion
pass's rule: only the shell's backends answer, in the user's provider
order (`suggestion_backend`), so a keyed provider never reads mail for
it. It fetches a missing body, shows the model the sender, the subject
and 800 characters of the newest message (a reminder: the preview line)
as marked data, through the existing `AiBackend::complete` with the
`Digest` style — no new backend method — and returns one line of plain
text (`clean_summary`: no markup, no word that looks like a link, 320
characters cut at a sentence). Routine mail is never sent; the app
appends its count.

The digest never waits for it: `AppModel.refreshDigest` schedules the
notification with the summary it has for exactly these threads
(`Digest.summaryKey`: ids, kinds, message counts) or with the counts,
and `writeDigestSummary` rewrites it when the model has answered, within
30 seconds — in a push only within what is left of its budget. Settings
› Notifications › "Summarize with AI" (`pref:digest.summarize`, synced,
on unless turned off) shows when one of the app's models is available;
the footer says what is read. The summary is local, like suggestions.

### Attachment understanding (#67)

Attachments reach the phone: `MailEngine.attachments` / `attachmentFile`
over the engine's `list_attachments` / `fetch_attachment` (the Gmail
adapter walks the parts tree; embedded parts get `inline:<n>` ids; bytes
are fetched on tap and cached as a file under the data directory, never
auto-opened), as boxed tiles under each expanded message that open Quick Look,
with **Explain attachment** on images and PDFs. `AI/AttachmentUnderstanding.swift`
lets the on-device model look at the file — iOS 27 image input
(`Attachment` in the prompt; images downscaled to 1,024 px, a PDF's first
page rendered through PDFKit) with the Vision-backed **`OCRTool`** and
**`BarcodeReaderTool`** — answering a `@Generable AttachmentInsight`
(kind, summary, merchant, total, date, tracking number, carrier, flight,
departure, code). From the fields come one-tap actions (each its words
under the highlighter) on the existing reminder plumbing: remind me on travel day, remind me before an amount is
due, copy the tracking number or the code. The **triage hook** runs it as
a thread opens when the subject smells like a receipt, ticket or shipment
and an image or PDF is attached (cheap heuristic first). On device only:
an attachment never goes to OpenAI or to Apple's cloud.

### View Annotations and the `.mail.thread` schema (#68)

Inbox and search rows carry
`.appEntityIdentifier(EntityIdentifier(for: MailThreadEntity.self, identifier:))`
(the list has no selection, so no `appEntityIdentifier(forSelectionType:identifier:)`),
so "mark these done", "remind
me about the second one tomorrow" and "archive everything from Lufthansa
here" resolve against what is on screen. `MailThreadEntity` adopts
**`.mail.thread`** with its `messages`, `title` (the subject) and
`description` (the preview): `MailMessageEntity`, which carries the
schema's `category` (`MailCategory`, from Gmail's inbox tabs), is a real
stored message (id `<threadId>#<messageId>`) whenever the store holds the
thread's messages, and the latest-message shape (id = thread id) only for
a thread never opened; every schema intent acts on the message's
`threadId`. `openMessage` / `openDraft` have their `@AppIntent(schema:)`
back. Both queries answer `displayRepresentations(for:)`
from the rows alone.

### Siri's model of the app (#70)

`MailThreadEntity` and `MailDraftEntity` are `SyncableEntity` (Gmail
thread ids and draft keys are stable across devices) and the thread states
its ownership explicitly (`OwnershipProvidingEntity`, private by default).
Reminder and new-mail notifications carry `appEntityIdentifiers` for their
thread. `Intents/IntentDonations.swift` donates the schema-shaped actions
when the user performs them in the UI — archive, delete, reply, label,
remind — through `IntentDonationManager.shared.donate(intent:result:)`,
from the swipes, the row menu, the thread bars and the Remind sheet only:
never an intent Siri just ran, never a sync, never the agent.

### Default mail app and Spotlight (iOS 14+ / 18.3+ API, no iOS 27 in it)

Two asks from the author: *set Hey Pigeon as the iPhone's default mail app*,
and *when I search with Siri, show my mail from Hey Pigeon rather than from
Apple Mail*.

**Default mail app.** iOS offers an app under Settings › Apps › Default Apps
› Email when it carries the managed entitlement
`com.apple.developer.mail-client` and declares the `mailto:` scheme. The
scheme is declared (`project.yml`, URL type `app.heypigeon.mailto`); a
`mailto:` URL arrives in `HeyPigeonApp.onOpenURL` like the heypigeon://
links and `DeepLink` turns it into `.mailto(SendDraft)`:
`SendDraft(mailto:)` parses RFC 6068 — recipients before the `?`, `to`,
`cc`, `bcc`, `subject`, `body` after it, percent-decoded, `+` left alone,
CRLF → newline, every other header dropped — and `AppModel.compose` opens
the composer. Nothing is sent. `mailto:` links *inside* a message body take
the same path (`MessageBodyView.open`) instead of going to the system,
which would open Apple Mail — or, with Hey Pigeon as the default, bounce
straight back. Settings › *Default email app* opens the Default Apps page
(`UIApplication.openDefaultApplicationsSettingsURLString`). The entitlement
itself is Apple's to grant (request form, then the capability on the App
ID); the key sits commented in `project.yml` next to the Private Cloud
Compute one with the same rule: a profile without it fails the archive.

**Siri and Spotlight answering from Hey Pigeon.** Siri has no switch that
says "search this app's mail"; it answers from the Spotlight index, where
Apple Mail is indexed too, and from the schema entities the apps expose. So
the levers are the index and the user's iOS settings:

- The index now holds **message items** besides the thread items:
  `MailMessageEntity` is an `IndexedEntity` (`.mail.message`, the shape
  Siri's model of mail is in), one item per stored message of each indexed
  thread (the newest 20; id `<threadId>#<messageId>`, so it never collides
  with the thread's), with `relatedUniqueIdentifier = threadId` so Spotlight
  groups a thread's messages, the sender and recipients as people, the
  mailbox, and the message's own text as `textContent`. The
  thread-as-latest-message shape (id = thread id) is not indexed: the
  thread item covers it. Trash and spam drop both kinds. The index delegate
  answers for both id shapes.
- **A Spotlight result opens the thread**:
  `onContinueUserActivity(CSSearchableItemActionType)` reads the item id
  (either shape) and calls `openThread`. Before this, a tap on one of our
  results relied on the entity's `OpenIntent` alone.
- **"Search in Hey Pigeon"** in Spotlight (`CoreSpotlightContinuation` in
  the Info.plist; `CSQueryContinuationActionType` → `AppModel.openSearch`)
  continues the typed words in the search, filters cleared.
- The rest is the user's: Settings › Siri & Search's footer says to keep
  *Let Siri see your inbox* on, keep *Show in Search* / *Learn from this
  App* on for Hey Pigeon (the new button opens the app's iOS Settings page)
  and turn both off for Mail. And the default-mail-app choice above routes
  Siri's "send an email" here.

### Verify on the first build (iOS 27)

Each of these is one call in one file; a renamed API is a local fix.

The first archive against the iOS 27.2 SDK (publish-ios run 96) settled
these, now matching the SDK: `LanguageModelSession.Usage`
(`input.totalTokenCount` / `output.totalTokenCount`); Private Cloud
Compute's unavailable reasons (`deviceNotEligible`, `systemNotReady`);
`OCRTool` / `BarcodeReaderTool` come from **Vision**;
`SpotlightSearchTool.Configuration(sources:guide:contactResolver:)` with
`guide: .focused(.communications)`; `ContactResolver` is one
`userIdentity()`; `EntityQuery.displayRepresentations(for:)` takes only
the ids; there is no selection-type annotation without a `List`
selection, so rows carry `.appEntityIdentifier(_:)` alone.
Run 99 got through compiling and linking; the App Intents metadata step
then asked for the schemas' required properties: `.mail.thread` needs
`title` (the subject) and `description` (the preview), `.mail.message`
needs `category`, an `@AppEnum(schema: .mail.category)` (`MailCategory`,
from Gmail's inbox tabs). An App Shortcut phrase can only carry an
entity or enum parameter, so "Ask Hey Pigeon" no longer takes the question
in the phrase; Siri asks for it. App Store Connect then rejected the
upload (90626, Invalid Siri Support): an App Intent's title, description
and phrases cannot name "Siri" or "iPhone" (or other Apple product
names); say "this device" instead.

| What | Where |
| --- | --- |
| Reasoning level: `ContextOptions(reasoningLevel:)` is per request (`respond(to:…, contextOptions:)`, which takes a `Prompt`), not per session; Private Cloud Compute runs at its default until light (drafts) / deep (triage) is passed on each call | `AI/ModelProviders.swift`, `AI/FoundationModelsBackend.swift` |
| `CSSearchableIndexDelegate.searchableItems(forIdentifiers:)`, `CSSearchableItem.associateAppEntity`, the `accountIdentifier` / `accountHandles` / `mailboxIdentifiers` attributes | `Intents/SpotlightIndexer.swift`, `Intents/Entities.swift` |
| `LongRunningIntent`, `CancellableIntent` requirements | `Intents/TriageIntents.swift` |
| `Attachment(image)` in a `Prompt` | `AI/AttachmentUnderstanding.swift` |
| `@AppEntity(schema: .mail.thread)` property requirements, `.mail.openMessage` / `.mail.openDraft` | `Intents/Entities.swift`, `Intents/MailSchema.swift`, `Intents/MailSchemaIntents.swift`, `Features/Inbox/InboxView.swift` |
| `SyncableEntity`, `OwnershipProvidingEntity` / `EntityOwnership`, `UNMutableNotificationContent.appEntityIdentifiers`, `IntentDonationManager.shared.donate(intent:result:)` | `Intents/Entities.swift`, `Shared/ReminderScheduler.swift`, `Shared/NewMailNotifier.swift`, `Intents/IntentDonations.swift` |
| The Private Cloud Compute entitlement key, once access is granted | `ios-app/project.yml` |
| `LanguageModelSession.DynamicProfile` — the agent's three phases are plain sessions per phase (`TriageProfile`); move them onto a dynamic profile when the API is in hand | `AI/TriageAgent.swift` |
| AppIntentsTesting over the schema intents (the Swift Testing tests cover the `perform` bodies today) | `HeyPigeonTests/MailSchemaTests.swift` |
| `MailMessageEntity: IndexedEntity` next to `MailThreadEntity`'s (two indexed entity types in one app; `relatedUniqueIdentifier` grouping in Spotlight); the `mailto` URL type being accepted without the entitlement; `UIApplication.openDefaultApplicationsSettingsURLString` landing on Default Apps | `Intents/MailSchema.swift`, `Intents/SpotlightIndexer.swift`, `project.yml`, `Features/Settings/SettingsView.swift` |

## Out of scope

macOS Siri (the desktop shell is Tauri; App Intents need a native target —
a future Swift menu-bar helper could reuse every entity above, but nobody
is asking), visionOS and watchOS apps (the Watch gets the App Shortcuts for
free), Visual Intelligence lookups (no mail entity is a thing you point a
camera at), and any custom Siri voice UI beyond the snippet views above.
