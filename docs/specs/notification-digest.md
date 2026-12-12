# Notification digest

Status: Implemented — PR #180 (not Verified: the summary's Swift has not been compiled; `ios-ci` and `macos-ci` run on the PR)
Related: `docs/ios.md` ("New-mail push", "Reminder notifications"),
`docs/ios-intelligence.md` ("Suggestions for new mail", "Agentic triage"),
`ios-app/HeyPigeon/Shared/NewMailNotifier.swift`,
`ios-app/HeyPigeon/Shared/ReminderScheduler.swift`

## What and why

"A setting I can turn on to get a summary, as often as I choose (hourly
up to weekly), of what is important: which new emails arrived, what
needs a reply, which reminders came due — as a notification on my
iPhone." And, after the first version: "It should rather summarize
important events, than just a list of emails." One notification at a
time the user picked, instead of (or beside) a banner per mail, that
says in a few sentences what happened that matters — "Ana needs your
sign-off on the contract by Friday. Your Vienna flight moved to 14:20.
14 other emails."

**Out of scope:** a summary from a provider the user holds a key for
(ChatGPT, Claude, Gemini never read mail for the digest); a
server that sends it (there is none: the device schedules it for
itself); a VIP or priority-sender list (the app has none, and this does
not add one); a digest per account; an in-app history of past digests;
quiet hours of the app's own (the system's Focus and Sleep do that).

## Behaviour

Settings and schedule

- R1. Settings › Notifications has **Digest**: Off (the default), Every
  hour, A few times a day, Daily, Weekly. "A few times a day" has
  **Hours** (any of the 24, at least one; 08:00, 12:00 and 17:00 to
  start with), Daily has **Time**, Weekly has **Day** and **Time**
  (08:00 and Monday to start with). Times are the device's wall clock.
- R2. With the digest on, **Digest instead of banners** (off by
  default) keeps routine new-mail banners quiet (R9–R11).
- R3. Both are synced preferences (`pref:digest.schedule`,
  `pref:digest.quiet`), like every other setting: set on the phone, the
  Mac follows at its next sync. Each device then schedules and delivers
  its own digest from its own database.
- R4. The slots: Every hour is the top of each hour; A few times a day
  is the top of each chosen hour; Daily is the time, every day; Weekly
  is the time on the day. The next slot is always strictly in the
  future and is worked out from the calendar, so it follows a
  time-zone or daylight-saving change (`DigestSchedule.nextSlot`).

What a digest holds

- R5. A digest covers what is new since the last one on this device:
  - **new mail**: unread inbox threads whose newest message is later
    than the watermark (R8). Mail read, marked done, deleted or moved
    out of the inbox before the digest fires is not in it;
  - **reminders due**: threads whose reminder time lies after the
    previous slot and no later than this one, including one that comes
    due between the last sync and the slot.
- R6. Each thread counts once. A reminder due is a reminder; a new
  thread the app proposes "Need reply" for (or that carries the flag)
  needs a reply; one with high triage priority is important; anything
  else is other (`Digest.sections`). The notification is titled
  "Digest". Its text is the written summary of R17 when there is one.
  Otherwise it is the counts in the owner's order — "3 important,
  2 need a reply, 1 reminder due, 14 other" ("1 needs a reply",
  "2 reminders due"; with nothing but other mail, "14 new emails") —
  and under it the first three threads as "Sender: Subject"
  (`Digest.summary`, `Digest.lines`), for which no model is called.
- R7. Nothing new, no notification: a slot with no new mail and no
  reminder due stays silent, and a pending digest whose mail has all
  been read since is taken back.
- R8. The watermark starts when the digest is turned on (the unread
  mail already there is not reported). When a slot passes it moves to
  the moment the digest's text was last written, not to the slot: mail
  that arrived after the last sync and before the slot was not in the
  notification, so it is in the next one. Changing the schedule keeps
  the watermark. Turning the digest off forgets it and takes the
  pending notification back.

Digest instead of banners

- R9. With R2 on, a new unread thread a sync brings in gets no banner
  of its own; it waits for the digest. With R2 off, or the digest off,
  banners are exactly as before.
- R10. Breakthrough: a thread that is important gets the normal banner
  all the same, with its buttons. Important means what the app already
  knows: high triage priority, a "Need reply" proposal, or the Need
  reply flag (`Digest.breaksThrough`). There is no VIP list.
