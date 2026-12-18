import Foundation

enum ProposalPreview {
  enum Status: Sendable, Equatable {
    /// Proposal targets the current head and can be applied cleanly.
    case ready
    /// Proposal was applied and its revision is on the current active branch.
    case applied
    /// Proposal was applied earlier, then undone or branched away from.
    case appliedEarlier
    /// The document changed without applying this proposal.
    case outdated
  }

  /// Immutable content and diff of a proposal against its base revision.
  struct Content: Sendable, Equatable {
    let baseText: String
    let proposedText: String
    let diff: HistorySearch.StructuredDiff
    let snippet: String
  }

  struct Evaluation: Sendable, Equatable {
    let status: Status
    let appliedRevisionID: UUID?
    let baseText: String
    let proposedText: String
    let diff: HistorySearch.StructuredDiff
    let snippet: String
  }

  static func status(
    of proposal: Proposal,
    in book: Notebook,
    currentBranchIDs: Set<UUID>? = nil
  ) -> (status: Status, appliedRevisionID: UUID?) {
    if book.head == proposal.base {
      return (.ready, nil)
    }
    let matching = book.revisions.filter {
      $0.parent == proposal.base
        && $0.origin == .assistant
        && editsMatchByteForByte($0.edits, proposal.edits)
    }
    guard !matching.isEmpty else {
      return (.outdated, nil)
    }
    let branchIDs = currentBranchIDs ?? HistorySearch.currentBranchIDs(in: book)
    if let active = matching.last(where: { branchIDs.contains($0.id) }) {
      return (.applied, active.id)
    }
    return (.appliedEarlier, matching.last?.id)
  }

  static func content(
    for proposal: Proposal,
    in book: Notebook,
    contextLines: Int = 3
  ) throws -> Content {
    let baseText =
      proposal.base == book.head
      ? book.text
      : try book.content(at: proposal.base)
    var bytes = Array(baseText.utf8)
    for edit in proposal.edits {
      try edit.apply(to: &bytes)
    }
    let proposedText = String(decoding: bytes, as: UTF8.self)
    let diff = HistorySearch.structuredDiff(
      from: baseText, to: proposedText, contextLines: contextLines)
    return Content(
      baseText: baseText,
      proposedText: proposedText,
      diff: diff,
      snippet: HistoryTimeline.snippet(for: proposal.edits))
  }

  static func evaluate(
    _ proposal: Proposal,
    in book: Notebook,
    contextLines: Int = 3
  ) throws -> Evaluation {
    let content = try content(for: proposal, in: book, contextLines: contextLines)
    let (status, appliedID) = status(of: proposal, in: book)
    return Evaluation(
      status: status,
      appliedRevisionID: appliedID,
      baseText: content.baseText,
      proposedText: content.proposedText,
      diff: content.diff,
      snippet: content.snippet)
  }

  private static func editsMatchByteForByte(_ lhs: [Edit], _ rhs: [Edit]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    for (a, b) in zip(lhs, rhs) {
      guard
        a.offset == b.offset,
        a.removed.utf8.count == b.removed.utf8.count,
        a.inserted.utf8.count == b.inserted.utf8.count,
        a.removed.utf8.elementsEqual(b.removed.utf8),
        a.inserted.utf8.elementsEqual(b.inserted.utf8)
      else {
        return false
      }
    }
    return true
  }
}
