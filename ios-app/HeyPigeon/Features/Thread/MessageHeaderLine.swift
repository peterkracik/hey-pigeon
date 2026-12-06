// A message's header as the thread shows it: who it is from and when,
// then one line under it — the snippet while the message is closed, who
// it went to once it is open, by name where the thread knows it, with the
// row's own control at that line's end. The thread's rows (ThreadView's MessageRow)
// and the conversation inside the composer (ComposeThreadHistory) each
// drew it; they are the same message at the same sizes.
//
// It is drawn as a row of the list is (docs/specs/marker-look.md): the
// sender in bold under the highlighter while the message is unread, in
// bold ink while it is open, in the medium grey of a read row otherwise;
// the time and the facts under an open message (who it went to, where
// replies go, what became of it) in the mono.

import SwiftUI

struct MessageHeaderLine<Trailing: View>: View {
    let message: MessageItem
    let expanded: Bool
    /// In the thread itself: the time of an open or an unread message is
    /// ink (a read, closed one's is grey, as a row's is), an open message
    /// says where its replies go (docs/specs/reply-recipients.md), and
    /// the user's own sent message what became of it
    /// (docs/specs/read-status.md). The composer's history is for reading
    /// back, and shows none of these.
    var inThread = true
    /// The thread's people by address (`ThreadDetail.knownNames`), for
    /// the "to" line; an address it does not know is shown as it is.
    var names: [String: String] = [:]
    /// The message carries files (not a picture its body shows): a
    /// paperclip before the time, as on a row of the list, so a closed
    /// message in a long thread says which one has them.
    var hasAttachments = false
    /// Set by the thread: the sender's name and the "to" line of an open
    /// message become menus of their addresses (`PersonMenu`). Nil in
    /// the composer's history, which is for reading back.
    var onPerson: ((PersonAction) -> Void)?
    /// What ends the "to" line of an open message (the thread's •••).
    /// Not after the time: the times of open and closed messages then
    /// ended at two different right edges.
    @ViewBuilder let trailing: () -> Trailing

    /// The open message and the unread ones carry the thread; a closed
    /// message that was read steps back.
    private var stands: Bool { expanded || !message.isRead }

