// App-side models: what the views read. The Rust engine's records are
// mapped into these (RustEngine.swift), the mock produces them directly —
// the same seam `data.ts` / `ipc.ts` form on the desktop side.

import Foundation

/// An account's tag colour (synced). Theme maps it to the desktop's five tag tokens.
enum AccountColor: String, CaseIterable, Hashable {
    case sky, lavender, mint, amber, coral
}

/// A connected Google account. `id` is the engine's account id (today the address).
struct MailAccount: Identifiable, Hashable, Sendable {
    let id: String
    let email: String
    let displayName: String
    let color: AccountColor
    let avatarURL: URL?
    let signature: String
    /// Read status is on for this mailbox (docs/specs/read-status.md R8):
    /// off unless the user turned it on, and theirs on every device.
    var readStatus = false
}

/// Jev triage urgency, spam→high.
enum TriageLevel: String, Hashable, Comparable {
    case spam, low, medium, high
    private var rank: Int {
        switch self {
        case .spam: 0
        case .low: 1
        case .medium: 2
        case .high: 3
        }
    }
    static func < (lhs: TriageLevel, rhs: TriageLevel) -> Bool { lhs.rank < rhs.rank }
}

/// What the AI proposes for a new unread email (crates/ffi/src/suggest.rs):
/// one tap accepts it, nothing happens until then.
enum MailSuggestion: Hashable, Sendable {
    case needsReply
    case remind(at: Date)

    /// The chip's words, the desktop's vocabulary.
    var title: String {
        switch self {
        case .needsReply: "Need reply"
        case .remind(let at): "Remind · \(Formatters.reminder(at))"
        }
    }

    var systemImage: String {
        switch self {
        case .needsReply: "arrowshape.turn.up.left"
        case .remind: "clock"
        }
    }
}

/// One thread as the lists show it: the store's row, no bodies. Immutable;
/// a change is a fresh row from the engine.
struct ThreadRow: Identifiable, Hashable, Sendable {
    let id: String
    let accountId: String
    let subject: String
    /// Preview line. For search results this is the highlighted FTS snippet.
    let snippet: String
    let lastMessageAt: Date
    let isRead: Bool
    /// Archived = "done" in this app's vocabulary.
    let isArchived: Bool
    let messageCount: Int
    /// "Priya Nair", "Priya, Me (3)".
    let fromSummary: String
    let lastFromAddress: String
    /// Local-only reminder ("remind me") — hides the row from the inbox until then.
    let scheduledAt: Date?
    /// The reminder is a "remind me if no reply" follow-up.
    let isFollowUp: Bool
    let needsReply: Bool
    /// Gmail star = the app's "pin".
    let isStarred: Bool
    let hasAttachment: Bool
    let priority: TriageLevel?
    /// Local Jev triage labels (Settings-managed), distinct from `labels`.
    let triageLabelIds: [String]
    /// Gmail label ids over the thread (INBOX, STARRED, Label_…).
    let labels: [String]
    /// The AI's proposal for this new email, until accepted or dismissed.
    var suggestion: MailSuggestion? = nil
    /// The bundle this thread belongs to (`BundleItem.id`), if any.
    var bundleId: String? = nil

    /// The proposal, while it still means something: the core drops it when
    /// the user flags the thread, but a row from before that (or a thread
    /// marked done) must not offer it.
    var openSuggestion: MailSuggestion? {
        guard !needsReply, scheduledAt == nil, !isArchived else { return nil }
        return suggestion
    }

    var isConversation: Bool { messageCount > 1 }
    /// The first name in `fromSummary` ("Ana, Me (4)" → "Ana"); nil when
    /// the summary is empty or leads with the user ("Me").
    var leadSenderName: String? {
        let first = (fromSummary.components(separatedBy: ",").first ?? "")
            .replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return first.isEmpty || first == "Me" ? nil : first
    }
    var isDone: Bool { isArchived }
    var isPinned: Bool { isStarred }
}

/// One message of an open thread, with its body when the store has it.
/// `to` holds addresses, the account's own as "me".
struct MessageItem: Identifiable, Hashable, Sendable {
    let id: String
    let fromName: String
    let fromAddress: String
    let to: [String]
    let date: Date
    let snippet: String
    /// Sanitized by the core (scripts, handlers, forms and frames gone;
    /// links and layout kept); still only rendered with scripts off,
    /// under a CSP, remote images blocked (MessageBodyView).
    let bodyHTML: String?
    let bodyText: String?
    let isRead: Bool
    let isMine: Bool
    /// An unsent Gmail draft (DRAFT label): shown under the thread as one,
    /// never replied to or read as part of the conversation.
    var isDraft = false
    /// The Cc line, like `to`: addresses, the account's own as "me". Empty
    /// for mail the store took in before it kept the header, until the
    /// thread is next fetched (opening it does that once).
    var cc: [String] = []
    /// The sender's `List-Unsubscribe` header, raw, when it sent one, and
    /// whether a POST to its https link is enough (RFC 8058 one-click).
    var listUnsubscribe: String?
    var unsubscribeOneClick = false
    /// The Reply-To line, like `to`: where the sender asked replies to go
    /// (a list, a booking system writing from a no-reply address). Empty
    /// when it set none, and for mail stored before the header was kept.
    var replyTo: [String] = []
    /// What became of this message when the user sent it: sent, bounced
    /// or answered (docs/specs/read-status.md). The core works it out
    /// from the thread; nil on anyone else's mail and on a draft.
    var readStatus: ReadStatus?

    /// Where a reply to this message goes when that is not its sender:
    /// the Reply-To addresses that are neither the sender nor the user.
    /// The open message says so under its recipients, before any reply
    /// is started.
    var repliesGoTo: [String] {
        guard !isMine else { return [] }
        let asked = replyTo.filter { $0 != "me" && !$0.isEmpty }
        return asked.contains { EmailAddress.same($0, fromAddress) } ? [] : asked
    }
}

/// One header of a message as it was sent; `id` is its place among them.
struct HeaderLine: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let value: String
}

/// The HTML part of a message as it was sent (the core's `SourceHtml`).
enum OriginalHTML: Hashable, Sendable {
    /// Unsanitized, as the sender wrote it: for the clipboard only. No
    /// view may be handed this string.
    case sent(String)
    /// The message has no HTML part.
    case missing
    /// Over the core's cap (`source::MAX_HTML_BYTES`); nothing was kept.
    case tooLarge
}

/// A message as it was sent (`MailEngine.originalMessage`): its headers in
/// the order they were sent, and its HTML part.
struct OriginalMessage: Hashable, Sendable {
    let headers: [HeaderLine]
    let html: OriginalHTML
}

/// The status of a message the user sent (docs/specs/read-status.md, R1).
/// The core decides it (`heypigeon_core::readstatus`); the shells only
/// show it.
enum ReadState: Hashable, Sendable {
    /// Gmail accepted the message.
    case sent
    /// Its picture was fetched by Apple's mail privacy proxy: delivered to
    /// a device that hides opens. Never shown as opened.
    case hidden
    /// Its picture was fetched by a mail app or Gmail's image proxy.
    case opened
    /// A bounce followed it in its thread.
    case notDelivered
    /// Someone answered in its thread.
    case replied
}

/// One fetch of a tracked message's picture, as the relay reported it.
struct ReadEvent: Hashable, Sendable {
    /// False: delivered to a device that hides opens.
    let opened: Bool
    let at: Date
}

struct ReadStatus: Hashable, Sendable {
    let state: ReadState
    /// When the reply or the bounce arrived, or the newest open or hidden
    /// fetch; nil for `.sent`.
    var at: Date?
    /// Everything the relay reported for the message, newest first,
    /// whatever `state` is; empty for a message that was not tracked.
    var events: [ReadEvent] = []
}

/// One row of Recent Opens: a message the user sent that was opened, as
/// this device's store knows it. Carries nothing of the relay's own
/// bookkeeping.
struct RecentOpenItem: Identifiable, Hashable, Sendable {
    let messageId: String
    let threadId: String
    let accountId: String
    let subject: String
    /// Who the message went to (To, then Cc), each by name where the
    /// header gave one, else by address.
    let recipients: [String]
    /// The newest open.
    let openedAt: Date
    /// How many opens are recorded for it.
    var opens = 1
    var id: String { messageId }
}

/// Recent Opens: its words and the shaping of its rows, in one place for
/// the phone, the iPad and the Mac.
enum RecentOpens {
    static let title = "Recent Opens"
    static let symbol = "eye"

    /// The rows under one heading.
    struct Group: Identifiable, Hashable {
        /// Stable while the list changes: "week", "month", or "2026-10".
        let id: String
        let title: String
        var items: [RecentOpenItem]
    }

    /// The sheet's dates, in the user's language: built once per draw
    /// (a date formatter is expensive to make) and pure — the tests hand
    /// it their own "now", calendar and locale.
    struct Format {
        let now: Date
        let calendar: Calendar
        private let weekday: DateFormatter
        private let clock: DateFormatter
        private let day: DateFormatter
        private let dayYear: DateFormatter
        private let month: DateFormatter
        private let monthYear: DateFormatter

