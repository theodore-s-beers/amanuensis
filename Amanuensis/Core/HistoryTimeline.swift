import Foundation

enum HistoryTimeline {
  enum Granularity: String, CaseIterable, Sendable {
    case sessions
    case raw
  }

  enum BranchFilter: String, CaseIterable, Sendable {
    case currentBranch
    case allBranches
  }

  struct Entry: Identifiable, Sendable, Equatable, Hashable {
    let revisionID: UUID
    let baseRevisionID: UUID?
    let startDate: Date
    let endDate: Date
    let revisionCount: Int
    let origin: Origin
    let isRoot: Bool
    let isHead: Bool
    let onCurrentBranch: Bool
    let isBranchPoint: Bool
    let bytesInserted: Int
    let bytesRemoved: Int
    let snippet: String

    var id: UUID { revisionID }
  }

  static let defaultPauseThreshold: TimeInterval = 60

  static func entries(
    in book: Notebook,
    granularity: Granularity = .sessions,
    branchFilter: BranchFilter = .currentBranch,
    pauseThreshold: TimeInterval = defaultPauseThreshold
  ) -> [Entry] {
    let branchIDs = HistorySearch.currentBranchIDs(in: book)
    let fullChildCounts = HistorySearch.childCounts(in: book)
    let revisionsToWalk: [(seq: Int, revision: Revision)] = book.revisions.enumerated().compactMap {
      seq, revision in
      if branchFilter == .currentBranch && !branchIDs.contains(revision.id) {
        return nil
      }
      return (seq, revision)
    }

    if granularity == .raw {
      let items = revisionsToWalk.map { seq, revision -> (seq: Int, entry: Entry) in
        let summary = summarize(edits: revision.edits, isRoot: revision.parent == nil)
        let entry = Entry(
          revisionID: revision.id,
          baseRevisionID: revision.parent,
          startDate: revision.date,
          endDate: revision.date,
          revisionCount: 1,
          origin: revision.origin,
          isRoot: revision.parent == nil,
          isHead: revision.id == book.head,
          onCurrentBranch: branchIDs.contains(revision.id),
          isBranchPoint: (fullChildCounts[revision.id] ?? 0) > 1,
          bytesInserted: summary.bytesInserted,
          bytesRemoved: summary.bytesRemoved,
          snippet: summary.snippet)
        return (seq, entry)
      }
      return sortNewestFirst(items)
    }

    // Session grouping: coalesce linear runs of writer revisions separated by at most
    // `pauseThreshold` seconds, never merging across root, head, non-writer origins, or
    // branch points. Uses O(active branches) memory to compute typo-free net session diffs.
    var remainingWalkChildren: [UUID: Int] = [:]
    for (_, revision) in revisionsToWalk {
      if let parent = revision.parent {
        remainingWalkChildren[parent, default: 0] += 1
      }
    }

    struct PendingSession {
      var revisionID: UUID
      var tailRevision: Revision
      var tailSeq: Int
      let baseRevisionID: UUID?
      let startDate: Date
      var endDate: Date
      var revisionCount: Int
      let origin: Origin
      let isRoot: Bool
      var isHead: Bool
      let onCurrentBranch: Bool
      var isBranchPoint: Bool
      var bytesInserted: Int
      var bytesRemoved: Int
      var snippet: String
    }

    var sessions: [PendingSession] = []
    var activeBytes: [UUID: [UInt8]] = [:]
    var openSessionByTail: [UUID: Int] = [:]
    var openSessionBaseBytes: [Int: [UInt8]] = [:]

    func finalizeSession(_ idx: Int, tailBytes: [UInt8]) {
      let baseBytes = openSessionBaseBytes.removeValue(forKey: idx)
      if sessions[idx].revisionCount == 1 {
        let rev = sessions[idx].tailRevision
        let summary = summarize(edits: rev.edits, isRoot: sessions[idx].isRoot)
        sessions[idx].bytesInserted = summary.bytesInserted
        sessions[idx].bytesRemoved = summary.bytesRemoved
        sessions[idx].snippet = summary.snippet
      } else if let baseBytes {
        let baseText = String(decoding: baseBytes, as: UTF8.self)
        let tailText = String(decoding: tailBytes, as: UTF8.self)
        let netEdit = Edit.between(baseText, tailText)
        let summary = summarize(edits: [netEdit], isRoot: false)
        sessions[idx].bytesInserted = summary.bytesInserted
        sessions[idx].bytesRemoved = summary.bytesRemoved
        sessions[idx].snippet = summary.snippet
      }
    }

    for (seq, revision) in revisionsToWalk {
      let parentBytes: [UInt8]
      var runningBytes: [UInt8]
      if let parentID = revision.parent {
        let base = activeBytes[parentID] ?? []
        parentBytes = base
        runningBytes = applyEdits(revision.edits, to: base)
        let remaining = (remainingWalkChildren[parentID] ?? 1) - 1
        if remaining == 0 {
          remainingWalkChildren.removeValue(forKey: parentID)
          activeBytes.removeValue(forKey: parentID)
        } else {
          remainingWalkChildren[parentID] = remaining
        }
      } else {
        parentBytes = []
        runningBytes = []
      }

      let hasWalkChildren = (remainingWalkChildren[revision.id] ?? 0) > 0
      let canContinueFromRevision =
        revision.parent != nil
        && revision.origin == .writer
        && revision.id != book.head
        && (fullChildCounts[revision.id] ?? 0) == 1
        && hasWalkChildren

      var coalesced = false
      if let parentID = revision.parent, let openIdx = openSessionByTail.removeValue(forKey: parentID) {
        let prev = sessions[openIdx].tailRevision
        let dt = revision.date.timeIntervalSince(prev.date)
        if prev.parent != nil
          && prev.origin == .writer
          && revision.origin == .writer
          && prev.id != book.head
          && (fullChildCounts[parentID] ?? 0) == 1
          && dt >= 0
          && dt <= pauseThreshold
        {
          sessions[openIdx].revisionID = revision.id
          sessions[openIdx].tailRevision = revision
          sessions[openIdx].tailSeq = seq
          sessions[openIdx].endDate = revision.date
          sessions[openIdx].revisionCount += 1
          sessions[openIdx].isHead = revision.id == book.head
          sessions[openIdx].isBranchPoint = (fullChildCounts[revision.id] ?? 0) > 1
          coalesced = true

          if canContinueFromRevision {
            openSessionByTail[revision.id] = openIdx
          } else {
            finalizeSession(openIdx, tailBytes: runningBytes)
          }
        } else {
          finalizeSession(openIdx, tailBytes: parentBytes)
        }
      }

      if !coalesced {
        let newIdx = sessions.count
        sessions.append(
          PendingSession(
            revisionID: revision.id,
            tailRevision: revision,
            tailSeq: seq,
            baseRevisionID: revision.parent,
            startDate: revision.date,
            endDate: revision.date,
            revisionCount: 1,
            origin: revision.origin,
            isRoot: revision.parent == nil,
            isHead: revision.id == book.head,
            onCurrentBranch: branchIDs.contains(revision.id),
            isBranchPoint: (fullChildCounts[revision.id] ?? 0) > 1,
            bytesInserted: 0,
            bytesRemoved: 0,
            snippet: ""))
        if canContinueFromRevision {
          openSessionByTail[revision.id] = newIdx
          openSessionBaseBytes[newIdx] = parentBytes
        } else {
          finalizeSession(newIdx, tailBytes: runningBytes)
        }
      }

      if hasWalkChildren {
        activeBytes[revision.id] = runningBytes
      }
    }

    let items = sessions.map { session -> (seq: Int, entry: Entry) in
      (
        session.tailSeq,
        Entry(
          revisionID: session.revisionID,
          baseRevisionID: session.baseRevisionID,
          startDate: session.startDate,
          endDate: session.endDate,
          revisionCount: session.revisionCount,
          origin: session.origin,
          isRoot: session.isRoot,
          isHead: session.isHead,
          onCurrentBranch: session.onCurrentBranch,
          isBranchPoint: session.isBranchPoint,
          bytesInserted: session.bytesInserted,
          bytesRemoved: session.bytesRemoved,
          snippet: session.snippet)
      )
    }
    return sortNewestFirst(items)
  }

