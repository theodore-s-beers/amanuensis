import Foundation

enum HistorySearch {
  struct Match: Sendable, Equatable {
    let text: String
    let firstRevisionID: UUID
    let firstDate: Date
    let lastPresentRevisionID: UUID
    let lastPresentDate: Date
    let startLine: Int
    let endLine: Int
    let deletedInRevisionID: UUID?
    let deletedDate: Date?
    let inCurrentDocument: Bool
    let onCurrentBranch: Bool
  }

  struct SearchResult: Sendable, Equatable {
    let matches: [Match]
    let totalCount: Int
    let hasMore: Bool
    let truncated: Bool
  }

  struct DocumentMatch: Sendable, Equatable {
    let matchedText: String
    let utf8Start: Int
    let utf8End: Int
    let startLine: Int
    let endLine: Int
    let contextStartLine: Int
    let contextEndLine: Int
    let editOccurrence: Int
    let editOccurrenceCount: Int
    let text: String
    let textTruncated: Bool
  }

  struct DocumentSearchResult: Sendable, Equatable {
    let matches: [DocumentMatch]
    let totalCount: Int
    let hasMore: Bool
  }

  private static let maxRetainedMatches = 1_000
  private static let maxRetainedBytes = 8 * 1024 * 1024

  struct DiffResult: Sendable, Equatable {
    let unified: String
    let linesAdded: Int
    let linesRemoved: Int
    let identical: Bool
  }

  struct DiffLine: Identifiable, Sendable, Equatable {
    enum Kind: Sendable, Equatable {
      case hunkHeader
      case context
      case removed
      case added
    }

    let id: Int
    let kind: Kind
    let oldLineNumber: Int?
    let newLineNumber: Int?
    let text: String
  }

  struct StructuredDiff: Sendable, Equatable {
    let lines: [DiffLine]
    let linesAdded: Int
    let linesRemoved: Int
    let identical: Bool
  }

  static func splitLines(_ text: String) -> [String] {
    guard !text.isEmpty else { return [] }
    return text.utf8
      .split(separator: 0x0A, omittingEmptySubsequences: false)
      .map { String(decoding: $0, as: UTF8.self) }
  }

  static func lineCount(in text: String) -> Int {
    guard !text.isEmpty else { return 0 }
    var count = 1
    for byte in text.utf8 where byte == 0x0A {
      count += 1
    }
    return count
  }

  private static let snippetTruncationThresholdBytes = 600
  private static let truncatedSnippetMarginBytes = 200

  static func literalUTF8Offsets(of needle: String, in haystack: String) -> [Int] {
    literalUTF8Offsets(of: Array(needle.utf8), in: Array(haystack.utf8))
  }

  static func literalUTF8Offsets(of needle: [UInt8], in haystack: [UInt8]) -> [Int] {
    guard !needle.isEmpty, needle.count <= haystack.count else { return [] }
    func isBoundary(_ i: Int) -> Bool { i == haystack.count || (haystack[i] & 0xC0) != 0x80 }

    var offsets: [Int] = []
    var i = 0
    let limit = haystack.count - needle.count
    while i <= limit {
      if isBoundary(i), isBoundary(i + needle.count),
        haystack[i..<(i + needle.count)].elementsEqual(needle)
      {
        offsets.append(i)
      }
      i += 1
    }
    return offsets
  }

  static func containsDocumentMatch(
    query: String,
    in text: String,
    caseSensitive: Bool = false,
    wholeWord: Bool = false,
    maxMatchUTF8End: Int? = nil
  ) -> Bool {
    guard !query.isEmpty, !text.isEmpty else { return false }
    if let maxMatchUTF8End, maxMatchUTF8End <= 0 { return false }
    let bytes = Array(text.utf8)
    return !documentMatchRanges(
      query: query,
      in: text,
      bytes: bytes,
      caseSensitive: caseSensitive,
      wholeWord: wholeWord,
      maxMatches: 1,
      maxMatchUTF8End: maxMatchUTF8End
    ).isEmpty
  }

  static func searchDocument(
    query: String,
    in text: String,
    caseSensitive: Bool = false,
    wholeWord: Bool = false,
    contextLines: Int = 0,
    limit: Int = 20,
    offset: Int = 0,
    includeEditOccurrences: Bool = true
  ) -> DocumentSearchResult {
    guard !query.isEmpty, !text.isEmpty, limit > 0, offset >= 0 else {
      return DocumentSearchResult(matches: [], totalCount: 0, hasMore: false)
    }

    let clampedContext = max(0, contextLines)
    let bytes = Array(text.utf8)
    let allRanges = documentMatchRanges(
      query: query,
      in: text,
      bytes: bytes,
      caseSensitive: caseSensitive,
      wholeWord: wholeWord)

    func isScalarBoundary(_ i: Int) -> Bool {
      i == bytes.count || (bytes[i] & 0xC0) != 0x80
    }

    let totalCount = allRanges.count
    guard offset < totalCount else {
      return DocumentSearchResult(matches: [], totalCount: totalCount, hasMore: false)
    }

    var lineStarts: [Int] = [0]
    for (idx, byte) in bytes.enumerated() where byte == 0x0A {
      lineStarts.append(idx + 1)
    }
    let lineCount = lineStarts.count

    func lineNumber(forUTF8Offset offset: Int) -> Int {
      var lo = 0
      var hi = lineStarts.count - 1
      while lo < hi {
        let mid = (lo + hi + 1) / 2
        if lineStarts[mid] <= offset {
          lo = mid
        } else {
          hi = mid - 1
        }
      }
      return lo + 1
    }

    func boundedSnippet(
      sliceStart: Int, sliceEnd: Int, matchRange: Range<Int>
    ) -> (text: String, truncated: Bool) {
      let fullLength = sliceEnd - sliceStart
      guard fullLength > Self.snippetTruncationThresholdBytes else {
        return (String(decoding: bytes[sliceStart..<sliceEnd], as: UTF8.self), false)
      }
      var windowStart = max(sliceStart, matchRange.lowerBound - Self.truncatedSnippetMarginBytes)
      while windowStart < matchRange.lowerBound && !isScalarBoundary(windowStart) {
        windowStart += 1
      }
      var windowEnd = min(sliceEnd, matchRange.upperBound + Self.truncatedSnippetMarginBytes)
      while windowEnd > matchRange.upperBound && !isScalarBoundary(windowEnd) {
        windowEnd -= 1
      }
      let clippedStart = windowStart > sliceStart
      let clippedEnd = windowEnd < sliceEnd
      var snippet = String(decoding: bytes[windowStart..<windowEnd], as: UTF8.self)
      if clippedStart { snippet = "…" + snippet }
      if clippedEnd { snippet += "…" }
      return (snippet, clippedStart || clippedEnd)
    }

    let pageEnd = min(totalCount, offset + limit)
    let page = allRanges[offset..<pageEnd]
    var matches: [DocumentMatch] = []
    matches.reserveCapacity(page.count)
    var exactOffsetsCache: [[UInt8]: [Int]] = [:]

    for range in page {
      let matchedBytes = Array(bytes[range])
      let editOccurrence: Int
      let editOccurrenceCount: Int
      if includeEditOccurrences {
        let exactOffsets: [Int]
        if let cached = exactOffsetsCache[matchedBytes] {
          exactOffsets = cached
        } else {
          let computed = literalUTF8Offsets(of: matchedBytes, in: bytes)
          exactOffsetsCache[matchedBytes] = computed
          exactOffsets = computed
        }
        editOccurrence = (exactOffsets.firstIndex(of: range.lowerBound) ?? 0) + 1
        editOccurrenceCount = exactOffsets.count
      } else {
        editOccurrence = 0
        editOccurrenceCount = 0
      }

      let startLine = lineNumber(forUTF8Offset: range.lowerBound)
      let endLine = lineNumber(forUTF8Offset: max(range.lowerBound, range.upperBound - 1))
      let ctxStart = max(1, startLine - clampedContext)
      let ctxEnd = min(lineCount, endLine + clampedContext)
      let sliceStart = lineStarts[ctxStart - 1]
      let sliceEnd = ctxEnd < lineCount ? lineStarts[ctxEnd] - 1 : bytes.count
      let snippet = boundedSnippet(
        sliceStart: sliceStart, sliceEnd: sliceEnd, matchRange: range)

      matches.append(
        DocumentMatch(
          matchedText: String(decoding: matchedBytes, as: UTF8.self),
          utf8Start: range.lowerBound,
          utf8End: range.upperBound,
          startLine: startLine,
          endLine: endLine,
          contextStartLine: ctxStart,
          contextEndLine: ctxEnd,
          editOccurrence: editOccurrence,
          editOccurrenceCount: editOccurrenceCount,
          text: snippet.text,
          textTruncated: snippet.truncated))
    }

    return DocumentSearchResult(
      matches: matches,
      totalCount: totalCount,
      hasMore: pageEnd < totalCount)
  }