        init(now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) {
            self.now = now
            self.calendar = calendar
            func make(_ template: String?) -> DateFormatter {
                let f = DateFormatter()
                f.calendar = calendar
                f.timeZone = calendar.timeZone
                f.locale = locale
                if let template {
                    f.setLocalizedDateFormatFromTemplate(template)
                } else {
                    f.dateStyle = .none
                    f.timeStyle = .short
                }
                return f
            }
            weekday = make("EEE")
            clock = make(nil)
            day = make("EEEdMMM")
            dayYear = make("EEEdMMMy")
            month = make("LLLL")
            monthYear = make("LLLLy")
        }

        /// Opened less than seven days before `now` (or after it: a clock
        /// that runs ahead is not "last month").
        func isRecent(_ date: Date) -> Bool {
            now.timeIntervalSince(date) < RecentOpens.recentSpan
        }

        private func sameYear(_ date: Date) -> Bool {
            calendar.component(.year, from: date) == calendar.component(.year, from: now)
        }

        /// When it was opened: the weekday and the time within the last
        /// seven days ("Thu 18:59"); before that the weekday, day and
        /// month ("Mon, 9 Nov"), with the year when it is not this one.
        func time(_ date: Date) -> String {
            if isRecent(date) { return "\(weekday.string(from: date)) \(clock.string(from: date))" }
            return (sameYear(date) ? day : dayYear).string(from: date)
        }

        /// The heading a row stands under, and its key.
        func heading(_ date: Date) -> (id: String, title: String) {
            if isRecent(date) { return ("week", "Last 7 days") }
            let parts = calendar.dateComponents([.year, .month], from: date)
            let current = calendar.dateComponents([.year, .month], from: now)
            if parts.year == current.year && parts.month == current.month { return ("month", "Earlier this month") }
            let id = "\(parts.year ?? 0)-\(parts.month ?? 0)"
            return (id, (sameYear(date) ? month : monthYear).string(from: date))
        }
    }

    /// "Last 7 days" is this long, to the second.
    static let recentSpan: TimeInterval = 7 * 86_400

    /// Who opened it: the one recipient there was. With several, nobody
    /// is named — one pixel serves them all, so nobody is known.
    static func who(_ item: RecentOpenItem) -> String {
        switch item.recipients.count {
        case 0: "A recipient"
        case 1: item.recipients[0]
        default: "One of \(item.recipients.count) recipients"
        }
    }

    static func subject(_ item: RecentOpenItem) -> String {
        item.subject.isEmpty ? "(no subject)" : item.subject
    }

    /// The row for VoiceOver, as a sentence.
    static func spoken(_ item: RecentOpenItem, format: Format = Format()) -> String {
        "\(who(item)) opened \(subject(item)), \(format.time(item.openedAt))"
    }

    /// The rows under their headings, in the order given (newest open
    /// first): "Last 7 days", then "Earlier this month", then a heading
    /// for each month before it, named by the month — with its year when
    /// that is not this year. Headings with no rows are left out.
    static func sections(_ items: [RecentOpenItem], format: Format = Format()) -> [Group] {
        var out: [Group] = []
        for item in items {
            let heading = format.heading(item.openedAt)
            if let index = out.firstIndex(where: { $0.id == heading.id }) {
                out[index].items.append(item)
            } else {
                out.append(Group(id: heading.id, title: heading.title, items: [item]))
            }
        }
        return out
    }

    /// What the sheet says when it has no rows: the build cannot do it,
    /// no account has it on, or nothing has been opened.
    static func emptyState(available: Bool, anyAccountOn: Bool) -> (title: String, detail: String) {
        if !available {
            return ("Read status is not available in this build",
                    "This build has no relay, so it cannot tell when mail you send is opened.")
        }
        if !anyAccountOn {
            return ("Read status is off",
                    "Turn it on for an account in Settings › Accounts to see when mail you send from it is opened.")
        }
        return ("No opens yet",
                "Mail you send with read status on is listed here when a recipient's mail app shows that it was opened. Apple Mail hides opens.")
    }

    /// Under the rows: what the list is, and that it has stopped growing
    /// when read status is off everywhere.
    static func footer(anyAccountOn: Bool) -> String {
        let base = "Opens of the last 90 days, at most 100, as this \(Device.name) recorded them. The relay keeps its own record of a message for 30 days; older rows are this \(Device.name)'s memory. Mail delivered to a device that hides opens is not listed."
        return anyAccountOn ? base : base + " Read status is off, so nothing new is added."
    }
}

/// The read-status setting of an account (Settings › Accounts) and the
/// composer's switch: their words.
enum ReadStatusSetting {
    /// The row is in Settings: a build with this sends what it says.
    static let isShown = true
    /// The setting, and the composer's switch for one message.
    static let title = "Read status"
    /// Under the switch when the build has no relay (R10).
    static let unavailable = "Not available in this build"
    /// Under the switch otherwise. Each sentence is checked against what
    /// the app and the relay do (docs/specs/read-status.md, "Privacy
    /// copy"); change the behaviour and this changes with it.
    static let footer = "Adds an invisible picture to mail you send from this account. When a recipient's mail app loads it, a small relay records that the message was opened and when, or that it reached a device that hides opens — never who or where, and never the message itself. The relay keeps this for 30 days. Recipients are not told and cannot agree to it first; in the EU and the UK that can require their consent, and it is yours to obtain. Apple Mail hides opens, and opening your own sent message in Gmail on the web counts as one. On an iPhone or iPad with “New mail (push)” on, the relay also sends a silent push when one of your messages is opened, so the status shows sooner; that push says only that something was opened. Turning this off stops it on this device at once and asks the relay to delete what it holds for this account, now if the app is online and otherwise when it next syncs; your other devices follow when they next sync. Removing the account asks the relay for the same deletion, which also clears read status for mail already sent from your other devices. What a device has already recorded about opened mail stays on that device until the account is removed from it. If the account is removed or signed out before the relay could be reached, what it holds is left to expire within 30 days."
    /// The composer's switch, for the pointer and VoiceOver.
    static let composerOn = "Read status is on for this message"
    static let composerOff = "Read status is off for this message"
}

/// The words and the symbol of a read status: one place, so the phone,
/// the iPad and the Mac say the same thing.
enum ReadStatusText {
    /// "Sent", "Not delivered", "Delivered · opens hidden",
    /// "Opened by Peter 10:42" (one recipient) / "Opened yesterday"
    /// (several: who is not known), "Replied Mon".
    ///
    /// `recipients` is everyone the message went to that the thread knows
    /// of (To and Cc); `names` the thread's people by lowercased address.
    static func line(_ status: ReadStatus, recipients: [String] = [], names: [String: String] = [:],
                     now: Date = Date()) -> String {
        switch status.state {
        case .sent: return "Sent"
        case .notDelivered: return "Not delivered"
        case .hidden: return "Delivered · opens hidden"
        case .opened:
            let time = status.at.map { " \(when($0, now: now))" } ?? ""
            guard recipients.count == 1, let only = recipients.first else { return "Opened\(time)" }
            return "Opened by \(names[only.lowercased()] ?? only)\(time)"
        case .replied: return status.at.map { "Replied \(when($0, now: now))" } ?? "Replied"
        }
    }

    /// The lines under the status of an open message: who could have
    /// opened it when that is not one person, and what the relay reported,
    /// newest first, when that says more than the status line does.
    static func details(_ status: ReadStatus, recipients: [String] = [], now: Date = Date()) -> [String] {
        var lines: [String] = []
        let opens = status.events.filter(\.opened).count
        if status.state == .opened || opens > 0, recipients.count > 1 {
            lines.append("by one of \(recipients.count) recipients")
        }
        // One event that is the status itself needs no second line.
        let told = status.events.count == 1 && (status.state == .opened || status.state == .hidden)
        guard !status.events.isEmpty, !told else { return lines }
        for event in status.events.prefix(maxEvents) {
            let time = Formatters.messageTime(event.at, now: now)
            lines.append(event.opened ? "Opened · \(time)" : "Delivered to a device that hides opens · \(time)")
        }
        let more = status.events.count - maxEvents
        if more > 0 { lines.append("and \(more) earlier") }
        return lines
    }

    /// Events listed under a message before "and N earlier".
    static let maxEvents = 5

    /// The list rows' time, inside a sentence: "Yesterday" loses its
    /// capital, the rest (a time, a weekday, a date) stays as it is.
    static func when(_ date: Date, now: Date = Date()) -> String {
        let text = Formatters.rowTime(date, now: now)
        return text == "Yesterday" ? "yesterday" : text
    }

    static func symbol(_ state: ReadState) -> String {
        switch state {
        case .sent: "checkmark"
        case .hidden: "eye.slash"
        case .opened: "eye"
        case .notDelivered: "exclamationmark.circle"
        case .replied: "arrowshape.turn.up.left"
        }
    }
}

