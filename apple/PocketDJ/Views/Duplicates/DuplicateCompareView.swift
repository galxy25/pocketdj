#if !os(tvOS)
import SwiftUI

// ============================================================================
// MARK: - Compare versions
// ============================================================================
//
// Two copies of one playlist, flipped in place. The logic (rows, marks, the merge preview, the actions) is in
// `DuplicateCompareModel`; this file only draws it. Spec: docs/design/playlist-duplicates.md §3.
//
// Layout: a sheet. Narrow (iPhone, compact iPad): one column, the version control flips in place. Wide (Mac, iPad,
// Vision Pro): one row shows both versions side by side. Arrow keys flip; Option-arrows jump between differences;
// Command-Return is Merge unique; Escape closes.

struct DuplicateCompareView: View {
    @State private var model: DuplicateCompareModel
    @State private var wide = false
    @State private var jumpTo: String?
    @Environment(\.dismiss) private var dismiss

    init(group: DuplicateGroup, store: DuplicateCompareStore, actionsEnabled: Bool) {
        _model = State(initialValue: DuplicateCompareModel(group: group, store: store, actionsEnabled: actionsEnabled))
    }

    /// One segment of the version control: a version, or the Merged tab.
    private enum Choice: Hashable {
        case version(Int)
        case merged
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                Divider()
                rowsList
                if model.actionsEnabled {
                    Divider()
                    actionArea
                }
            }
            .onGeometryChange(for: Bool.self, of: { $0.size.width >= 760 }, action: { wide = $0 })
            .navigationTitle(model.title)
            #if !os(macOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityLabel("Close without changing anything")
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        jumpTo = model.nextDifference(after: jumpTo, forward: false)
                    } label: {
                        Label("Previous difference", systemImage: "chevron.up")
                    }
                    .keyboardShortcut(.upArrow, modifiers: .option)
                    .disabled(model.isMergedTab)
                    .accessibilityLabel("Previous difference")

                    Button {
                        jumpTo = model.nextDifference(after: jumpTo, forward: true)
                    } label: {
                        Label("Next difference", systemImage: "chevron.down")
                    }
                    .keyboardShortcut(.downArrow, modifiers: .option)
                    .disabled(model.isMergedTab)
                    .accessibilityLabel("Next difference")
                }
            }
        }
        .task(id: model.previewRequest) { await model.loadPreview() }
    }

    // MARK: Header

    private var choice: Binding<Choice> {
        Binding(
            get: { model.isMergedTab ? .merged : .version(model.selected) },
            set: { value in
                switch value {
                case .merged:
                    model.showTab(.merged)
                case .version(let index):
                    model.showTab(.versions)
                    model.select(index)
                }
            })
    }

    private var filter: Binding<DuplicateCompareModel.Filter> {
        Binding(get: { model.filter }, set: { model.setFilter($0) })
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Version to show", selection: choice) {
                ForEach(0..<model.group.versions.count, id: \.self) { index in
                    Text(model.label(index)).tag(Choice.version(index))
                }
                Text("Merged").tag(Choice.merged)
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Version to show")

            if model.isMergedTab {
                Text("What Merge unique would save, read against \(model.label(model.mergeBaseIndex)).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(model.summaryLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(model.onlyHereCount) only here · \(model.missingHereCount) missing here")
                    .font(.subheadline.weight(.medium))
                    .accessibilityLabel("\(model.onlyHereCount) songs only in this version, \(model.missingHereCount) missing from it")
            }

            Picker("Which rows", selection: filter) {
                Text("All songs").tag(DuplicateCompareModel.Filter.all)
                Text("Differences").tag(DuplicateCompareModel.Filter.differences)
            }
            .pickerStyle(.segmented)
            .disabled(model.isMergedTab)
            .accessibilityLabel("Which rows to show")
        }
        .padding()
    }

    // MARK: Rows

    private var rowsList: some View {
        ScrollViewReader { proxy in
            List {
                if wide && !model.isMergedTab && model.group.versions.count == 2 {
                    sideBySideHeader
                }
                ForEach(model.visibleRows) { row in
                    if row.startsChapter, !row.chapter.isEmpty {
                        Text(row.chapter)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                            .id("chapter|" + row.id)
                    }
                    DuplicateCompareRowView(row: row, sideBySide: wide && !model.isMergedTab,
                                            isMerged: model.isMergedTab)
                        .id(row.id)
                }
            }
            .listStyle(.plain)
            .onKeyPress(.leftArrow) {
                guard !model.isMergedTab else { return .ignored }
                model.step(by: -1)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                guard !model.isMergedTab else { return .ignored }
                model.step(by: 1)
                return .handled
            }
            .onChange(of: jumpTo) { _, id in
                guard let id else { return }
                withAnimation { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private var sideBySideHeader: some View {
        HStack(spacing: 12) {
            Text(model.label(model.selected))
                .font(.caption.weight(.semibold))
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            Divider()
            Text(model.label(model.compared))
                .font(.caption.weight(.semibold))
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    // MARK: Actions

    private var actionArea: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let message = model.message {
                HStack(alignment: .firstTextBaseline) {
                    Text(message)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.undoKey != nil {
                        Button("Undo") { model.undo() }
                            .accessibilityLabel("Undo this change")
                    }
                }
            }
            if model.isMergedTab {
                mergedDetails
            } else if !model.keepLine.isEmpty {
                Text(model.keepLine)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.isMergedTab, !model.mergeRemovalLine.isEmpty {
                Text(model.mergeRemovalLine)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.pendingRemoval != nil {
                removalConfirmation
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { buttonSet }
                    VStack(alignment: .leading, spacing: 8) { buttonSet }
                }
            }
        }
        .padding()
    }

    /// Asked before Keep this or Merge unique removes the other copy of a same-name pair.
    private var removalConfirmation: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.confirmationLine)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Cancel") { model.cancelRemoval() }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Cancel: keep both playlists as they are")
                Button("Remove the copy", role: .destructive) { Task { await model.confirmRemoval() } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Remove the copy and continue")
            }
        }
    }

    private var mergedDetails: some View {
        VStack(alignment: .leading, spacing: 6) {
            Menu {
                ForEach(0..<model.group.versions.count, id: \.self) { index in
                    Button(model.label(index)) { model.setMergeBase(index) }
                }
            } label: {
                Text("Starting from \(model.label(model.mergeBaseIndex))")
            }
            .accessibilityLabel("Start the merge from another version")

            Toggle("Put back songs removed here", isOn: Binding(
                get: { model.putBackRemoved },
                set: { model.setPutBackRemoved($0) }))
                .font(.footnote)

            if model.isPreviewLoading {
                ProgressView("Working out the merge")
            } else if let preview = model.preview {
                Text(mergeSummary(preview))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(preview.settingLines, id: \.self) { line in
                    Text(line)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func mergeSummary(_ preview: DuplicateMergePreview) -> String {
        let added = preview.result.added
        var text = "Merge unique adds \(added == 1 ? "1 song" : "\(added) songs")."
        let leftOut = preview.result.leftOutAsRemoved.count
        if leftOut > 0 {
            text += " \(leftOut == 1 ? "1 song" : "\(leftOut) songs") stay out because they were removed here."
        }
        return text
    }

    /// In a same-name group Keep both is the default (prominent, ⌘Return); Merge unique is the default otherwise.
    @ViewBuilder
    private var buttonSet: some View {
        if model.confirmsRemoval {
            Button("Keep both") { Task { await model.keepBoth() } }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canAct)
                .accessibilityLabel("Keep both: keep both playlists")
        } else {
            Button("Keep both") { Task { await model.keepBoth() } }
                .buttonStyle(.bordered)
                .disabled(!model.canAct)
                .accessibilityLabel("Keep both: add the file as its own playlist")
        }
        Button("Keep this") { Task { await model.keepSelected() } }
            .buttonStyle(.bordered)
            .disabled(!model.canAct || model.isMergedTab)
            .accessibilityLabel("Keep this version as it is")
        if model.confirmsRemoval {
            Button("Merge unique") { Task { await model.mergeUnique() } }
                .buttonStyle(.bordered)
                .disabled(!model.canAct)
                .accessibilityLabel("Merge unique: one playlist with every song from both versions")
        } else {
            Button("Merge unique") { Task { await model.mergeUnique() } }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canAct)
                .accessibilityLabel("Merge unique: one playlist with every song from both versions")
        }
    }
}

// MARK: - One row

private struct DuplicateCompareRowView: View {
    let row: DuplicateCompareRow
    let sideBySide: Bool
    let isMerged: Bool

    var body: some View {
        if sideBySide {
            HStack(alignment: .top, spacing: 12) {
                cell(present: row.mark != .onlyRight)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                Divider()
                cell(present: row.mark != .onlyLeft)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityText)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if let symbol {
                    Image(systemName: symbol)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(row.mark == .onlyRight ? Color.secondary : Color.primary)
                    if !row.detail.isEmpty {
                        Text(row.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                if !row.words.isEmpty {
                    Text(row.words)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityText)
        }
    }

    /// One side of a side-by-side row. A gap says what is missing, in words.
    @ViewBuilder
    private func cell(present: Bool) -> some View {
        if present {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .fixedSize(horizontal: false, vertical: true)
                if !row.detail.isEmpty {
                    Text(row.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            Text(row.words.isEmpty ? "—" : row.words)
                .font(.caption)
                .foregroundStyle(.secondary)
                .italic()
        }
    }

    private var symbol: String? {
        switch row.mark {
        case .both: return nil
        case .onlyLeft: return "plus.circle"
        case .onlyRight: return isMerged ? "minus.circle" : "circle.dashed"
        }
    }

    private var accessibilityText: String {
        var parts = [row.title]
        if !row.detail.isEmpty { parts.append(row.detail) }
        if !row.words.isEmpty { parts.append(row.words) }
        return parts.joined(separator: ", ")
    }
}
#endif
