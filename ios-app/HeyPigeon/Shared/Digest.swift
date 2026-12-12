// The notification digest (docs/specs/notification-digest.md): one local
// notification at a time the user picked — every hour up to once a week —
// that says what is new since the last one: important mail, mail that
// needs a reply, reminders that came due, the rest. Composed here from the
// rows the store already serves; no model and no server takes part.
//
// iOS never promises to run the app at a given minute, so the digest is
// not posted when its time comes: it waits as a scheduled notification for
// the next slot (the way ReminderScheduler's reminders wait) and its text
// is rewritten after every sync. It fires on time either way and says what
// the last sync before it knew.
//
// Everything that decides something is a pure function of its arguments
// (`DigestSchedule.nextSlot`, `Digest.sections`, `.summary`, `.advance`,
// `.split`, `.release`), tested in DigestTests; `AppModel.refreshDigest`
// strings them together and `DigestScheduler` talks to the system.

import Foundation
import UserNotifications

/// When the digest arrives (Settings › Notifications › Digest). Synced as
/// one pref, so a change made on the phone moves the Mac's slots too; the
/// times are each device's own wall clock.
struct DigestSchedule: Equatable, Sendable {
    enum Frequency: String, CaseIterable, Sendable {
        case off, hourly, hours, daily, weekly

        /// The picker's words.
        var title: String {
            switch self {
            case .off: "Off"
            case .hourly: "Every hour"
            case .hours: "A few times a day"
            case .daily: "Daily"
            case .weekly: "Weekly"
            }
        }
    }

    var frequency = Frequency.off
    /// "A few times a day": the hours (0–23) it arrives at, ascending.
    var hours = DigestSchedule.defaultHours
    /// Daily and weekly: the time, in minutes after midnight.
    var minuteOfDay = 8 * 60
    /// Weekly: the day, in `Calendar`'s numbering (1 = Sunday).
    var weekday = 2

    static let defaultHours = [8, 12, 17]

    var isOn: Bool { frequency != .off }

    /// The first slot strictly after `date`; nil with the digest off. Asked
    /// of the calendar rather than added up in seconds, so a slot keeps its
    /// wall-clock time across a daylight-saving change and follows the
    /// device into another time zone.
    func nextSlot(after date: Date, calendar: Calendar = .current) -> Date? {
        func next(_ components: DateComponents) -> Date? {
            calendar.nextDate(after: date, matching: components, matchingPolicy: .nextTime)
        }
        let hour = minuteOfDay / 60, minute = minuteOfDay % 60
        switch frequency {
        case .off:
            return nil
        case .hourly:
            return next(DateComponents(minute: 0, second: 0))
        case .hours:
            return hours.compactMap { next(DateComponents(hour: $0, minute: 0, second: 0)) }.min()
        case .daily:
            return next(DateComponents(hour: hour, minute: minute, second: 0))
        case .weekly:
            return next(DateComponents(hour: hour, minute: minute, second: 0, weekday: weekday))
        }
    }

    /// The schedule with one hour of "A few times a day" turned on or off.
    /// The last hour cannot be turned off: a digest with no slot would be
    /// "Off" under another name.
    func toggling(hour: Int, on: Bool) -> DigestSchedule {
        guard (0..<24).contains(hour) else { return self }
        var set = Set(hours)
        if on { set.insert(hour) } else if set.count > 1 { set.remove(hour) }
        var copy = self
        copy.hours = set.sorted()
        return copy
    }

    /// The days of the week in the calendar's own order (Monday first
    /// where the week starts on Monday), as `weekday` numbers.
    static func weekdays(_ calendar: Calendar = .current) -> [Int] {
        (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 + 1 }
    }

    // MARK: The synced pref (`digest.schedule`)

    /// The pref's value: a small JSON object, so the four parts change
    /// together and two devices never mix one's hours with another's day.
    var pref: [String: Any] {
        ["frequency": frequency.rawValue, "hours": hours, "time": minuteOfDay, "weekday": weekday]
    }

    init() {}

    /// From the pref as the engine hands it back. A part that is missing or
    /// out of range (a newer build's, a hand edit) keeps its default; an
    /// unknown frequency is off.
    init(pref: [String: Any]) {
        frequency = (pref["frequency"] as? String).flatMap(Frequency.init(rawValue:)) ?? .off
        // JSON numbers come back as NSNumber: Int or Double, both are fine.
        func int(_ key: String) -> Int? { (pref[key] as? NSNumber)?.intValue }
        if let raw = pref["hours"] as? [Any] {
            let valid = Set(raw.compactMap { ($0 as? NSNumber)?.intValue }.filter { (0..<24).contains($0) })
            if !valid.isEmpty { hours = valid.sorted() }
        }
        if let time = int("time"), (0..<24 * 60).contains(time) { minuteOfDay = time }
        if let day = int("weekday"), (1...7).contains(day) { weekday = day }
    }
}