extension ThreadRow {
    /// The row's state in words, for VoiceOver on both apps: unread is
    /// the highlighter and a font weight, the rest bare symbols or a
    /// time. In the app's own words ("Need reply", "Follow up … if no
    /// reply").
    func spokenState(showsDone: Bool) -> String {
        var parts: [String] = []
        if !isRead { parts.append("Unread") }
        if let at = scheduledAt {
            parts.append(isFollowUp ? "Follow up \(Formatters.reminder(at)) if no reply" : "Reminder \(Formatters.reminder(at))")
        }
        if needsReply { parts.append("Need reply") }
        if isPinned { parts.append("Pinned") }
        if isDone && showsDone { parts.append("Done") }
        if hasAttachment { parts.append("Has attachment") }
        return parts.joined(separator: ", ")
    }
}

/// An open thread: its row and every stored message, drafts included.
struct ThreadDetail: Hashable, Sendable {
    let thread: ThreadRow
    let messages: [MessageItem]

    /// Whether any body refers to a `cid:` picture: the thread's parts are
    /// worth listing for the web view even when it has no attachment.
    static func showsInlinePictures(_ messages: [MessageItem]) -> Bool {
        messages.contains { m in m.bodyHTML.map { !InlineImages.references(in: $0).isEmpty } ?? false }
    }

    /// The conversation without its unsent drafts: what replies answer,
    /// what the AI reads.
    var mail: [MessageItem] { messages.filter { !$0.isDraft } }
    var drafts: [MessageItem] { messages.filter(\.isDraft) }

    /// Plain-text transcript, oldest first, "Me" for the user's own
    /// messages: the AI's context for drafting a reply. One shape for the
    /// thread view, the Reply intent and the triage agent.
    var transcript: String { Self.transcript(of: mail) }

    /// Characters a transcript keeps; the newest messages win.
    static let transcriptBudget = 12_000
    /// Characters one message may take in it.
    static let transcriptMessageLimit = 4_000

    /// Each message contributes what its author wrote, not the history
    /// quoted under it (QuotedText.ownText): a long thread used to repeat
    /// every earlier message once per reply, which made the models slow
    /// and pushed the latest message out of their window. When the whole
    /// thread still does not fit `transcriptBudget`, the oldest messages
    /// are counted out at the top instead.
    static func transcript(of messages: [MessageItem]) -> String {
        var kept: [String] = []
        var total = 0
        for m in messages.reversed() {
            var body = QuotedText.ownText(m.bodyText ?? m.snippet)
            if body.count > transcriptMessageLimit { body = String(body.prefix(transcriptMessageLimit)) + " …" }
            let line = "\(m.isMine ? "Me" : m.fromName): \(body)"
            if !kept.isEmpty, total + line.count > transcriptBudget { break }
            kept.append(line)
            total += line.count + 2
        }
        let omitted = messages.count - kept.count
        let out = kept.reversed().joined(separator: "\n\n")
        guard omitted > 0 else { return out }
        return "[\(omitted) earlier message\(omitted == 1 ? "" : "s") omitted]\n\n" + out
    }

    /// The other people in the conversation, in order of first appearance;
    /// nil when only the user wrote (the row's summary is used then).
    var participantNames: String? {
        var seen: [String] = []
        for m in mail where !m.isMine && !seen.contains(m.fromName) { seen.append(m.fromName) }
        return seen.isEmpty ? nil : seen.joined(separator: ", ")
    }

    /// Who the thread's people are, by address (lowercased): a message's
    /// "to" line then reads "to Ana, Ben" where it listed raw addresses.
    /// The first name an address wrote under wins.
    static func knownNames(_ messages: [MessageItem]) -> [String: String] {
        var names: [String: String] = [:]
        for m in messages where !m.fromName.isEmpty {
            let key = m.fromAddress.lowercased()
            if names[key] == nil { names[key] = m.fromName }
        }
        return names
    }

    /// A message's recipients as one line: the name of each address the
    /// thread knows, the address itself (or "me") for the rest.
    static func recipientLine(_ addresses: [String], names: [String: String]) -> String {
        addresses.map { names[$0.lowercased()] ?? $0 }.joined(separator: ", ")
    }

    /// Everyone a message went to, To before Cc, each address once
    /// whatever its case: the "to" line's menu (MessageHeaderLine).
    static func people(to: [String], cc: [String]) -> [String] {
        var seen = Set<String>()
        return (to + cc).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// Long threads fold their middle into one "N earlier" row: the first
    /// message stays, then the last two and any unread run just before
    /// them. Returns the indices folded away (never fewer than two), or nil
    /// when nothing folds.
    static func foldedRange(_ messages: [MessageItem]) -> Range<Int>? {
        let lastIndex = messages.count - 1
        var keepFrom = max(lastIndex - 1, 1)
        while keepFrom > 1 && !messages[keepFrom - 1].isRead { keepFrom -= 1 }
        return keepFrom - 1 >= 2 ? 1..<keepFrom : nil
    }
}

/// RFC 5322-ish address handling for what the core hands over as header
/// text (`"Ana Novak" <ana@acme.test>`, or a bare address).
/// A stored message's or draft's html on its way into a composer.
enum ComposerHTML {
    /// Without its `<style>` blocks (the Mac's editor loads the html into
    /// its own page, where they could restyle the editor or hide text
    /// that is still sent) and without its `cid:` pictures (the picture
    /// itself travels as an ordinary attachment with no Content-ID, so
    /// the html would go out pointing at nothing). And without what the
    /// core's sanitizer left in a received body for this app alone: the
    /// markers where tracking pictures were, and the seal after them
    /// (core/src/sanitize.rs) — a forwarded message would carry both out.
    static func clean(_ html: String) -> String {
        html.replacingOccurrences(of: #"<style\b[^>]*>[\s\S]*?</style\s*>"#, with: "",
                                  options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<img\b[^>]*\bsrc\s*=\s*["']?\s*cid:[^>]*>"#, with: "",
                                  options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: MailDocument.trackerMarker, with: "")
            .replacingOccurrences(of: #"<!--hp-seal:[0-9a-f]*-->"#, with: "", options: .regularExpression)
    }
}

enum EmailAddress {
    /// The address that text still being typed into a recipient field
    /// stands for, nil while it is not one yet ("ana@", a name).
    static func pending(_ text: String) -> String? {
        let a = text.trimmingCharacters(in: CharacterSet(charactersIn: " ,;")).lowercased()
        return isPlausible(a) ? a : nil
    }

    /// The address between the angle brackets, or the trimmed text itself.
    /// The last pair: a display name may hold brackets of its own
    /// (`"Support <alerts@bank.test>" <someone@else.test>`), and the mail
    /// is from the address that follows the name.
    static func address(in header: String) -> String {
        if let open = header.lastIndex(of: "<"), let close = header[open...].firstIndex(of: ">") {
            return String(header[header.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
        }
        return header.trimmingCharacters(in: .whitespaces)
    }

    /// The display name, quotes stripped; the address when there is none.
    static func displayName(in header: String) -> String {
        let name = header.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        return name.isEmpty ? address(in: header) : name
    }

    /// Same mailbox: the addresses compared whole and without case. Not a
    /// substring test — "hana@acme.test" is not "ana@acme.test".
    static func same(_ a: String, _ b: String) -> Bool {
        address(in: a).caseInsensitiveCompare(address(in: b)) == .orderedSame
    }

    /// Good enough to turn typed text into a recipient chip: one "@" with
    /// something before it, a dotted domain after it, no spaces.
    static func isPlausible(_ s: String) -> Bool {
        let parts = s.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !s.contains(where: \.isWhitespace) else { return false }
        let domain = parts[1]
        return domain.contains(".") && !domain.hasPrefix(".") && !domain.hasSuffix(".")
    }
}

/// Bytes a standard base64 string decodes to, from its length alone: the
/// size shown for an attachment without decoding megabytes to count them.
enum Base64 {
    static func decodedLength(_ s: String) -> Int {
        let chars = s.utf8.filter { $0 != UInt8(ascii: "\n") && $0 != UInt8(ascii: "\r") }
        guard !chars.isEmpty else { return 0 }
        let padding = chars.reversed().prefix(2).prefix { $0 == UInt8(ascii: "=") }.count
        return chars.count / 4 * 3 + (chars.count % 4 == 0 ? 0 : max(0, chars.count % 4 - 1)) - padding
    }
}

/// One attachment of a message, as the provider names it; the bytes come
/// on demand through `MailEngine.attachmentFile` and are cached as a file.
struct AttachmentItem: Identifiable, Hashable {
    let threadId: String
    let messageId: String
    let attachmentId: String
    let filename: String
    let mimeType: String
    /// Bytes as the provider reports them; 0 when unknown.
    let size: Int
    /// The part's Content-ID: the HTML body shows it as `cid:` (an inline
    /// picture, a signature logo). Nil for an ordinary attachment.
    var contentId: String? = nil

    var id: String { messageId + "|" + attachmentId }
    var isImage: Bool { mimeType.lowercased().hasPrefix("image/") }
    var isPDF: Bool { mimeType.lowercased() == "application/pdf" || filename.lowercased().hasSuffix(".pdf") }
    /// What the on-device model can look at.
    var isExplainable: Bool { isImage || isPDF }

    var sizeText: String? {
        size > 0 ? ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) : nil
    }
}

/// A user-created Gmail label (system labels map to folders).
struct MailLabelItem: Identifiable, Hashable, Sendable {
    let id: String
    let accountId: String
    let name: String
}

/// One app-local Jev triage category (Settings "Triage" list) — the labels
/// in the bottom pill.
struct TriageLabelItem: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
}

/// What a bundle is about (docs/bundles.md). Decides its icon and which
/// facts the bundle view leads with.
enum BundleCategory: String, CaseIterable, Identifiable, Hashable {
    case trip, shopping, project, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .trip: "Trip"
        case .shopping: "Shopping"
        case .project: "Project"
        case .other: "Other"
        }
    }
    var systemImage: String {
        switch self {
        case .trip: "airplane"
        case .shopping: "bag"
        case .project: "folder"
        case .other: "square.stack"
        }
    }
}

/// One bundle as the Bundles list shows it: the mail about one specific
/// thing (a trip, an order, a project), app-local and synced.
struct BundleItem: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let category: BundleCategory
    /// The user's one line; empty when none.
    let description: String
    let isArchived: Bool
    let createdAt: Date
    /// Threads in the bundle, done ones included.
    let threadCount: Int
    /// Of those, still in the inbox.
    let openCount: Int
    /// Newest message in the bundle; nil when it is empty.
    let lastActivityAt: Date?
    /// Made by the model and not touched by the user yet: it stays on this
    /// device until the user edits it.
    var isAutomatic = false
}

