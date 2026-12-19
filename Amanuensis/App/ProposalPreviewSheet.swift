import SwiftUI

struct PreviewedProposal: Identifiable {
  let id: UUID
  let proposal: Proposal
}

struct ProposalCard: View {
  @ObservedObject var store: EditorStore
  let messageID: UUID
  let proposal: Proposal
  let isVisible: Bool
  let onPreview: () -> Void
  let onApply: () -> Void

  @State private var cardSummary: CardSummary?
  @State private var loadedStatus: (key: StatusKey, status: ProposalPreview.Status)?

  private struct CardSummary: Sendable, Equatable {
    let addedLines: Int?
    let removedLines: Int?
    let snippet: String
  }

  private struct StatusKey: Equatable {
    let head: UUID
    let revisionCount: Int
  }

  private var activeKey: StatusKey? {
    guard isVisible else { return nil }
    return StatusKey(head: store.book.head, revisionCount: store.book.revisions.count)
  }

  private var messageStillExists: Bool {
    store.book.messages.contains { $0.id == messageID }
  }

  private var isReadyNow: Bool {
    proposal.base == store.book.head
  }

  private var resolvedStatus: ProposalPreview.Status? {
    if isReadyNow { return .ready }
    if let key = activeKey, let loadedStatus, loadedStatus.key == key {
      return loadedStatus.status
    }
    return nil
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Text(
          proposal.edits.count == 1
            ? "1 proposed edit"
            : "\(proposal.edits.count) proposed edits"
        )
        .font(.caption.weight(.semibold))
        .foregroundStyle(Theme.primaryText)

        if let added = cardSummary?.addedLines, let removed = cardSummary?.removedLines {
          Text("+\(added) −\(removed)")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(Theme.secondaryText)
        }

        Spacer(minLength: 4)

        if let status = resolvedStatus, status != .ready {
          statusBadge(for: status)
        }
      }

      Text(cardSummary?.snippet ?? " ")
        .font(.subheadline)
        .foregroundStyle(Theme.secondaryText)
        .lineLimit(2, reservesSpace: true)
        .accessibilityHidden(cardSummary == nil)

      HStack(spacing: 8) {
        Button {
          guard messageStillExists else { return }
          onPreview()
        } label: {
          Label("Preview diff", systemImage: "doc.text.magnifyingglass")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(!messageStillExists)

        if isReadyNow {
          Button {
            guard messageStillExists else { return }
            onApply()
          } label: {
            Text(proposal.edits.count == 1 ? "Apply edit" : "Apply edits")
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .disabled(store.locked || !messageStillExists)
        } else {
          Button(inactiveButtonTitle) {}
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(true)
        }
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .strokeBorder(Theme.border, lineWidth: 1)
    )
    // Compute immutable proposal diff line counts and snippet once per proposal message.
    .task(id: messageID) {
      let book = store.book
      let proposal = self.proposal
      let summary = try? await runDetachedCancellable {
        if let content = try? ProposalPreview.content(for: proposal, in: book) {
          return CardSummary(
            addedLines: content.diff.linesAdded,
            removedLines: content.diff.linesRemoved,
            snippet: content.snippet)
        }
        return CardSummary(
          addedLines: nil,
          removedLines: nil,
          snippet: HistoryTimeline.snippet(for: proposal.edits))
      }
      guard !Task.isCancelled else { return }
      cardSummary = summary
    }
    // Refresh only the lightweight application status when visible and history changes.
    .task(id: activeKey) {
      guard let key = activeKey else { return }
      guard proposal.base != key.head else {
        loadedStatus = (key, .ready)
        return
      }
      if let loadedStatus, loadedStatus.key == key {
        return
      }
      let book = store.book
      let proposal = self.proposal
      guard
        let status = try? await runDetachedCancellable({
          ProposalPreview.status(of: proposal, in: book).status
        })
      else {
        return
      }
      guard !Task.isCancelled else { return }
      loadedStatus = (key, status)
    }
  }

  private var inactiveButtonTitle: String {
    switch resolvedStatus {
    case .applied: return "Applied"
    case .appliedEarlier: return "Applied earlier"
    case .outdated: return "Outdated"
    case .ready: return proposal.edits.count == 1 ? "Apply edit" : "Apply edits"
    case nil: return "Checking…"
    }
  }

  @ViewBuilder
  private func statusBadge(for status: ProposalPreview.Status) -> some View {
    switch status {
    case .ready:
      HistoryBadge(title: "Ready", color: Theme.accent)
    case .applied:
      HistoryBadge(title: "Applied", color: Theme.green)
    case .appliedEarlier:
      HistoryBadge(title: "Applied earlier", color: Theme.secondaryText)
    case .outdated:
      HistoryBadge(title: "Outdated", color: Theme.orange)
    }
  }
}

struct ProposalPreviewSheet: View {
  enum PreviewMode: String, CaseIterable {
    case diff = "Diff"
    case proposedText = "Proposed text"
  }

