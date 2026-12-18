import Foundation

extension Edit {
  /// Converts a UIKit UTF-16 `NSRange` replacement into a UTF-8 scalar-aligned `Edit`.
  /// Returns `nil` if `range` is out of bounds or splits a UTF-16 surrogate pair.
  static func replacingUTF16(_ range: NSRange, with replacement: String, in text: String) -> Edit? {
    let utf16 = text.utf16
    guard
      range.location != NSNotFound,
      range.location >= 0,
      range.length >= 0,
      range.location <= utf16.count,
      range.length <= utf16.count - range.location
    else {
      return nil
    }
    let start16 = utf16.index(utf16.startIndex, offsetBy: range.location)
    let end16 = utf16.index(start16, offsetBy: range.length)
    guard
      let startScalar = start16.samePosition(in: text.unicodeScalars),
      let endScalar = end16.samePosition(in: text.unicodeScalars)
    else {
      return nil
    }
    let offset = text.utf8.distance(from: text.startIndex, to: startScalar)
    let removed = String(text.unicodeScalars[startScalar..<endScalar])
    return Edit(offset: offset, removed: removed, inserted: replacement)
  }
}

enum UndoGrouping {
  struct Step: Sendable, Equatable {
    let target: UUID
    let firstRevisionID: UUID
    let traversedEdges: [(parent: UUID, child: UUID)]
    let cursorUTF8Offset: Int?

    static func == (lhs: Step, rhs: Step) -> Bool {
      lhs.target == rhs.target
        && lhs.firstRevisionID == rhs.firstRevisionID
        && lhs.cursorUTF8Offset == rhs.cursorUTF8Offset
        && lhs.traversedEdges.count == rhs.traversedEdges.count
        && zip(lhs.traversedEdges, rhs.traversedEdges).allSatisfy {
          $0.parent == $1.parent && $0.child == $1.child
        }
    }
  }

  static let defaultPauseThreshold: TimeInterval = 1.5

  private enum DeleteDirection {
    case backward
    case forward
  }

  static func undoStep(
    in book: Notebook,
    pauseThreshold: TimeInterval = defaultPauseThreshold
  ) -> Step? {
    let byID = Dictionary(uniqueKeysWithValues: book.revisions.map { ($0.id, $0) })
    guard let headRev = byID[book.head], headRev.parent != nil else { return nil }

    let childCounts = HistorySearch.childCounts(in: book)

    // Collect the maximal uninterrupted single-child writer segment ending at headRev.
    var segment: [Revision] = [headRev]
    var cur = headRev
    while let parentID = cur.parent,
      let parent = byID[parentID],
      parent.parent != nil,
      (childCounts[parentID] ?? 0) == 1,
      parent.origin == .writer,
      cur.origin == .writer,
      parent.edits.count == 1,
      cur.edits.count == 1
    {
      let interval = cur.date.timeIntervalSince(parent.date)
      guard interval >= 0 && interval <= pauseThreshold else { break }
      segment.append(parent)
      cur = parent
    }
    segment.reverse()

    // Partition the segment canonically forward (oldest -> newest) so Undo and Redo always agree.
    var groupStart = 0
    var groupDeleteDirection: DeleteDirection?
    for i in 1..<segment.count {
      if canCoalesce(
        previous: segment[i - 1],
        next: segment[i],
        previousChildCount: 1,
        pauseThreshold: pauseThreshold,
        deleteDirection: &groupDeleteDirection)
      {
        continue
      }
      groupStart = i
      groupDeleteDirection = nil
    }

    let firstInGroup = segment[groupStart]
    guard let targetID = firstInGroup.parent else { return nil }
    let edges: [(parent: UUID, child: UUID)] = segment[groupStart...].compactMap { rev in
      rev.parent.map { (parent: $0, child: rev.id) }
    }
    let cursor = firstInGroup.edits.first.map {
      groupDeleteDirection == .forward ? $0.offset : ($0.offset + $0.removed.utf8.count)
    }
    return Step(
      target: targetID,
      firstRevisionID: firstInGroup.id,
      traversedEdges: edges,
      cursorUTF8Offset: cursor)
  }