/// What this device remembers between two digests. Its own, not synced:
/// each device reports what it has itself brought in.
struct DigestState: Codable, Equatable, Sendable {
    /// Mail newer than this has not been in a digest yet.
    var since: Date
    /// Reminders due after this have not been in a digest yet: the last
    /// slot that passed.
    var remindersSince: Date
    /// The slot the pending digest is scheduled for.
    var slot: Date
    /// When the pending digest's text was last written. The watermark
    /// moves here when the slot passes: later mail was not in it.
    var covered: Date
    /// Threads whose banner "Digest instead of banners" held back. One
    /// that turns out important before the slot gets its banner after all.
    var held: [String] = []
}

/// The digest that waits for its slot, as the system is given it.
struct DigestNotification: Equatable, Sendable {
    let fireAt: Date
    let title: String
    let body: String
    /// The threads it counts, in the order the sheet lists them.
    let threadIds: [String]
}

/// The Digest sheet a tap on the notification opens: exactly its threads.
struct DigestPresentation: Identifiable, Equatable {
    let id = UUID()
    let threadIds: [String]
}

enum Digest {
    /// The sheet's and the notification's title.
    static let title = "Digest"
    /// The sheet, when none of the digest's threads exists any more.
    static let emptyTitle = "Nothing left of this digest"
    static let emptyDetail = "Its mail has been deleted since."

    /// What a thread is in a digest. Each thread is one of these, once.
    enum Kind: String, CaseIterable, Sendable {
        /// The order the counts and the sheet's groups stand in.
        case important, needReply, reminder, other

        /// The sheet's group titles.
        var title: String {
            switch self {
            case .important: "Important"
            case .needReply: "Need reply"
            case .reminder: "Reminders due"
            case .other: "Other"
            }
        }

        /// "3 important", "1 needs a reply", "2 reminders due", "14 other".
        /// `alone`: other mail is all there is, so it is simply new mail.
        func count(_ n: Int, alone: Bool = false) -> String {
            switch self {
            case .important: "\(n) important"
            case .needReply: n == 1 ? "1 needs a reply" : "\(n) need a reply"
            case .reminder: n == 1 ? "1 reminder due" : "\(n) reminders due"
            case .other: alone ? (n == 1 ? "1 new email" : "\(n) new emails") : "\(n) other"
            }
        }
    }

    struct Section: Identifiable, Equatable, Sendable {
        let kind: Kind
        let rows: [ThreadRow]
        var id: String { kind.rawValue }
    }

    /// The thread asks for an answer: the user's flag, or the AI's
    /// proposal while it stands.
    static func needsReply(_ row: ThreadRow) -> Bool {
        row.needsReply || row.openSuggestion == .needsReply
    }

    /// Mail that keeps its own banner under "Digest instead of banners":
    /// what the app already knows to be important — high triage priority
    /// or a reply someone waits for. The app has no VIP list.
    static func breaksThrough(_ row: ThreadRow) -> Bool {
        row.priority == .high || needsReply(row)
    }

    /// The groups of a digest, each thread once: a reminder that came due
    /// is a reminder whatever else it is; of the new mail, one that needs
    /// a reply says so before its priority does. Empty groups are left
    /// out; the groups stand in `Kind`'s order, their rows newest first
    /// (reminders: the one due first).
    static func sections(new: [ThreadRow], due: [ThreadRow]) -> [Section] {
        var seen = Set<String>()
        var groups: [Kind: [ThreadRow]] = [:]
        for row in due.sorted(by: { ($0.scheduledAt ?? .distantPast) < ($1.scheduledAt ?? .distantPast) })
        where seen.insert(row.id).inserted {
            groups[.reminder, default: []].append(row)
        }
        for row in new.sorted(by: { $0.lastMessageAt > $1.lastMessageAt }) where seen.insert(row.id).inserted {
            let kind: Kind = needsReply(row) ? .needReply : row.priority == .high ? .important : .other
            groups[kind, default: []].append(row)
        }
        return Kind.allCases.compactMap { kind in groups[kind].map { Section(kind: kind, rows: $0) } }
    }

    /// What the digest for `state`'s slot holds, from the unread inbox and
    /// the reminders as they are now: unread mail newer than the watermark,
    /// and reminders due after the last slot and by this one — one that
    /// comes due between now and the slot is already counted, since the
    /// app may not run again before it fires.
    static func sections(unread: [ThreadRow], reminders: [ThreadRow], state: DigestState) -> [Section] {
        let new = unread.filter { !$0.isRead && !$0.isArchived && $0.lastMessageAt > state.since }
        let due = reminders.filter { row in
            row.scheduledAt.map { $0 > state.remindersSince && $0 <= state.slot } ?? false
        }
        return sections(new: new, due: due)
    }

    /// The sheet's groups for the threads of a delivered digest, as they
    /// are now: a reminder whose time has come is a reminder.
    static func sections(delivered rows: [ThreadRow], now: Date = Date()) -> [Section] {
        let due = rows.filter { row in row.scheduledAt.map { $0 <= now } ?? false }
        let dueIds = Set(due.map(\.id))
        return sections(new: rows.filter { !dueIds.contains($0.id) }, due: due)
    }