  @Environment(\.dismiss) private var dismiss
  @ObservedObject var store: EditorStore
  @ObservedObject var editor: DocumentEditorController
  let messageID: UUID
  let proposal: Proposal

  @State private var mode: PreviewMode = .diff
  @State private var content: ProposalPreview.Content?
  @State private var loadError: String?
  @State private var loadedStatus: (key: StatusKey, status: ProposalPreview.Status)?

  private struct StatusKey: Equatable {
    let head: UUID
    let revisionCount: Int
  }

  private var activeKey: StatusKey {
    StatusKey(head: store.book.head, revisionCount: store.book.revisions.count)
  }

  private var messageStillExists: Bool {
    store.book.messages.contains { $0.id == messageID }
  }

  private var statusMatchesCurrent: Bool {
    if proposal.base == store.book.head { return true }
    return loadedStatus?.key == activeKey
  }

  private var resolvedStatus: ProposalPreview.Status? {
    if proposal.base == store.book.head { return .ready }
    if let loadedStatus, loadedStatus.key == activeKey {
      return loadedStatus.status
    }
    return nil
  }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        header
        Picker("Preview mode", selection: $mode) {
          ForEach(PreviewMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
        .padding(.bottom, 10)
        Divider().overlay(Theme.border)

        if let loadError {
          ContentUnavailableView(
            "Preview unavailable",
            systemImage: "exclamationmark.triangle",
            description: Text(loadError))
        } else if let content {
          ScrollView {
            VStack(alignment: .leading, spacing: 12) {
              if resolvedStatus == .outdated {
                Text("The document has changed since this proposal was prepared.")
                  .font(.caption)
                  .foregroundStyle(Theme.orange)
                  .padding(.horizontal)
                  .padding(.top, 10)
              }

              switch mode {
              case .diff:
                diffContent(content.diff)
              case .proposedText:
                Text(content.proposedText.isEmpty ? "Empty document" : content.proposedText)
                  .font(.body)
                  .foregroundStyle(content.proposedText.isEmpty ? Theme.secondaryText : Theme.primaryText)
                  .textSelection(.enabled)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .padding()
              }
            }
          }
        } else {
          ProgressView("Preparing preview…")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      .background(Theme.background.ignoresSafeArea())
      .navigationTitle(proposal.edits.count == 1 ? "Proposed edit" : "Proposed edits")
      .navigationBarTitleDisplayMode(.inline)
      .solarizedNavigationBar()
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("Done") { dismiss() }
        }
      }
      .safeAreaInset(edge: .bottom) {
        if content != nil {
          VStack(spacing: 0) {
            Divider().overlay(Theme.border)
            HStack {
              Button {
                guard messageStillExists else {
                  dismiss()
                  return
                }
                if editor.applyProposal(proposal, messageID: messageID, in: store) {
                  dismiss()
                }
              } label: {
                Text(actionButtonTitle(for: resolvedStatus))
                  .frame(maxWidth: .infinity)
              }
              .buttonStyle(.borderedProminent)
              .disabled(
                !messageStillExists
                  || !statusMatchesCurrent
                  || resolvedStatus != .ready
                  || store.locked
              )
            }
            .padding()
            .background(Theme.surface)
          }
        }
      }
      .onChange(of: messageStillExists) { _, exists in
        if !exists { dismiss() }
      }
      .alert(
        "Amanuensis",
        isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })
      ) {
        Button("OK") { store.error = nil }
      } message: {
        Text(store.error ?? "")
      }
      // Compute immutable proposal diff once per previewed message.
      .task(id: messageID) {
        guard messageStillExists else {
          dismiss()
          return
        }
        let book = store.book
        let proposal = self.proposal
        do {
          let computed = try await runDetachedCancellable {
            try ProposalPreview.content(for: proposal, in: book)
          }
          guard !Task.isCancelled else { return }
          content = computed
          loadError = nil
        } catch {
          guard !Task.isCancelled else { return }
          content = nil
          loadError = error.localizedDescription
        }
      }
      // Refresh only lightweight status when history changes.
      .task(id: activeKey) {
        let key = activeKey
        guard proposal.base != key.head else {
          loadedStatus = (key, .ready)
          return
        }
        let book = store.book
        let proposal = self.proposal
        guard
          let status = try? await runDetachedCancellable({
            ProposalPreview.status(of: proposal, in: book).status
          })
        else {
          return
        }
        guard !Task.isCancelled else { return }
        loadedStatus = (key, status)
      }
    }
    .solarizedSheet()
  }

  private var header: some View {
    HStack(spacing: 6) {
      Text(
        proposal.edits.count == 1
          ? "1 edit"
          : "\(proposal.edits.count) edits"
      )
      .font(.caption)
      .foregroundStyle(Theme.secondaryText)
      if let content {
        Text("· +\(content.diff.linesAdded) −\(content.diff.linesRemoved) lines")
          .font(.caption.monospacedDigit())
          .foregroundStyle(Theme.secondaryText)
      }
      Spacer(minLength: 4)
      if let status = resolvedStatus {
        switch status {
        case .ready:
          HistoryBadge(title: "Ready to apply", color: Theme.accent)
        case .applied:
          HistoryBadge(title: "Applied", color: Theme.green)
        case .appliedEarlier:
          HistoryBadge(title: "Applied earlier", color: Theme.secondaryText)
        case .outdated:
          HistoryBadge(title: "Outdated", color: Theme.orange)
        }
      }
    }
    .padding(.horizontal)
    .padding(.vertical, 8)
  }

  @ViewBuilder
  private func diffContent(_ diff: HistorySearch.StructuredDiff) -> some View {
    if diff.identical {
      ContentUnavailableView(
        "No differences",
        systemImage: "checkmark.circle",
        description: Text("This proposal makes no changes to the document."))
        .padding(.top, 24)
    } else if diff.lines.isEmpty {
      ContentUnavailableView(
        "Encoding difference",
        systemImage: "character.book.closed",
        description: Text("This proposal changes Unicode normalization or byte encoding only."))
        .padding(.top, 24)
    } else {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(diff.lines) { line in
          DiffLineRow(line: line)
        }
      }
      .padding(.top, 4)
    }
  }

  private func actionButtonTitle(for status: ProposalPreview.Status?) -> String {
    switch status {
    case .ready:
      return proposal.edits.count == 1 ? "Apply edit" : "Apply edits"
    case .applied:
      return "Already applied"
    case .appliedEarlier:
      return "Applied earlier"
    case .outdated:
      return "Document has changed"
    case nil:
      return "Checking…"
    }
  }
}

private func runDetachedCancellable<T: Sendable>(
  _ operation: @escaping @Sendable () throws -> T
) async throws -> T {
  let task = Task.detached(priority: .userInitiated) {
    try Task.checkCancellation()
    return try operation()
  }
  return try await withTaskCancellationHandler {
    try await task.value
  } onCancel: {
    task.cancel()
  }
}
