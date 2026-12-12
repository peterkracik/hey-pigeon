// The Digest sheet (docs/specs/notification-digest.md R15): the threads a
// digest notification counted, exactly those, under Important, Need
// reply, Reminders due and Other. One sheet for the phone, the iPad and
// the Mac; a tap on the notification opens it (`AppModel.openDigest`) and
// a row opens its thread. The rows are the store's as they are now — the
// model reads them when the sheet opens and again when the store changes.
// Over them stands the summary the notification led with, when a model
// wrote one: the model's words, shown as plain text and nothing more —
// never parsed as markup, never a link (`Text(verbatim:)`).
//
// The look is the menu sheets' (docs/specs/marker-look.md), laid out as
// Recent Opens is: the phone and the iPad draw a grouped list
// (`menuCard`), the Mac the same pieces in a column of its own
// (`SheetRows.drawnByList`). A row is the inbox's row (`ThreadRowView`).

import SwiftUI

struct DigestSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let sections = model.digestSections
        Group {
            if SheetRows.drawnByList {
                list(sections)
            } else {
                column(sections)
            }
        }
        // A sheet stands on the raised paper (a step up on dark).
        .background(Theme.raised)
        .sheetSize(.large)
        .task { await model.loadDigest() }
    }

    // MARK: The phone's and the iPad's list

    private func list(_ sections: [Digest.Section]) -> some View {
        List {
            Section {
                if sections.isEmpty { emptyState.padding(.vertical, 6) }
            } header: {
                SheetHeader(title: Digest.title, subtitle: subtitle(sections)) { dismiss() }
            }
            .menuCard()
            if let summary = model.digestSheet?.summary {
                Section {
                    summaryText(summary)
                } header: {
                    SectionTitle(Digest.summaryTitle, systemImage: "sparkles")
                }
                .menuCard()
            }
            ForEach(sections) { section in
                Section {
                    ForEach(section.rows) { row in
                        Button { model.openFromDigest(row) } label: { self.row(row) }
                            .buttonStyle(.plain)
                    }
                } header: {
                    SectionTitle(section.kind.title)
                }
                .menuCard()
            }
        }
        .groupedListStyle()
        // The list's own grouped background, for the sheet's paper.
        .scrollContentBackground(.hidden)
    }

    // MARK: The Mac's column

    /// The sheet's margin on the Mac: Recent Opens'.
    private static let inset: CGFloat = 20

    private func column(_ sections: [Digest.Section]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                SheetHeader(title: Digest.title, subtitle: subtitle(sections)) { dismiss() }
                    .padding(.top, 20)
                    .padding(.horizontal, Self.inset)
                if sections.isEmpty {
                    emptyState
                        .padding(.top, 10)
                        .padding(.horizontal, Self.inset)
                }
                if let summary = model.digestSheet?.summary {
                    SectionTitle(Digest.summaryTitle, systemImage: "sparkles")
                        .padding(.top, 12)
                        .padding(.bottom, 4)
                        .padding(.horizontal, Self.inset)
                    summaryText(summary)
                        .padding(.vertical, 6)
                        .padding(.horizontal, Self.inset)
                }
                ForEach(sections) { section in
                    SectionTitle(section.kind.title)
                        .padding(.top, section.id == sections.first?.id && model.digestSheet?.summary == nil ? 12 : 24)
                        .padding(.bottom, 4)
                        .padding(.horizontal, Self.inset)
                    ForEach(section.rows) { row in
                        Button { model.openFromDigest(row) } label: {
                            self.row(row)
                                .padding(.vertical, 9)
                                .padding(.horizontal, Self.inset)
                        }
                        .buttonStyle(.plain)
                        .threadRowHover()
                        if row.id != section.rows.last?.id {
                            RowRule().padding(.horizontal, Self.inset)
                        }
                    }
                }
            }
            .padding(.bottom, 24)
        }
        // The Mac's lists show no scroll bar.
        .scrollIndicators(.never)
    }

    // MARK: The pieces

    /// The notification's own counts, for the threads as they are now.
    private func subtitle(_ sections: [Digest.Section]) -> String? {
        sections.isEmpty ? nil : Digest.summary(sections)
    }

    /// Every thread of the digest has gone since (deleted here or on
    /// another device); nothing before the first read.
    @ViewBuilder private var emptyState: some View {
        if model.digestLoaded {
            VStack(alignment: .leading, spacing: 4) {
                Text(Digest.emptyTitle).font(Theme.sans(.body, .medium)).foregroundStyle(Theme.textPrimary)
                Text(Digest.emptyDetail).font(Theme.bodySmall).foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }

    /// The model's sentences. Verbatim: what a model wrote about mail is
    /// text to read, not markup to render and not a link to follow.
    private func summaryText(_ summary: String) -> some View {
        Text(verbatim: summary)
            .font(Theme.text(.row)).lineSpacing(4).foregroundStyle(Theme.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }

    private func row(_ row: ThreadRow) -> some View {
        ThreadRowView(row: row, showAccountDot: model.accounts.count > 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }
}
