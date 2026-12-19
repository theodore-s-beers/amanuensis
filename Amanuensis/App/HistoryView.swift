import SwiftUI
import UIKit

struct HistoryView: View {
  @Environment(\.dismiss) private var dismiss
  @ObservedObject var store: EditorStore

  @State private var granularity: HistoryTimeline.Granularity = .sessions
  @State private var branchFilter: HistoryTimeline.BranchFilter = .currentBranch
  @State private var searchQuery = ""
  @State private var searchLimit = 50
  @State private var loadedTimeline: (key: TimelineKey, entries: [HistoryTimeline.Entry])?
  @State private var loadedSearch: (scope: SearchScope, result: HistorySearch.SearchResult)?
  @State private var loadedSearchError: (scope: SearchScope, message: String)?
  @State private var inspectedEntry: HistoryTimeline.Entry?
  @State private var copiedKey: String?

  private var trimmedQuery: String {
    searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var isSearching: Bool { !trimmedQuery.isEmpty }

  private var activeTimelineKey: TimelineKey {
    TimelineKey(
      head: store.book.head,
      revisionCount: store.book.revisions.count,
      granularity: granularity,
      branchFilter: branchFilter)
  }

  private var activeSearchScope: SearchScope {
    SearchScope(
      head: store.book.head,
      revisionCount: store.book.revisions.count,
      query: trimmedQuery,
      branchFilter: branchFilter)
  }

  private struct TimelineKey: Equatable {
    let head: UUID
    let revisionCount: Int
    let granularity: HistoryTimeline.Granularity
    let branchFilter: HistoryTimeline.BranchFilter
  }

  private struct SearchScope: Equatable {
    let head: UUID
    let revisionCount: Int
    let query: String
    let branchFilter: HistoryTimeline.BranchFilter
  }

  private struct SearchKey: Equatable {
    let scope: SearchScope
    let limit: Int
  }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        controlsBar
        Divider().overlay(Theme.border)
        if isSearching {
          searchResultsList
        } else {
          timelineList
        }
      }
      .background(Theme.background.ignoresSafeArea())
      .navigationTitle("Revision history")
      .navigationBarTitleDisplayMode(.inline)
      .solarizedNavigationBar()
      .searchable(
        text: $searchQuery,
        placement: .navigationBarDrawer(displayMode: .always),
        prompt: "Search document history"
      )
      .onChange(of: trimmedQuery) { _, _ in
        searchLimit = 50
      }
      .onChange(of: branchFilter) { _, _ in
        searchLimit = 50
      }
      .toolbar {
        if !isSearching {
          ToolbarItem(placement: .topBarLeading) {
            Menu {
              Picker("Grouping", selection: $granularity) {
                Text("Editing sessions").tag(HistoryTimeline.Granularity.sessions)
                Text("All revisions").tag(HistoryTimeline.Granularity.raw)
              }
            } label: {
              Label(
                granularity == .sessions ? "Sessions" : "All revisions",
                systemImage: granularity == .sessions
                  ? "rectangle.3.group" : "list.bullet"
              )
              .labelStyle(.titleAndIcon)
              .font(.subheadline)
            }
          }
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button("Done") { dismiss() }
        }
      }
      .navigationDestination(item: $inspectedEntry) { entry in
        RevisionDetailView(store: store, entry: entry) {
          dismiss()
        }
      }
      .task(id: activeTimelineKey) {
        let key = activeTimelineKey
        let book = store.book
        let computed = await Task.detached(priority: .userInitiated) {
          HistoryTimeline.entries(
            in: book, granularity: key.granularity, branchFilter: key.branchFilter)
        }.value
        guard !Task.isCancelled else { return }
        loadedTimeline = (key, computed)
      }
      .task(id: SearchKey(scope: activeSearchScope, limit: searchLimit)) {
        let scope = activeSearchScope
        guard !scope.query.isEmpty else {
          loadedSearch = nil
          loadedSearchError = nil
          return
        }
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled else { return }
        let book = store.book
        let includeAbandoned = scope.branchFilter == .allBranches
        let limit = searchLimit
        do {
          let result = try await Task.detached(priority: .userInitiated) {
            try HistorySearch.search(
              query: scope.query,
              in: book,
              caseSensitive: false,
              includeAbandonedBranches: includeAbandoned,
              limit: limit,
              offset: 0)
          }.value
          guard !Task.isCancelled else { return }
          loadedSearch = (scope, result)
          loadedSearchError = nil
        } catch {
          guard !Task.isCancelled else { return }
          loadedSearch = nil
          loadedSearchError = (scope, error.localizedDescription)
        }
      }
    }
    .solarizedSheet()
  }

  private var controlsBar: some View {
    Picker("Branch filter", selection: $branchFilter) {
      Text("Current branch").tag(HistoryTimeline.BranchFilter.currentBranch)
      Text("All branches").tag(HistoryTimeline.BranchFilter.allBranches)
    }
    .pickerStyle(.segmented)
    .padding(.horizontal)
    .padding(.vertical, 8)
  }

  @ViewBuilder
  private var timelineList: some View {
    if let loaded = loadedTimeline, loaded.key == activeTimelineKey {
      List(loaded.entries) { entry in
        Button {
          inspectedEntry = entry
        } label: {
          TimelineRow(entry: entry)
        }
        .buttonStyle(.plain)
        .listRowBackground(Theme.background)
        .listRowSeparatorTint(Theme.border)
      }
      .listStyle(.plain)
      .scrollContentBackground(.hidden)
      .background(Theme.background)
    } else {
      ProgressView("Loading history…")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  @ViewBuilder
  private var searchResultsList: some View {
    let scope = activeSearchScope
    if let error = loadedSearchError, error.scope == scope {
      ContentUnavailableView(
        "Search unavailable",
        systemImage: "exclamationmark.triangle",
        description: Text(error.message))
    } else if let loaded = loadedSearch, loaded.scope == scope {
      let result = loaded.result
      if result.matches.isEmpty {
        ContentUnavailableView.search(text: trimmedQuery)
      } else {
        List {
          Section {
            ForEach(Array(result.matches.enumerated()), id: \.offset) { index, match in
              let key = "\(match.lastPresentRevisionID.uuidString)-\(match.startLine)-\(index)"
              SearchMatchRow(
                match: match,
                isCopied: copiedKey == key,
                onCopy: {
                  UIPasteboard.general.string = Self.cleanedPassageText(match.text)
                  copiedKey = key
                  Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    if copiedKey == key { copiedKey = nil }
                  }
                },
                onOpenRevision: {
                  if let entry = HistoryTimeline.entry(
                    for: match.lastPresentRevisionID, in: store.book)
                  {
                    inspectedEntry = entry
                  }
                })
              .listRowBackground(Theme.background)
              .listRowSeparatorTint(Theme.border)
            }
          } header: {
            Text(
              result.totalCount == 1
                ? "1 matching passage"
                : "\(result.totalCount) matching passages"
            )
            .foregroundStyle(Theme.secondaryText)
          } footer: {
            if result.truncated {
              Text("Showing top matches; refine your search query to narrow results.")
                .foregroundStyle(Theme.secondaryText)
            }
          }

          if result.hasMore {
            Button("Load more matches") {
              searchLimit += 50
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .listRowBackground(Theme.background)
          }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.background)
      }
    } else {
      ProgressView("Searching history…")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  fileprivate static func cleanedPassageText(_ text: String) -> String {
    text.hasSuffix("\r") ? String(text.dropLast()) : text
  }
}

// MARK: - Timeline & Search Rows

private struct TimelineRow: View {
  let entry: HistoryTimeline.Entry

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 6) {
        Text(entry.displayTitle)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(Theme.primaryText)
        Spacer(minLength: 4)
        if entry.isHead {
          HistoryBadge(title: "Current", color: Theme.accent)
        }
        if !entry.onCurrentBranch {
          HistoryBadge(title: "Abandoned branch", color: Theme.orange)
        }
        if entry.isBranchPoint {
          Image(systemName: "arrow.triangle.branch")
            .font(.caption2)
            .foregroundStyle(Theme.secondaryText)
            .accessibilityLabel("Branch point")
        }
        Image(systemName: "chevron.right")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(Theme.tertiaryText)
      }

      Text(entry.snippet)
        .font(.subheadline)
        .foregroundStyle(entry.isRoot ? Theme.secondaryText : Theme.primaryText)
        .lineLimit(2)

      HStack(spacing: 6) {
        Text(entry.endDate.formatted(date: .abbreviated, time: .shortened))
        if entry.revisionCount > 1 {
          Text("· \(entry.revisionCount) edits")
        }
      }
      .font(.caption)
      .foregroundStyle(Theme.secondaryText)
    }
    .padding(.vertical, 2)
    .contentShape(Rectangle())
  }
}