  static func entry(for revisionID: UUID, in book: Notebook) -> Entry? {
    guard let revision = book.revisions.first(where: { $0.id == revisionID }) else {
      return nil
    }
    let branchIDs = HistorySearch.currentBranchIDs(in: book)
    let childCounts = HistorySearch.childCounts(in: book)
    let summary = summarize(edits: revision.edits, isRoot: revision.parent == nil)
    return Entry(
      revisionID: revision.id,
      baseRevisionID: revision.parent,
      startDate: revision.date,
      endDate: revision.date,
      revisionCount: 1,
      origin: revision.origin,
      isRoot: revision.parent == nil,
      isHead: revision.id == book.head,
      onCurrentBranch: branchIDs.contains(revision.id),
      isBranchPoint: (childCounts[revision.id] ?? 0) > 1,
      bytesInserted: summary.bytesInserted,
      bytesRemoved: summary.bytesRemoved,
      snippet: summary.snippet)
  }

  // MARK: - Helpers

  private static func sortNewestFirst(_ items: [(seq: Int, entry: Entry)]) -> [Entry] {
    items.sorted { $0.seq > $1.seq }.map(\.entry)
  }

  private static func applyEdits(_ edits: [Edit], to base: [UInt8]) -> [UInt8] {
    var buffer = base
    for edit in edits {
      let start = edit.offset
      let end = start + edit.removed.utf8.count
      guard start >= 0 && end <= buffer.count else { continue }
      buffer.replaceSubrange(start..<end, with: edit.inserted.utf8)
    }
    return buffer
  }