/// What a key fact identifies.
enum BundleFactCategory: String, Hashable {
    case flight, booking, order, invoice, tracking
    var title: String {
        switch self {
        case .flight: "Flight"
        case .booking: "Booking"
        case .order: "Order"
        case .invoice: "Invoice"
        case .tracking: "Tracking"
        }
    }
    var systemImage: String {
        switch self {
        case .flight: "airplane"
        case .booking: "ticket"
        case .order: "bag"
        case .invoice: "doc.text"
        case .tracking: "shippingbox"
        }
    }
}

/// One key fact in the bundle view: an identifier found in the bundle's
/// mail and the email it came from (tapping it opens that email).
struct BundleFactItem: Identifiable, Hashable {
    let category: BundleFactCategory
    /// As found, upper-cased: `AT1323`, `112-334`.
    let value: String
    let threadId: String
    let at: Date
    /// For a tracking number: the tracking link its email carries.
    var url: URL? = nil
    var id: String { "\(category.rawValue):\(value)" }
}

/// A web address taken from mail, before the app shows where it leads or
/// opens it (the parcel card, a bundle's Info page).
enum MailLink {
    /// The address as a URL, or nil when it is not one the app may name
    /// by its host: http or https only, a host, and no user or password
    /// before it — `https://dhl.com@evil.example/`, and what
    /// `URL(string:)` makes of `https://dhl.com\@evil.example/` (it
    /// escapes the backslash, and the host is `evil.example`). With
    /// `host`, the URL's own host must be that one: what the core read
    /// off the text and what the system will open are then the same by
    /// construction, whatever either parser does with an odd address.
    static func url(_ string: String, host: String? = nil) -> URL? {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.user() == nil, url.password() == nil,
              let real = self.host(of: url) else { return nil }
        if let host, real != host.lowercased() { return nil }
        return url
    }

    /// The host a URL leads to, lower-cased; nil when it has none.
    static func host(of url: URL) -> String? {
        guard let host = url.host()?.lowercased(), !host.isEmpty else { return nil }
        return host
    }
}

/// A tracking link found in a bundle's mail ("Track your parcel").
struct BundleLinkItem: Identifiable, Hashable {
    let url: URL
    /// `track.dpd.example`, for the row: the URL's own host
    /// (`MailLink.host(of:)`), not a second reading of the address.
    let host: String
    let threadId: String
    /// The email's subject: which order the link tracks.
    var subject = ""
    var id: URL { url }
}

/// How far along a parcel is, as its mail says. Unknown is nil on the
/// parcel: nothing is guessed (docs/specs/parcel-card.md R3).
enum ParcelProgress: String, Hashable, Sendable {
    case shipped, outForDelivery, delivered
}

/// One parcel on the inbox's card (docs/specs/parcel-card.md): a shipment
/// of an active bundle, with what its mail says about it. The core works
/// it out (`Engine.trackingOverview`); `progress`, `expectedDay` and
/// `title` are nil when no email states them.
struct ParcelItem: Identifiable, Hashable, Sendable {
    /// The same on every device (`number:<a digest of the tracking or
    /// order number>` or `thread:<thread id>`): what a dismissal names.
    /// Opaque here; the core makes it (`parcels::number_id`).
    let id: String
    let bundleId: String
    /// The newest email about it, and the account that email is in.
    let threadId: String
    let accountId: String
    /// That email's tracking link: what Track parcel opens.
    let url: URL
    /// The host the link leads to: `track.dhl.com`. The URL's own host
    /// (`MailLink.url(_:host:)` in `RustEngine`), a name and never an IP
    /// address: the row and VoiceOver say it wherever Track parcel is.
    let host: String
    /// That email's subject, sender and time.
    var subject = ""
    var sender = ""
    let at: Date
    var progress: ParcelProgress? = nil
    /// The day it is expected, a calendar date as the shop wrote it:
    /// `2026-11-20`.
    var expectedDay: String? = nil
    /// What is in it, from the shop's markup.
    var title: String? = nil
}

/// The model's brief on a bundle: where things stand and what is left for
/// the user to do. `status` carries **bold** key facts (SummaryMarkup).
struct BundleBrief: Hashable {
    let status: String
    let actions: [String]
}

/// Everything the bundle view shows.
struct BundleContents: Hashable {
    let bundle: BundleItem
    let facts: [BundleFactItem]
    /// Tracking links from the bundle's mail, newest first.
    var links: [BundleLinkItem] = []
    /// Newest first, done ones included — a bundle is a reference, not a
    /// to-do list.
    let threads: [ThreadRow]

    var open: [ThreadRow] { threads.filter { !$0.isDone } }
    var done: [ThreadRow] { threads.filter(\.isDone) }
}

/// An account's connection and sync health, for Settings and the sidebar.
struct AccountState: Identifiable, Hashable {
    let id: String
    let isConnected: Bool
    /// pending | ok | unavailable | auth_expired | error
    let syncState: String
    let syncDetail: String?
    let lastSyncAt: Date?
}

/// Engine-side view of the push relay: registered or not, and when each
/// account's Gmail watch lease runs out unless renewed (the engine renews
/// on every sync once less than 6 days remain).
struct PushState: Hashable {
    let enabled: Bool
    let relayURL: String?
    let topic: String?
    let accounts: [PushAccountState]
}

/// One account's Gmail watch lease at the relay.
struct PushAccountState: Identifiable, Hashable {
    let id: String
    let watchExpiresAt: Date?
}

/// Which AI provider answers (`providerId`: "apple" on device,
/// "apple-cloud" for Apple's Private Cloud Compute, "openai", "anthropic"
/// or "gemini" with a key),
/// which one is preferred, what this device has, and who is next when the
/// preferred one cannot answer.
struct AIStatus: Hashable {
    let configured: Bool
    let providerId: String?
    /// The selected model of the preferred keyed provider (synced).
    let model: String?
    var preferredProviderId = "openai"
    var onDeviceAvailable = false
    var openaiConfigured = false
    /// Keyed providers with a key on this device ("openai", "anthropic", "gemini").
    var keyedProviderIds: [String] = []
    /// Shell backends registered on this device, in registration order.
    var availableProviderIds: [String] = []
    /// `pref:ai.fallback`: on device → Apple's cloud → the keyed providers unless changed.
    var fallbackOrder: [String] = AIProvider.defaultFallback.map(\.rawValue)

    var answersOnDevice: Bool { providerId == AIProvider.apple.rawValue }
    var answersInAppleCloud: Bool { providerId == AIProvider.appleCloud.rawValue }
    func isAvailable(_ p: AIProvider) -> Bool {
        p.takesKey ? hasKey(p) : availableProviderIds.contains(p.rawValue)
    }
    /// A key for this provider is stored on this device.
    func hasKey(_ p: AIProvider) -> Bool {
        keyedProviderIds.contains(p.rawValue) || (p == .openai && openaiConfigured)
    }
}

/// A writing call refused: the provider that would answer is no longer the
/// one the user was shown (the core's `EngineError::ProviderChanged`).
/// Nothing was sent. The words are for the user; showing them redraws the
/// privacy line with who answers now.
struct AIProviderChanged: LocalizedError, Equatable {
    var errorDescription: String? {
        "The AI provider changed, so this request was not sent. Check where it goes now, then try again."
    }
}

/// The AI providers by their synced ids: Apple on device, Apple's Private
/// Cloud Compute, and the three the user brings an API key for — ChatGPT
/// (OpenAI), Claude (Anthropic), Gemini (Google), which the Rust core
/// calls. Third-party packages registered in `ModelProviderRegistry`
/// arrive as `.other(id)`.
enum AIProvider: Hashable, Identifiable {
    case apple, appleCloud, openai, anthropic, gemini
    case other(String)