  private static func documentMatchRanges(
    query: String,
    in text: String,
    bytes: [UInt8],
    caseSensitive: Bool,
    wholeWord: Bool,
    maxMatches: Int? = nil,
    maxMatchUTF8End: Int? = nil
  ) -> [Range<Int>] {
    let needle = Array(query.utf8)
    let endCap = min(bytes.count, maxMatchUTF8End ?? bytes.count)

    func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
      if scalar == "_" || scalar.properties.isAlphabetic { return true }
      switch scalar.properties.generalCategory {
      case .decimalNumber, .nonspacingMark, .spacingMark:
        return true
      default:
        return false
      }
    }

    func passesWholeWord(utf8Start: Int, utf8End: Int) -> Bool {
      guard wholeWord else { return true }
      let lowerIdx = text.utf8.index(text.utf8.startIndex, offsetBy: utf8Start)
      let upperIdx = text.utf8.index(text.utf8.startIndex, offsetBy: utf8End)
      guard
        let lowerScalar = lowerIdx.samePosition(in: text.unicodeScalars),
        let upperScalar = upperIdx.samePosition(in: text.unicodeScalars)
      else {
        return false
      }
      if lowerScalar > text.unicodeScalars.startIndex {
        let prev = text.unicodeScalars[text.unicodeScalars.index(before: lowerScalar)]
        if isWordScalar(prev) { return false }
      }
      if upperScalar < text.unicodeScalars.endIndex {
        let next = text.unicodeScalars[upperScalar]
        if isWordScalar(next) { return false }
      }
      return true
    }

    func isScalarBoundary(_ i: Int) -> Bool {
      i == bytes.count || (bytes[i] & 0xC0) != 0x80
    }

    var ranges: [Range<Int>] = []
    if caseSensitive {
      let n = needle.count
      if n <= endCap {
        let first = needle[0]
        let limitIndex = endCap - n
        var i = 0
        while i <= limitIndex {
          if bytes[i] == first && isScalarBoundary(i) && isScalarBoundary(i + n) {
            var matched = true
            var k = 1
            while k < n {
              if bytes[i + k] != needle[k] {
                matched = false
                break
              }
              k += 1
            }
            if matched && passesWholeWord(utf8Start: i, utf8End: i + n) {
              ranges.append(i..<(i + n))
              if let maxMatches, ranges.count >= maxMatches { return ranges }
              i += n
              continue
            }
          }
          i += 1
        }
      }
      return ranges
    }