  private struct EditSummary {
    let bytesInserted: Int
    let bytesRemoved: Int
    let snippet: String
  }

  static func snippet(for edits: [Edit]) -> String {
    summarize(edits: edits, isRoot: false).snippet
  }

  private static func summarize(edits: [Edit], isRoot: Bool) -> EditSummary {
    if isRoot && edits.isEmpty {
      return EditSummary(bytesInserted: 0, bytesRemoved: 0, snippet: "Empty document")
    }
    let insertedBytes = edits.reduce(0) { $0 + $1.inserted.utf8.count }
    let removedBytes = edits.reduce(0) { $0 + $1.removed.utf8.count }
    guard let first = edits.first else {
      return EditSummary(bytesInserted: 0, bytesRemoved: 0, snippet: "No net change")
    }

    if edits.count == 1 {
      let snippet = formatSingleEdit(first)
      return EditSummary(
        bytesInserted: insertedBytes, bytesRemoved: removedBytes, snippet: snippet)
    }

    let lead = formatSingleEdit(first, maxLength: 48)
    return EditSummary(
      bytesInserted: insertedBytes,
      bytesRemoved: removedBytes,
      snippet: "\(lead) (+\(edits.count - 1) more)")
  }

  private static func formatSingleEdit(_ edit: Edit, maxLength: Int = 72) -> String {
    switch (edit.removed.isEmpty, edit.inserted.isEmpty) {
    case (true, true):
      return "No net change"
    case (true, false):
      return "+ \(formatSnippetText(edit.inserted, maxLength: maxLength))"
    case (false, true):
      return "− \(formatSnippetText(edit.removed, maxLength: maxLength))"
    case (false, false):
      let half = max(16, (maxLength - 3) / 2)
      let old = formatSnippetText(edit.removed, maxLength: half)
      let new = formatSnippetText(edit.inserted, maxLength: half)
      return "\(old) → \(new)"
    }
  }

  private static func formatSnippetText(_ text: String, maxLength: Int) -> String {
    let collapsed =
      text
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
      .replacingOccurrences(of: "\t", with: " ")
      .split(whereSeparator: { $0 == " " })
      .joined(separator: " ")
    if collapsed.isEmpty {
      if text.contains("\n") || text.contains("\r") {
        return "line break"
      }
      return "whitespace"
    }
    if collapsed.count <= maxLength {
      return collapsed
    }
    let prefix = collapsed.prefix(max(1, maxLength - 1))
    return String(prefix) + "…"
  }
}