    init(rawValue: String) {
        switch rawValue {
        case "apple": self = .apple
        case "apple-cloud": self = .appleCloud
        case "openai": self = .openai
        case "anthropic": self = .anthropic
        case "gemini": self = .gemini
        default: self = .other(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .apple: "apple"
        case .appleCloud: "apple-cloud"
        case .openai: "openai"
        case .anthropic: "anthropic"
        case .gemini: "gemini"
        case .other(let id): id
        }
    }

    var id: String { rawValue }
    var title: String {
        switch self {
        case .apple: "Apple Intelligence · on this \(Device.name)"
        case .appleCloud: "Apple Intelligence · Apple's cloud"
        case .openai: "ChatGPT (OpenAI)"
        case .anthropic: "Claude (Anthropic)"
        case .gemini: "Gemini (Google)"
        case .other(let id): id.capitalized
        }
    }

    /// The short name in sentences ("Paste your Claude key").
    var shortName: String {
        switch self {
        case .apple, .appleCloud: "Apple Intelligence"
        case .openai: "ChatGPT"
        case .anthropic: "Claude"
        case .gemini: "Gemini"
        case .other(let id): id.capitalized
        }
    }

    /// Answers with an API key the user pastes (tokens only, no sign-in).
    var takesKey: Bool { Self.keyed.contains(self) }

    /// What the key looks like, for the empty field.
    var keyPlaceholder: String {
        switch self {
        case .openai: "sk-…"
        case .anthropic: "sk-ant-…"
        case .gemini: "AIza…"
        default: "API key"
        }
    }

    /// The providers that take a key, in the engine's fallback order.
    static let keyed: [AIProvider] = [.openai, .anthropic, .gemini]
    /// Who answers when the preferred provider cannot, least data leaving
    /// the device first.
    static let defaultFallback: [AIProvider] = [.apple, .appleCloud] + keyed
    static let allCases: [AIProvider] = defaultFallback
}

/// The triage classifiers by their synced ids: the two Apple models, the
/// keyed AI providers (with the same key as Settings › AI), and Jev.
enum TriageClassifier: String, CaseIterable, Identifiable {
    case apple, appleCloud = "apple-cloud", openai, anthropic, gemini, jev
    var id: String { rawValue }
    var title: String {
        switch self {
        case .jev: "Jev"
        default: AIProvider(rawValue: rawValue).title
        }
    }

    /// The AI provider this classifier is, when it is one (all but Jev).
    var aiProvider: AIProvider? { self == .jev ? nil : AIProvider(rawValue: rawValue) }
}

/// A model of a keyed provider, as the Settings picker offers it.
struct AIModel: Identifiable, Hashable {
    let id: String
    let label: String
}

/// Who classifies new mail (an Apple model, a keyed provider or Jev), whether auto-triage
/// is on, and what this device can run.
struct TriageStatus: Hashable {
    let configured: Bool
    let enabled: Bool
    let lastError: String?
    var classifierId = TriageClassifier.jev.rawValue
    var onDeviceAvailable = false
    var jevConfigured = false
    /// Classifiers this device can run ("apple", "apple-cloud", the keyed
    /// providers with a key, "jev").
    var availableClassifierIds: [String] = []

    func isAvailable(_ c: TriageClassifier) -> Bool { availableClassifierIds.contains(c.rawValue) }
}

/// The engine's shipped system prompts (crates/ffi/src/settings.rs).
struct AIPrompts: Hashable {
    let summary: String
    let threadSummary: String
    let draftReply: String
    let edit: String
    /// The proofread, write-from-a-brief and translate instructions.
    var proofread = ""
    var write = ""
    var translate = ""
}

/// Who is writing to whom, for the writing assistant (crates/ffi
/// `AiWriteContext`): the model writes as the sender, addresses the
/// recipients and keeps to the conversation's language. Every field is
/// optional; the composer sends what it knows.
struct AIWriteContext: Hashable {
    var senderName: String?
    var senderEmail: String?
    /// To and Cc — names when the composer knows them, else addresses.
    var recipients: [String] = []
    var subject: String?
}

/// One model provider as Settings lists it: the engine's id, the row
/// title, and whether this device can run it (with the reason when not).
struct AIProviderInfo: Identifiable, Hashable {
    let id: String
    let title: String
    let modelLabel: String
    let leavesDevice: Bool
    let available: Bool
    let unavailableReason: String?
}

/// What the root list shows. The folder set mirrors the desktop sidebar.
enum MailView: Hashable, Sendable {
    case inbox, scheduled, needReply, starred, drafts, sent, archive, all, spam, trash
    case label(id: String, name: String)

    var title: String {
        switch self {
        case .inbox: "Inbox"
        case .scheduled: "Remind me"
        case .needReply: "Need reply"
        // Gmail's star is this app's pin: the action is Pin, the list's
        // group is Pinned, and so is the folder (it read "Starred").
        case .starred: "Pinned"
        case .drafts: "Drafts"
        case .sent: "Sent"
        case .archive: "Archive"
        case .all: "All emails"
        case .spam: "Spam"
        case .trash: "Trash"
        case .label(_, let name): name
        }
    }

    var systemImage: String {
        switch self {
        case .inbox: "tray"
        case .scheduled: "clock"
        case .needReply: "arrowshape.turn.up.left"
        case .starred: "pin"
        case .drafts: "doc"
        case .sent: "paperplane"
        case .archive: "checkmark.square"
        case .all: "envelope.open"
        case .spam: "xmark.bin"
        case .trash: "trash"
        case .label: "tag"
        }
    }

    /// Key in the engine's unread-count map.
    var countKey: String {
        switch self {
        case .inbox: "inbox"
        case .scheduled: "scheduled"
        case .needReply: "needreply"
        case .starred: "starred"
        case .drafts: "drafts"
        case .sent: "sent"
        case .archive: "archive"
        case .all: "all"
        case .spam: "spam"
        case .trash: "trash"
        case .label(let id, _): "label:\(id)"
        }
    }

    /// Views where "done" removes the row from what is shown.
    var archivesOut: Bool {
        switch self {
        case .inbox, .starred, .label, .scheduled, .needReply: true
        default: false
        }
    }

    /// Views the engine pages by `before` (keyset on `lastMessageAt`).
    /// Scheduled and Need reply are bounded lists that come back whole, so
    /// there is never a next page to ask for.
    var isPaged: Bool {
        switch self {
        case .scheduled, .needReply: false
        default: true
        }
    }

    /// Sidebar folders in the desktop's order (Scheduled and Need reply are tabs).
    static let folders: [MailView] = [
        .starred, .sent, .drafts, .archive, .all, .spam, .trash,
    ]
}

/// A person the Search tab filters on (From / To): `address` goes into the
/// query, `name` is what the filter button shows.
struct SearchPerson: Hashable, Codable {
    let name: String
    let address: String
}

/// A From / To picker entry: the person and the account they last wrote to.
struct PersonSuggestion: Identifiable {
    let person: SearchPerson
    let accountId: String
    var id: String { person.address }
}

/// The Search tab's filter buttons. They compose into the core's operators
/// (core/src/search.rs: from:, to:, is:unread, account:) so the field only
/// holds the words the user typed.
struct SearchFilters: Hashable, Codable {
    var from: SearchPerson?
    var to: SearchPerson?
    var unreadOnly = false
    var accountId: String?

    var isEmpty: Bool { from == nil && to == nil && !unreadOnly && accountId == nil }

    var operators: [String] {
        var ops: [String] = []
        if let from { ops.append("from:\(from.address)") }
        if let to { ops.append("to:\(to.address)") }
        if unreadOnly { ops.append("is:unread") }
        if let accountId { ops.append("account:\(accountId)") }
        return ops
    }
}

/// One entry of the Search tab's "Recent" list (kept on this device).
struct RecentSearch: Hashable, Codable, Identifiable {
    var text: String
    var filters: SearchFilters
    var id: RecentSearch { self }
}

/// The places a list shows — the desktop rail: Inbox · Scheduled · Need
/// reply · Search. The first three are the phone's tab bar; Search is the
/// field pulled down over a list there, and a sidebar row on the iPad.
enum MainTab: Hashable {
    case inbox, scheduled, needReply, search
    var title: String {
        switch self {
        case .inbox: "Inbox"
        case .scheduled: "Remind me"
        case .needReply: "Need reply"
        case .search: "Search"
        }
    }
    var systemImage: String {
        switch self {
        case .inbox: "tray"
        case .scheduled: "clock"
        case .needReply: "arrowshape.turn.up.left"
        case .search: "magnifyingglass"
        }
    }
}

/// The row actions a swipe tier can be set to (Settings "Swipe actions" —
/// the desktop's "Hover actions", same keys). Mark done lives on the long
/// right swipe by default, like the desktop's always-present checkbox.
enum RowAction: String, CaseIterable, Identifiable, Hashable {
    case done, delete, remind, needReply = "needreply", pin, read = "unread"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .done: "Mark done"
        case .delete: "Delete"
        case .remind: "Remind me"
        case .needReply: "Need reply"
        case .pin: "Pin"
        case .read: "Read / unread"
        }
    }
    var systemImage: String {
        switch self {
        case .done: "checkmark"
        case .delete: "trash"
        case .remind: "clock"
        case .needReply: "arrowshape.turn.up.left"
        case .pin: "pin"
        case .read: "envelope.open"
        }
    }
}