  static func redoStep(
    in book: Notebook,
    preferredChild: [UUID: UUID] = [:],
    pauseThreshold: TimeInterval = defaultPauseThreshold
  ) -> Step? {
    let childrenByParent = Dictionary(grouping: book.revisions.filter { $0.parent != nil }) {
      $0.parent!
    }
    guard let firstChild = nextChild(of: book.head, in: childrenByParent, preferredChild: preferredChild)
    else {
      return nil
    }

    var current = firstChild
    var edges: [(parent: UUID, child: UUID)] = [(parent: book.head, child: firstChild.id)]
    var deleteDirection: DeleteDirection?

    while let next = nextChild(of: current.id, in: childrenByParent, preferredChild: preferredChild)
    {
      let currentChildCount = childrenByParent[current.id]?.count ?? 0
      guard
        canCoalesce(
          previous: current,
          next: next,
          previousChildCount: currentChildCount,
          pauseThreshold: pauseThreshold,
          deleteDirection: &deleteDirection)
      else {
        break
      }
      edges.append((parent: current.id, child: next.id))
      current = next
    }

    let cursor = current.edits.last.map { $0.offset + $0.inserted.utf8.count }
    return Step(
      target: current.id,
      firstRevisionID: firstChild.id,
      traversedEdges: edges,
      cursorUTF8Offset: cursor)
  }

  static func utf8Offset(forUTF16Location utf16Location: Int, in text: String) -> Int? {
    let utf16 = text.utf16
    guard utf16Location >= 0 && utf16Location <= utf16.count else { return nil }
    let idx16 = utf16.index(utf16.startIndex, offsetBy: utf16Location)
    guard let scalarIdx = idx16.samePosition(in: text.unicodeScalars) else { return nil }
    return text.utf8.distance(from: text.startIndex, to: scalarIdx)
  }

  /// Clamps and snaps a UTF-16 `NSRange` onto valid extended grapheme cluster boundaries in `text`
  /// so a caret or selection never splits a UTF-16 surrogate pair, combining sequence, or CRLF.
  static func clampedUTF16Range(_ range: NSRange, in text: String) -> NSRange {
    let utf16 = text.utf16
    let maxLen = utf16.count
    guard maxLen > 0, range.location != NSNotFound else {
      return NSRange(location: 0, length: 0)
    }

    let rawStart = max(0, min(range.location, maxLen))
    let rawLen = max(0, min(range.length, maxLen - rawStart))
    let rawEnd = rawStart + rawLen

    let start16 = utf16.index(utf16.startIndex, offsetBy: rawStart)
    let end16 = utf16.index(utf16.startIndex, offsetBy: rawEnd)

    let snappedStart = snapToCharacterBoundary(start16, in: text, roundUp: false)
    let snappedEnd = snapToCharacterBoundary(end16, in: text, roundUp: rawLen > 0)

    let loc = utf16.distance(from: utf16.startIndex, to: snappedStart)
    let endLoc = utf16.distance(from: utf16.startIndex, to: snappedEnd)
    return NSRange(location: loc, length: max(0, endLoc - loc))
  }

  private static func snapToCharacterBoundary(
    _ index16: String.UTF16View.Index, in text: String, roundUp: Bool
  ) -> String.Index {
    let utf16 = text.utf16
    if index16 == utf16.endIndex { return text.endIndex }
    if let exact = index16.samePosition(in: text) { return exact }

    var cursor = index16
    if roundUp {
      while cursor < utf16.endIndex {
        cursor = utf16.index(after: cursor)
        if cursor == utf16.endIndex { return text.endIndex }
        if let exact = cursor.samePosition(in: text) { return exact }
      }
      return text.endIndex
    } else {
      while cursor > utf16.startIndex {
        cursor = utf16.index(before: cursor)
        if let exact = cursor.samePosition(in: text) { return exact }
      }
      return text.startIndex
    }
  }

  static func utf16CursorRange(forUTF8Offset utf8Offset: Int, in text: String) -> NSRange {
    let utf8 = text.utf8
    let clamped = max(0, min(utf8Offset, utf8.count))
    var index = utf8.index(utf8.startIndex, offsetBy: clamped)
    while index > utf8.startIndex && index < utf8.endIndex && (utf8[index] & 0xC0) == 0x80 {
      index = utf8.index(before: index)
    }
    let utf16Location = text.utf16.distance(from: text.utf16.startIndex, to: index)
    return clampedUTF16Range(NSRange(location: utf16Location, length: 0), in: text)
  }