    var body: some View {
        // A closed message is a row of the list: 3 pt between its lines.
        VStack(alignment: .leading, spacing: expanded ? 2 : 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                sender
                Spacer(minLength: 8)
                if hasAttachments {
                    Image(systemName: "paperclip").font(Theme.glyph(.caption)).foregroundStyle(Theme.textTertiary)
                        .accessibilityLabel("Has attachments")
                }
                Text(expanded ? Formatters.messageTime(message.date) : Formatters.rowTime(message.date))
                    .font(Theme.meta)
                    .foregroundStyle(inThread && stands ? Theme.textPrimary : Theme.textTertiary)
                    .monospacedDigit()
                    // The whole date, for the pointer and for VoiceOver.
                    .help(Formatters.fullDate(message.date))
                    .accessibilityLabel(Formatters.fullDate(message.date))
            }
            if expanded {
                HStack(spacing: 8) {
                    recipients
                    Spacer(minLength: 0)
                    // Taller than the line it ends: it overhangs it, so
                    // the header keeps its height.
                    trailing().padding(.vertical, -4)
                }
                // The sender asked for replies elsewhere: said here, not
                // first in the composer's To field.
                if inThread, !message.repliesGoTo.isEmpty {
                    Text("replies go to \(message.repliesGoTo.joined(separator: ", "))")
                        .font(Theme.tag).foregroundStyle(Theme.textSecondary).lineLimit(2)
                }
                // What became of the user's own sent message
                // (docs/specs/read-status.md): sent, bounced, delivered to
                // a device that hides opens, opened or answered — and
                // under it what the relay reported, when that says more.
                // A state, so a glyph and a few words: quiet, but in the
                // danger colour and the medium when the message did not
                // arrive, which is news.
                if inThread, let status = message.readStatus {
                    let recipients = message.to + message.cc
                    let failed = status.state == .notDelivered
                    StateMark(text: ReadStatusText.line(status, recipients: recipients, names: names),
                              systemImage: ReadStatusText.symbol(status.state),
                              tint: failed ? Theme.dangerText : Theme.textTertiary,
                              weight: failed ? .medium : .regular)
                    // By position: two fetches in the same minute read alike.
                    let details = ReadStatusText.details(status, recipients: recipients)
                    ForEach(details.indices, id: \.self) { index in
                        Text(details[index]).font(Theme.tag).foregroundStyle(Theme.textTertiary).lineLimit(1)
                    }
                }
            } else {
                Text(message.snippet).font(Theme.secondary).foregroundStyle(Theme.textTertiary).lineLimit(1)
            }
        }
        .contentShape(Rectangle())
    }

    /// The sender's name. In an open message of the thread it is a menu
    /// (`PersonMenu`): the name alone does not say which address wrote
    /// (a display name is the sender's to choose). A closed message's tap
    /// opens it, as before; the composer's history is only for reading back.
    @ViewBuilder private var sender: some View {
        let label = message.isMine ? "Me" : message.fromName
        let name = Text(label)
            .font(Theme.sender(stands))
            .foregroundStyle(stands ? Theme.textPrimary : Theme.textSecondary)
            .lineLimit(1)
            // Unread is the bold weight, as on a row.
        if let onPerson, expanded, !message.fromAddress.isEmpty {
            Menu {
                PersonMenu(address: message.fromAddress, isSender: !message.isMine, name: message.fromName, onPerson: onPerson)
            } label: {
                name.tapArea(vertical: 11)
            }
            .labelOnlyMenu()
            .help(message.fromAddress)
            .accessibilityLabel(label)
            .accessibilityValue(message.fromAddress)
            .accessibilityHint("Shows the address, to copy it or write to it")
        } else {
            name
        }
    }

    /// "to …": in an open message of the thread, a menu of everyone it
    /// went to (To, then Cc), each with their address, as the sender's
    /// name is. The line names people the thread knows by name only.
    @ViewBuilder private var recipients: some View {
        let line = Text("to \(ThreadDetail.recipientLine(message.to, names: names))")
            .font(Theme.tag).foregroundStyle(Theme.textTertiary).lineLimit(1)
        let everyone = ThreadDetail.people(to: message.to, cc: message.cc)
        if let onPerson, !everyone.isEmpty {
            Menu {
                ForEach(everyone, id: \.self) { address in
                    let name = names[address.lowercased()]
                    Menu {
                        PersonMenu(address: address, isSender: false, onPerson: onPerson)
                    } label: {
                        if let name { Text(name); Text(address) } else { Text(address) }
                    }
                }
            } label: {
                line.tapArea(vertical: 11)
            }
            .labelOnlyMenu()
            .accessibilityHint("Shows each address, to copy it or write to it")
        } else {
            line
        }
    }
}

/// What the thread's header offers on a person (`PersonMenu`). The thread
/// acts on it (`ThreadView.act(_:)`): it knows the row and how to close.
enum PersonAction: Equatable {
    case copy(String)
    case write(String)
    /// Search mail from them, the search's From filter.
    case searchFrom(address: String, name: String)
    /// Block the sender (`AppModel.block`): this thread goes to Spam.
    case block(String)
}

/// The items of a person's menu: their address as its title, Copy
/// address and New message; for the sender also Search mail from them
/// and, when it can be blocked (`AppModel.blockable`), Block.
struct PersonMenu: View {
    let address: String
    let isSender: Bool
    /// The name the message gives them, for the search's From filter.
    var name = ""
    let onPerson: (PersonAction) -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        Section(address) {
            Button("Copy address", systemImage: "doc.on.doc") { onPerson(.copy(address)) }
            Button("New message", systemImage: "square.and.pencil") { onPerson(.write(address)) }
            if isSender {
                Button("Search mail from them", systemImage: "magnifyingglass") { onPerson(.searchFrom(address: address, name: name)) }
            }
        }
        if isSender, let blockable = model.blockable(address) {
            Button("Block sender", systemImage: "hand.raised.slash", role: .destructive) { onPerson(.block(blockable)) }
        }
    }
}

extension MessageHeaderLine where Trailing == EmptyView {
    /// The header with nothing at the end of its "to" line.
    init(message: MessageItem, expanded: Bool, inThread: Bool = true, names: [String: String] = [:]) {
        self.init(message: message, expanded: expanded, inThread: inThread, names: names) { EmptyView() }
    }
}