/// A file attached in the composer (or a loaded draft), as base64.
struct DraftAttachment: Hashable, Identifiable {
    var id: String { filename + "\(size)" }
    let filename: String
    let mimeType: String
    let size: Int
    /// Standard base64 content.
    let dataBase64: String
}

/// Everything the composer edits and the outbox sends; also the Gmail
/// draft it is saved as. Built by the composer, Siri, the share sheet and
/// mailto: links alike.
struct SendDraft: Hashable {
    var to: [String] = []
    var cc: [String] = []
    var bcc: [String] = []
    var subject: String = ""
    var bodyText: String = ""
    /// Rich body when formatting was applied — the MIME html part.
    var bodyHTML: String?
    /// The editor's attributed body as it was sent, so a send that is undone
    /// reopens the composer with its formatting intact. Never serialized.
    var bodyRich: AttributedString?
    var attachments: [DraftAttachment] = []
    var replyToThreadId: String?
    /// Account that received the thread (replies go out from it).
    var fromAccountId: String?
    /// A "Send mail as" address of that account to send from instead of
    /// its own (Gmail's aliases); nil sends from the account's default.
    var fromAddress: String?
    /// Plain-text transcript of the thread being replied to (AI context).
    var history: String?
    /// The composer's id: its Gmail draft is saved and deleted under it.
    var draftKey = UUID().uuidString
    /// A Gmail draft was saved for it (a send or a discard deletes it).
    var draftSaved = false
    /// A reply that goes where the message's Reply-To says and not to its
    /// sender. The sender chose that address, so the composer shows it as
    /// an address, never under a name the thread knows (the Mac opens the
    /// fields): a reply must not be sent somewhere the user did not see.
    var repliesElsewhere = false
    /// The "Read status" choice for this one message
    /// (docs/specs/read-status.md R15). nil until a composer has shown its
    /// switch: the composer starts it on and writes the user's choice
    /// here. Mail that never passes a composer — an unsubscribe request,
    /// an invitation's answer, a saved draft a Shortcut sends — keeps nil
    /// and is not tracked: the user never saw a switch for it
    /// (`AppModel.tracksOpens`).
    var trackOpens: Bool?
    /// Bumped when something other than the composer changed the open
    /// draft (Siri's "update draft"); the composer adopts the new fields.
    var externalRevision = 0

    /// A forward of one message: the subject with one "Fwd:", the message
    /// quoted under a header (Gmail's: From, Date, Subject, To), recipients
    /// left to the user. The signature goes over the quote: the composer
    /// adds one only to an empty body, so a forward never had it.
    /// `AppModel.forwardDraft` adds the message's files.
    static func forward(of m: MessageItem, in thread: ThreadRow, signature: String = "") -> SendDraft {
        var d = SendDraft()
        d.subject = thread.subject.lowercased().hasPrefix("fwd:") ? thread.subject : "Fwd: \(thread.subject)"
        var header = "From: \(m.fromName) <\(m.fromAddress)>\nDate: \(Formatters.fullDate(m.date))\nSubject: \(thread.subject)"
        let to = m.to.filter { $0 != "me" && !$0.isEmpty }
        if !to.isEmpty { header += "\nTo: \(to.joined(separator: ", "))" }
        d.bodyText = "\n\n" + (signature.isEmpty ? "" : "\(signature)\n\n")
            + "---------- Forwarded message ----------\n\(header)\n\n\(m.bodyText ?? m.snippet)"
        d.fromAccountId = thread.accountId
        return d
    }

    /// A reply to one message of a thread: to its sender (or, for a message
    /// of ours, its recipients), everyone else in Cc for Reply all, the
    /// subject with one "Re:", from the thread's account. The thread view
    /// and the Siri Reply intent build the same draft. `mine` is the
    /// account's other addresses, lowercased ("Send mail as" aliases):
    /// mail sent from one is the user's own, and none of them is a
    /// recipient of the reply.
    static func reply(to m: MessageItem, in thread: ThreadRow, all: Bool, history: String?,
                      mine: Set<String> = []) -> SendDraft {
        var d = SendDraft()
        func others(_ list: [String]) -> [String] {
            list.filter { $0 != "me" && !$0.isEmpty && !mine.contains($0.lowercased()) }
        }
        // Mail that came to an alias is answered from it, and a follow-up
        // to one's own alias-sent message goes out from it again — as
        // Gmail does; the composer's From shows it.
        func alias(_ a: String) -> Bool { mine.contains(a.lowercased()) && !EmailAddress.same(a, thread.accountId) }
        if alias(m.fromAddress) {
            d.fromAddress = m.fromAddress
        } else if !m.isMine {
            d.fromAddress = (m.to + m.cc).first(where: alias)
        }
        if m.isMine || mine.contains(m.fromAddress.lowercased()) {
            // A reply to one's own message goes where that one went.
            d.to = others(m.to)
            if all { d.cc = others(m.cc) }
        } else {
            // Where the sender asked for replies, when it did: the From of
            // a list or a booking system is often a no-reply address.
            let asked = others(m.replyTo)
            d.to = asked.isEmpty ? [m.fromAddress] : asked
            d.repliesElsewhere = !asked.isEmpty && !asked.contains { EmailAddress.same($0, m.fromAddress) }
            // Reply all: everyone else the message went to, To and Cc
            // alike (the Cc line used to be dropped: the store did not
            // keep it), each once, the sender not again.
            if all {
                var seen = Set(d.to.map { $0.lowercased() } + [m.fromAddress.lowercased()])
                d.cc = (others(m.to) + others(m.cc)).filter { seen.insert($0.lowercased()).inserted }
            }
        }
        d.subject = thread.subject.lowercased().hasPrefix("re:") ? thread.subject : "Re: \(thread.subject)"
        d.replyToThreadId = thread.id
        d.fromAccountId = thread.accountId
        d.history = history
        return d
    }
}

/// The composer's draft key identifies the sheet that edits it
/// (`.sheet(item:)` on both platforms).
extension SendDraft: Identifiable {
    var id: String { draftKey }
}

/// Optimistic changes queued for Gmail — same set as the desktop IPC.
enum MailAction: Hashable {
    case archive(threadId: String)
    case unarchive(threadId: String)
    case markRead(threadId: String, read: Bool)
    case trash(threadId: String)
    case star(threadId: String, starred: Bool)
    case modifyLabel(threadId: String, labelId: String, add: Bool)
    /// Out of Trash, back into the inbox.
    case untrash(threadId: String)
    /// To Spam, or ("Not spam") back into the inbox.
    case markSpam(threadId: String, spam: Bool)
    case send(SendDraft)
    case saveDraft(SendDraft)
    case deleteDraft(key: String)
}

/// An address an account may send from (`MailEngine.sendAliases`).
struct SendAlias: Identifiable, Hashable, Sendable, Codable {
    let email: String
    /// The name it sends under; empty when Gmail has none for it.
    let name: String
    let isDefault: Bool
    var id: String { email }
}

/// One suggestion for a recipient field (`MailEngine.searchContacts`).
struct ContactMatch: Identifiable, Hashable, Sendable {
    let name: String
    let email: String
    var id: String { email.lowercased() }
}

/// The consent URL the engine built and the scheme its redirect comes back on.
struct OAuthStart: Hashable {
    let url: URL
    let callbackScheme: String
}

/// The background analysis pass (auto-triage): of the emails this pass
/// found to classify, how many are done, and whether a round is working
/// now. A pass spans sync rounds; `total == 0` means nothing to analyze.
struct AnalysisProgress: Hashable, Sendable {
    var done = 0
    var total = 0
    var isRunning = false

    static let idle = AnalysisProgress()

    /// Below this a pass is new mail trickling in, finished before a bar
    /// could be read; the inbox only shows passes at least this big.
    static let visibleFrom = 5
    /// A pass worth following from other apps (the Live Activity): what
    /// "Reanalyze all emails" or a first triage of the mailbox starts.
    static let liveActivityFrom = 20

    var isActive: Bool { total > 0 }
    var remaining: Int { max(total - done, 0) }
    var fraction: Double { total > 0 ? min(Double(done) / Double(total), 1) : 0 }
    var isVisible: Bool { total >= Self.visibleFrom }
}

/// The store's synchronous, local reads that may run off the main actor
/// (`MailEngine.readInBackground`): what a list reload, the badge, the
/// widgets and the Spotlight refresh read together. The main-actor engine
/// offers the same reads, one call at a time.
protocol StoreReader: Sendable {
    func accounts() throws -> [MailAccount]
    func labels() throws -> [MailLabelItem]
    func bundles() throws -> [BundleItem]
    /// The inbox card's parcels, every account's, in the card's order
    /// (docs/specs/parcel-card.md). Local: read from mail already here.
    func parcels() throws -> [ParcelItem]
    func unreadCounts(accountId: String?) throws -> [String: Int]
    func threads(in view: MailView, accountId: String?, before: Date?, limit: Int) throws -> [ThreadRow]
    func threadRow(id: String) throws -> ThreadRow?
    func threadLocal(id: String) throws -> ThreadDetail?
    /// Recent Opens: the user's sent messages opened in the last 90 days,
    /// newest open first, 100 at most; one account's, or all. Local.
    func recentOpens(accountId: String?) throws -> [RecentOpenItem]
}

