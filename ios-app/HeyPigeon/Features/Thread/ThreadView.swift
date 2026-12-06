// A thread: the other people's names between the back and action circles,
// the subject with one line of marks under it (priority, the Jev labels
// as tags, the reminder and need reply as writing in their colours) and
// the message count, then the messages under a rule as the inbox's rows —
// flat on the paper and parted by hairlines, the latest expanded, the
// middle of long threads folded — and two floating glass bars at the
// bottom: the Reply button — tap for the default action, chevron for
// Reply · Reply all · Forward, as in Superhuman — with the AI draft
// circle beside it, and one triage bar in the desktop's words: Done ·
// Remind · Need reply · Pin · Delete. Reply is the screen's one ink
// action and the AI's circle its one pink fill
// (docs/specs/marker-look.md). The header, the dates, the fold and the
// hierarchy are the same on the three devices; only what holds them
// differs (ThreadChrome): edge to edge on the phone, a 760 pt column on
// the iPad, and on the Mac the same column with Reply · Reply all ·
// Forward as pills at the last message's foot and the triage alone on
// the floating bar. Unsent reply drafts sit under the messages, marked
// as drafts, to edit or delete; the Reply button then continues the
// draft.

import AppIntents
import SwiftUI

struct ThreadView: View {
    /// NSUserActivity type for the open thread (project.yml NSUserActivityTypes).
    static let activityType = "app.heypigeon.thread"
    /// The subject's size: 26 on the phone and the iPad; 20 in the Mac's
    /// window, whose type does not scale (`ThreadChrome.oneBar` is the
    /// Mac's thread: Theme has no size of its own for a thread's subject).
    private static let subjectSize: CGFloat = ThreadChrome.oneBar ? 20 : 26

    let row: ThreadRow
    let onClose: () -> Void
    @Environment(AppModel.self) private var model
    @State private var detail: ThreadDetail?
    @State private var expanded: Set<String> = []
    @State private var allCollapsed = false
    @State private var failed: String?
    /// Bumped by "Try again" on a thread that did not load: the load runs
    /// once more.
    @State private var loadAttempt = 0
    @State private var drafting = false
    /// Reply kind picked from the chevron; nil follows the default.
    @State private var replyChoice: ReplyKind?
    @State private var unfolded = false
    /// The thread's attachments, by message, once the detail is here and
    /// the row has a paperclip. One network read per thread.
    @State private var attachments: [String: [AttachmentItem]] = [:]
    /// The triage hook: a receipt / ticket / shipment with an image or PDF,
    /// read on device as soon as the thread opens; what it suggests sits
    /// under the subject line. Empty until (and unless) there is something
    /// to offer.
    @State private var hintActions: [AttachmentAction] = []
    /// The invitation an .ics attachment of the thread holds, read on the
    /// device once the attachments are listed (InviteCard).
    @State private var invite: CalendarInvite?
    /// The draft the delete confirmation is asking about: one whose
    /// content could not be read first, so its delete has no Undo.
    @State private var deletingDraft: ThreadDraft?
    /// Stored drafts being deleted: off the screen at once, while the
    /// draft is read for the Undo and the delete syncs back.
    @State private var discardedDrafts: Set<String> = []
    /// The saved draft this thread opened with, which the Mac puts
    /// straight into its composer under the messages (`reopenDraft`): it
    /// neither takes the keyboard nor scrolls the thread to itself.
    @State private var reopenedDraft: String?
    /// The thread whose draft was already reopened: once an open, so a
    /// draft closed with the X stays a draft under the messages.
    @State private var reopenedFor: String?
    /// The scroll view's height: room under an inline reply, so it can
    /// sit in the middle of the view.
    @State private var viewportHeight: CGFloat = 0

    /// Live from the store (AppModel.openThread), never the copy this view
    /// was opened with: that one goes stale with the first action.
    private var current: ThreadRow {
        if let open = model.openThread, open.id == row.id { return open }
        return model.rows.first { $0.id == row.id } ?? detail?.thread ?? row
    }

    private var participants: String { detail?.participantNames ?? row.fromSummary }

    /// A person's menu in a message's header (PersonMenu). Search and
    /// Block leave the thread: the search is over the list, and a blocked
    /// sender's thread goes to Spam, as Block in the More menu does.
    private func act(_ action: PersonAction) {
        switch action {
        case .copy(let address):
            model.copyAddress(address)
        case .write(let address):
            model.compose(SendDraft(to: [address]))
        case .searchFrom(let address, let name):
            onClose()
            model.searchMail(from: address, name: name)
        case .block(let address):
            model.block(sender: address, row: current)
            onClose()
        }
    }

    /// Reply all when it would copy someone, else Reply — asked of the
    /// draft itself, so the pill and the recipients agree (mail to the
    /// user's alias alone said "Reply all" and then copied nobody).
    private var defaultReply: ReplyKind {
        guard let last = detail?.mail.last, !last.isMine else { return .reply }
        let all = SendDraft.reply(to: last, in: current, all: true, history: nil, mine: model.ownAddresses(of: current.accountId))
        return all.cc.isEmpty ? .reply : .replyAll
    }

    private var replyKind: ReplyKind { replyChoice ?? defaultReply }

    /// Plain-text transcript, oldest first, "Me" for own messages (AI context).
    private var transcript: String { detail?.transcript ?? "" }

