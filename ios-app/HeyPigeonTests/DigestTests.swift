// The notification digest (docs/specs/notification-digest.md): the slots
// of a schedule, what a digest counts and says, how its watermark moves,
// which banners "Digest instead of banners" lets through, what a model is
// asked to summarize and when its answer is used — pure functions
// first, then the model over the mock engine with the system's
// notification centre swapped for a recorder.

import Foundation
import Testing
@testable import HeyPigeon

/// A new unread inbox row with what the digest looks at.
private func digestRow(_ id: String, account: String = "me@work.test", from: String = "Ana", subject: String = "Subject",
                       at: Date = Date(), read: Bool = false, priority: TriageLevel? = nil,
                       suggestion: MailSuggestion? = nil, needsReply: Bool = false,
                       scheduledAt: Date? = nil) -> ThreadRow {
    ThreadRow(id: id, accountId: account, subject: subject, snippet: "Preview", lastMessageAt: at, isRead: read,
              isArchived: false, messageCount: 1, fromSummary: from, lastFromAddress: "\(from.lowercased())@acme.test",
              scheduledAt: scheduledAt, isFollowUp: false, needsReply: needsReply, isStarred: false,
              hasAttachment: false, priority: priority, triageLabelIds: [], labels: ["INBOX"], suggestion: suggestion)
}