extension MailEngine {
    /// Nothing waits in an engine that keeps no outbox (the sample inbox).
    func pendingChanges() -> Int { 0 }
    func failedChanges() -> Int { 0 }
    func outbox() async -> [QueuedChange] { [] }
    func retryOutbox(id: Int64) async throws {}
    func discardOutbox(id: Int64) async throws {}
}

/// One change in the engine's outbox (`MailEngine.outbox`).
struct QueuedChange: Identifiable, Hashable, Sendable {
    let id: Int64
    let accountId: String
    /// "send", "draft", "archive", "label"… (the core's words).
    let kind: String
    /// What it is about: a send's recipient and subject, a thread's subject.
    let summary: String
    let attempts: Int
    /// Gmail refused it until the engine stopped retrying.
    let failed: Bool
    let lastError: String?

    /// The kind in the app's words.
    var title: String {
        switch kind {
        case "send": "Send"
        case "draft": "Save draft"
        case "delete_draft": "Delete draft"
        case "archive": "Mark done"
        case "unarchive": "Mark not done"
        case "read": "Read / unread"
        case "trash": "Delete"
        case "untrash": "Move to inbox"
        case "star": "Pin"
        case "label": "Label"
        case "spam": "Spam"
        default: kind.capitalized
        }
    }
}

/// `StoreReader` over the main-actor engine itself: the reads a synchronous
/// reload makes on the main actor, and the mock's `readInBackground`, which
/// runs in place. Only ever used on the main actor, which `assumeIsolated`
/// checks.
struct MainActorStoreReader: StoreReader, @unchecked Sendable {
    let engine: any MailEngine

    func accounts() throws -> [MailAccount] { try MainActor.assumeIsolated { try engine.accounts() } }
    func labels() throws -> [MailLabelItem] { try MainActor.assumeIsolated { try engine.labels() } }
    func bundles() throws -> [BundleItem] { try MainActor.assumeIsolated { try engine.bundles() } }
    func parcels() throws -> [ParcelItem] { try MainActor.assumeIsolated { try engine.parcels() } }
    func unreadCounts(accountId: String?) throws -> [String: Int] {
        try MainActor.assumeIsolated { try engine.unreadCounts(accountId: accountId) }
    }
    func threads(in view: MailView, accountId: String?, before: Date?, limit: Int) throws -> [ThreadRow] {
        try MainActor.assumeIsolated { try engine.threads(in: view, accountId: accountId, before: before, limit: limit) }
    }
    func threadRow(id: String) throws -> ThreadRow? { try MainActor.assumeIsolated { try engine.threadRow(id: id) } }
    func threadLocal(id: String) throws -> ThreadDetail? { try MainActor.assumeIsolated { try engine.threadLocal(id: id) } }
    func recentOpens(accountId: String?) throws -> [RecentOpenItem] {
        try MainActor.assumeIsolated { try engine.recentOpens(accountId: accountId) }
    }
}

/// The engine the app talks to. Reads are synchronous and local; anything
/// that can touch the network is async.
@MainActor
protocol MailEngine: AnyObject {
    var onThreadsUpdated: (() -> Void)? { get set }
    var onAccountDisconnected: ((String) -> Void)? { get set }
    /// A sync round applied settings written on another device: account
    /// name/colour/signature, triage labels, prefs, the AI model or the
    /// triage switch. Re-read them. Never fires for this device's own
    /// edits, so it cannot race the optimistic UI.
    var onPrefsUpdated: (() -> Void)? { get set }
    /// The analysis pass moved (a round started, an email was classified,
    /// the pass paused or ended). Fires per email: not a reload.
    var onAnalysisProgress: ((AnalysisProgress) -> Void)? { get set }

    func accounts() throws -> [MailAccount]
    func accountStates() throws -> [AccountState]
    func labels() throws -> [MailLabelItem]
    func triageLabels() throws -> [TriageLabelItem]
    func unreadCounts(accountId: String?) throws -> [String: Int]
    /// Newest first; `before` is the previous page's last `lastMessageAt`.
    /// `.scheduled` and `.needReply` are not paged (`MailView.isPaged`):
    /// the whole list comes back, whatever `before` and `limit` say.
    func threads(in view: MailView, accountId: String?, before: Date?, limit: Int) throws -> [ThreadRow]
    func search(_ query: String, limit: Int) throws -> [ThreadRow]
    /// `search` off the main thread, for the words typed in the field: a
    /// short word ranks nearly every message and froze the keyboard when
    /// it ran on the main actor. No results on an error.
    func searchInBackground(_ query: String, limit: Int) async -> [ThreadRow]
    /// Run `read` off the main actor against the same store: one pass of
    /// synchronous reads (`StoreReader`) that lands as one value. The list's
    /// reload, the counts behind the badge and the widgets, and the Spotlight
    /// refresh go through here, so the main thread only draws (each used to
    /// run a dozen queries on it). The mock answers in memory and runs
    /// `read` in place.
    func readInBackground<T: Sendable>(_ read: @escaping @Sendable (any StoreReader) throws -> T) async throws -> T
    func thread(id: String) async throws -> ThreadDetail?
    /// The thread with whatever messages the store already holds — bodies
    /// only when it was opened before. No network: what the Spotlight index
    /// and the message entities read.
    func threadLocal(id: String) throws -> ThreadDetail?
    /// The thread's saved Gmail draft, ready for the composer (keyed so its
    /// saves update that draft). Nil when the thread holds none.
    func draft(threadId: String) async throws -> SendDraft?
    /// One thread's row from the store (no network), whatever list it is in.
    func threadRow(id: String) throws -> ThreadRow?
    /// The thread's attachments (filename, type, size): one network read,
    /// asked for when a message with a paperclip is on screen.
    func attachments(threadId: String) async throws -> [AttachmentItem]
    /// The attachment's bytes as a cached file, fetched once. Never called
    /// without the user tapping (or the on-device triage hook asking),
    /// except for the inline pictures a body shows as `cid:`: those are
    /// part of the message, from Gmail, not a remote image.
    func attachmentFile(_ attachment: AttachmentItem) async throws -> URL
    /// One message as it was sent (docs/specs/message-advanced.md): every
    /// header and its HTML part untouched, asked from Gmail now — one
    /// request, never stored. Only on the user's own ask (the Advanced
    /// menu); the HTML is for the clipboard and is never shown.
    func originalMessage(threadId: String, messageId: String) async throws -> OriginalMessage

    func perform(_ action: MailAction, accountId: String) async throws
    /// How many changes (done, read, a label, a send) are still waiting to
    /// reach Gmail: the Mac's toolbar says so while there is no network.
    func pendingChanges() -> Int
    /// How many of them Gmail refused until the engine stopped retrying.
    func failedChanges() -> Int
    /// The outbox, oldest first: what waits, and what is stuck and why.
    func outbox() async -> [QueuedChange]
    /// Clear a stuck change's failures and send it again now.
    func retryOutbox(id: Int64) async throws
    /// Remove a change from the outbox without sending it.
    func discardOutbox(id: Int64) async throws

    // Gmail labels: made, renamed and deleted in the account itself.
    func createLabel(accountId: String, name: String) async throws -> MailLabelItem
    func renameLabel(_ label: MailLabelItem, to name: String) async throws
    func deleteLabel(_ label: MailLabelItem) async throws
    /// Ask Gmail itself for threads matching `query` (its own search
    /// syntax), one account or all: mail the store has not downloaded yet
    /// is found too. The rows land in the store; bodies are not fetched.
    func searchRemote(_ query: String, accountId: String?, limit: Int) async throws -> [ThreadRow]
    /// The addresses the account may send from: its own and its verified
    /// "Send mail as" aliases.
    func sendAliases(accountId: String) async throws -> [SendAlias]
    /// People for a recipient field: who the stored mail was exchanged
    /// with, then the account's Google contacts. Empty on an error.
    func searchContacts(_ query: String, limit: Int) async -> [ContactMatch]
    func setReminder(threadId: String, at date: Date?, onlyIfNoReply: Bool) throws
    func setNeedsReply(threadId: String, _ value: Bool) throws
    /// Drop the AI's proposal without acting on it. Accepting needs no call
    /// of its own: setting the flag or the reminder drops it in the core.
    func dismissSuggestion(threadId: String) throws
    func setManualTriageLabels(threadId: String, ids: [String]) throws