private struct SearchMatchRow: View {
  let match: HistorySearch.Match
  let isCopied: Bool
  let onCopy: () -> Void
  let onOpenRevision: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(HistoryView.cleanedPassageText(match.text))
        .font(.body)
        .foregroundStyle(Theme.primaryText)
        .lineLimit(4)
        .textSelection(.enabled)

      HStack(spacing: 6) {
        if match.inCurrentDocument {
          HistoryBadge(title: "In current draft", color: Theme.accent)
        } else if let deletedDate = match.deletedDate {
          HistoryBadge(
            title: "Deleted \(deletedDate.formatted(date: .abbreviated, time: .shortened))",
            color: Theme.red)
        } else {
          HistoryBadge(title: "Earlier version", color: Theme.secondaryText)
        }
        if !match.onCurrentBranch {
          HistoryBadge(title: "Abandoned branch", color: Theme.orange)
        }
        Spacer(minLength: 4)
        Text(
          match.startLine == match.endLine
            ? "Line \(match.startLine)"
            : "Lines \(match.startLine)–\(match.endLine)"
        )
        .font(.caption)
        .foregroundStyle(Theme.secondaryText)
      }

      HStack(spacing: 12) {
        Button {
          onCopy()
        } label: {
          Label(isCopied ? "Copied" : "Copy passage", systemImage: isCopied ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)

        Button {
          onOpenRevision()
        } label: {
          Label("Open revision", systemImage: "doc.text.magnifyingglass")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
    }
    .padding(.vertical, 4)
  }
}

struct HistoryBadge: View {
  let title: String
  let color: Color