struct DigestTests {
    private var utc: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        // June 2026: the 1st is a Monday.
        utc.date(from: DateComponents(year: 2026, month: 6, day: day, hour: hour, minute: minute))!
    }

    // MARK: R1, R4 — the schedule

    @Test func slotsFollowTheSchedule() {
        var schedule = DigestSchedule()
        #expect(!schedule.isOn && schedule.nextSlot(after: date(1, 9, 30), calendar: utc) == nil)

        schedule.frequency = .hourly
        #expect(schedule.nextSlot(after: date(1, 9, 30), calendar: utc) == date(1, 10))
        // Strictly after: on the hour, the next one.
        #expect(schedule.nextSlot(after: date(1, 10), calendar: utc) == date(1, 11))

        schedule.frequency = .hours
        #expect(schedule.hours == [8, 12, 17])
        #expect(schedule.nextSlot(after: date(1, 9, 30), calendar: utc) == date(1, 12))
        #expect(schedule.nextSlot(after: date(1, 12), calendar: utc) == date(1, 17))
        // Past the day's last hour: tomorrow's first.
        #expect(schedule.nextSlot(after: date(1, 18), calendar: utc) == date(2, 8))

        schedule.frequency = .daily
        schedule.minuteOfDay = 7 * 60 + 45
        #expect(schedule.nextSlot(after: date(1, 6), calendar: utc) == date(1, 7, 45))
        #expect(schedule.nextSlot(after: date(1, 7, 45), calendar: utc) == date(2, 7, 45))

        schedule.frequency = .weekly
        schedule.weekday = 6 // Friday
        #expect(schedule.nextSlot(after: date(1, 6), calendar: utc) == date(5, 7, 45))
        #expect(schedule.nextSlot(after: date(5, 8), calendar: utc) == date(12, 7, 45))
    }

    @Test func hoursKeepAtLeastOne() {
        var schedule = DigestSchedule()
        schedule = schedule.toggling(hour: 21, on: true).toggling(hour: 8, on: false)
        #expect(schedule.hours == [12, 17, 21])
        schedule = schedule.toggling(hour: 12, on: false).toggling(hour: 17, on: false)
        #expect(schedule.hours == [21])
        // The last one stays, and an hour that is none changes nothing.
        #expect(schedule.toggling(hour: 21, on: false).hours == [21])
        #expect(schedule.toggling(hour: 24, on: true).hours == [21])
    }

    @Test func weekdaysStartWhereTheWeekDoes() {
        var monday = utc
        monday.firstWeekday = 2
        #expect(DigestSchedule.weekdays(monday) == [2, 3, 4, 5, 6, 7, 1])
        var sunday = utc
        sunday.firstWeekday = 1
        #expect(DigestSchedule.weekdays(sunday) == [1, 2, 3, 4, 5, 6, 7])
    }

    // MARK: R3 — the pref

    @Test func scheduleSurvivesThePref() throws {
        var schedule = DigestSchedule()
        schedule.frequency = .weekly
        schedule.hours = [6, 20]
        schedule.minuteOfDay = 18 * 60 + 30
        schedule.weekday = 5
        #expect(DigestSchedule(pref: schedule.pref) == schedule)
        // As the engine hands it back: through JSON.
        let json = try JSONSerialization.data(withJSONObject: schedule.pref)
        let back = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(DigestSchedule(pref: back) == schedule)
        // What it cannot read keeps its default; an unknown frequency is off.
        let odd = DigestSchedule(pref: ["frequency": "fortnightly", "hours": [99, "x"] as [Any], "time": 5_000, "weekday": 0])
        #expect(odd == DigestSchedule())
    }

    // MARK: R5, R6 — what a digest holds

    @Test func sectionsCountEachThreadOnce() {
        let since = date(1, 8), slot = date(1, 12)
        let state = DigestState(since: since, remindersSince: since, slot: slot, covered: date(1, 9))
        let unread = [
            digestRow("old", at: date(1, 7)),
            digestRow("read", at: date(1, 9), read: true),
            digestRow("high", at: date(1, 9), priority: .high),
            digestRow("reply", at: date(1, 10), priority: .high, suggestion: .needsReply),
            digestRow("plain", at: date(1, 11), priority: .medium),
            // Also a reminder that comes due: counted there, once.
            digestRow("both", at: date(1, 11), priority: .high, scheduledAt: date(1, 11, 30)),
        ]
        let reminders = [
            digestRow("both", at: date(1, 11), priority: .high, scheduledAt: date(1, 11, 30)),
            // Due between now and the slot: already in.
            digestRow("soon", at: date(1, 2), read: true, scheduledAt: slot),
            // Due before the last slot, and after this one: neither.
            digestRow("earlier", at: date(1, 2), read: true, scheduledAt: since),
            digestRow("later", at: date(1, 2), read: true, scheduledAt: date(1, 12, 1)),
        ]
        let sections = Digest.sections(unread: unread, reminders: reminders, state: state)
        #expect(sections.map(\.kind) == [.important, .needReply, .reminder, .other])
        #expect(sections.map { $0.rows.map(\.id) } == [["high"], ["reply"], ["both", "soon"], ["plain"]])
        // Nothing new: no groups, and so no notification (R7).
        #expect(Digest.sections(unread: [unread[0]], reminders: [], state: state).isEmpty)
        #expect(Digest.notification([], at: slot) == nil)
    }

    @Test func summaryWords() {
        func rows(_ n: Int, _ prefix: String) -> [ThreadRow] { (0..<n).map { digestRow("\(prefix)\($0)") } }
        let all = [
            Digest.Section(kind: .important, rows: rows(3, "i")),
            Digest.Section(kind: .needReply, rows: rows(2, "n")),
            Digest.Section(kind: .reminder, rows: rows(1, "r")),
            Digest.Section(kind: .other, rows: rows(14, "o")),
        ]
        #expect(Digest.summary(all) == "3 important, 2 need a reply, 1 reminder due, 14 other")
        #expect(Digest.summary([Digest.Section(kind: .needReply, rows: rows(1, "n")),
                                Digest.Section(kind: .reminder, rows: rows(2, "r"))]) == "1 needs a reply, 2 reminders due")
        // Other mail alone is simply new mail.
        #expect(Digest.summary([Digest.Section(kind: .other, rows: rows(14, "o"))]) == "14 new emails")
        #expect(Digest.summary([Digest.Section(kind: .other, rows: rows(1, "o"))]) == "1 new email")
    }

    @Test func linesNameSenderAndSubject() throws {
        let sections = Digest.sections(new: [
            digestRow("a", from: "Ana, Me (3)", subject: "Contract draft", at: date(1, 9), priority: .high),
            digestRow("b", from: "Priya", subject: "", at: date(1, 10)),
            digestRow("c", from: "Bank", subject: "Statement", at: date(1, 8)),
            digestRow("d", from: "Shop", subject: "Receipt", at: date(1, 7)),
        ], due: [])
        // The important one first, then the rest newest first; three at most.
        #expect(Digest.lines(sections) == ["Ana: Contract draft", "Priya: (no subject)", "Bank: Statement"])
        let note = try #require(Digest.notification(sections, at: date(1, 12)))
        #expect(note.title == "Digest" && note.fireAt == date(1, 12))
        #expect(note.body == "1 important, 3 other\nAna: Contract draft\nPriya: (no subject)\nBank: Statement")
        #expect(note.threadIds == ["a", "b", "c", "d"])
    }

    @Test func deliveredThreadsAreGroupedAsTheyAreNow() {
        let now = date(1, 13)
        let sections = Digest.sections(delivered: [
            digestRow("due", at: date(1, 2), read: true, scheduledAt: date(1, 11)),
            digestRow("snoozed", at: date(1, 3), scheduledAt: date(2, 9)),
            digestRow("flagged", at: date(1, 4), needsReply: true),
        ], now: now)
        #expect(sections.map(\.kind) == [.needReply, .reminder, .other])
        #expect(sections.map { $0.rows.map(\.id) } == [["flagged"], ["due"], ["snoozed"]])
    }

    // MARK: R17–R23 — the written summary

    @Test func eventsAreTheMailThatMattersCapped() {
        let t = date(1, 9)
        func rows(_ n: Int, _ prefix: String, priority: TriageLevel? = nil, suggestion: MailSuggestion? = nil) -> [ThreadRow] {
            (0..<n).map { digestRow("\(prefix)\($0)", at: t.addingTimeInterval(-Double($0)), priority: priority, suggestion: suggestion) }
        }
        let due = [digestRow("r0", at: t, read: true, scheduledAt: t), digestRow("r1", at: t, read: true, scheduledAt: t.addingTimeInterval(1))]
        let sections = Digest.sections(new: rows(3, "i", priority: .high) + rows(3, "n", suggestion: .needsReply) + rows(4, "o"), due: due)
        // Who waits for an answer, then what is important; five at most,
        // so the reminders fall off here. Routine mail is never sent.
        let events = Digest.events(sections)
        #expect(events.map(\.threadId) == ["n0", "n1", "n2", "i0", "i1"])
        #expect(events.map(\.kind) == [.needReply, .needReply, .needReply, .important, .important])
        #expect(events.count == Digest.summarizedThreads)
        // The rest is the trailing count: 12 threads, 5 written about.
        #expect(Digest.trailer(sections) == "7 other emails.")

        let few = Digest.sections(new: rows(1, "i", priority: .high), due: [due[0]])
        #expect(Digest.events(few) == [Digest.Event(threadId: "i0", kind: .important), Digest.Event(threadId: "r0", kind: .reminder)])
        #expect(Digest.trailer(few) == nil)
        // Only routine mail: nothing to write about, nothing sent.
        let routine = Digest.sections(new: rows(4, "o"), due: [])
        #expect(Digest.events(routine).isEmpty && Digest.summaryKey(routine) == nil)
    }

    @Test func summaryKeyFollowsTheThreadsItIsAbout() throws {
        let t = date(1, 9)
        let high = digestRow("a", at: t, priority: .high)
        let key = try #require(Digest.summaryKey(Digest.sections(new: [high], due: [])))
        // More routine mail changes the count, not the summary.
        #expect(Digest.summaryKey(Digest.sections(new: [high, digestRow("o", at: t)], due: [])) == key)
        // Another thread that matters, the same thread as something else,
        // or a new message in it: written again.
        #expect(Digest.summaryKey(Digest.sections(new: [high, digestRow("b", at: t, priority: .high)], due: [])) != key)
        #expect(Digest.summaryKey(Digest.sections(new: [digestRow("a", at: t, suggestion: .needsReply)], due: [])) != key)
        let grown = ThreadRow(id: "a", accountId: high.accountId, subject: high.subject, snippet: high.snippet,
                              lastMessageAt: t, isRead: false, isArchived: false, messageCount: 2, fromSummary: high.fromSummary,
                              lastFromAddress: high.lastFromAddress, scheduledAt: nil, isFollowUp: false, needsReply: false,
                              isStarred: false, hasAttachment: false, priority: .high, triageLabelIds: [], labels: ["INBOX"])
        #expect(Digest.summaryKey(Digest.sections(new: [grown], due: [])) != key)
    }

    @Test func bodyLeadsWithTheSummaryOrFallsBack() throws {
        let t = date(1, 9)
        let sections = Digest.sections(new: [digestRow("a", from: "Ana", subject: "Contract", at: t, priority: .high),
                                             digestRow("o1", from: "Shop", subject: "Receipt", at: t.addingTimeInterval(-1)),
                                             digestRow("o2", from: "News", subject: "Weekly", at: t.addingTimeInterval(-2))], due: [])
        let counts = "1 important, 2 other\nAna: Contract\nShop: Receipt\nNews: Weekly"
        // No model, the switch off, a failure, not done in time: the counts.
        #expect(Digest.body(sections, summary: nil) == counts)
        #expect(Digest.body(sections, summary: " \n ") == counts)
        #expect(Digest.notification(sections, at: t)?.summary == nil)

        let written = "Ana needs your sign-off on the contract\nby Friday."
        #expect(Digest.body(sections, summary: written) == "Ana needs your sign-off on the contract by Friday. 2 other emails.")
        let note = try #require(Digest.notification(sections, at: t, summary: written))
        #expect(note.summary == "Ana needs your sign-off on the contract by Friday.")
        #expect(note.threadIds == ["a", "o1", "o2"])
        // Nothing but what the summary is about: no trailer.
        #expect(Digest.body(Digest.sections(new: [sections[0].rows[0]], due: []), summary: "Done.") == "Done.")
    }

    @Test func aSummaryIsOneCappedLineOfPlainText() {
        #expect(Digest.plain(nil) == nil && Digest.plain("") == nil && Digest.plain("\n\t ") == nil)
        #expect(Digest.plain("One.\n\nTwo.\tThree.") == "One. Two. Three.")
        let long = String(repeating: "word ", count: 200)
        #expect(Digest.plain(long)?.count == Digest.summaryLimit)
    }

    // MARK: R8 — the watermark

    @Test func watermarkMovesToWhatWasCovered() {
        // Turned on at 09:30: the mail already there is not news.
        let first = Digest.advance(nil, next: date(1, 10), now: date(1, 9, 30))
        #expect(first == DigestState(since: date(1, 9, 30), remindersSince: date(1, 9, 30), slot: date(1, 10), covered: date(1, 9, 30)))

        // A sync at 09:45 wrote the digest; the slot is still ahead.
        var state = first
        state.covered = date(1, 9, 45)
        state.held = ["x"]
        let same = Digest.advance(state, next: date(1, 10), now: date(1, 9, 50))
        #expect(same == state)

        // The slot passed with no sync since 09:45: mail from 09:45 on was
        // not in it, so the watermark is 09:45, not 10:00; reminders were
        // counted up to the slot; the held banners were in it.
        let passed = Digest.advance(state, next: date(1, 11), now: date(1, 10, 20))
        #expect(passed.since == date(1, 9, 45) && passed.remindersSince == date(1, 10))
        #expect(passed.slot == date(1, 11) && passed.held.isEmpty)

        // The schedule changed (daily at 18:00): only the slot follows.
        let moved = Digest.advance(state, next: date(1, 18), now: date(1, 9, 50))
        #expect(moved.since == state.since && moved.slot == date(1, 18) && moved.held == ["x"])
    }

    // MARK: R9–R11 — digest instead of banners

    @Test func importantBreaksThrough() {
        #expect(Digest.breaksThrough(digestRow("a", priority: .high)))
        #expect(Digest.breaksThrough(digestRow("b", suggestion: .needsReply)))
        #expect(Digest.breaksThrough(digestRow("c", needsReply: true)))
        #expect(!Digest.breaksThrough(digestRow("d", priority: .medium)))
        #expect(!Digest.breaksThrough(digestRow("e", suggestion: .remind(at: Date()))))
        #expect(!Digest.breaksThrough(digestRow("f")))
        let split = Digest.split([digestRow("a", priority: .high), digestRow("f"), digestRow("b", suggestion: .needsReply)])
        #expect(split.now.map(\.id) == ["a", "b"] && split.held.map(\.id) == ["f"])
    }

    @Test func heldBannersAreReleasedOnce() {
        // "sorted" got its priority a sync later; "read" was read
        // meanwhile; "gone" left the inbox; "waiting" is still routine.
        let unread = [digestRow("sorted", priority: .high), digestRow("waiting"), digestRow("read", read: true),
                      digestRow("other", priority: .high)]
        let first = Digest.release(held: ["sorted", "waiting", "read", "gone"], unread: unread)
        #expect(first.announce.map(\.id) == ["sorted"])
        #expect(first.held == ["waiting"])
        // Its banner is not posted a second time.
        #expect(Digest.release(held: first.held, unread: unread).announce.isEmpty)
    }
}