    /// The thread's unsent drafts, oldest first. A draft saved a moment ago
    /// and not synced back yet stands in for the stored copy it updates.
    private var drafts: [ThreadDraft] {
        let local = model.unsyncedDrafts[row.id]
        var out = (detail?.drafts ?? [])
            .filter { $0.id != local?.draftKey && !discardedDrafts.contains($0.id) }
            .map { ThreadDraft(stored: $0, accountId: current.accountId) }
        if let local { out.append(ThreadDraft(unsynced: local, accountId: current.accountId)) }
        return out
    }

    /// The reply written under the thread (the Mac; the phone opens its
    /// sheet, `ComposePresentation.inlineReplies`): the open composer's
    /// draft when it answers this thread and was not pulled out into a
    /// window.
    private var inlineDraft: SendDraft? {
        guard ComposePresentation.inlineReplies, let d = model.composeDraft,
              d.replyToThreadId == row.id, !model.composeDetached else { return nil }
        return d
    }

    /// The inline reply once it is on screen: the detail comes first, the
    /// composer under it.
    private var inlineDraftShown: String? { detail == nil ? nil : inlineDraft?.draftKey }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Text(row.subject.isEmpty ? "(no subject)" : row.subject)
                        .font(Theme.display(Self.subjectSize, relativeTo: .title2))
                        // A title is drawn a little tight (0.02 em).
                        .tracking(Self.subjectSize * -0.02)
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, ThreadChrome.headerInset).padding(.top, 6)

                    metaLine.padding(.horizontal, ThreadChrome.headerInset).padding(.top, 8)
                    if let s = current.openSuggestion {
                        SuggestionCard(suggestion: s, row: current)
                            .padding(.horizontal, ThreadChrome.headerInset).padding(.top, 12)
                    }
                    if let invite {
                        InviteCard(invite: invite, row: current)
                            .padding(.horizontal, ThreadChrome.headerInset).padding(.top, 14)
                    }
                    if !hintActions.isEmpty {
                        AttachmentActionChips(actions: hintActions, row: current)
                            .padding(.horizontal, ThreadChrome.headerInset).padding(.top, 10)
                            .accessibilityLabel("Suggested from the attachment")
                    }

                    if let detail {
                        // The messages are a group with no name: they
                        // open with the rule alone, as wide as their text.
                        SectionRule().padding(.horizontal, ThreadChrome.headerInset).padding(.top, 16)
                        messageList(detail.mail, names: ThreadDetail.knownNames(detail.messages))
                        // The draft being written under the thread is not
                        // listed as a draft to edit as well.
                        let pending = drafts.filter { $0.id != inlineDraft?.draftKey }
                        if !pending.isEmpty {
                            VStack(spacing: 12) {
                                ForEach(pending) { d in
                                    DraftRow(draft: d) { edit(d) } onDelete: { discard(d) }
                                }
                            }
                            // In the messages' text column, under the last
                            // of them.
                            .padding(.horizontal, ThreadChrome.headerInset)
                        }
                    } else if let failed {
                        // With the way to ask again: the only one was to
                        // go back to the list and open the thread anew.
                        ContentUnavailableView {
                            Label {
                                Text("Couldn't load").font(Theme.display(24, relativeTo: .title2)).tracking(-0.4)
                            } icon: {
                                Image(systemName: "wifi.exclamationmark")
                            }
                        } description: {
                            Text(failed).font(Theme.sans(.subheadline))
                        } actions: {
                            Button("Try again") {
                                self.failed = nil
                                loadAttempt += 1
                            }
                            .font(Theme.sans(.body, .semibold))
                        }
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(40)
                    }
                }
                // The reply being written, under the lazy stack and not in
                // it: a lazy stack lets go of a row that scrolls out of
                // view, which read here as the thread closing — the draft
                // came off the model and was a draft to open again when
                // the reader scrolled back.
                if detail != nil, let draft = inlineDraft {
                    ComposeView(draft: draft, inline: true, takesFocus: draft.draftKey != reopenedDraft)
                        .id(draft.draftKey)
                        // The thread closing (or the next one taking
                        // its place) takes the draft with it, saved on
                        // the way out by the composer itself; the sheet
                        // must not come up in its place.
                        .onDisappear {
                            if !model.composeDetached, model.composeDraft?.draftKey == draft.draftKey {
                                model.composeDraft = nil
                            }
                        }
                }
                }
                .padding(.top, 6)
                // Room under an inline reply, so it can sit in the middle.
                .padding(.bottom, inlineDraft == nil ? 150 : max(150, viewportHeight / 2))
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
            // On a wide iPad the messages keep to a readable column; the
            // Mac's is the same width, with the bars centred under it.
            .readableColumn()
            .threadColumn()
            // The reply opens in the middle of the view: a moment after it
            // is there, so the lazy stack has laid it out.
            .onChange(of: inlineDraftShown) { _, key in
                // A draft the thread opened with stays where it is, under
                // the messages: the reader came for the thread.
                guard let key, key != reopenedDraft else { return }
                Task {
                    try? await Task.sleep(for: .milliseconds(120))
                    withAnimation(.snappy(duration: 0.3)) { proxy.scrollTo(key, anchor: .center) }
                }
            }
        }
        .background(ThreadChrome.page)
        // The names are the principal item. No .toolbar(removing: .title)
        // here: a plain-text principal counts as the title and went with it.
        .navigationTitle(participants)
        .toolbarTitleDisplayMode(.inline)
        .hidesTabBar()
        .toolbar {
            if ThreadChrome.titleInBar {
                ToolbarItem(placement: .principal) {
                    Text(participants)
                        .font(Theme.display(17, relativeTo: .headline))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                }
            }
            if model.aiConfigured {
                ToolbarItem(placement: .barTrailing) {
                    Button {
                        if let d = detail { model.openThreadSummary(current, messages: d.mail) }
                    } label: { Image(systemName: "sparkles") }
                    .disabled(detail == nil)
                    .accessibilityLabel("Summarize thread")
                }
            }
            ToolbarItem(placement: .barTrailing) {
                // What the bars do not hold. Pin and Remind me are in the
                // triage bar (and on s · h), Unsubscribe is the mark under
                // the subject: each used to be here as well.
                Menu {
                    Button { model.toggleRead(current); onClose() } label: { Label("Mark unread", systemImage: "envelope.badge") }
                    Button { model.pendingBundlePick = current } label: {
                        Label(current.bundleId == nil ? "Add to bundle…" : "Move to bundle…", systemImage: "square.stack")
                    }
                    LabelMenuItems(row: current) { onClose() }
                    Button { if let last = detail?.mail.last { forward(last) } } label: {
                        Label("Forward", systemImage: "arrowshape.turn.up.right")
                    }
                    Divider()
                    FolderMoveItem(row: current) { onClose() }
                    Button(role: .destructive) { IntentDonations.deleted(current, in: model); model.delete(current); onClose() } label: {
                        Label(RowAction.delete.label(for: current), systemImage: RowAction.delete.glyph(for: current))
                    }
                } label: { Image(systemName: "ellipsis") }
                .accessibilityLabel("More")
            }
        }
        // Above the bars, where a browser has its status line.
        .hoveredLinkStatus()
        .safeAreaInset(edge: .bottom) { bottomBars }
        .confirmationDialog("Delete this draft?", isPresented: Binding(get: { deletingDraft != nil }, set: { if !$0 { deletingDraft = nil } }),
                            titleVisibility: .visible, presenting: deletingDraft) { d in
            Button("Delete draft", role: .destructive) { deleteDraft(d) }
        }
        // On-screen awareness: "Hey Siri, remind me about this tomorrow"
        // resolves to this thread (MailThreadQuery.defaultResult is the
        // fallback when Siri cannot read the activity).
        .userActivity(ThreadView.activityType) { activity in
            activity.title = row.subject.isEmpty ? row.fromSummary : row.subject
            #if os(iOS)
            activity.appEntityIdentifier = EntityIdentifier(for: MailThreadEntity(current, account: model.account(for: current)))
            #endif
        }
        .onAppear { model.showThread(row) }
        .onDisappear { model.hideThread(row) }
        .task(id: "\(row.id)|\(loadAttempt)") {
            // What the store already holds is on screen at once (a thread
            // opened before, or prefetched, whole; another as its snippets):
            // the thread used to show a spinner until Gmail had answered,
            // and nothing at all without a network.
            let id = row.id
            let hadBodies: Bool
            // Two signposts: asked for → something to read, and → Gmail's copy.
            let opening = Trace.begin("thread.open")
            let fetching = Trace.begin("thread.fetch")
            if detail == nil, let local = try? await model.engine.readInBackground({ try $0.threadLocal(id: id) }),
               !local.mail.isEmpty, !Task.isCancelled {
                detail = local
                hadBodies = local.mail.allSatisfy { $0.bodyHTML != nil || $0.bodyText != nil }
            } else {
                hadBodies = false
            }
            let shownFromStore = detail != nil
            if shownFromStore { Trace.end("thread.open", opening) }
            reopenDraft(settled: false)
            do {
                let fresh = try await model.engine.thread(id: row.id)
                Trace.end("thread.fetch", fetching)
                if !shownFromStore { Trace.end("thread.open", opening) }
                if fresh != detail { detail = fresh }
                reopenDraft(settled: true)
                // The first open stores the bodies: the index can now carry them.
                if !hadBodies { SpotlightIndexer.invalidate(threadId: row.id) }
                if detail == nil { failed = "This thread is no longer available." }
                else if model.autoSummarize && model.aiConfigured, let d = detail {
                    model.summarizeThread(current, messages: d.mail)
                }
            } catch {
                Trace.end("thread.fetch", fetching)
                if !shownFromStore { Trace.end("thread.open", opening) }
                // Offline with the stored copy on screen: keep reading it.
                if detail == nil { failed = error.localizedDescription }
            }
            await loadAttachments()
        }
        // A draft was saved, edited or deleted and is now in the store.
        .onChange(of: model.draftsRevision) { _, _ in
            Task {
                if let fresh = try? await model.engine.thread(id: row.id) {
                    detail = fresh
                    // A delete that has landed needs no hiding any more;
                    // left in, it would hide the draft an Undo saved back.
                    discardedDrafts.formIntersection(fresh.drafts.map(\.id))
                }
            }
        }
        // Undo saved a discarded draft back: show it again.
        .onChange(of: model.unsyncedDrafts[row.id]?.draftKey) { _, key in
            if let key { discardedDrafts.remove(key) }
        }
    }

    // MARK: Unsubscribe

    /// What the thread's sender offers for leaving its list (the
    /// List-Unsubscribe header of its newest message), if anything.
    private var unsubscribeOffer: Unsubscribe.Offer? {
        detail.flatMap { Unsubscribe.offer(in: $0.mail) }
    }

    /// One click where the sender supports it; else the sender's
    /// unsubscribe address gets a message (with the send's Undo), or its
    /// page opens in the browser.
    private func unsubscribe(_ offer: Unsubscribe.Offer) {
        switch offer.method {
        case .post(let url):
            Task {
                do {
                    try await Unsubscribe.post(url)
                    model.show("Unsubscribed from \(offer.sender)")
                } catch {
                    model.show("Couldn't unsubscribe: \(error.localizedDescription)")
                }
            }
        case .mail(let url):
            var draft = SendDraft(mailto: url)
            if draft.subject.isEmpty { draft.subject = "unsubscribe" }
            model.send(draft, from: current.accountId)
        case .open(let url):
            Browser.open(url)
        }
    }

    // MARK: Attachments

    /// The tiles under each message, and — for mail that smells like a
    /// receipt, a ticket or a shipment — the on-device read of the first
    /// image or PDF, offered as one-tap actions. Never leaves the device.
    private func loadAttachments() async {
        // The flag is known only once the bodies are fetched, and the first
        // open is that fetch: the row the list handed over still says no,
        // so ask the detail that just came back as well.
        // A picture the body shows inline does not set the flag (it is not
        // a file to the reader), so a body that refers to one asks too.
        guard detail?.thread.hasAttachment == true || current.hasAttachment
                || ThreadDetail.showsInlinePictures(detail?.messages ?? []), let list = try? await model.engine.attachments(threadId: row.id), !list.isEmpty else { return }
        attachments = Dictionary(grouping: list, by: \.messageId)
        // An invitation (the newest .ics): what, when and where, with the
        // answers, above the messages.
        if let ics = list.last(where: \.isCalendar), let file = try? await model.engine.attachmentFile(ics),
           let text = try? String(contentsOf: file, encoding: .utf8), let parsed = CalendarInvite.parse(text) {
            withAnimation(.snappy) { invite = parsed }
        }
        guard AttachmentUnderstanding.isAvailable, AttachmentUnderstanding.looksActionable(subject: row.subject),
              let first = list.first(where: \.isExplainable) else { return }
        do {
            let file = try await model.engine.attachmentFile(first)
            let insight = try await AttachmentUnderstanding.explain(file: file, mimeType: first.mimeType, filename: first.filename)
            withAnimation(.snappy) { hintActions = AttachmentUnderstanding.actions(for: insight) }
        } catch {
            // A hint, not a feature the user asked for: fail quietly.
        }
    }

    // MARK: Messages

    /// The messages as ruled rows, as in the list: a hairline under each
    /// but the last, drawn by the row itself (`MessageRow.ruled`), so the
    /// rows stand edge to edge with nothing between them. Long threads
    /// fold their middle into one row: the first message, "N earlier",
    /// then the last two and any unread run before them. Opening a
    /// message unfolds. On the Mac the last message ends with
    /// Reply · Reply all · Forward, unless a reply is being written
    /// under it. `names` is the thread's people, for the "to" lines.
    private func messageList(_ messages: [MessageItem], names: [String: String]) -> some View {
        let lastIndex = messages.count - 1
        // Folded unless the user unfolded it or opened a message inside it.
        let folded = unfolded ? nil : ThreadDetail.foldedRange(messages).flatMap { range in
            messages[range].contains { expanded.contains($0.id) } ? nil : range
        }
        return VStack(spacing: 0) {
            ForEach(Array(messages.enumerated()), id: \.element.id) { index, m in
                if let folded, folded.contains(index) {
                    if index == folded.lowerBound {
                        EarlierRow(count: folded.count) { withAnimation(.snappy) { unfolded = true } }
                    }
                } else {
                    let open = !allCollapsed && (expanded.contains(m.id) || index == lastIndex)
                    // The first and the last message are never in the fold.
                    MessageRow(message: m, expanded: open, attachments: attachments[m.id] ?? [], names: names,
                               shape: ThreadChrome.rowShape(first: index == 0, last: index == lastIndex),
                               ruled: index != lastIndex,
                               replyFoot: ThreadChrome.replyAtFoot && index == lastIndex && inlineDraft == nil,
                               onPerson: act) {
                        allCollapsed = false
                        if expanded.contains(m.id) { expanded.remove(m.id) } else { expanded.insert(m.id) }
                    } onAction: { kind in run(kind, on: m) } onAdvanced: { action in
                        model.advanced(action, on: m, in: current)
                    }
                }
            }
        }
        .threadCard()
        // Opened at a message (a row of Recent Opens): that message is
        // open when the thread shows, wherever it is in the fold.
        .onChange(of: model.pendingMessageId, initial: true) { _, id in
            guard let id, messages.contains(where: { $0.id == id }) else { return }
            allCollapsed = false
            expanded.insert(id)
            model.pendingMessageId = nil
        }
    }

    // MARK: Header pieces

    /// One line of marks, as writing in the mono: priority, the Jev labels
    /// as tags with a "+" to edit them by hand (sticky until "Reanalyze
    /// all emails" in Settings), the reminder and need reply in their
    /// state's colour; then the count. Nothing on it is a chip.
    private var metaLine: some View {
        // On one line while it fits, as it always was; when the marks are
        // too many or too large for the width (long labels, large type, a
        // small phone) they wrap instead of being squeezed and cut.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                metaChips
                Spacer(minLength: 4)
                messageCount
            }
            HStack(alignment: .top, spacing: 10) {
                FlowLayout(spacing: 10) { metaChips }
                messageCount
            }
        }
    }

    /// How many messages the thread holds, at the line's end.
    @ViewBuilder private var messageCount: some View {
        let count = detail?.mail.count ?? row.messageCount
        if count > 1 {
            // In words, as under a row's preview on the Mac: a bare
            // number beside the marks read as one more of them.
            Text("\(count) messages").font(Theme.tag).foregroundStyle(Theme.textTertiary).monospacedDigit()
                .lineLimit(1).fixedSize()
        }
    }

    /// The marks of the line, in order.
    @ViewBuilder private var metaChips: some View {
        let names = current.triageLabelIds.compactMap { id in model.triageLabels.first { $0.id == id } }
        Group {
            if let p = current.priority { PriorityIndicator(priority: p) }
            // A label is a word in the margin, `#Travel`.
            ForEach(names) { l in
                TagText(l.name)
            }
            if !model.triageLabels.isEmpty {
                Menu {
                    TriageLabelToggles(row: current, offImage: "tag")
                } label: {
                    // A quiet button, written like the tags it edits.
                    StateMark(text: names.isEmpty ? "Label" : nil, systemImage: "plus", tint: Theme.textSecondary)
                        // A glyph and a word: larger to the finger.
                        .tapArea(horizontal: 8, vertical: 13)
                }
                // The mark is the whole control: the Mac's menu drew a
                // white bezel around it under the pointer.
                .labelOnlyMenu()
                .accessibilityLabel("Edit labels")
            }
            // States are writing in their colour, not fills; in the
            // medium, as what a thread's state has to say is its news.
            if let at = current.scheduledAt {
                StateMark(text: Formatters.reminder(at), systemImage: current.isFollowUp ? "clock.arrow.circlepath" : "clock",
                          tint: Theme.state(Self.remindTone), weight: .medium)
                    .accessibilityLabel(current.isFollowUp ? "Follow up \(Formatters.reminder(at)) if no reply" : "Reminder \(Formatters.reminder(at))")
            }
            if current.needsReply {
                StateMark(text: "Need reply", systemImage: "arrowshape.turn.up.left", tint: Theme.state(Self.replyTone),
                          weight: .medium)
            }
            // A list's mail says how to leave it: one tap here.
            if let offer = unsubscribeOffer {
                Button { unsubscribe(offer) } label: {
                    StateMark(text: "Unsubscribe", systemImage: "hand.raised", tint: Theme.textSecondary)
                        .tapArea(vertical: 13)
                }
                .buttonStyle(.plain)
                .help("Unsubscribe from \(offer.sender)")
            }
        }
    }

    // MARK: Bottom bars

    /// The Reply pill, then the triage actions as one glass bar; on the
    /// Mac the triage alone on one small bar (ThreadChrome.oneBar): its
    /// reply buttons end the last message (ThreadChrome.replyAtFoot).
    /// State colours, shared by the header's marks and the active bar
    /// buttons: both draw them as writing (`Theme.state`), never a fill.
    private static let remindTone = AccountColor.lavender
    private static let replyTone = AccountColor.sky
    private static let doneTone = AccountColor.mint

    private var bottomBars: some View {
        Group {
            if ThreadChrome.oneBar {
                // The Mac: one bar as wide as its contents, in the middle.
                // The keys (e · h · n · s · ⌘⌫) run the same actions, so
                // the bar stays small. Reply is not on it: its pills are
                // at the last message's foot, where the reply is written.
                HStack(spacing: 4) { triageButtons }
                .padding(5)
                .floatingBar()
                .padding(.bottom, 12)
            } else {
                VStack(spacing: 10) {
                    // While the reply is being written under the thread, the
                    // pill has nothing to offer.
                    if inlineDraft == nil {
                        HStack(spacing: 10) {
                            replyPill
                            if model.aiConfigured { aiButton }
                        }
                    }
                    HStack(spacing: 0) { triageButtons }
                        .frame(height: 52)
                        .floatingBar()
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
            }
        }
    }

    /// The AI draft circle beside the Reply pill (the phone and the
    /// iPad; the Mac drafts from the palette, the menu bar and the
    /// composer's ⌘J). It is the screen's one pink fill: the AI's own
    /// button, with the paper's colour for its sparkle.
    private var aiButton: some View {
        Button { Task { await draftReply() } } label: {
            Image(systemName: "sparkles")
                .font(.title3)
                .foregroundStyle(Theme.onPrimary)
                .frame(width: 48, height: 48)
                .background(Theme.accent.opacity(drafting ? 0.4 : 1), in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(detail == nil || drafting)
        .help("Draft a reply with AI")
        .accessibilityLabel("Draft a reply with AI")
    }

    /// The five triage buttons, in the row actions' words
    /// (Shared/RowActionPresentation.swift): ink glyphs on the bar. Each
    /// toggle shows its state: the filled glyph in the state's colour (the
    /// pin's is ink); Delete is the danger colour, as writing. With a
    /// hardware keyboard (iPad, the Mac) the desktop's keys run them:
    /// e · h · n · s · ⌘⌫.
    @ViewBuilder private var triageButtons: some View {
        bar(RowAction.done.label(for: current), current.isDone ? "checkmark.circle.fill" : "checkmark",
            tint: current.isDone ? Theme.state(Self.doneTone) : nil, key: "e") {
            if !current.isDone { IntentDonations.archived(current, in: model) }
            model.toggleDone(current); onClose()
        }
        bar(RowAction.remindSheetLabel(for: current), current.scheduledAt == nil ? "clock" : "clock.fill",
            tint: current.scheduledAt == nil ? nil : Theme.state(Self.remindTone), key: "h") {
            model.pendingRemind = current
        }
        bar(RowAction.needReply.label(for: current),
            current.needsReply ? "arrowshape.turn.up.left.fill" : "arrowshape.turn.up.left",
            tint: current.needsReply ? Theme.state(Self.replyTone) : nil, key: "n") {
            model.toggleNeedsReply(current)
        }
        bar(RowAction.pin.label(for: current), current.isPinned ? "pin.fill" : "pin", tint: current.isPinned ? Theme.pin : nil, key: "s") {
            model.togglePin(current)
        }
        bar(RowAction.delete.label(for: current), RowAction.delete.glyph(for: current), tint: Theme.dangerText, key: .delete, modifiers: .command) { IntentDonations.deleted(current, in: model); model.delete(current); onClose() }
    }

    /// Superhuman's reply button: the chevron picks Reply · Reply all ·
    /// Forward (kept for this thread), the label runs it on the latest
    /// message. The AI draft is its own circle next to it. It fills its
    /// row and is the screen's one ink action: an ink capsule with the
    /// paper's colour for its words. The ink is laid here, right under
    /// the words, and the system's glass (`replyPillSurface`,
    /// Platform.swift) stays behind it, where the pill floats among the
    /// bars: paper-coloured words on the helper's plain glass alone
    /// would not be read. (The phone and the iPad; the Mac has its three
    /// pills at the last message's foot, `ThreadReplyFoot`.)
    private var replyPill: some View {
        HStack(spacing: 0) {
            Menu {
                ForEach(ReplyKind.allCases) { kind in
                    Button { replyChoice = kind; run(kind) } label: {
                        Label(kind.title, systemImage: kind == replyKind ? "checkmark" : kind.systemImage)
                        Text(recipients(kind))
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: replyKind.systemImage)
                    Image(systemName: "chevron.down").font(Theme.glyph(.caption2, .bold))
                }
                // Said on the label itself: a menu's label would
                // otherwise take the app's tint, which is the ink it
                // stands on.
                .foregroundStyle(Theme.onPrimary)
                .padding(.leading, 18).padding(.trailing, 12)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            // The icon and chevron are the control: the Mac's menu put a
            // bezel and a second chevron around them.
            .labelOnlyMenu()
            .accessibilityLabel("Choose reply type")
            // The hairline between the two halves, on ink.
            Rectangle().fill(Theme.onPrimary.opacity(0.28)).frame(width: 1, height: 22)
            Button { if let d = drafts.last { edit(d) } else { run(replyKind) } } label: {
                Text(drafts.isEmpty ? replyKind.title : "Continue draft")
                    .font(Theme.sans(.callout, .semibold))
                    .foregroundStyle(Theme.onPrimary)
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .threadKey("r")
        }
        .foregroundStyle(Theme.onPrimary)
        .frame(height: 48)
        .background(Theme.textPrimary, in: Capsule())
        .replyPillSurface()
        .disabled(detail == nil)
    }

    /// Who a reply kind goes to, for the menu's second line.
    private func recipients(_ kind: ReplyKind) -> String {
        guard let last = detail?.mail.last else { return "" }
        switch kind {
        case .forward: return "Choose recipients"
        case .reply, .replyAll:
            let d = replyDraft(to: last, all: kind == .replyAll)
            return ThreadDetail.recipientLine(d.to + d.cc, names: ThreadDetail.knownNames(detail?.messages ?? []))
        }
    }

    /// One triage button; `key` is its hardware-keyboard shortcut. On the
    /// phone it takes a fifth of the bar; on the Mac it is a square that
    /// tints under the pointer.
    private func bar(_ label: String, _ systemImage: String, tint: Color? = nil,
                     key: KeyEquivalent, modifiers: EventModifiers = [], action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if ThreadChrome.oneBar {
                    Image(systemName: systemImage).font(.system(size: 15, weight: .medium))
                        .frame(width: 34, height: 32)
                } else {
                    Image(systemName: systemImage).font(.title3)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .contentShape(Rectangle())
        }
        .barButton()
        .foregroundStyle(tint ?? Theme.textPrimary)
        .threadKey(key, modifiers: modifiers)
        .help(label)
        .accessibilityLabel(label)
    }

    // MARK: Reply / forward

    /// Runs a reply kind on one message; the latest when none is given.
    private func run(_ kind: ReplyKind, on message: MessageItem? = nil) {
        guard let m = message ?? detail?.mail.last else { return }
        switch kind {
        case .reply: reply(to: m, all: false)
        case .replyAll: reply(to: m, all: true)
        case .forward: forward(m)
        }
    }

    private func reply(to m: MessageItem, all: Bool) {
        IntentDonations.replied(current, all: all, in: model)
        model.composeDraft = replyDraft(to: m, all: all)
    }

    private func replyDraft(to m: MessageItem, all: Bool) -> SendDraft {
        SendDraft.reply(to: m, in: current, all: all, history: transcript, mine: model.ownAddresses(of: current.accountId))
    }

    private func forward(_ m: MessageItem) {
        let thread = current
        Task { model.composeDraft = await model.forwardDraft(of: m, in: thread) }
    }

    /// Desktop "Draft with AI" in the inline reply: writes the reply body,
    /// the user edits and sends.
    private func draftReply() async {
        guard let last = detail?.mail.last else { return }
        drafting = true
        defer { drafting = false }
        do {
            let text = try await model.engine.aiDraftReply(subject: row.subject, history: transcript, notes: nil)
            reply(to: last, all: false)
            model.composeDraft?.bodyText = text
        } catch { model.show(error.localizedDescription) }
    }

    // MARK: Drafts

    /// Reopen a draft in the composer: one not synced yet as it was saved,
    /// a stored one read from Gmail (recipients, body, attachments).
    private func edit(_ d: ThreadDraft) {
        reopenedDraft = nil
        if let local = d.unsynced { model.composeDraft = local } else { model.openDraft(current) }
    }

    /// Where a reply is written under its thread (the Mac), a thread with
    /// a saved draft opens with that draft in the composer, not as a draft
    /// to click first. Once per open of a thread, and only while no other message is
    /// being written; the phone's composer is a sheet, which a thread does
    /// not open by itself.
    private func reopenDraft(settled: Bool) {
        guard ComposePresentation.inlineReplies, reopenedFor != row.id, detail != nil else { return }
        // The stored copy may not know of the draft yet: Gmail's answer
        // (`settled`) is the last word for this open.
        guard model.composeDraft == nil, let d = drafts.last else {
            if settled { reopenedFor = row.id }
            return
        }
        reopenedFor = row.id
        reopenedDraft = d.id
        if let local = d.unsynced { model.composeDraft = local } else { model.openDraft(current) }
    }

    /// Delete a draft at once, with Undo in the toast
    /// (AppModel.discardSavedDraft). Undo saves the draft back, so its
    /// whole content must be in hand first: the composer's own copy, or
    /// the stored draft read from Gmail. When that cannot be read
    /// (offline, or the thread's other draft came back), the delete could
    /// not be undone, so it asks first as it always did.
    private func discard(_ d: ThreadDraft) {
        if let local = d.unsynced {
            model.discardSavedDraft(local, from: d.accountId)
            return
        }
        discardedDrafts.insert(d.id)
        let threadId = row.id
        Task {
            if let full = try? await model.engine.draft(threadId: threadId), full.draftKey == d.id {
                model.discardSavedDraft(full, from: d.accountId)
            } else {
                discardedDrafts.remove(d.id)
                deletingDraft = d
            }
        }
    }

    /// The confirmed delete of a draft that has no Undo.
    private func deleteDraft(_ d: ThreadDraft) {
        model.deleteDraft(d.id, from: d.accountId)
        if let detail {
            self.detail = ThreadDetail(thread: detail.thread, messages: detail.messages.filter { $0.id != d.id })
        }
        model.show("Draft deleted")
    }
}

/// An unsent reply under the thread: the stored DRAFT message, or the
/// composer's copy while its save syncs back.
struct ThreadDraft: Identifiable {
    /// The draft's key: the Gmail message id, or the composer's own.
    let id: String
    let accountId: String
    let to: [String]
    let text: String
    let date: Date
    var unsynced: SendDraft?

    init(stored m: MessageItem, accountId: String) {
        id = m.id
        self.accountId = accountId
        to = m.to
        text = m.bodyText ?? m.snippet
        date = m.date
    }

    init(unsynced d: SendDraft, accountId: String) {
        id = d.draftKey
        self.accountId = d.fromAccountId ?? accountId
        to = d.to + d.cc
        text = d.bodyText
        date = Date()
        unsynced = d
    }
}

/// A draft under the messages, on the same paper: a dashed rule in the
/// draft's colour where a message would have its hairline (it is not
/// sent yet), "Draft" as a state's writing, who it goes to, the start of
/// the text, and Edit · Delete as outlined capsules — Delete in the
/// danger colour, never a fill. Tapping the draft edits it too.
private struct DraftRow: View {
    let draft: ThreadDraft
    let onEdit: () -> Void
    let onDelete: () -> Void

    private static let tone = AccountColor.coral
    /// The two buttons' words: the thread's small text in semibold. Said
    /// on the labels: the capsules' own size is a text style, which is
    /// smaller than this in the Mac's window.
    private static let buttonFont = Theme.text(.secondary, .semibold)

    private var preview: String {
        let t = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "Empty draft" : t
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onEdit) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        // The state is this row's news: the medium.
                        StateMark(text: "Draft", systemImage: "pencil", tint: Theme.state(Self.tone), weight: .medium)
                        Text(draft.to.isEmpty ? "No recipients" : "to \(draft.to.joined(separator: ", "))")
                            .font(Theme.tag).foregroundStyle(Theme.textTertiary).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(Formatters.rowTime(draft.date))
                            .font(Theme.meta).foregroundStyle(Theme.textTertiary).monospacedDigit()
                    }
                    Text(preview)
                        .font(Theme.bodySmall)
                        .foregroundStyle(draft.text.isEmpty ? Theme.textTertiary : Theme.textSecondary)
                        .lineLimit(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            HStack(spacing: 8) {
                Button(action: onEdit) {
                    Label("Edit", systemImage: "square.and.pencil").font(Self.buttonFont)
                }
                .buttonStyle(OutlineButtonStyle(compact: true))
                Button(role: .destructive, action: onDelete) {
                    Label("Delete", systemImage: "trash").font(Self.buttonFont)
                }
                .buttonStyle(DangerOutlineButtonStyle())
                Spacer()
            }
        }
        .padding(.top, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) {
            HorizontalLine()
                .stroke(Theme.state(Self.tone).opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                .frame(height: 1)
                .allowsHitTesting(false)
        }
        .contextMenu {
            Button(action: onEdit) { Label("Edit draft", systemImage: "square.and.pencil") }
            Button(role: .destructive, action: onDelete) { Label("Delete draft", systemImage: "trash") }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Draft")
    }
}

/// A line through the middle of its frame, edge to edge: stroked with a
/// dash, it is the rule over an unsent draft.
private struct HorizontalLine: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

/// The small `OutlineButtonStyle` (its `compact` measures) in the danger
/// colour, for a draft's Delete beside its Edit: deleting is danger
/// writing in an outline, never a fill, and the shared capsule is ink
/// only.
private struct DangerOutlineButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.sans(.footnote, .semibold))
            .foregroundStyle(Theme.dangerText)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().strokeBorder(Theme.dangerText, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Capsule())
    }
}

/// The reply button's three choices.
enum ReplyKind: String, CaseIterable, Identifiable {
    case reply, replyAll, forward
    var id: String { rawValue }

    var title: String {
        switch self {
        case .reply: "Reply"
        case .replyAll: "Reply all"
        case .forward: "Forward"
        }
    }

    var systemImage: String {
        switch self {
        case .reply: "arrowshape.turn.up.left"
        case .replyAll: "arrowshape.turn.up.left.2"
        case .forward: "arrowshape.turn.up.right"
        }
    }
}

/// One message as the inbox row: sender · time, one snippet line, and a
/// hairline under it; an unread one has its sender in bold under the
/// highlighter (MessageHeaderLine), and no bar on its edge. Expanded, it
/// stays on the same paper with the recipients and the body, and its •••
/// at the end of the "to" line (or a long press on the header line)
/// replies to or forwards this message, and holds its Advanced menu
/// (Copy original HTML · Copy plain text · Show headers:
/// docs/specs/message-advanced.md). The thread's last message ends
/// with the Mac's reply pills (`replyFoot`). The body is outside that
/// menu on purpose: a context menu on the whole row took the long press
/// before the web view or the text view saw it, so no selection could
/// ever start in a message on the phone.
struct MessageRow: View {
    let message: MessageItem
    let expanded: Bool
    var attachments: [AttachmentItem] = []
    /// The thread's people by address, for the "to" line.
    var names: [String: String] = [:]
    /// The row's surface, as the thread's chrome shapes it
    /// (`ThreadChrome.rowShape`): its hover tint and its fill take it.
    var shape = ThreadChrome.rowShape(first: false, last: false)
    /// A hairline under the row, parting it from the next: every message
    /// but the thread's last (the last row of a group has none).
    var ruled = true
    /// Ends with Reply · Reply all · Forward (the Mac's last message).
    var replyFoot = false
    /// The sender's name and the "to" line were used (MessageHeaderLine).
    var onPerson: ((PersonAction) -> Void)?
    let onToggle: () -> Void
    let onAction: (ReplyKind) -> Void
    /// One of the message's Advanced actions was chosen (MessageAdvanced).
    let onAdvanced: (MessageAdvancedAction) -> Void

    /// The message's files: not a picture the body already shows (a
    /// signature logo), which is not offered again as a file.
    private var files: [AttachmentItem] {
        attachments.filter { !InlineImages.isShownInline($0, in: message.bodyHTML) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                // The header the composer's history shows too
                // (MessageHeaderLine), with this row's ••• ending its
                // "to" line.
                MessageHeaderLine(message: message, expanded: expanded, names: names,
                                  hasAttachments: !files.isEmpty, onPerson: onPerson) {
                    if expanded { actionsMenu }
                }
            }
            .buttonStyle(.plain)
            .contextMenu { menuItems }
            if expanded {
                // Received mail can be translated from a selection; what the
                // user wrote themselves is theirs to read.
                MessageBodyView(html: message.bodyHTML, text: message.bodyText ?? message.snippet,
                                senderAddress: message.fromAddress,
                                inlineImages: attachments.filter { $0.contentId != nil },
                                translatable: !message.isMine)
                    .padding(.top, 12)
                if !files.isEmpty {
                    AttachmentChips(attachments: files).padding(.top, 10)
                }
            }
            // Under a closed last message too (everything collapsed):
            // the pills are the Mac's only reply buttons.
            if replyFoot {
                ThreadReplyFoot(onAction: onAction).padding(.top, expanded ? 14 : 10)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, expanded ? 14 : 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .threadRowHover(!expanded, in: shape)
        .threadRowSurface(expanded ? ThreadChrome.openRow : ThreadChrome.closedRow, in: shape)
        .overlay(alignment: .bottom) {
            // The rule between two messages, as wide as their text: on
            // the row's own bottom edge, under its padding, so nothing
            // lies over the message's web view and nothing is clipped.
            if ruled {
                RowRule().padding(.horizontal, 16).allowsHitTesting(false)
            }
        }
    }

    /// What the ••• and the long press on the header line both offer:
    /// one list, so the two cannot come apart.
    @ViewBuilder private var menuItems: some View {
        ForEach(ReplyKind.allCases) { kind in
            Button { onAction(kind) } label: { Label(kind.title, systemImage: kind.systemImage) }
        }
        Divider()
        MessageAdvancedMenu(run: onAdvanced)
    }

    private var actionsMenu: some View {
        Menu {
            menuItems
        } label: {
            Image(systemName: "ellipsis").font(Theme.glyph(.secondary, .semibold)).foregroundStyle(Theme.textTertiary)
                .frame(width: ThreadChrome.actionsSize.width, height: ThreadChrome.actionsSize.height)
                // 28 × 22 as drawn on the phone; 44 × 44 to the finger.
                .tapArea(horizontal: 8, vertical: 11)
        }
        .labelOnlyMenu()
        .threadIconHover()
        .help("Actions for this message")
        .accessibilityLabel("Actions for this message")
    }
}

/// The folded middle of a long thread: "4 earlier messages", as a quiet
/// ruled row in the mono between the rows it stands for — a count, not
/// one more message.
private struct EarlierRow: View {
    let count: Int
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.down").font(Theme.glyph(.caption2, .bold))
                Text("\(count) earlier messages").font(Theme.tag)
                Spacer()
            }
            .foregroundStyle(Theme.textTertiary)
            .padding(.horizontal, 16).padding(.vertical, 6)
            // The line is some 28 pt tall: taller to the finger.
            .tapArea(vertical: 8)
            .threadRowHover()
            .background(ThreadChrome.closedRow)
            // Ruled like the messages around it: the fold is never last.
            .overlay(alignment: .bottom) {
                RowRule().padding(.horizontal, 16).allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
    }
}
