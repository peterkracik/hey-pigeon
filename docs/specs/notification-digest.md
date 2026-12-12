# Notification digest

Status: Implemented — PR to follow (not Verified: no Swift was compiled, `ios-ci` and `macos-ci` run on the PR)
Related: `docs/ios.md` ("New-mail push", "Reminder notifications"),
`docs/ios-intelligence.md` ("Suggestions for new mail", "Agentic triage"),
`ios-app/HeyPigeon/Shared/NewMailNotifier.swift`,
`ios-app/HeyPigeon/Shared/ReminderScheduler.swift`

## What and why

"A setting I can turn on to get a summary, as often as I choose (hourly
up to weekly), of what is important: which new emails arrived, what
needs a reply, which reminders came due — as a notification on my
iPhone." One notification at a time the user picked, instead of (or
beside) a banner per mail.

**Out of scope:** a model-written summary (the digest is counts, senders
and subjects from the local database; no AI call is made for it); a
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
  "Digest"; its text is the counts in the owner's order — "3 important,
  2 need a reply, 1 reminder due, 14 other" ("1 needs a reply",
  "2 reminders due"; with nothing but other mail, "14 new emails") —
  and under it the first three threads as "Sender: Subject"
  (`Digest.summary`, `Digest.lines`). No model is called.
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
- R16. Offline: the digest needs no network; it reports what the
  database holds. Two accounts: one digest across all of them, each row
  of the sheet as its own account's thread. A thread read on another
  device drops out at the next sync before the slot.

## Where it lives