    /// "3 important, 2 need a reply, 1 reminder due, 14 other".
    static func summary(_ sections: [Section]) -> String {
        let alone = sections.count == 1
        return sections.map { $0.kind.count($0.rows.count, alone: alone) }.joined(separator: ", ")
    }

    /// How many threads the notification names under its counts.
    static let namedThreads = 3

    /// "Ana: Contract draft" for the first few threads, the important
    /// ones first.
    static func lines(_ sections: [Section]) -> [String] {
        sections.flatMap(\.rows).prefix(namedThreads).map { row in
            "\(NewMailNotifier.sender(of: row).name): \(row.subject.isEmpty ? "(no subject)" : row.subject)"
        }
    }

    /// The most threads a notification carries for its sheet.
    static let threadLimit = 100

    /// The notification for these groups at `slot`; nil when there is
    /// nothing to say (nothing new, no notification).
    static func notification(_ sections: [Section], at slot: Date) -> DigestNotification? {
        guard !sections.isEmpty else { return nil }
        return DigestNotification(
            fireAt: slot,
            title: title,
            body: ([summary(sections)] + lines(sections)).joined(separator: "\n"),
            threadIds: Array(sections.flatMap(\.rows).map(\.id).prefix(threadLimit))
        )
    }

    /// The state for the slot `next`, the first one after `now`. A first
    /// run starts the watermark now: the unread mail already there is not
    /// a digest's news. A slot that has passed moves the watermark to what
    /// its digest covered (not to the slot: mail that came in after the
    /// last sync was not in it) and lets go of the banners it held — they
    /// were in it. A slot still ahead only follows the schedule.
    static func advance(_ state: DigestState?, next: Date, now: Date) -> DigestState {
        guard var state else {
            return DigestState(since: now, remindersSince: now, slot: next, covered: now)
        }
        if state.slot <= now {
            state.since = min(state.covered, state.slot)
            state.remindersSince = state.slot
            state.held = []
        }
        state.slot = next
        return state
    }

    /// The sync's new threads under "Digest instead of banners": the ones
    /// that get their banner now and the ones that wait for the digest.
    static func split(_ fresh: [ThreadRow]) -> (now: [ThreadRow], held: [ThreadRow]) {
        (fresh.filter(breaksThrough), fresh.filter { !breaksThrough($0) })
    }

    /// The held banners after a sync: a thread the app has since found
    /// important gets its banner (once: it leaves the list), one read or
    /// filed meanwhile is dropped, the rest keep waiting.
    static func release(held: [String], unread: [ThreadRow]) -> (announce: [ThreadRow], held: [String]) {
        let byId = Dictionary(unread.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let waiting = held.compactMap { byId[$0] }.filter { !$0.isRead }
        return (waiting.filter(breaksThrough), waiting.filter { !breaksThrough($0) }.map(\.id))
    }

    /// "08:00, 12:00, 17:00" — the hours of "A few times a day", in the
    /// device's own clock format.
    static func hoursLabel(_ hours: [Int], calendar: Calendar = .current) -> String {
        hours.map { hourLabel($0, calendar: calendar) }.joined(separator: ", ")
    }

    /// One hour of the day as the device writes a time.
    static func hourLabel(_ hour: Int, calendar: Calendar = .current) -> String {
        let date = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: Date()) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }
}

/// The system's side of the digest: at most one notification, pending for
/// the next slot or delivered from the last.
enum DigestScheduler {
    /// The request's identifier. One for every digest: the next one takes
    /// the previous one's place instead of stacking under it.
    static let identifier = "digest"
    /// `userInfo`: the ids of the threads the digest counts.
    static let threadIdsKey = "digestThreadIds"

    /// Put `digest` in place of whatever is pending, or take the pending
    /// one back (nil: nothing new, or the digest is off).
    @MainActor
    static func deliver(_ digest: DigestNotification?) async {
        let center = UNUserNotificationCenter.current()
        guard let digest else {
            if pending != nil || !clearedOnce {
                center.removePendingNotificationRequests(withIdentifiers: [identifier])
                clearedOnce = true
            }
            pending = nil
            return
        }
        // The same digest for the same slot as last time is already there:
        // most syncs change nothing in it.
        if pending == digest { return }
        let content = UNMutableNotificationContent()
        content.title = digest.title
        content.body = digest.body
        content.sound = .default
        content.threadIdentifier = identifier
        content.userInfo = [threadIdsKey: digest.threadIds]
        // Seconds-precise, as the reminders are (ReminderScheduler): a
        // calendar trigger rounded to the minute can land in the past.
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, digest.fireAt.timeIntervalSinceNow), repeats: false)
        do {
            // The same identifier: this replaces the pending request.
            try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
            pending = digest
        } catch {
            // No permission yet: tried again after the next sync.
            pending = nil
        }
    }

    /// What `deliver` last put in place, to tell when nothing moved.
    @MainActor private static var pending: DigestNotification?
    /// A fresh process does not know what an earlier one left pending:
    /// the first "nothing" takes it back for certain.
    @MainActor private static var clearedOnce = false
}