  var body: some View {
    Text(title)
      .font(.caption2.weight(.medium))
      .foregroundStyle(color)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(color.opacity(0.12), in: Capsule())
  }
}

// MARK: - Revision Detail & Diff View

private struct RevisionDetailView: View {
  enum PreviewMode: String, CaseIterable {
    case diffVsCurrent = "vs. Current"
    case stepChanges = "This step"
    case fullText = "Full text"
  }

  @ObservedObject var store: EditorStore
  let entry: HistoryTimeline.Entry
  let onRestored: () -> Void

  @State private var mode: PreviewMode
  @State private var loaded: LoadedRevision?
  @State private var loadFailed = false
  @State private var copied = false

  private struct LoadedRevision {
    let headID: UUID
    let revisionCount: Int
    let onCurrentBranch: Bool
    let isBranchPoint: Bool
    let targetText: String
    let diffVsCurrent: HistorySearch.StructuredDiff
    let diffThisStep: HistorySearch.StructuredDiff?
  }

  private struct DetailKey: Equatable {
    let revisionID: UUID
    let head: UUID
    let revisionCount: Int
  }

  private var isCurrentHead: Bool {
    entry.revisionID == store.book.head
  }

  private var loadedMatchesCurrentStore: Bool {
    guard let loaded else { return false }
    return loaded.headID == store.book.head && loaded.revisionCount == store.book.revisions.count
  }

  private var resolvedOnCurrentBranch: Bool {
    if isCurrentHead { return true }
    if let loaded, loadedMatchesCurrentStore { return loaded.onCurrentBranch }
    return entry.onCurrentBranch
  }

  private var resolvedIsBranchPoint: Bool {
    if let loaded, loadedMatchesCurrentStore { return loaded.isBranchPoint }
    return entry.isBranchPoint
  }