| Layer | What goes here |
| --- | --- |
| Core (`desktop-app/crates/core`, adapters) | Nothing new. The digest reads rows the core already serves (inbox, scheduled, priority, suggestion) and stores two prefs through the existing generic `set_pref` |
| Bridge (`crates/ffi`, `RustEngine`, `MockEngine`) | Nothing new: no `Engine` operation was added, so `MockEngine` needs no twin |
| Shared shell (`ios-app/HeyPigeon`) | `Shared/Digest.swift`: `DigestSchedule` (slots, the pref), `Digest` (sections, summary, lines, the watermark's `advance`, `breaksThrough`, `split`, `release`), `DigestScheduler` (the one pending local notification). `AppModel`: `digestSchedule`, `digestQuiet`, `digestState`, `refreshDigest`, `bannersNow(for:)`, `openDigest`, `loadDigest`. `NewMailNotifier.handle` (quiet mode, the triage round). `Features/Digest/DigestSheet.swift`. `SettingsView` (`NotificationsSection`) |
| iPhone / iPad only | `App/AppDelegate.swift` hands a digest tap to `AppModel.openDigest`; `HeyPigeonApp` presents the sheet and refreshes the digest on the way to the background |
| Mac only (`macos-app/HeyPigeonMac`) | `MacAppDelegate` hands the tap over; `MacSyncLoop` asks `bannersNow(for:)`; `MainWindow` presents the sheet; `HeyPigeonMacApp` refreshes on the way to the background |

Syncs between devices: yes — the two prefs, last write wins like every
pref. The watermark, the pending slot and the held banners are this
device's own (UserDefaults, `digest.state`): each device reports what
it has itself synced, and a digest read on the phone says nothing about
what the Mac has shown.

Leaves the device: nothing new. The relay is not told about the digest
and no mail text goes to an AI provider for it. The two prefs travel in
the user's own Drive channel with the other settings. The triage round
of R11 is the same round every sync already runs, with the user's
configured classifier. Privacy sentence (Settings › Notifications
footer): "The digest is put together on this <device> from mail already
here: no mail leaves it for the digest and no AI writes it. When it
arrives is a setting like the others and syncs to your other devices."

## Platform matrix

| | iPhone | iPad | Mac |
| --- | --- | --- | --- |
| Surface | A local notification; the Digest sheet | The same | The same (a banner in Notification Center; the sheet over the window) |
| Entry points (gesture, key, menu, palette, intent) | Tap the notification | Tap the notification | Click the notification |
| Settings | Settings › Notifications: Digest, Hours / Day / Time, Digest instead of banners | The same | The same rows, under the Mac's "New mail" switch |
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
- [x] R15 — `DigestModelTests.tapOpensExactlyThoseThreads`, `DigestTests.deliveredThreadsAreGroupedAsTheyAreNow`
- [x] Same wording on every platform: the strings are `DigestSchedule.Frequency.title`, `Digest.Kind.title`, `Digest.summary` and the one `NotificationsSection`
- [x] `MockEngine` covers the new operations — none were added
- [ ] `rust-ci`, `ios-ci`, `macos-ci` green — `rust-ci`'s commands pass locally (no crate changed); the two Swift workflows run on the PR
- [x] Guides and privacy copy updated (`docs/ios.md`, `ios-app/README.md`, `ios-app/CLAUDE.md`, `macos-app/CLAUDE.md`, `macos-app/README.md`)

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
- **Not asked before building:** nothing here is expensive to reverse.
  No schema, no sync format (two ordinary prefs), nothing new leaves
  the device.

## Verification

2026-12-12, on Linux: the Rust checks ran, no Swift was compiled. The
tests named above are written and read against the code but have not
run; `ios-ci` and `macos-ci` decide.

```
Spec: docs/specs/notification-digest.md   Verdict: Not verified (Swift unbuilt; code read against the spec, no rule found failing)

Rules           R1 SettingsView.swift:1313 (digestRows) · R2 SettingsView.swift:1313, AppModel.holdsBannersForDigest
                R3 AppModel.swift:499 (PrefName), loadPrefs · R4 Digest.swift:56 (nextSlot)
                R5 Digest.swift:229 · R6 Digest.swift:210, 246, 256 · R7 Digest.swift:267, DigestScheduler.deliver:336
                R8 Digest.swift:283 (advance), AppModel.refreshDigest:824 · R9/R10 AppModel.bannersNow:861, Digest.swift:201, 298
                R11 NewMailNotifier.swift:78 (triage round), Digest.swift:305 (release) · R12 AppModel.refreshDigest, bannersNow (focusAllows)
                R13 AppModel.swift:1671 (sync), NewMailNotifier.swift:90, HeyPigeonApp.swift:73, HeyPigeonMacApp.swift:101
                R14 AppDelegate / MacAppDelegate willPresent (unchanged) · R15 AppDelegate.swift:76, MacAppDelegate.swift:88, DigestSheet
                R16 no network call anywhere in Digest.swift; one unified read (accountId: nil)
Parity          iPhone = iPad = Mac: one `AppModel.refreshDigest`, one `bannersNow`, one `DigestSheet`, one `NotificationsSection`;
                the platform files only hand over (delegates, the two roots' `.sheet`, the two `.background` hooks, MacSyncLoop).
                Differences found are the five under "Platform differences"; no bare `#if` in the feature's files.
Layering        No rule in a view; no core or bridge change; state per device in UserDefaults, prefs through `savePref`.
Tests / CI      rust: `cargo fmt --all -- --check` and rust-ci's `cargo test` pass locally (no crate changed) ·
                ios-ci not run · macos-ci not run
Not checked     That the Swift compiles and the Swift tests pass (no toolchain here). On a device: that the notification
                fires at the slot with the app suspended or quit, that a rewrite replaces the pending request and a new
                digest replaces a delivered one, the 25-second budget with a real triage round in a push wake, the
                Settings rows' look (the Hours menu, the time picker in the Mac's form), the sheet on the Mac.
Drift / fixes   Adjacent, not changed: docs/ios-intelligence.md says push-driven syncs run the suggestion pass; a push
                for a known account runs `sync_now`, which does not (hence R11). The Mac's "New mail" switch is not
                read by the push handler (`NewMailNotifier.handle`), which the Mac build never reaches today.
```