/// The model's side, over the mock engine. The digest that would be
/// scheduled lands in `delivered` instead of the notification centre.
@MainActor
struct DigestModelTests {
    let model: AppModel
    let engine: MockEngine
    let delivered = Recorder()

    @MainActor
    final class Recorder {
        var last: DigestNotification?
        var count = 0
        /// Every body scheduled, in order (nil: the digest was taken back).
        var bodies: [String?] = []
    }

    init() {
        engine = MockEngine()
        model = AppModel(engine: engine)
        let recorder = delivered
        model.deliverDigest = { digest in
            recorder.last = digest
            recorder.count += 1
            recorder.bodies.append(digest?.body)
        }
    }

    /// Turn the digest on and wait for the refresh that starts its
    /// watermark; returns that moment. Daily, half a day from now: no
    /// slot passes under a test that runs near the top of an hour.
    private func turnOn() async -> Date {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: Date())
        var schedule = DigestSchedule()
        schedule.frequency = .daily
        schedule.minuteOfDay = ((parts.hour ?? 0) * 60 + (parts.minute ?? 0) + 12 * 60) % (24 * 60)
        model.digestSchedule = schedule
        await model.digestRefresh?.value
        return Date()
    }

    @Test func prefsAreSavedAndAdopted() async throws {
        #expect(!model.digestSchedule.isOn && !model.digestQuiet)
        model.digestSchedule.frequency = .daily
        model.digestSchedule.minuteOfDay = 18 * 60
        model.digestQuiet = true
        await model.digestRefresh?.value
        let prefs = try engine.prefs()
        let stored = try #require(prefs["digest.schedule"] as? [String: Any])
        #expect(DigestSchedule(pref: stored) == model.digestSchedule)
        #expect(prefs["digest.quiet"] as? Bool == true)

        // Another device changed it: the model follows.
        var theirs = DigestSchedule()
        theirs.frequency = .weekly
        theirs.weekday = 7
        try engine.setPref("digest.schedule", theirs.pref)
        try engine.setPref("digest.quiet", false)
        engine.onPrefsUpdated?()
        #expect(model.digestSchedule == theirs && !model.digestQuiet)
        await model.digestRefresh?.value
    }

    @Test func refreshSchedulesTheNextSlot() async throws {
        let start = await turnOn()
        // The sample inbox's unread mail was there before: not news.
        #expect(delivered.last == nil)
        let state = try #require(model.digestState)
        #expect(state.slot == model.digestSchedule.nextSlot(after: state.covered))

        engine.insert([digestRow("n1", from: "Ana", subject: "Contract draft", at: start.addingTimeInterval(60), priority: .high),
                       digestRow("n2", from: "Shop", subject: "Receipt", at: start.addingTimeInterval(90))])
        await model.settleReloads()
        let now = start.addingTimeInterval(120)
        await model.refreshDigest(now: now)
        let note = try #require(delivered.last)
        #expect(note.fireAt == model.digestSchedule.nextSlot(after: now))
        #expect(note.body.hasPrefix("1 important, 1 other\nAna: Contract draft"))
        #expect(note.threadIds == ["n1", "n2"])

        // The slot passes: what it covered is not said again.
        let later = note.fireAt.addingTimeInterval(60)
        await model.refreshDigest(now: later)
        #expect(delivered.last == nil)
        #expect(model.digestState?.since == now)
    }

    @Test func nothingNewDeliversNothing() async throws {
        let start = await turnOn()
        engine.insert([digestRow("n1", at: start.addingTimeInterval(60))])
        await model.settleReloads()
        await model.refreshDigest(now: start.addingTimeInterval(120))
        #expect(delivered.last != nil)
        // Read before the slot: the pending digest is taken back.
        try await engine.perform(.markRead(threadId: "n1", read: true), accountId: "me@work.test")
        await model.settleReloads()
        await model.refreshDigest(now: start.addingTimeInterval(180))
        #expect(delivered.last == nil)
    }

    @Test func offForgetsTheState() async {
        _ = await turnOn()
        #expect(model.digestState != nil)
        let before = delivered.count
        model.digestSchedule.frequency = .off
        await model.digestRefresh?.value
        #expect(model.digestState == nil && delivered.last == nil && delivered.count == before + 1)
        // Off and forgotten: a later sync's refresh does nothing at all.
        await model.refreshDigest()
        #expect(delivered.count == before + 1)
    }

    @Test func quietModeHoldsRoutineBanners() async {
        let fresh = [digestRow("high", priority: .high), digestRow("routine"), digestRow("reply", suggestion: .needsReply)]
        // Digest off, or on without the option: every banner, as before.
        model.digestQuiet = true
        #expect(model.bannersNow(for: fresh).map(\.id) == ["high", "routine", "reply"])
        _ = await turnOn()
        model.digestQuiet = false
        #expect(model.bannersNow(for: fresh).map(\.id) == ["high", "routine", "reply"])
        #expect(model.digestState?.held.isEmpty == true)

        model.digestQuiet = true
        #expect(model.holdsBannersForDigest)
        #expect(model.bannersNow(for: fresh).map(\.id) == ["high", "reply"])
        #expect(model.digestState?.held == ["routine"])
    }

    @Test func focusNarrowsTheDigest() async throws {
        let start = await turnOn()
        engine.insert([digestRow("w", account: "me@work.test", at: start.addingTimeInterval(60)),
                       digestRow("p", account: "me@personal.test", at: start.addingTimeInterval(61))])
        await model.settleReloads()
        model.applyFocus(accountId: "me@work.test")
        defer { model.applyFocus(accountId: nil) }
        await model.refreshDigest(now: start.addingTimeInterval(120))
        #expect(delivered.last?.threadIds == ["w"])
        #expect(model.bannersNow(for: [digestRow("w2"), digestRow("p2", account: "me@personal.test")]).map(\.id) == ["w2"])
    }

    // MARK: R17–R23 — the written summary

    /// The digest on, one important and one routine new thread in it.
    private func digestWithOneEvent() async -> Date {
        let start = await turnOn()
        engine.insert([digestRow("n1", from: "Ana", subject: "Contract draft", at: start.addingTimeInterval(60), priority: .high),
                       digestRow("n2", from: "Shop", subject: "Receipt", at: start.addingTimeInterval(90))])
        await model.settleReloads()
        return start.addingTimeInterval(120)
    }

    private let counts = "1 important, 1 other\nAna: Contract draft\nShop: Receipt"

    @Test func summaryIsWrittenAfterTheDigestAndKept() async throws {
        engine.onDeviceAI = true
        engine.digestSummaryAnswer = .success("Ana needs your sign-off on the contract by Friday.")
        let now = await digestWithOneEvent()
        delivered.bodies = []
        await model.refreshDigest(now: now)
        // The digest is there at once, with its counts: it does not wait.
        #expect(delivered.bodies == [counts])
        await model.digestSummaryTask?.value
        let written = "Ana needs your sign-off on the contract by Friday. 1 other email."
        #expect(delivered.bodies == [counts, written])
        #expect(delivered.last?.summary == "Ana needs your sign-off on the contract by Friday.")
        #expect(engine.digestSummariesAsked == [[Digest.Event(threadId: "n1", kind: .important)]])

        // The same threads at the next sync: the summary it has, no model.
        await model.refreshDigest(now: now.addingTimeInterval(30))
        await model.digestSummaryTask?.value
        #expect(delivered.bodies.last == written && engine.digestSummariesAsked.count == 1)

        // Another thread that matters: counts until it is written again.
        engine.insert([digestRow("n3", from: "Bank", subject: "Statement", at: now.addingTimeInterval(40), suggestion: .needsReply)])
        await model.settleReloads()
        engine.digestSummaryAnswer = .success("The bank asks you to confirm. Ana needs your sign-off.")
        await model.refreshDigest(now: now.addingTimeInterval(60))
        #expect(delivered.bodies.last == "1 important, 1 needs a reply, 1 other\nAna: Contract draft\nBank: Statement\nShop: Receipt")
        await model.digestSummaryTask?.value
        #expect(delivered.bodies.last == "The bank asks you to confirm. Ana needs your sign-off. 1 other email.")
        #expect(engine.digestSummariesAsked.count == 2)
        #expect(engine.digestSummariesAsked.last?.map(\.threadId) == ["n3", "n1"])
    }

    @Test func withoutAModelOrWithTheSwitchOffTheCountsStay() async {
        // No model of the app's own: nobody is asked, the counts stay.
        let now = await digestWithOneEvent()
        await model.refreshDigest(now: now)
        await model.digestSummaryTask?.value
        #expect(delivered.last?.body == counts && delivered.last?.summary == nil)
        #expect(engine.digestSummariesAsked.isEmpty)

        // A model, but the switch off.
        engine.onDeviceAI = true
        model.digestSummarize = false
        await model.digestRefresh?.value
        await model.digestSummaryTask?.value
        #expect(model.digestSummaryTask == nil && engine.digestSummariesAsked.isEmpty)
        #expect(delivered.last?.body == counts && model.digestState?.summaryKey == nil)
        #expect((try? engine.prefs()["digest.summarize"]) as? Bool == false)
    }

    @Test func aModelThatFailsIsNotAskedAboutTheSameThreadsAgain() async {
        engine.onDeviceAI = true
        engine.digestSummaryAnswer = .failure(.invalid("The model is not ready."))
        let now = await digestWithOneEvent()
        await model.refreshDigest(now: now)
        await model.digestSummaryTask?.value
        #expect(delivered.last?.body == counts)
        #expect(engine.digestSummariesAsked.count == 1)
        await model.refreshDigest(now: now.addingTimeInterval(30))
        await model.digestSummaryTask?.value
        #expect(delivered.last?.body == counts && engine.digestSummariesAsked.count == 1)
    }

    @Test func withNoTimeLeftNothingIsWrittenNow() async {
        engine.onDeviceAI = true
        engine.digestSummaryAnswer = .success("Ana needs your sign-off.")
        let now = await digestWithOneEvent()
        // A push with no budget left: the counts, and no model call.
        await model.refreshDigest(now: now, summaryTime: nil)
        #expect(model.digestSummaryTask == nil && engine.digestSummariesAsked.isEmpty)
        #expect(delivered.last?.body == counts)
        // The next sync has the time.
        await model.refreshDigest(now: now.addingTimeInterval(30))
        await model.digestSummaryTask?.value
        #expect(delivered.last?.body == "Ana needs your sign-off. 1 other email.")
    }

    @Test func tapOpensExactlyThoseThreads() async throws {
        engine.insert([digestRow("d1", from: "Ana", priority: .high), digestRow("d2", from: "Shop")])
        await model.settleReloads()
        model.showSettings = true
        model.openDigest(threadIds: ["d1", "d2", "no-such-thread"])
        #expect(model.digestSheet?.threadIds == ["d1", "d2", "no-such-thread"] && !model.showSettings)
        #expect(!model.digestLoaded)
        await model.loadDigest()
        #expect(model.digestLoaded)
        #expect(model.digestSections.map(\.kind) == [.important, .other])
        #expect(model.digestSections.flatMap(\.rows).map(\.id) == ["d1", "d2"])

        // A row: the sheet closes and its thread opens.
        model.openFromDigest(model.digestSections[0].rows[0])
        #expect(model.digestSheet == nil && model.pendingThreadId == "d1")

        // The summary the notification carried stands over them, as text.
        model.openDigest(threadIds: ["d1"], summary: "Ana needs your sign-off.\nBy Friday.")
        #expect(model.digestSheet?.summary == "Ana needs your sign-off. By Friday.")
        model.openDigest(threadIds: ["d1"])
        #expect(model.digestSheet?.summary == nil)
    }
}