  init(store: EditorStore, entry: HistoryTimeline.Entry, onRestored: @escaping () -> Void) {
    self.store = store
    self.entry = entry
    self.onRestored = onRestored
    _mode = State(initialValue: entry.revisionID == store.book.head ? .stepChanges : .diffVsCurrent)
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      Picker("Preview mode", selection: $mode) {
        ForEach(PreviewMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }
      .pickerStyle(.segmented)
      .padding(.horizontal)
      .padding(.bottom, 10)
      Divider()

      if loadFailed {
        ContentUnavailableView(
          "Revision unavailable",
          systemImage: "exclamationmark.triangle",
          description: Text("This revision could not be reconstructed."))
      } else if let loaded {
        ScrollView {
          VStack(alignment: .leading, spacing: 12) {
            switch mode {
            case .diffVsCurrent:
              if loadedMatchesCurrentStore {
                diffSection(
                  diff: loaded.diffVsCurrent,
                  summary: isCurrentHead
                    ? "This is the current draft."
                    : loaded.diffVsCurrent.identical
                      ? "Identical to current draft."
                      : "Restoring this version: +\(loaded.diffVsCurrent.linesAdded) −\(loaded.diffVsCurrent.linesRemoved) lines",
                  emptyMessage: isCurrentHead
                    ? "This is the current draft."
                    : "This version is identical to your current draft.")
              } else {
                ProgressView("Updating comparison…")
                  .frame(maxWidth: .infinity)
                  .padding(.top, 32)
              }
            case .stepChanges:
              if let stepDiff = loaded.diffThisStep {
                diffSection(
                  diff: stepDiff,
                  summary: stepDiff.identical
                    ? "No net changes in this step."
                    : entry.revisionCount > 1
                      ? "Changes across \(entry.revisionCount) edits: +\(stepDiff.linesAdded) −\(stepDiff.linesRemoved) lines"
                      : "Changes in this revision: +\(stepDiff.linesAdded) −\(stepDiff.linesRemoved) lines",
                  emptyMessage: "No net changes in this step.")
              } else {
                ContentUnavailableView(
                  "Initial document",
                  systemImage: "doc",
                  description: Text("This is the initial empty document state."))
              }
            case .fullText:
              Text(loaded.targetText.isEmpty ? "Empty document" : loaded.targetText)
                .font(.body)
                .foregroundStyle(loaded.targetText.isEmpty ? Theme.secondaryText : Theme.primaryText)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
          }
        }
      } else {
        ProgressView("Loading revision…")
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .background(Theme.background.ignoresSafeArea())
    .navigationTitle(entry.displayTitle)
    .navigationBarTitleDisplayMode(.inline)
    .solarizedNavigationBar()
    .safeAreaInset(edge: .bottom) {
      if let loaded {
        VStack(spacing: 0) {
          Divider().overlay(Theme.border)
          HStack(spacing: 12) {
            Button {
              UIPasteboard.general.string = loaded.targetText
              copied = true
              Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
              }
            } label: {
              Label(copied ? "Copied" : "Copy text", systemImage: copied ? "checkmark" : "doc.on.doc")
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(loaded.targetText.isEmpty)

            Button {
              if store.restore(entry.revisionID) {
                onRestored()
              }
            } label: {
              Text("Restore this version")
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!loadedMatchesCurrentStore || loaded.diffVsCurrent.identical || store.locked)
          }
          .padding()
          .background(Theme.surface)
        }
      }
    }
    .task(
      id: DetailKey(
        revisionID: entry.revisionID,
        head: store.book.head,
        revisionCount: store.book.revisions.count)
    ) {
      let book = store.book
      let entry = self.entry
      do {
        let computed = try await Task.detached(priority: .userInitiated) { () -> LoadedRevision in
          let targetText = try book.content(at: entry.revisionID)
          let diffVsCurrent = HistorySearch.structuredDiff(from: book.text, to: targetText)
          let diffThisStep: HistorySearch.StructuredDiff?
          if let baseID = entry.baseRevisionID {
            let baseText = try book.content(at: baseID)
            diffThisStep = HistorySearch.structuredDiff(from: baseText, to: targetText)
          } else {
            diffThisStep = nil
          }
          let branchIDs = HistorySearch.currentBranchIDs(in: book)
          let childCounts = HistorySearch.childCounts(in: book)
          return LoadedRevision(
            headID: book.head,
            revisionCount: book.revisions.count,
            onCurrentBranch: branchIDs.contains(entry.revisionID),
            isBranchPoint: (childCounts[entry.revisionID] ?? 0) > 1,
            targetText: targetText,
            diffVsCurrent: diffVsCurrent,
            diffThisStep: diffThisStep)
        }.value
        guard !Task.isCancelled else { return }
        loaded = computed
        loadFailed = false
      } catch {
        guard !Task.isCancelled else { return }
        loaded = nil
        loadFailed = true
      }
    }
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Text(entry.endDate.formatted(date: .abbreviated, time: .shortened))
          .font(.caption)
          .foregroundStyle(Theme.secondaryText)
        if entry.revisionCount > 1 {
          Text("· \(entry.revisionCount) edits")
            .font(.caption)
            .foregroundStyle(Theme.secondaryText)
        }
        Spacer(minLength: 4)
        if isCurrentHead {
          HistoryBadge(title: "Current", color: Theme.accent)
        }
        if !resolvedOnCurrentBranch {
          HistoryBadge(title: "Abandoned branch", color: Theme.orange)
        }
        if resolvedIsBranchPoint {
          HistoryBadge(title: "Branch point", color: Theme.secondaryText)
        }
      }
    }
    .padding(.horizontal)
    .padding(.vertical, 8)
  }

  @ViewBuilder
  private func diffSection(
    diff: HistorySearch.StructuredDiff,
    summary: String,
    emptyMessage: String
  ) -> some View {
    if diff.identical {
      ContentUnavailableView(
        "No differences",
        systemImage: "checkmark.circle",
        description: Text(emptyMessage))
        .padding(.top, 24)
    } else if diff.lines.isEmpty {
      ContentUnavailableView(
        "Encoding difference",
        systemImage: "character.book.closed",
        description: Text("The text differs only in Unicode normalization or byte encoding."))
        .padding(.top, 24)
    } else {
      VStack(alignment: .leading, spacing: 0) {
        Text(summary)
          .font(.caption)
          .foregroundStyle(Theme.secondaryText)
          .padding(.horizontal)
          .padding(.top, 10)
          .padding(.bottom, 8)

        LazyVStack(alignment: .leading, spacing: 0) {
          ForEach(diff.lines) { line in
            DiffLineRow(line: line)
          }
        }
      }
    }
  }
}

struct DiffLineRow: View {
  let line: HistorySearch.DiffLine