    var cursor = text.startIndex
    while cursor < text.endIndex,
      let range = text.range(
        of: query, options: [.caseInsensitive], range: cursor..<text.endIndex)
    {
      guard range.lowerBound < range.upperBound else {
        cursor = text.index(after: cursor)
        continue
      }
      if let lowerUTF8 = range.lowerBound.samePosition(in: text.utf8),
        let upperUTF8 = range.upperBound.samePosition(in: text.utf8)
      {
        let start = text.utf8.distance(from: text.utf8.startIndex, to: lowerUTF8)
        if start >= endCap { break }
        let end = text.utf8.distance(from: text.utf8.startIndex, to: upperUTF8)
        if end <= endCap && passesWholeWord(utf8Start: start, utf8End: end) {
          ranges.append(start..<end)
          if let maxMatches, ranges.count >= maxMatches { return ranges }
          cursor = range.upperBound
          continue
        }
      }
      cursor = text.index(after: range.lowerBound)
    }
    return ranges
  }

  static func currentBranchIDs(in book: Notebook) -> Set<UUID> {
    var ids: Set<UUID> = []
    var next: UUID? = book.head
    for revision in book.revisions.reversed() where revision.id == next {
      ids.insert(revision.id)
      next = revision.parent
    }
    return ids
  }

  static func childCounts(in book: Notebook) -> [UUID: Int] {
    var counts: [UUID: Int] = [:]
    for revision in book.revisions {
      if let parent = revision.parent {
        counts[parent, default: 0] += 1
      }
    }
    return counts
  }

  static func search(
    query: String,
    in book: Notebook,
    caseSensitive: Bool = false,
    includeAbandonedBranches: Bool = true,
    limit: Int = 20,
    offset: Int = 0
  ) throws -> SearchResult {
    guard !query.isEmpty, limit > 0 else {
      return SearchResult(matches: [], totalCount: 0, hasMore: false, truncated: false)
    }

    let matcher = QueryMatcher(query: query, caseSensitive: caseSensitive)
    let branchIDs = currentBranchIDs(in: book)
    let revisionsToWalk =
      includeAbandonedBranches
      ? book.revisions
      : book.revisions.filter { branchIDs.contains($0.id) }
    var remainingChildren: [UUID: Int] = [:]
    for revision in revisionsToWalk {
      if let parent = revision.parent {
        remainingChildren[parent, default: 0] += 1
      }
    }
    let revisionByID = Dictionary(uniqueKeysWithValues: revisionsToWalk.map { ($0.id, $0) })

    let headBytes = Array(book.text.utf8)
    let currentLineMatches = matcher.allLineMatches(in: headBytes)
    var currentMatchByKey: [[UInt8]: LineMatch] = [:]
    for match in currentLineMatches where currentMatchByKey[match.bytes] == nil {
      currentMatchByKey[match.bytes] = match
    }
    let currentKeySet = Set(currentMatchByKey.keys)

    struct Entry {
      var firstRevisionID: UUID
      var firstDate: Date
      var lastPresentRevisionID: UUID
      var lastPresentDate: Date
      var lastPresentSeq: Int
      var startLine: Int
      var endLine: Int
      var deletedInRevisionID: UUID?
      var deletedDate: Date?
      var deletedSeq: Int?
      var onCurrentBranch: Bool
      var lastActivitySeq: Int
    }

    struct DeletionBurst {
      var pos: Int
      var peaks: [LineMatch]
      let revision: Revision
      let onBranch: Bool
    }

    var entries: [[UInt8]: Entry] = [:]
    var entryLengths: Set<Int> = []
    var totalEntryBytes = 0
    var truncated = false
    var activeBytes: [UUID: [UInt8]] = [:]
    var activeDeletionBurst: [UUID: DeletionBurst] = [:]
    var activeLineSpan: [UUID: (start: Int, end: Int)] = [:]
    var revisionSeqByID: [UUID: Int] = [:]
    revisionSeqByID.reserveCapacity(revisionsToWalk.count)

    func isRankedBefore(
      _ lhs: (key: [UInt8], value: Entry),
      _ rhs: (key: [UInt8], value: Entry)
    ) -> Bool {
      let lhsPriority =
        (currentKeySet.contains(lhs.key) || lhs.value.deletedInRevisionID != nil) ? 1 : 0
      let rhsPriority =
        (currentKeySet.contains(rhs.key) || rhs.value.deletedInRevisionID != nil) ? 1 : 0
      if lhsPriority != rhsPriority { return lhsPriority > rhsPriority }
      if lhs.value.lastActivitySeq != rhs.value.lastActivitySeq {
        return lhs.value.lastActivitySeq > rhs.value.lastActivitySeq
      }
      return lhs.key.lexicographicallyPrecedes(rhs.key)
    }

    func trimEntries(limitCount: Int, limitBytes: Int) {
      let ranked = entries.sorted(by: isRankedBefore)
      var kept: [[UInt8]: Entry] = [:]
      kept.reserveCapacity(min(ranked.count, limitCount))
      var keptBytes = 0
      for (key, value) in ranked {
        if kept.count >= limitCount || (keptBytes + key.count > limitBytes && !kept.isEmpty) {
          truncated = true
          break
        }
        kept[key] = value
        keptBytes += key.count
      }
      entries = kept
      entryLengths = Set(kept.keys.map(\.count))
      totalEntryBytes = keptBytes
    }

    func pruneEntriesIfNeeded() {
      guard
        entries.count > Self.maxRetainedMatches * 2
          || totalEntryBytes > Self.maxRetainedBytes * 2
      else {
        return
      }
      trimEntries(limitCount: Self.maxRetainedMatches, limitBytes: Self.maxRetainedBytes)
    }

    func registerNewEntryKey(_ key: [UInt8]) {
      entryLengths.insert(key.count)
      totalEntryBytes += key.count
      pruneEntriesIfNeeded()
    }

    func recordPresent(
      _ match: LineMatch,
      revision: Revision,
      onBranch: Bool,
      seq: Int
    ) {
      let occurrenceSeq = revisionSeqByID[revision.id] ?? seq
      if var existing = entries[match.bytes] {
        let existingLatestSeq = max(existing.lastPresentSeq, existing.deletedSeq ?? -1)
        let supersedes =
          (onBranch && !existing.onCurrentBranch)
          || (onBranch == existing.onCurrentBranch
            && (occurrenceSeq > existingLatestSeq || occurrenceSeq == existing.deletedSeq))
        if supersedes {
          existing.lastPresentRevisionID = revision.id
          existing.lastPresentDate = revision.date
          existing.lastPresentSeq = occurrenceSeq
          existing.startLine = match.startLine
          existing.endLine = match.endLine
          existing.deletedInRevisionID = nil
          existing.deletedDate = nil
          existing.deletedSeq = nil
          existing.onCurrentBranch = onBranch
        }
        existing.lastActivitySeq = max(existing.lastActivitySeq, seq)
        entries[match.bytes] = existing
      } else {
        entries[match.bytes] = Entry(
          firstRevisionID: revision.id,
          firstDate: revision.date,
          lastPresentRevisionID: revision.id,
          lastPresentDate: revision.date,
          lastPresentSeq: occurrenceSeq,
          startLine: match.startLine,
          endLine: match.endLine,
          deletedInRevisionID: nil,
          deletedDate: nil,
          deletedSeq: nil,
          onCurrentBranch: onBranch,
          lastActivitySeq: seq)
        registerNewEntryKey(match.bytes)
      }
    }

    func recordDeleted(
      _ match: LineMatch,
      parentRev: Revision,
      deletedIn revision: Revision,
      parentOnBranch: Bool,
      seq: Int
    ) {
      let deletedOnBranch = branchIDs.contains(revision.id)
      // Never attribute an abandoned branch's deletion to a current-branch occurrence,
      // while still letting a newer current-branch occurrence supersede an older deletion.
      if parentOnBranch && !deletedOnBranch {
        recordPresent(match, revision: parentRev, onBranch: true, seq: seq)
        return
      }

      let parentSeq = revisionSeqByID[parentRev.id] ?? seq
      if var existing = entries[match.bytes] {
        let existingLatestSeq = max(existing.lastPresentSeq, existing.deletedSeq ?? -1)
        let supersedes =
          (parentOnBranch && !existing.onCurrentBranch)
          || (parentOnBranch == existing.onCurrentBranch && seq >= existingLatestSeq)
        if supersedes {
          existing.lastPresentRevisionID = parentRev.id
          existing.lastPresentDate = parentRev.date
          existing.lastPresentSeq = parentSeq
          existing.startLine = match.startLine
          existing.endLine = match.endLine
          existing.deletedInRevisionID = revision.id
          existing.deletedDate = revision.date
          existing.deletedSeq = seq
          existing.onCurrentBranch = parentOnBranch
        }
        existing.lastActivitySeq = max(existing.lastActivitySeq, seq)
        entries[match.bytes] = existing
      } else {
        entries[match.bytes] = Entry(
          firstRevisionID: parentRev.id,
          firstDate: parentRev.date,
          lastPresentRevisionID: parentRev.id,
          lastPresentDate: parentRev.date,
          lastPresentSeq: parentSeq,
          startLine: match.startLine,
          endLine: match.endLine,
          deletedInRevisionID: revision.id,
          deletedDate: revision.date,
          deletedSeq: seq,
          onCurrentBranch: parentOnBranch,
          lastActivitySeq: seq)
        registerNewEntryKey(match.bytes)
      }
    }

    let queryContainsNewline = query.utf8.contains(0x0A)

    for (seq, revision) in revisionsToWalk.enumerated() {
      revisionSeqByID[revision.id] = seq
      var running: [UInt8]
      var nextDeletionBurst: DeletionBurst? = nil
      var nextLineSpan: (start: Int, end: Int)? = nil
      if let parentID = revision.parent {
        let parentBuffer: [UInt8]
        let parentBurst = activeDeletionBurst[parentID]
        let parentLineSpan = activeLineSpan[parentID]
        let remaining = (remainingChildren[parentID] ?? 1) - 1
        if remaining == 0 {
          remainingChildren.removeValue(forKey: parentID)
          guard let owned = activeBytes.removeValue(forKey: parentID) else {
            throw NotebookError.invalidHistory
          }
          parentBuffer = owned
          activeDeletionBurst.removeValue(forKey: parentID)
          activeLineSpan.removeValue(forKey: parentID)
        } else {
          remainingChildren[parentID] = remaining
          guard let shared = activeBytes[parentID] else {
            throw NotebookError.invalidHistory
          }
          parentBuffer = shared
        }
        running = parentBuffer

        let onBranch = branchIDs.contains(revision.id)
        let parentRev = revisionByID[parentID] ?? revision
        let parentOnBranch = branchIDs.contains(parentID)

        if revision.edits.count == 1, let edit = revision.edits.first {
          // Single-edit fast path: before state is parentRev, after state is revision.
          let removedLen = edit.removed.utf8.count
          let insertedLen = edit.inserted.utf8.count
          let editStart = edit.offset
          let editOldEnd = editStart + removedLen
          let editNewEnd = editStart + insertedLen

          let insertedHasNonASCII = edit.inserted.utf8.contains { $0 >= 0x80 }
          let (beforeLo, beforeHi) = clampedWindow(
            in: running, start: editStart, end: editOldEnd,
            margin: matcher.margin, unicodeMargin: matcher.unicodeMargin,
            forceUnicodeMargin: insertedHasNonASCII,
            stopAtNewline: !queryContainsNewline)
          let beforeRanges = matcher.matchRanges(in: running, lo: beforeLo, hi: beforeHi)

          // Capture the pre-edit matching line on any removal/replacement, while only continuing
          // or propagating deletion bursts across pure deletions.
          var startedNewBurst = false
          var activeBurstForEdit: DeletionBurst? = nil
          if removedLen > 0 && !queryContainsNewline {
            let crossesNewline = edit.removed.utf8.contains(0x0A)
            let continuingSameLine =
              insertedLen == 0
              && !crossesNewline
              && parentBurst != nil
              && (parentBurst!.pos == editStart || parentBurst!.pos == editOldEnd)

            if continuingSameLine, var burst = parentBurst {
              burst.pos = editStart
              activeBurstForEdit = burst
            } else {
              let span = enclosingLinesSpan(in: running, start: editStart, end: editOldEnd)
              let peakRanges = matcher.matchRanges(
                in: running, lo: span.lowerBound, hi: span.upperBound)
              let peaks = peakRanges.isEmpty ? [] : extractLineMatches(in: running, ranges: peakRanges)
              activeBurstForEdit = DeletionBurst(
                pos: editStart, peaks: peaks, revision: parentRev, onBranch: parentOnBranch)
              startedNewBurst = true
            }
          }

          let beforeOverlaps =
            removedLen > 0
            && beforeRanges.contains { rangeOverlaps($0, editStart..<editOldEnd) }

          try edit.apply(to: &running)

          // Reuse the exact same surrounding context before and after the edit so removing or
          // inserting non-ASCII bytes cannot asymmetrically shrink or grow the search window.
          let afterLo = beforeLo
          let afterHi = beforeHi + (insertedLen - removedLen)
          let afterRanges = matcher.matchRanges(in: running, lo: afterLo, hi: afterHi)

          var deletedKeysInThisRevision: Set<[UInt8]> = []
          var usedBurstPeaks = false

          if !(beforeRanges.isEmpty && afterRanges.isEmpty) {
            let afterOverlaps =
              insertedLen > 0
              && afterRanges.contains { rangeOverlaps($0, editStart..<editNewEnd) }
            let pureSameLineGrowth: Bool
            if removedLen == 0
              && !queryContainsNewline
              && !edit.inserted.utf8.contains(0x0A)
              && !afterRanges.isEmpty
            {
              if !beforeRanges.isEmpty {
                pureSameLineGrowth = true
              } else {
                pureSameLineGrowth = hasMatchOnSameLineOutside(
                  matcher: matcher, in: running, excludeStart: editStart, excludeEnd: editNewEnd)
              }
            } else {
              pureSameLineGrowth = false
            }

            if !pureSameLineGrowth
              && (beforeRanges.count != afterRanges.count || beforeOverlaps || afterOverlaps)
            {
              var delta: [[UInt8]: Int] = [:]
              var parentLineInfo: [[UInt8]: LineMatch] = [:]
              var finalLineInfo: [[UInt8]: LineMatch] = [:]

              if !beforeRanges.isEmpty {
                // Reconstruct pre-edit matches lazily via edit.inverse to keep `running` uniquely
                // referenced on the fast path while avoiding work on suppressed typing edits.
                try edit.inverse.apply(to: &running)
                let beforeMatches = extractLineMatches(in: running, ranges: beforeRanges)
                try edit.apply(to: &running)
                for match in beforeMatches {
                  delta[match.bytes, default: 0] -= 1
                  parentLineInfo[match.bytes] = match
                }
              }
              if !afterRanges.isEmpty {
                for match in extractLineMatches(in: running, ranges: afterRanges) {
                  delta[match.bytes, default: 0] += 1
                  finalLineInfo[match.bytes] = match
                }
              }

              for (key, change) in delta where change != 0 {
                if change > 0, let info = finalLineInfo[key] {
                  recordPresent(info, revision: revision, onBranch: onBranch, seq: seq)
                } else if change < 0, let info = parentLineInfo[key] {
                  if let burst = activeBurstForEdit, !burst.peaks.isEmpty {
                    // Promote the full pre-deletion peak as the deleted passage instead of a stub fragment.
                    if !usedBurstPeaks {
                      for peak in burst.peaks {
                        recordDeleted(
                          peak, parentRev: burst.revision, deletedIn: revision,
                          parentOnBranch: burst.onBranch, seq: seq)
                        deletedKeysInThisRevision.insert(peak.bytes)
                      }
                      usedBurstPeaks = true
                    }
                  } else {
                    recordDeleted(
                      info, parentRev: parentRev, deletedIn: revision,
                      parentOnBranch: parentOnBranch, seq: seq)
                    deletedKeysInThisRevision.insert(info.bytes)
                  }
                }
              }
            }
          }

          // Refresh any already-recorded historical passage recreated by this edit (insertion,
          // typo correction, backspace, or newline split), while reusing the cached line span
          // across consecutive same-line edits so long growing lines stay O(1).
          if !queryContainsNewline && !entries.isEmpty {
            let insertedHasNewline = edit.inserted.utf8.contains(0x0A)
            if !insertedHasNewline {
              let lineStart: Int
              let lineEnd: Int
              if let prevSpan = parentLineSpan,
                editStart >= prevSpan.start,
                editOldEnd <= prevSpan.end,
                !edit.removed.utf8.contains(0x0A)
              {
                lineStart = prevSpan.start
                lineEnd = prevSpan.end + (insertedLen - removedLen)
              } else {
                var start = editStart
                while start > 0 && running[start - 1] != 0x0A { start -= 1 }
                var end = editNewEnd
                while end < running.count && running[end] != 0x0A { end += 1 }
                lineStart = start
                lineEnd = end
              }
              nextLineSpan = (lineStart, lineEnd)
              if entryLengths.contains(lineEnd - lineStart) {
                let lineBytes = Array(running[lineStart..<lineEnd])
                if entries[lineBytes] != nil {
                  var lineNum = 1
                  var idx = 0
                  while idx < lineStart {
                    if running[idx] == 0x0A { lineNum += 1 }
                    idx += 1
                  }
                  recordPresent(
                    LineMatch(bytes: lineBytes, startLine: lineNum, endLine: lineNum),
                    revision: revision, onBranch: onBranch, seq: seq)
                }
              }
            } else {
              var spanStart = editStart
              while spanStart > 0 && running[spanStart - 1] != 0x0A { spanStart -= 1 }
              var spanEnd = editNewEnd
              while spanEnd < running.count && running[spanEnd] != 0x0A { spanEnd += 1 }

              var baseLineNum: Int? = nil
              var lineOffset = 0
              var pos = spanStart
              var lastLineStart = spanStart
              while pos <= spanEnd {
                var end = pos
                while end < spanEnd && running[end] != 0x0A { end += 1 }
                lastLineStart = pos
                if entryLengths.contains(end - pos) {
                  let lineBytes = Array(running[pos..<end])
                  if entries[lineBytes] != nil {
                    let startLineNum: Int
                    if let cached = baseLineNum {
                      startLineNum = cached + lineOffset
                    } else {
                      var count = 1
                      var idx = 0
                      while idx < spanStart {
                        if running[idx] == 0x0A { count += 1 }
                        idx += 1
                      }
                      baseLineNum = count
                      startLineNum = count + lineOffset
                    }
                    recordPresent(
                      LineMatch(bytes: lineBytes, startLine: startLineNum, endLine: startLineNum),
                      revision: revision, onBranch: onBranch, seq: seq)
                  }
                }
                if end >= spanEnd { break }
                pos = end + 1
                lineOffset += 1
              }
              nextLineSpan = (lastLineStart, spanEnd)
            }
          }

          if let burst = activeBurstForEdit {
            if startedNewBurst {
              for peak in burst.peaks where !deletedKeysInThisRevision.contains(peak.bytes) {
                recordPresent(peak, revision: burst.revision, onBranch: burst.onBranch, seq: seq)
              }
            }
            if insertedLen == 0 {
              nextDeletionBurst = burst
            }
          }
        } else {
          // Multi-edit revision: compare full parent and final states so line numbers are exact.
          let parentSnapshot = running
          for edit in revision.edits {
            try edit.apply(to: &running)
          }

          let beforeMatches = matcher.allLineMatches(in: parentSnapshot)
          let afterMatches = matcher.allLineMatches(in: running)

          var delta: [[UInt8]: Int] = [:]
          var parentLineInfo: [[UInt8]: LineMatch] = [:]
          var finalLineInfo: [[UInt8]: LineMatch] = [:]

          for match in beforeMatches {
            delta[match.bytes, default: 0] -= 1
            parentLineInfo[match.bytes] = match
          }
          for match in afterMatches {
            delta[match.bytes, default: 0] += 1
            finalLineInfo[match.bytes] = match
          }

          for (key, change) in delta where change != 0 {
            if change > 0, let info = finalLineInfo[key] {
              recordPresent(info, revision: revision, onBranch: onBranch, seq: seq)
            } else if change < 0, let info = parentLineInfo[key] {
              recordDeleted(
                info, parentRev: parentRev, deletedIn: revision,
                parentOnBranch: parentOnBranch, seq: seq)
            }
          }
        }
      } else {
        running = []
      }

      let isLeaf = remainingChildren[revision.id] == nil
      if isLeaf || revision.id == book.head {
        let onBranch = branchIDs.contains(revision.id)
        for match in matcher.allLineMatches(in: running) {
          recordPresent(match, revision: revision, onBranch: onBranch, seq: seq)
        }
      }

      if !isLeaf {
        activeBytes[revision.id] = running
        if let nextDeletionBurst {
          activeDeletionBurst[revision.id] = nextDeletionBurst
        }
        if let nextLineSpan {
          activeLineSpan[revision.id] = nextLineSpan
        }
      }
    }

    if entries.count > Self.maxRetainedMatches || totalEntryBytes > Self.maxRetainedBytes {
      trimEntries(limitCount: Self.maxRetainedMatches, limitBytes: Self.maxRetainedBytes)
    }

    let sorted = entries.sorted(by: isRankedBefore)
    let safeOffset = max(0, offset)
    let matches: [Match]
    let hasMore: Bool
    if safeOffset >= sorted.count {
      matches = []
      hasMore = false
    } else {
      let available = sorted.count - safeOffset
      let pageSize = min(limit, available)
      let page = sorted[safeOffset..<(safeOffset + pageSize)]
      let headDate = revisionByID[book.head]?.date ?? book.current.date
      matches = page.map { key, entry in
        if let headMatch = currentMatchByKey[key] {
          return Match(
            text: String(decoding: key, as: UTF8.self),
            firstRevisionID: entry.firstRevisionID,
            firstDate: entry.firstDate,
            lastPresentRevisionID: book.head,
            lastPresentDate: headDate,
            startLine: headMatch.startLine,
            endLine: headMatch.endLine,
            deletedInRevisionID: nil,
            deletedDate: nil,
            inCurrentDocument: true,
            onCurrentBranch: true)
        }
        return Match(
          text: String(decoding: key, as: UTF8.self),
          firstRevisionID: entry.firstRevisionID,
          firstDate: entry.firstDate,
          lastPresentRevisionID: entry.lastPresentRevisionID,
          lastPresentDate: entry.lastPresentDate,
          startLine: entry.startLine,
          endLine: entry.endLine,
          deletedInRevisionID: entry.deletedInRevisionID,
          deletedDate: entry.deletedDate,
          inCurrentDocument: false,
          onCurrentBranch: branchIDs.contains(entry.lastPresentRevisionID))
      }
      hasMore = pageSize < available
    }

    return SearchResult(
      matches: matches,
      totalCount: sorted.count,
      hasMore: hasMore,
      truncated: truncated)
  }

  static func diff(from oldText: String, to newText: String, contextLines: Int = 3) -> DiffResult {
    let structured = structuredDiff(from: oldText, to: newText, contextLines: contextLines)
    if structured.identical {
      return DiffResult(unified: "", linesAdded: 0, linesRemoved: 0, identical: true)
    }
    let unified = structured.lines.map { line -> String in
      switch line.kind {
      case .hunkHeader: return line.text
      case .context: return " " + line.text
      case .removed: return "-" + line.text
      case .added: return "+" + line.text
      }
    }.joined(separator: "\n")
    return DiffResult(
      unified: unified,
      linesAdded: structured.linesAdded,
      linesRemoved: structured.linesRemoved,
      identical: false)
  }

  static func structuredDiff(
    from oldText: String, to newText: String, contextLines: Int = 3
  ) -> StructuredDiff {
    if oldText.utf8.count == newText.utf8.count && oldText.utf8.elementsEqual(newText.utf8) {
      return StructuredDiff(lines: [], linesAdded: 0, linesRemoved: 0, identical: true)
    }

    let oldLines = splitLineBytes(oldText)
    let newLines = splitLineBytes(newText)

    var prefix = 0
    while prefix < oldLines.count, prefix < newLines.count, oldLines[prefix] == newLines[prefix] {
      prefix += 1
    }

    var oldEnd = oldLines.count
    var newEnd = newLines.count
    while oldEnd > prefix, newEnd > prefix, oldLines[oldEnd - 1] == newLines[newEnd - 1] {
      oldEnd -= 1
      newEnd -= 1
    }

    enum Op {
      case equal([UInt8])
      case delete([UInt8])
      case insert([UInt8])
    }

    var ops: [Op] = []
    ops.reserveCapacity(oldLines.count + newLines.count)
    for i in 0..<prefix { ops.append(.equal(oldLines[i])) }

    let midOld = Array(oldLines[prefix..<oldEnd])
    let midNew = Array(newLines[prefix..<newEnd])

    if midOld.count * midNew.count <= 2_000_000 {
      let m = midOld.count
      let n = midNew.count
      var lcs = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
      if m > 0 && n > 0 {
        for i in stride(from: m - 1, through: 0, by: -1) {
          for j in stride(from: n - 1, through: 0, by: -1) {
            if midOld[i] == midNew[j] {
              lcs[i][j] = lcs[i + 1][j + 1] + 1
            } else {
              lcs[i][j] = max(lcs[i + 1][j], lcs[i][j + 1])
            }
          }
        }
      }

      var i = 0
      var j = 0
      while i < m && j < n {
        if midOld[i] == midNew[j] {
          ops.append(.equal(midOld[i]))
          i += 1
          j += 1
        } else if lcs[i + 1][j] >= lcs[i][j + 1] {
          ops.append(.delete(midOld[i]))
          i += 1
        } else {
          ops.append(.insert(midNew[j]))
          j += 1
        }
      }
      while i < m {
        ops.append(.delete(midOld[i]))
        i += 1
      }
      while j < n {
        ops.append(.insert(midNew[j]))
        j += 1
      }
    } else {
      for line in midOld { ops.append(.delete(line)) }
      for line in midNew { ops.append(.insert(line)) }
    }

    for i in oldEnd..<oldLines.count { ops.append(.equal(oldLines[i])) }

    var added = 0
    var removed = 0
    var changeIndices: [Int] = []
    for (idx, op) in ops.enumerated() {
      switch op {
      case .equal: break
      case .delete:
        removed += 1
        changeIndices.append(idx)
      case .insert:
        added += 1
        changeIndices.append(idx)
      }
    }

    guard !changeIndices.isEmpty else {
      return StructuredDiff(lines: [], linesAdded: 0, linesRemoved: 0, identical: false)
    }

    let ctx = max(0, contextLines)
    var ranges: [(Int, Int)] = []
    for idx in changeIndices {
      let lo = max(0, idx - ctx)
      let hi = min(ops.count - 1, idx + ctx)
      if let last = ranges.last, lo <= last.1 + 1 {
        ranges[ranges.count - 1].1 = max(last.1, hi)
      } else {
        ranges.append((lo, hi))
      }
    }

    var oldLineAt = Array(repeating: 1, count: ops.count + 1)
    var newLineAt = Array(repeating: 1, count: ops.count + 1)
    var oLine = 1
    var nLine = 1
    for (idx, op) in ops.enumerated() {
      oldLineAt[idx] = oLine
      newLineAt[idx] = nLine
      switch op {
      case .equal:
        oLine += 1
        nLine += 1
      case .delete:
        oLine += 1
      case .insert:
        nLine += 1
      }
    }
    oldLineAt[ops.count] = oLine
    newLineAt[ops.count] = nLine

    var lines: [DiffLine] = []
    var nextID = 0
    for (lo, hi) in ranges {
      let oldStart = oldLineAt[lo]
      let newStart = newLineAt[lo]
      let oldCount = oldLineAt[hi + 1] - oldStart
      let newCount = newLineAt[hi + 1] - newStart
      lines.append(
        DiffLine(
          id: nextID,
          kind: .hunkHeader,
          oldLineNumber: nil,
          newLineNumber: nil,
          text: "@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@"))
      nextID += 1
      for idx in lo...hi {
        switch ops[idx] {
        case .equal(let line):
          lines.append(
            DiffLine(
              id: nextID,
              kind: .context,
              oldLineNumber: oldLineAt[idx],
              newLineNumber: newLineAt[idx],
              text: String(decoding: line, as: UTF8.self)))
        case .delete(let line):
          lines.append(
            DiffLine(
              id: nextID,
              kind: .removed,
              oldLineNumber: oldLineAt[idx],
              newLineNumber: nil,
              text: String(decoding: line, as: UTF8.self)))
        case .insert(let line):
          lines.append(
            DiffLine(
              id: nextID,
              kind: .added,
              oldLineNumber: nil,
              newLineNumber: newLineAt[idx],
              text: String(decoding: line, as: UTF8.self)))
        }
        nextID += 1
      }
    }

    return StructuredDiff(
      lines: lines,
      linesAdded: added,
      linesRemoved: removed,
      identical: false)
  }

  // MARK: - Internal Search Helpers

  private struct LineMatch {
    let bytes: [UInt8]
    let startLine: Int
    let endLine: Int
  }

  private struct QueryMatcher {
    private enum Mode {
      case exactBytes([UInt8])
      case asciiCaseInsensitive(lowerNeedle: [UInt8], query: String)
      case unicodeCaseInsensitive(String)
    }

    private let mode: Mode
    let margin: Int
    let unicodeMargin: Int

    init(query: String, caseSensitive: Bool) {
      let utf8 = Array(query.utf8)
      if caseSensitive {
        mode = .exactBytes(utf8)
        margin = max(0, utf8.count - 1)
        unicodeMargin = margin
      } else if utf8.allSatisfy({ $0 < 0x80 }) {
        mode = .asciiCaseInsensitive(lowerNeedle: utf8.map(Self.asciiLower), query: query)
        margin = utf8.count
        unicodeMargin = max(utf8.count * 3, 16)
      } else {
        mode = .unicodeCaseInsensitive(query)
        margin = max(utf8.count * 3, 16)
        unicodeMargin = margin
      }
    }

    func matchRanges(in bytes: [UInt8], lo: Int, hi: Int) -> [Range<Int>] {
      guard lo < hi else { return [] }
      switch mode {
      case .exactBytes(let needle):
        return findExact(needle: needle, in: bytes, lo: lo, hi: hi)
      case .asciiCaseInsensitive(let lowerNeedle, let query):
        if Self.isPureASCII(bytes, lo: lo, hi: hi) {
          return findASCIICaseInsensitive(lowerNeedle: lowerNeedle, in: bytes, lo: lo, hi: hi)
        }
        return findUnicodeCaseInsensitive(query: query, in: bytes, lo: lo, hi: hi)
      case .unicodeCaseInsensitive(let query):
        return findUnicodeCaseInsensitive(query: query, in: bytes, lo: lo, hi: hi)
      }
    }

    func hasAnyMatch(in bytes: [UInt8], lo: Int, hi: Int) -> Bool {
      guard lo < hi else { return false }
      switch mode {
      case .exactBytes(let needle):
        let n = needle.count
        guard n > 0, hi - lo >= n else { return false }
        let first = needle[0]
        let limit = hi - n
        var i = lo
        while i <= limit {
          if bytes[i] == first && isScalarBoundary(bytes, i) && isScalarBoundary(bytes, i + n) {
            var matched = true
            var k = 1
            while k < n {
              if bytes[i + k] != needle[k] {
                matched = false
                break
              }
              k += 1
            }
            if matched { return true }
          }
          i += 1
        }
        return false
      case .asciiCaseInsensitive(let lowerNeedle, let query):
        if Self.isPureASCII(bytes, lo: lo, hi: hi) {
          let n = lowerNeedle.count
          guard n > 0, hi - lo >= n else { return false }
          let first = lowerNeedle[0]
          let limit = hi - n
          var i = lo
          while i <= limit {
            if Self.asciiLower(bytes[i]) == first {
              var matched = true
              var k = 1
              while k < n {
                if Self.asciiLower(bytes[i + k]) != lowerNeedle[k] {
                  matched = false
                  break
                }
                k += 1
              }
              if matched { return true }
            }
            i += 1
          }
          return false
        }
        return hasUnicodeCaseInsensitiveMatch(query: query, in: bytes, lo: lo, hi: hi)
      case .unicodeCaseInsensitive(let query):
        return hasUnicodeCaseInsensitiveMatch(query: query, in: bytes, lo: lo, hi: hi)
      }
    }

    func allLineMatches(in bytes: [UInt8]) -> [LineMatch] {
      let ranges = matchRanges(in: bytes, lo: 0, hi: bytes.count)
      guard !ranges.isEmpty else { return [] }
      return extractLineMatches(in: bytes, ranges: ranges)
    }

    private func findExact(needle: [UInt8], in bytes: [UInt8], lo: Int, hi: Int) -> [Range<Int>] {
      let n = needle.count
      guard n > 0, hi - lo >= n else { return [] }
      let first = needle[0]
      let limit = hi - n
      var results: [Range<Int>] = []
      var i = lo
      while i <= limit {
        if bytes[i] == first && isScalarBoundary(bytes, i) && isScalarBoundary(bytes, i + n) {
          var matched = true
          var k = 1
          while k < n {
            if bytes[i + k] != needle[k] {
              matched = false
              break
            }
            k += 1
          }
          if matched {
            results.append(i..<(i + n))
            i += n
            continue
          }
        }
        i += 1
      }
      return results
    }

    private func findASCIICaseInsensitive(
      lowerNeedle: [UInt8], in bytes: [UInt8], lo: Int, hi: Int
    ) -> [Range<Int>] {
      let n = lowerNeedle.count
      guard n > 0, hi - lo >= n else { return [] }
      let first = lowerNeedle[0]
      let limit = hi - n
      var results: [Range<Int>] = []
      var i = lo
      while i <= limit {
        if Self.asciiLower(bytes[i]) == first {
          var matched = true
          var k = 1
          while k < n {
            if Self.asciiLower(bytes[i + k]) != lowerNeedle[k] {
              matched = false
              break
            }
            k += 1
          }
          if matched {
            results.append(i..<(i + n))
            i += n
            continue
          }
        }
        i += 1
      }
      return results
    }

    private func findUnicodeCaseInsensitive(
      query: String, in bytes: [UInt8], lo: Int, hi: Int
    ) -> [Range<Int>] {
      let extendedLo = Self.expandClusterStart(bytes, lo)
      let extendedHi = Self.expandClusterEnd(bytes, hi)
      let sliceText = String(decoding: bytes[extendedLo..<extendedHi], as: UTF8.self)
      var results: [Range<Int>] = []
      var cursor = sliceText.startIndex
      while cursor < sliceText.endIndex,
        let range = sliceText.range(
          of: query, options: [.caseInsensitive], range: cursor..<sliceText.endIndex)
      {
        let startOffset =
          extendedLo + sliceText.utf8.distance(from: sliceText.startIndex, to: range.lowerBound)
        let endOffset =
          extendedLo + sliceText.utf8.distance(from: sliceText.startIndex, to: range.upperBound)
        if startOffset < hi && endOffset > lo {
          results.append(startOffset..<endOffset)
        }
        cursor = range.upperBound
      }
      return results
    }

    private func hasUnicodeCaseInsensitiveMatch(
      query: String, in bytes: [UInt8], lo: Int, hi: Int
    ) -> Bool {
      let extendedLo = Self.expandClusterStart(bytes, lo)
      let extendedHi = Self.expandClusterEnd(bytes, hi)
      let sliceText = String(decoding: bytes[extendedLo..<extendedHi], as: UTF8.self)
      var cursor = sliceText.startIndex
      while cursor < sliceText.endIndex,
        let range = sliceText.range(
          of: query, options: [.caseInsensitive], range: cursor..<sliceText.endIndex)
      {
        let startOffset =
          extendedLo + sliceText.utf8.distance(from: sliceText.startIndex, to: range.lowerBound)
        let endOffset =
          extendedLo + sliceText.utf8.distance(from: sliceText.startIndex, to: range.upperBound)
        if startOffset >= lo && endOffset <= hi {
          return true
        }
        cursor = range.upperBound
      }
      return false
    }

    private static func isPureASCII(_ bytes: [UInt8], lo: Int, hi: Int) -> Bool {
      var i = lo
      while i < hi {
        if bytes[i] >= 0x80 { return false }
        i += 1
      }
      return hi == bytes.count || bytes[hi] < 0x80
    }

    private static func expandClusterStart(_ bytes: [UInt8], _ index: Int) -> Int {
      var i = max(0, min(index, bytes.count))
      while i > 0 && i < bytes.count && bytes[i] >= 0x80,
        let (scalar, _) = decodeScalar(in: bytes, at: i),
        isClusterContinuation(scalar)
      {
        i = scalarFloor(bytes, i - 1)
      }
      return i
    }

    private static func expandClusterEnd(_ bytes: [UInt8], _ index: Int) -> Int {
      var i = max(0, min(index, bytes.count))
      while i < bytes.count && bytes[i] >= 0x80,
        let (scalar, next) = decodeScalar(in: bytes, at: i),
        isClusterContinuation(scalar)
      {
        i = next
      }
      return i
    }

    private static func decodeScalar(in bytes: [UInt8], at index: Int) -> (Unicode.Scalar, Int)? {
      guard index >= 0 && index < bytes.count else { return nil }
      let b0 = bytes[index]
      if b0 < 0x80 {
        return (Unicode.Scalar(b0), index + 1)
      }
      var decoder = UTF8()
      var slice = bytes[index..<min(bytes.count, index + 4)].makeIterator()
      if case .scalarValue(let scalar) = decoder.decode(&slice) {
        return (scalar, index + UTF8.width(scalar))
      }
      return nil
    }

    private static func isClusterContinuation(_ scalar: Unicode.Scalar) -> Bool {
      scalar.properties.canonicalCombiningClass != .notReordered
        || scalar.properties.isGraphemeExtend
        || scalar.value == 0x200D
    }

    private static func asciiLower(_ byte: UInt8) -> UInt8 {
      (byte >= 65 && byte <= 90) ? (byte + 32) : byte
    }

    private func isScalarBoundary(_ bytes: [UInt8], _ index: Int) -> Bool {
      index == bytes.count || (bytes[index] & 0xC0) != 0x80
    }
  }

  private static func splitLineBytes(_ text: String) -> [[UInt8]] {
    guard !text.isEmpty else { return [] }
    return text.utf8
      .split(separator: 0x0A, omittingEmptySubsequences: false)
      .map(Array.init)
  }

  private static func clampedWindow(
    in bytes: [UInt8],
    start: Int,
    end: Int,
    margin: Int,
    unicodeMargin: Int,
    forceUnicodeMargin: Bool,
    stopAtNewline: Bool
  ) -> (lo: Int, hi: Int) {
    func bounds(for m: Int) -> (Int, Int) {
      var lo = max(0, start - m)
      var hi = min(bytes.count, end + m)
      if stopAtNewline {
        var i = start
        while i > lo && bytes[i - 1] != 0x0A { i -= 1 }
        lo = i
        var j = end
        while j < hi && bytes[j] != 0x0A { j += 1 }
        hi = j
      }
      return (lo, hi)
    }

    if forceUnicodeMargin && unicodeMargin > margin {
      let (lo, hi) = bounds(for: unicodeMargin)
      return (scalarFloor(bytes, lo), scalarCeil(bytes, hi))
    }

    var (lo, hi) = bounds(for: margin)
    if unicodeMargin > margin {
      var sawNonASCII =
        (lo > 0 && bytes[lo - 1] >= 0x80 && (!stopAtNewline || bytes[lo - 1] != 0x0A))
        || (hi < bytes.count && bytes[hi] >= 0x80)
      if !sawNonASCII {
        var k = lo
        while k < hi {
          if bytes[k] >= 0x80 {
            sawNonASCII = true
            break
          }
          k += 1
        }
      }
      if sawNonASCII {
        (lo, hi) = bounds(for: unicodeMargin)
      }
    }
    return (scalarFloor(bytes, lo), scalarCeil(bytes, hi))
  }

  private static func scalarFloor(_ bytes: [UInt8], _ index: Int) -> Int {
    var i = max(0, min(index, bytes.count))
    while i > 0 && i < bytes.count && (bytes[i] & 0xC0) == 0x80 {
      i -= 1
    }
    return i
  }

  private static func scalarCeil(_ bytes: [UInt8], _ index: Int) -> Int {
    var i = max(0, min(index, bytes.count))
    while i < bytes.count && (bytes[i] & 0xC0) == 0x80 {
      i += 1
    }
    return i
  }

  private static func rangeOverlaps(_ lhs: Range<Int>, _ rhs: Range<Int>) -> Bool {
    lhs.lowerBound < rhs.upperBound && rhs.lowerBound < lhs.upperBound
  }

  private static func hasMatchOnSameLineOutside(
    matcher: QueryMatcher, in bytes: [UInt8], excludeStart: Int, excludeEnd: Int
  ) -> Bool {
    // Probe a small local window on both sides of the edit first to avoid scanning long lines.
    let probeBytes = max(64, matcher.margin + 16)
    var leftLo = excludeStart
    let leftStop = max(0, excludeStart - probeBytes)
    while leftLo > leftStop && bytes[leftLo - 1] != 0x0A {
      leftLo -= 1
    }
    leftLo = scalarCeil(bytes, leftLo)
    if leftLo < excludeStart && matcher.hasAnyMatch(in: bytes, lo: leftLo, hi: excludeStart) {
      return true
    }

    var rightHi = excludeEnd
    let rightStop = min(bytes.count, excludeEnd + probeBytes)
    while rightHi < rightStop && bytes[rightHi] != 0x0A {
      rightHi += 1
    }
    rightHi = scalarFloor(bytes, rightHi)
    if excludeEnd < rightHi && matcher.hasAnyMatch(in: bytes, lo: excludeEnd, hi: rightHi) {
      return true
    }

    // Fall back to the full enclosing line if not found nearby.
    let span = enclosingLineSpan(in: bytes, at: excludeStart)
    if span.lowerBound < leftLo
      && matcher.hasAnyMatch(in: bytes, lo: span.lowerBound, hi: excludeStart)
    {
      return true
    }
    if rightHi < span.upperBound
      && matcher.hasAnyMatch(in: bytes, lo: excludeEnd, hi: span.upperBound)
    {
      return true
    }
    return false
  }

  private static func enclosingLineSpan(in bytes: [UInt8], at offset: Int) -> Range<Int> {
    enclosingLinesSpan(in: bytes, start: offset, end: offset)
  }

  private static func enclosingLinesSpan(
    in bytes: [UInt8], start: Int, end: Int
  ) -> Range<Int> {
    var lo = max(0, min(start, bytes.count))
    while lo > 0 && bytes[lo - 1] != 0x0A {
      lo -= 1
    }
    var hi = max(lo, min(end, bytes.count))
    while hi < bytes.count && bytes[hi] != 0x0A {
      hi += 1
    }
    return lo..<hi
  }

  private static func extractLineMatches(in bytes: [UInt8], ranges: [Range<Int>]) -> [LineMatch] {
    var seenSpans: Set<Range<Int>> = []
    var results: [LineMatch] = []
    var lastSpan: Range<Int>?
    for range in ranges {
      if let lastSpan, range.lowerBound >= lastSpan.lowerBound && range.upperBound <= lastSpan.upperBound {
        continue
      }
      var lineLo = range.lowerBound
      while lineLo > 0 && bytes[lineLo - 1] != 0x0A {
        lineLo -= 1
      }
      var lineHi = range.upperBound
      while lineHi < bytes.count && bytes[lineHi] != 0x0A {
        lineHi += 1
      }
      let span = lineLo..<lineHi
      lastSpan = span
      guard seenSpans.insert(span).inserted else { continue }
      let startLine = 1 + countNewlines(in: bytes, from: 0, to: lineLo)
      let endLine = startLine + countNewlines(in: bytes, from: lineLo, to: lineHi)
      results.append(
        LineMatch(
          bytes: Array(bytes[lineLo..<lineHi]),
          startLine: startLine,
          endLine: endLine))
    }
    return results
  }

  private static func countNewlines(in bytes: [UInt8], from lo: Int, to hi: Int) -> Int {
    var count = 0
    var i = lo
    while i < hi {
      if bytes[i] == 0x0A { count += 1 }
      i += 1
    }
    return count
  }
}