  static func utf16Range(forUTF8Range utf8Range: Range<Int>, in text: String) -> NSRange {
    let utf8 = text.utf8
    let count = utf8.count
    let rawLower = max(0, min(utf8Range.lowerBound, count))
    let rawUpper = max(rawLower, min(utf8Range.upperBound, count))

    var startIndex = utf8.index(utf8.startIndex, offsetBy: rawLower)
    while startIndex > utf8.startIndex && startIndex < utf8.endIndex
      && (utf8[startIndex] & 0xC0) == 0x80
    {
      startIndex = utf8.index(before: startIndex)
    }

    var endIndex = utf8.index(utf8.startIndex, offsetBy: rawUpper)
    while endIndex < utf8.endIndex && (utf8[endIndex] & 0xC0) == 0x80 {
      endIndex = utf8.index(after: endIndex)
    }

    let loc = text.utf16.distance(from: text.utf16.startIndex, to: startIndex)
    let endLoc = text.utf16.distance(from: text.utf16.startIndex, to: endIndex)
    return clampedUTF16Range(NSRange(location: loc, length: max(0, endLoc - loc)), in: text)
  }

  // MARK: - Grouping Rules

  private static func nextChild(
    of parentID: UUID,
    in childrenByParent: [UUID: [Revision]],
    preferredChild: [UUID: UUID]
  ) -> Revision? {
    guard let children = childrenByParent[parentID], !children.isEmpty else { return nil }
    if let preferredID = preferredChild[parentID],
      let match = children.first(where: { $0.id == preferredID })
    {
      return match
    }
    return children.last
  }

  private static func canCoalesce(
    previous: Revision,
    next: Revision,
    previousChildCount: Int,
    pauseThreshold: TimeInterval,
    deleteDirection: inout DeleteDirection?
  ) -> Bool {
    guard
      previous.parent != nil,
      previousChildCount == 1,
      previous.origin == .writer,
      next.origin == .writer,
      previous.edits.count == 1,
      next.edits.count == 1
    else {
      return false
    }

    let interval = next.date.timeIntervalSince(previous.date)
    guard interval >= 0 && interval <= pauseThreshold else {
      return false
    }

    let prevEdit = previous.edits[0]
    let nextEdit = next.edits[0]

    // Pure single-character typing burst.
    if isSingleCharacterInsert(prevEdit) && isSingleCharacterInsert(nextEdit) {
      guard deleteDirection == nil else { return false }
      guard nextEdit.offset == prevEdit.offset + prevEdit.inserted.utf8.count else { return false }
      guard !isLineBreak(prevEdit.inserted) && !isLineBreak(nextEdit.inserted) else { return false }
      // Break when starting a new word after whitespace.
      if isInlineWhitespace(prevEdit.inserted) && !isInlineWhitespace(nextEdit.inserted) {
        return false
      }
      return true
    }

    // Pure single-character deletion burst.
    if isSingleCharacterDelete(prevEdit) && isSingleCharacterDelete(nextEdit) {
      guard !isLineBreak(prevEdit.removed) && !isLineBreak(nextEdit.removed) else { return false }
      let stepDirection: DeleteDirection
      if nextEdit.offset + nextEdit.removed.utf8.count == prevEdit.offset {
        stepDirection = .backward
      } else if nextEdit.offset == prevEdit.offset {
        stepDirection = .forward
      } else {
        return false
      }
      if let existing = deleteDirection, existing != stepDirection {
        return false
      }
      // Break when crossing from whitespace into the next word.
      if isInlineWhitespace(prevEdit.removed) && !isInlineWhitespace(nextEdit.removed) {
        return false
      }
      deleteDirection = stepDirection
      return true
    }

    return false
  }

  private static func isSingleCharacterInsert(_ edit: Edit) -> Bool {
    edit.removed.isEmpty && edit.inserted.count == 1
  }

  private static func isSingleCharacterDelete(_ edit: Edit) -> Bool {
    edit.inserted.isEmpty && edit.removed.count == 1
  }

  private static func isLineBreak(_ text: String) -> Bool {
    text.utf8.contains(0x0A) || text.utf8.contains(0x0D)
  }

  private static func isInlineWhitespace(_ text: String) -> Bool {
    !text.isEmpty && !isLineBreak(text)
      && text.unicodeScalars.allSatisfy { $0.properties.isWhitespace }
  }
}