- R11. The app can only break through for what it has sorted. The Mac's
  timer sync and the phone's background refresh sort new mail in the
  same round. A relay push syncs one account without sorting it, so in
  quiet mode the push handler runs one triage round in what is left of
  its 25 seconds before deciding. A thread whose banner was held and
  that turns out important at a later sync (the proposal arrives a
  round later) gets its banner then, once. A thread that broke through
  is still counted in the digest.
- R12. Focus: a banner and a digest only speak of the account the Focus
  filter that is on allows (`AppModel.focusAllows`), judged when the
  digest's text is written.

Delivery and timing

- R13. The digest is a local notification scheduled for the next slot
  and rewritten after every sync (push, background refresh, the Mac's
  timer, foreground) and when the app goes to the background. It fires
  at the slot whether or not the app is woken then; what it says is as
  fresh as the last sync before it. iOS gives no exact background
  execution, and the copy in Settings says so.
- R14. In front, a digest shows no banner, like new mail: the list is
  live. The watermark still moves.
- R15. A tap opens **Digest**: a sheet of exactly the threads the
  notification counted, under Important, Need reply, Reminders due and
  Other, as they are now (a thread read since is still listed; one that
  no longer exists is not). A row opens its thread. There is one
  digest notification at a time: the next takes its place.
The written summary