    func updateAccount(id: String, displayName: String?, color: AccountColor?, signature: String?) throws
    /// Recent Opens, read from the local store (`StoreReader.recentOpens`).
    func recentOpens(accountId: String?) throws -> [RecentOpenItem]
    /// The relay this build was made with ("" for none), told to the
    /// engine at launch. Read status needs one; push registers with it.
    func configureRelay(url: String) throws
    /// Whether read status can be turned on here: the build has a relay.
    func readStatusAvailable() -> Bool
    /// One mailbox's read-status switch. Stored on the account and synced
    /// to the user's other devices; throws when turned on without a relay.
    /// Async: the engine writes the setting and returns, and on its own
    /// runtime pushes it to the other devices and — turned off — asks the
    /// relay to delete the mailbox's records, without waiting for a sync.
    func setReadStatus(accountId: String, enabled: Bool) async throws
    /// Async: with push on, the engine first forgets the device at the relay and stops the Gmail watch.
    func removeAccount(id: String) async throws
    /// App-wide preferences synced between the user's devices (`pref:<name>`
    /// keys in the same Drive channel as reminders): the engine's store is
    /// the truth. Values are JSON-compatible — Bool, String, [String].
    /// Missing = never set.
    func prefs() throws -> [String: Any]
    /// Set (`value` non-nil) or clear (`nil`) one preference.
    func setPref(_ name: String, _ value: Any?) throws
    func syncAll() async throws -> Bool
    /// One account only (a silent push names the mailbox that changed).
    func syncNow(accountId: String) async throws -> Bool
    /// One step of the archive walk (mail older than the 30-day sync
    /// window). True while any account has more to fetch.
    func backfillOlder() async throws -> Bool
    func beginOAuth(loginHint: String?) throws -> OAuthStart
    /// Resolves with the email that signed in.
    func finishOAuth(callbackURL: URL) async throws -> String

    // AI providers: Apple's models, and ChatGPT, Claude and Gemini with a
    // key (token) the user pastes. A key never comes back out.
    func aiStatus() throws -> AIStatus
    /// The models a keyed provider offers (static, no key needed).
    func aiModels(for provider: AIProvider) throws -> [AIModel]
    /// The model picked for a keyed provider (synced), if any.
    func aiSelectedModel(for provider: AIProvider) throws -> String?
    /// Verify the key with the provider, then keep it on this device.
    func setAIKey(_ key: String, for provider: AIProvider) async throws
    func removeAIKey(for provider: AIProvider) throws
    func setAIModel(_ model: String, for provider: AIProvider) throws
    /// Prefer an Apple model or a keyed provider (synced; a device that
    /// cannot run the preferred one falls back on its own).
    func setAIProvider(_ provider: AIProvider) throws
    /// Who answers when the preferred provider cannot, in order (synced).
    /// Empty restores the default: on device → Apple's cloud → the keyed providers.
    func setAIFallback(_ order: [AIProvider]) throws
    /// The model providers the shell knows (Apple on device, Apple's cloud,
    /// registered packages), available or not, for Settings › AI.
    func aiProviders() -> [AIProviderInfo]
    /// Re-check which providers this device can run (Apple Intelligence
    /// turned on, the network came back) and register the backends anew.
    func refreshAIProviders()
    /// Revise compose text under an instruction. `history` is the thread's
    /// transcript when replying; `context` who writes to whom (nil keeps
    /// the plain prompt). `expectedProvider` is the provider the user was
    /// told would answer (`AIStatus.providerId` as the privacy line was
    /// drawn; empty when it showed none): when another one would answer
    /// now, the call throws `AIProviderChanged` and sends nothing. nil
    /// asks for no check.
    func aiEditText(instruction: String, text: String, history: String?, context: AIWriteContext?,
                    expectedProvider: String?) async throws -> String
    func aiDraftReply(subject: String, history: String, notes: String?, context: AIWriteContext?,
                      expectedProvider: String?) async throws -> String
    /// Spelling, grammar and punctuation corrected, nothing else changed
    /// (its own prompt: under the edit one a small model rewrote).
    func aiProofread(text: String, expectedProvider: String?) async throws -> String
    /// A new message written from the user's brief.
    func aiWriteMessage(brief: String, subject: String, context: AIWriteContext?,
                        expectedProvider: String?) async throws -> String
    /// One passage of received mail translated into `target` (a language
    /// name in English); `source` is the language it is in, when known.
    /// The panel sends a long selection a few paragraphs at a time
    /// (`Translation.segments`).
    func aiTranslate(text: String, source: String?, target: String, expectedProvider: String?) async throws -> String
    func aiSummarizeThread(subject: String, items: [(from: String, snippet: String)]) async throws -> String
    func aiSummarizeGroup(items: [(from: String, subject: String, snippet: String)]) async throws -> String
    /// A few plain sentences about the digest's threads that matter
    /// (docs/specs/notification-digest.md R17–R23), most pressing first;
    /// `today` is the date in the user's words. Only the app's own models
    /// answer, in the user's order, never a keyed provider: the core
    /// decides, and what the model reads (crates/ffi/src/digest.rs). nil
    /// when nobody is there to write one or "Summarize with AI" is off;
    /// throws when the model failed. May fetch a body, so never on the
    /// way of something that cannot wait.
    func digestSummary(events: [Digest.Event], today: String) async throws -> String?
    /// The system prompts the engine runs (summary, thread summary, draft
    /// reply, edit) — what the evaluation harness scores variants against.
    func aiPrompts() -> AIPrompts

    // Optional iOS push relay (relay/README.md). The Google access token used
    // to authenticate with the relay never leaves the engine.
    func registerPushToken(relayURL: String, deviceToken: String, environment: String) async throws
    func disablePush() async throws
    func pushStatus() throws -> PushState

    // Triage (an Apple model, a keyed provider, or Jev).
    func triageStatus() throws -> TriageStatus
    func setJevKey(_ key: String) async throws
    func removeJevKey() throws
    func setAutoTriage(_ enabled: Bool) throws
    func setTriageClassifier(_ classifier: TriageClassifier) throws
    func createTriageLabel(name: String) throws -> TriageLabelItem
    func renameTriageLabel(id: String, name: String) throws
    func deleteTriageLabel(id: String) throws
    func reanalyzeTriage() throws
    /// Where the analysis pass stands (the last state a round left).
    func analysisProgress() -> AnalysisProgress
    /// One analysis round outside the sync cadence, then where the pass
    /// stands. AppModel loops it while the app is in front.
    func analyzePending() async -> AnalysisProgress

    // Bundles (docs/bundles.md). App-local, synced between devices.
    /// Active first, then archived, each by name.
    func bundles() throws -> [BundleItem]
    /// The inbox card's parcels (docs/specs/parcel-card.md): the shipments
    /// of the active bundles that are still on their way, every
    /// account's, in the card's order.
    func parcels() throws -> [ParcelItem]
    /// Nil for an unknown id (deleted on another device).
    func bundleContents(id: String) throws -> BundleContents?
    /// "New bundle…", optionally from selected threads, which join it.
    func createBundle(name: String, category: BundleCategory, description: String, threadIds: [String]) throws -> BundleItem
    func updateBundle(id: String, name: String, category: BundleCategory, description: String) throws
    func setBundleArchived(id: String, _ archived: Bool) throws
    /// The mail stays; only the grouping goes.
    func deleteBundle(id: String) throws
    /// The user's choice, sticky. Threads sharing a booking, order or
    /// tracking number with it come along; returns how many.
    @discardableResult
    func addToBundle(threadId: String, bundleId: String) throws -> Int
    /// The thread leaves its bundle and is never put back automatically.
    func removeFromBundle(threadId: String) throws
    /// The bundle to offer first in the picker, by a shared identifier.
    func suggestedBundle(threadId: String) throws -> String?
    /// The model's status and to-dos for a bundle, from its newest emails.
    /// `expectedProvider` as for the writing calls: the brief asked for
    /// with no tap because the model is on this device names that
    /// provider, and is not sent (`AIProviderChanged`) to another one.
    func aiSummarizeBundle(id: String, expectedProvider: String?) async throws -> BundleBrief
}

extension MailEngine {
    /// The mock answers in memory, so the plain call is enough.
    func searchInBackground(_ query: String, limit: Int) async -> [ThreadRow] {
        (try? search(query, limit: limit)) ?? []
    }
    /// The mock answers in memory: the reads run here, in place.
    func readInBackground<T: Sendable>(_ read: @escaping @Sendable (any StoreReader) throws -> T) async throws -> T {
        try read(MainActorStoreReader(engine: self))
    }
    /// A brief asked for on a tap, or under auto-summarize: whoever answers.
    func aiSummarizeBundle(id: String) async throws -> BundleBrief {
        try await aiSummarizeBundle(id: id, expectedProvider: nil)
    }
    /// The writing calls without an expected provider: for a caller that
    /// shows no sentence naming who answers before the request.
    func aiEditText(instruction: String, text: String, history: String?, context: AIWriteContext?) async throws -> String {
        try await aiEditText(instruction: instruction, text: text, history: history, context: context, expectedProvider: nil)
    }
    func aiDraftReply(subject: String, history: String, notes: String?, context: AIWriteContext?) async throws -> String {
        try await aiDraftReply(subject: subject, history: history, notes: notes, context: context, expectedProvider: nil)
    }
    /// The writing calls without a context: the translation panel, the
    /// Reply intent and the triage agent send the text alone.
    func aiEditText(instruction: String, text: String, history: String?) async throws -> String {
        try await aiEditText(instruction: instruction, text: text, history: history, context: nil)
    }
    func aiDraftReply(subject: String, history: String, notes: String?) async throws -> String {
        try await aiDraftReply(subject: subject, history: history, notes: notes, context: nil)
    }
    /// ChatGPT's key, the one the app took before Claude and Gemini.
    func setAIKey(_ key: String) async throws { try await setAIKey(key, for: .openai) }
}