  var body: some View {
    switch line.kind {
    case .hunkHeader:
      Text(line.text)
        .font(.caption.monospaced())
        .foregroundStyle(Theme.secondaryText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Theme.surface)
    case .context, .removed, .added:
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(lineNumberLabel)
          .font(.caption2.monospacedDigit())
          .foregroundStyle(Theme.secondaryText)
          .frame(width: 30, alignment: .trailing)
        Text(marker)
          .font(.callout.monospaced().weight(.semibold))
          .foregroundStyle(markerColor)
          .frame(width: 12, alignment: .center)
        Text(displayText)
          .font(.callout)
          .foregroundStyle(Theme.primaryText)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
        if hasCarriageReturn {
          Text("CRLF")
            .font(.caption2.monospaced())
            .foregroundStyle(Theme.secondaryText)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 3))
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 3)
      .background(rowBackground)
    }
  }

  private var hasCarriageReturn: Bool {
    line.text.hasSuffix("\r")
  }

  private var lineNumberLabel: String {
    if let n = line.newLineNumber { return "\(n)" }
    if let o = line.oldLineNumber { return "\(o)" }
    return ""
  }

  private var marker: String {
    switch line.kind {
    case .added: return "+"
    case .removed: return "−"
    case .context, .hunkHeader: return " "
    }
  }

  private var markerColor: Color {
    switch line.kind {
    case .added: return Theme.green
    case .removed: return Theme.red
    case .context, .hunkHeader: return Theme.secondaryText
    }
  }

  private var rowBackground: Color {
    switch line.kind {
    case .added: return Theme.green.opacity(0.14)
    case .removed: return Theme.red.opacity(0.14)
    case .context, .hunkHeader: return .clear
    }
  }

  private var displayText: String {
    let cleaned = line.text.hasSuffix("\r") ? String(line.text.dropLast()) : line.text
    return cleaned.isEmpty ? " " : cleaned
  }
}

private extension HistoryTimeline.Entry {
  var displayTitle: String {
    if isRoot { return "New document" }
    switch origin {
    case .writer:
      return revisionCount > 1 ? "Editing session" : "Writer"
    case .assistant:
      return "Assistant"
    case .restoration:
      return "Restored version"
    }
  }
}