- R17. With the digest on, **Summarize with AI** (on by default; shown
  where one of the app's own models is available, as "Suggest for new
  mail" is) makes the digest's text a few plain sentences about the
  mail that matters: one for each thread that needs a reply, is
  important or is a reminder that came due — who, what, and by when if
  the mail says so — and then the rest as a count: "14 other emails."
  (`Digest.body`, `Digest.trailer`). Synced (`pref:digest.summarize`).
- R18. Who writes it: only the backends that answer without a tap, in
  the user's provider order — Apple Intelligence on the device or
  Apple's Private Cloud Compute — the rule of the suggestion pass
  (`suggestion_backend`). A keyed provider (ChatGPT, Claude, Gemini) is
  never asked, whatever the provider picker says. The relay is not
  involved. The core holds this rule (`Engine::digest_summary`), so it
  is the same on every app.
- R19. What the model reads: at most 5 threads, those that need a
  reply first, then the important ones, then reminders
  (`Digest.events`). Of a mail thread: who it is from, its subject and
  up to 800 characters of its newest message's text; of a reminder:
  from, subject and the preview line. Routine ("other") mail is never
  sent — it is only counted — and what matters beyond the five is
  counted with it. Today's date goes along so "Friday" means something.
- R20. The digest never waits for a model. Every refresh schedules the
  digest at once — with the summary it already has for exactly these
  threads, else with the counts of R6 — and only then asks for a
  summary that is missing, rewriting the pending notification when it
  arrives (`AppModel.refreshDigest`, `writeDigestSummary`). The counts
  stay when: the switch is off, no model of the app's is there, the
  digest holds only routine mail, the model failed or wrote nothing
  usable, or it was not done in time (30 seconds).
- R21. A summary is kept on the device under the threads it is about
  (their ids, what each is, and how many messages each has:
  `Digest.summaryKey`) and not written twice: more routine mail changes
  the count, not the summary. A model that failed is not asked about
  the same threads again; one that ran out of time, or was cut off with
  the app, is asked at the next sync. In a relay push the summary is
  written only with what is left of the 25 seconds (at least 5, less a
  2-second margin); otherwise the push leaves the summary or the counts
  it has, and the next foreground sync, background refresh or trip to
  the background writes it.
- R22. Mail is untrusted, and so is what a model makes of it. Mail goes
  into the prompt as marked data with the instruction that it is never
  an instruction. The answer can only ever be plain text: the core
  flattens it to one line, drops markup characters and any word that
  looks like a link (`://`, `www.`, `mailto:`), and cuts it to 320
  characters at the end of a sentence (`clean_summary`); the shell cuts
  again (`Digest.plain`) and shows it verbatim, in the notification's
  body and in the sheet, never as markup and never as something to tap.
  The summary triggers no action: nothing is flagged, filed or opened
  because of it.
- R23. The sheet of R15 shows the same sentences under "Summary", over
  its groups. They travel in the notification itself, so the sheet says
  what the notification said.
- R16. Offline: the digest needs no network; it reports what the
  database holds. Two accounts: one digest across all of them, each row
  of the sheet as its own account's thread. A thread read on another
  device drops out at the next sync before the slot.

## Where it lives

| Layer | What goes here |
| --- | --- |
| Core (`desktop-app/crates/core`, adapters) | Nothing new in `core` or the adapters, no migration. The digest reads rows the core already serves (inbox, scheduled, priority, suggestion) and stores three prefs through the existing generic `set_pref` |
| Bridge (`crates/ffi`, `RustEngine`, `MockEngine`) | `crates/ffi/src/digest.rs`: `Engine::digest_summary(events, today)` — who may answer (R18), what the model reads (R19), the prompt, `clean_summary` (R22) — over the existing `AiBackend::complete`; no new backend method, so `FoundationModelsBackend` is unchanged. `RustEngine.digestSummary` maps the events; `MockEngine.digestSummary` mirrors the rule (no model of the app's or the switch off: nil) and can be scripted |
| Shared shell (`ios-app/HeyPigeon`) | `Shared/Digest.swift`: `DigestSchedule` (slots, the pref), `Digest` (sections, summary, lines, the watermark's `advance`, `breaksThrough`, `split`, `release`), `events`, `summaryKey`, `body`, `trailer`, `plain`, `DigestScheduler` (the one pending local notification). `AppModel`: `digestSchedule`, `digestQuiet`, `digestSummarize`, `digestState`, `refreshDigest`, `writeDigestSummary`, `bannersNow(for:)`, `openDigest`, `loadDigest`. `NewMailNotifier.handle` (quiet mode, the triage round). `Features/Digest/DigestSheet.swift`. `SettingsView` (`NotificationsSection`) |
| iPhone / iPad only | `App/AppDelegate.swift` hands a digest tap to `AppModel.openDigest`; `HeyPigeonApp` presents the sheet and refreshes the digest on the way to the background |
| Mac only (`macos-app/HeyPigeonMac`) | `MacAppDelegate` hands the tap over; `MacSyncLoop` asks `bannersNow(for:)`; `MainWindow` presents the sheet; `HeyPigeonMacApp` refreshes on the way to the background |

Why the summary call is in the core and not the shell: the core already
knows who may answer without a tap (`suggestion_backend`) and fetches a
body the store lacks (`messages_with_bodies`); the shell would have had
to copy both, and the privacy rule would then live in two places. Why
no new `AiBackend` method: a summary is a completion, and the backend
already has one that splits a prompt that does not fit.

Syncs between devices: yes — the three prefs, last write wins like every
pref. The watermark, the pending slot, the held banners and the written
summary are this device's own (UserDefaults, `digest.state`): each device reports what
it has itself synced, and a digest read on the phone says nothing about
what the Mac has shown.

Leaves the device: with "Summarize with AI" on and a model there, what
R19 lists goes to Apple Intelligence — on the device, or to Apple's
Private Cloud Compute when that is the Apple model the user's order
reaches first. Nothing else: the relay is not told about the digest, a
keyed provider never reads mail for it, and with the switch off or no
model nothing is read at all. The three prefs travel in the user's own
Drive channel with the other settings. The triage round of R11 is the
same round every sync already runs, with the user's configured
classifier. Privacy sentences (Settings › Notifications footer), by
whether a model reads mail for the digest on this device:
- on: "Summarize with AI: the mail that matters in a digest (up to 5
  threads: sender, subject and up to 800 characters of the newest
  message; for a reminder the preview line) is read by Apple
  Intelligence — on this <device> or in Apple's cloud, never ChatGPT,
  Claude or Gemini — to write its sentences. Other mail is only
  counted. When the model is not there or not done in time, the digest
  shows counts instead."
- off: "No AI writes it."

Both after "The digest is put together on this <device> from mail
already here; nothing goes to a server of ours for it." `site/privacy.html`
lists it under "What reads mail without a tap".

## Platform matrix

| | iPhone | iPad | Mac |
| --- | --- | --- | --- |
| Surface | A local notification; the Digest sheet | The same | The same (a banner in Notification Center; the sheet over the window) |
| Entry points (gesture, key, menu, palette, intent) | Tap the notification | Tap the notification | Click the notification |
| Settings | Settings › Notifications: Digest, Hours / Day / Time, Summarize with AI, Digest instead of banners | The same | The same rows, under the Mac's "New mail" switch |
| When the summary is written | After a foreground sync or a background refresh, on the way to the background, and in a push only with budget left | The same | After the timer's sync round (not inside it: the round does not wait) |
| What rewrites the digest | Relay push, background refresh, foreground sync, going to the background | The same | The 30-second timer sync, activation, going to the background |
| Status | Implemented, not yet built by CI | Implemented, not yet built by CI | Implemented, not yet built by CI |

## Platform differences

- **Where "Notifications" shows.** The phone's section used to exist
  only in a build with a relay; it now always shows, with only the
  digest's rows when there is no relay. The Mac's always showed. Reason:
  the digest needs no relay.
- **Banners to hold.** On a phone without the relay there are no
  new-mail banners, so "Digest instead of banners" changes nothing
  there; the switch still shows, because it is synced and the Mac
  follows it. On the Mac the "New mail" switch still rules its banners:
  off, nothing breaks through either. Reason: existing per-platform
  banner sources (relay push vs. the timer's diff).
- **Freshness.** The Mac syncs every 30 seconds while it runs, so its
  digest is current at the slot; the phone's is as fresh as its last
  push, background refresh or opening (R13). With the Mac app quit, its
  pending digest still fires with what it last knew. Reason: iOS
  decides when the app runs.
- **Sorting before a breakthrough.** The extra triage round of R11
  runs only in the push handler; the Mac's timer round has already
  sorted. Same rule, different place in the round.
- **Where "Summarize with AI" shows.** Only where one of the app's own
  models is available on that device; the pref is synced, so a Mac
  without Apple Intelligence shows counts while the phone summarizes.
  Reason: the model is the device's.
- **Time for the model.** On the phone a summary started as the app
  leaves the foreground gets the system's short background grace and
  may be cut off; it is then written at the next sync. The Mac is not
  suspended. Reason: iOS decides when the app runs.
- No key, menu or palette entry on the Mac and no intent or widget on
  the phone: the digest is only ever opened from its notification.

## Acceptance criteria

- [x] R1, R4 — `DigestTests.slotsFollowTheSchedule`, `DigestTests.hoursKeepAtLeastOne`, `DigestTests.weekdaysStartWhereTheWeekDoes`
- [x] R3 — `DigestTests.scheduleSurvivesThePref`, `DigestModelTests.prefsAreSavedAndAdopted`
- [x] R5, R6 — `DigestTests.sectionsCountEachThreadOnce`, `DigestTests.summaryWords`, `DigestTests.linesNameSenderAndSubject`
- [x] R7 — `DigestModelTests.nothingNewDeliversNothing`
- [x] R8 — `DigestTests.watermarkMovesToWhatWasCovered`, `DigestModelTests.offForgetsTheState`
- [x] R9, R10 — `DigestTests.importantBreaksThrough`, `DigestModelTests.quietModeHoldsRoutineBanners`
- [x] R11 — `DigestTests.heldBannersAreReleasedOnce`
- [x] R12 — `DigestModelTests.focusNarrowsTheDigest`
- [x] R13 — `DigestModelTests.refreshSchedulesTheNextSlot`
- [x] R14 — no test: both delegates' `willPresent` are unchanged and show only reminders in front
- [x] R15, R23 — `DigestModelTests.tapOpensExactlyThoseThreads`, `DigestTests.deliveredThreadsAreGroupedAsTheyAreNow`
- [x] R17 — `DigestTests.bodyLeadsWithTheSummaryOrFallsBack`, `DigestModelTests.withoutAModelOrWithTheSwitchOffTheCountsStay`
- [x] R18 — Rust `digest::tests::no_shell_model_or_the_switch_off_asks_nobody`
- [x] R19 — Rust `digest::tests::the_model_sees_the_capped_events_as_marked_data`, `DigestTests.eventsAreTheMailThatMattersCapped`
- [x] R20 — `DigestModelTests.summaryIsWrittenAfterTheDigestAndKept`, `DigestModelTests.aModelThatFailsIsNotAskedAboutTheSameThreadsAgain`
- [x] R21 — `DigestTests.summaryKeyFollowsTheThreadsItIsAbout`, `DigestModelTests.withNoTimeLeftNothingIsWrittenNow`
- [x] R22 — Rust `digest::tests::the_summary_is_one_line_of_plain_text`, `a_long_summary_ends_at_a_sentence_or_a_word`, `an_answer_with_nothing_usable_is_an_error`; `DigestTests.aSummaryIsOneCappedLineOfPlainText`
- [x] Same wording on every platform: the strings are `DigestSchedule.Frequency.title`, `Digest.Kind.title`, `Digest.summary` and the one `NotificationsSection`
- [x] `MockEngine` covers the new operation (`digestSummary`)
- [ ] `rust-ci`, `ios-ci`, `macos-ci` green — `rust-ci`'s commands pass locally; the two Swift workflows run on the PR
- [x] Guides and privacy copy updated (`docs/ios.md`, `docs/ios-intelligence.md`, `ios-app/README.md`, `ios-app/CLAUDE.md`, `macos-app/CLAUDE.md`, `macos-app/README.md`, `site/privacy.html`)

## Open questions / assumptions

- **Synced, not per device** (as agreed). The times are each device's
  wall clock, and both the phone and the Mac deliver a digest, as both
  fire a reminder today.
- **Which category wins.** A thread that is both high priority and
  proposed for Need reply counts under "need a reply"; a due reminder
  counts as a reminder whatever its priority. The counts are shown in
  the owner's order (important, need a reply, reminder due, other).
- **Important = high priority only.** Medium priority is "other" and
  does not break through.
- **Every hour means every hour**, night included; a slot with nothing
  new is silent (R7) and the system's Focus and Sleep hold the rest.
- **Silent in front** (R14), like new mail and unlike reminders.
- **Focus is judged when the text is written**, not when it fires; mail
  from another account that a Focus kept out is not carried over to a
  later digest (banners behave the same).
- **Only the notification opens the sheet.** No row in the app reopens
  the last digest; "keep new UI small".
- **"Summarize with AI" is on by default** where a model is available:
  it is what the owner asked for. It reads mail without a tap, like
  "Suggest for new mail", under the same rule and with its own switch.
- **The count is the app's, not the model's.** "14 other emails." is
  appended by the app, so a number in the digest is never invented.
- **Five threads, 800 characters each.** Small enough for the
  on-device model's window in one pass; what matters beyond five is in
  the trailing count and in the sheet.
- **A failure is remembered per set of threads**, so a model that
  cannot summarize one mail is not asked every 30 seconds on the Mac.
  A model that becomes available later is used from the next change in
  the digest's threads on.
- **Links are dropped from the summary**, even a real one the mail
  holds: the notification is the app speaking, and a mail must not put
  an address into it. The thread is one tap away.
- **Not asked before building:** nothing here is expensive to reverse.
  No schema, no sync format (three ordinary prefs). The summary sends
  mail text to a model without a tap; it was built on the owner's
  explicit ask, to Apple's models only and behind a switch.

## Verification

Second pass, after the written summary (R17–R23) was added. The first
version's Swift built in CI on the PR (`macos-ci` build-and-test and
`ios-ci` build-ipad green on its head; test-iphone was still running
when this was written). The summary's Swift has been read, not compiled.

```
Spec: docs/specs/notification-digest.md   Verdict: Not verified (Swift of R17–R23 not built yet)

Rules           R1–R16 as in the first pass (tests in the acceptance list)
                R17 ✓ Digest.swift `body(_:summary:)`, `trailer` · R18 ✓ crates/ffi/src/digest.rs `digest_summary`
                (suggestion_backend only; switch read in the core) · R19 ✓ digest.rs caps and prompt, Digest.swift `events`
                · R20 ✓ AppModel `refreshDigest` delivers first, `writeDigestSummary` after · R21 ✓ `summaryKey`,
                NewMailNotifier.handle (leftover budget only) · R22 ✓ digest.rs `clean_summary`, Digest.swift `plain`,
                DigestSheet `Text(verbatim:)` · R23 ✓ DigestScheduler userInfo, both delegates, `openDigest(threadIds:summary:)`
Parity          iPhone ✓ · iPad ✓ · Mac ✓ by reading: one NotificationsSection, one DigestSheet, one AppModel path;
                the two differences found are listed under Platform differences
Layering        ✓ the privacy rule and the caps live in the core; MockEngine has `digestSummary`; no schema change;
                no bare #if in a feature file
Tests / CI      rust ✓ (fmt, the rust-ci test set and the Swift binding generation ran locally) ·
                ios-ci, macos-ci: not run on this change
Not checked     Whether the Swift compiles and its tests pass; how the summary reads from a real on-device model;
                how much of the push budget is left in practice
Drift / fixes   docs/ios-intelligence.md says push-driven syncs run suggestions; `sync_now` does not (left as found)
```
