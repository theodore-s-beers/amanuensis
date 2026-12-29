import Foundation
import Testing

@testable import AmanuensisCore

struct UndoGroupingTests {
  private func typeCharacters(
    _ chars: String,
    into book: inout Notebook,
    startingAt startTime: Date,
    stepSeconds: TimeInterval = 0.1
  ) throws -> Date {
    var time = startTime
    for ch in chars {
      let s = String(ch)
      try book.commit(
        [Edit(offset: book.text.utf8.count, removed: "", inserted: s)],
        base: book.head, origin: .writer, date: time)
      time = time.addingTimeInterval(stepSeconds)
    }
    return time
  }

  @Test func testWordAndPauseGroupingAndExactRedoSymmetry() throws {
    var book = Notebook()
    let t0 = Date(timeIntervalSinceReferenceDate: 1_000)

    // Type "hello world" rapidly -> two word groups: "hello " and "world".
    let t1 = try typeCharacters("hello world", into: &book, startingAt: t0, stepSeconds: 0.1)
    #expect(book.text == "hello world")

    // Pause > 1.5s, then type "!" -> separate third group.
    _ = try typeCharacters("!", into: &book, startingAt: t1.addingTimeInterval(2.0))
    #expect(book.text == "hello world!")

    var trail: [UUID: UUID] = [:]

    // Undo 1: removes "!" (after pause).
    let u1 = try #require(UndoGrouping.undoStep(in: book))
    for edge in u1.traversedEdges { trail[edge.parent] = edge.child }
    try book.checkout(u1.target)
    #expect(book.text == "hello world")
    #expect(u1.cursorUTF8Offset == "hello world".utf8.count)

    // Undo 2: removes "world".
    let u2 = try #require(UndoGrouping.undoStep(in: book))
    for edge in u2.traversedEdges { trail[edge.parent] = edge.child }
    try book.checkout(u2.target)
    #expect(book.text == "hello ")
    #expect(u2.cursorUTF8Offset == "hello ".utf8.count)

    // Undo 3: removes "hello ".
    let u3 = try #require(UndoGrouping.undoStep(in: book))
    for edge in u3.traversedEdges { trail[edge.parent] = edge.child }
    try book.checkout(u3.target)
    #expect(book.text == "")
    #expect(u3.cursorUTF8Offset == 0)
    #expect(UndoGrouping.undoStep(in: book) == nil)

    // Redo retraces the exact same group boundaries.
    let r1 = try #require(UndoGrouping.redoStep(in: book, preferredChild: trail))
    try book.checkout(r1.target)
    #expect(book.text == "hello ")
    #expect(r1.cursorUTF8Offset == "hello ".utf8.count)

    let r2 = try #require(UndoGrouping.redoStep(in: book, preferredChild: trail))
    try book.checkout(r2.target)
    #expect(book.text == "hello world")
    #expect(r2.cursorUTF8Offset == "hello world".utf8.count)

    let r3 = try #require(UndoGrouping.redoStep(in: book, preferredChild: trail))
    try book.checkout(r3.target)
    #expect(book.text == "hello world!")
    #expect(r3.cursorUTF8Offset == "hello world!".utf8.count)
    #expect(UndoGrouping.redoStep(in: book, preferredChild: trail) == nil)
  }

  @Test func testNewlinesPastesAssistantEditsAndRestoresAreDistinctGroups() throws {
    var book = Notebook()
    var time = Date(timeIntervalSinceReferenceDate: 2_000)

    time = try typeCharacters("first", into: &book, startingAt: time)
    let afterFirst = book.head

    // Pressing Return is its own undo boundary.
    try book.commit(
      [Edit(offset: book.text.utf8.count, removed: "", inserted: "\n")],
      base: book.head, origin: .writer, date: time)
    time = time.addingTimeInterval(0.1)

    // Pasting multiple characters is its own undo boundary.
    try book.commit(
      [Edit(offset: book.text.utf8.count, removed: "", inserted: "pasted phrase")],
      base: book.head, origin: .writer, date: time)
    time = time.addingTimeInterval(0.1)

    // Assistant edit is its own undo boundary.
    try book.commit(
      [Edit(offset: 0, removed: "first", inserted: "First")],
      base: book.head, origin: .assistant, date: time)
    time = time.addingTimeInterval(0.1)

    // Historical restoration is its own undo boundary.
    try book.restore(afterFirst, date: time)
    #expect(book.text == "first")

    let u1 = try #require(UndoGrouping.undoStep(in: book))
    try book.checkout(u1.target)
    #expect(book.text == "First\npasted phrase")

    let u2 = try #require(UndoGrouping.undoStep(in: book))
    try book.checkout(u2.target)
    #expect(book.text == "first\npasted phrase")

    let u3 = try #require(UndoGrouping.undoStep(in: book))
    try book.checkout(u3.target)
    #expect(book.text == "first\n")

    let u4 = try #require(UndoGrouping.undoStep(in: book))
    try book.checkout(u4.target)
    #expect(book.text == "first")

    let u5 = try #require(UndoGrouping.undoStep(in: book))
    try book.checkout(u5.target)
    #expect(book.text == "")
  }

  @Test func testBackspaceAndForwardDeleteGrouping() throws {
    var book = Notebook()
    var time = Date(timeIntervalSinceReferenceDate: 3_000)
    try book.commit([.between("", "hello world")], base: book.head, origin: .writer, date: time)
    time = time.addingTimeInterval(2.0)

    // Backspace " world" then "hello" rapidly.
    while !book.text.isEmpty {
      let last = String(book.text.last!)
      try book.commit(
        [Edit(offset: book.text.utf8.count - last.utf8.count, removed: last, inserted: "")],
        base: book.head, origin: .writer, date: time)
      time = time.addingTimeInterval(0.1)
    }
    #expect(book.text == "")

    let u1 = try #require(UndoGrouping.undoStep(in: book))
    try book.checkout(u1.target)
    #expect(book.text == "hello")

    let u2 = try #require(UndoGrouping.undoStep(in: book))
    try book.checkout(u2.target)
    #expect(book.text == "hello world")
    #expect(u2.cursorUTF8Offset == "hello world".utf8.count)

    // Forward-delete "hello" from offset 0.
    time = time.addingTimeInterval(2.0)
    for _ in 0..<5 {
      let first = String(book.text.first!)
      try book.commit(
        [Edit(offset: 0, removed: first, inserted: "")],
        base: book.head, origin: .writer, date: time)
      time = time.addingTimeInterval(0.1)
    }
    #expect(book.text == " world")

    let uf = try #require(UndoGrouping.undoStep(in: book))
    try book.checkout(uf.target)
    #expect(book.text == "hello world")
    #expect(uf.cursorUTF8Offset == 0)
  }

  @Test func testBranchPointStopsCoalescingAndRedoTrailFollowsOriginBranch() throws {
    var book = Notebook()
    var time = Date(timeIntervalSinceReferenceDate: 4_000)

    // Type "hel" -> branch point -> type "lo" on branch A.
    time = try typeCharacters("hel", into: &book, startingAt: time)
    let branchPoint = book.head
    time = try typeCharacters("lo", into: &book, startingAt: time)
    let branchA = book.head

    // Checkout branchPoint and create sibling branch B ("help").
    try book.checkout(branchPoint)
    _ = try typeCharacters("p", into: &book, startingAt: time)
    #expect(book.text == "help")

    // Return to branch A ("hello") and undo: must stop at branchPoint ("hel"), not overshoot to root.
    try book.checkout(branchA)
    var trail: [UUID: UUID] = [:]
    let u1 = try #require(UndoGrouping.undoStep(in: book))
    for edge in u1.traversedEdges { trail[edge.parent] = edge.child }
    try book.checkout(u1.target)
    #expect(book.head == branchPoint)
    #expect(book.text == "hel")

    // Redo with trail must return to branch A ("hello"), even though branch B is a newer child.
    let r1 = try #require(UndoGrouping.redoStep(in: book, preferredChild: trail))
    try book.checkout(r1.target)
    #expect(book.head == branchA)
    #expect(book.text == "hello")
  }

  @Test func testUTF16ReplacementAndCursorConversion() async throws {
    // Emoji + decomposed scalar + CRLF.
    let text = "👩🏽‍💻 e\u{301}\r\nend"

    // Replace "e\u{301}" via UTF-16 NSRange.
    let nsRange = (text as NSString).range(of: "e\u{301}")
    let edit = try #require(Edit.replacingUTF16(nsRange, with: "X", in: text))
    #expect(try edit.apply(to: text) == "👩🏽‍💻 X\r\nend")

    // Delete just the combining acute accent scalar (UTF-16 length 1).
    let accentRange = NSRange(location: nsRange.location + 1, length: 1)
    let accentEdit = try #require(Edit.replacingUTF16(accentRange, with: "", in: text))
    #expect(try accentEdit.apply(to: text) == "👩🏽‍💻 e\r\nend")

    // Splitting a UTF-16 surrogate pair (first code unit of 👩) must return nil safely.
    let badSurrogate = NSRange(location: 0, length: 1)
    #expect(Edit.replacingUTF16(badSurrogate, with: "a", in: text) == nil)

    // Out-of-bounds NSRange must return nil safely.
    #expect(Edit.replacingUTF16(NSRange(location: 999, length: 1), with: "a", in: text) == nil)

    // UTF-8 offset to UTF-16 cursor conversion aligns safely even mid-scalar.
    let endOffset = "👩🏽‍💻 e\u{301}\r\n".utf8.count
    let cursor = UndoGrouping.utf16CursorRange(forUTF8Offset: endOffset, in: text)
    let expectedUTF16 = ("👩🏽‍💻 e\u{301}\r\n" as NSString).length
    #expect(cursor == NSRange(location: expectedUTF16, length: 0))

    // Mid-byte of first emoji clamps cleanly to scalar boundary 0.
    let midEmojiCursor = UndoGrouping.utf16CursorRange(forUTF8Offset: 2, in: text)
    #expect(midEmojiCursor == NSRange(location: 0, length: 0))

    // UTF-16 location -> UTF-8 offset conversion rejects surrogate split & out-of-bounds.
    #expect(UndoGrouping.utf8Offset(forUTF16Location: expectedUTF16, in: text) == endOffset)
    #expect(UndoGrouping.utf8Offset(forUTF16Location: 1, in: text) == nil)
    #expect(UndoGrouping.utf8Offset(forUTF16Location: 999, in: text) == nil)

    // Clamping UTF-16 ranges snaps surrogate pairs, ZWJ emoji, combining marks, and CRLF cleanly.
    let rockets = "🚀🚀🚀🚀🚀"
    // Caret at UTF-16 offset 3 splits the second rocket (2..<4) -> snaps to offset 2.
    #expect(
      UndoGrouping.clampedUTF16Range(NSRange(location: 3, length: 0), in: rockets)
        == NSRange(location: 2, length: 0))
    // Valid boundary at UTF-16 offset 4 stays at 4 (UTF-8 offset 8).
    #expect(
      UndoGrouping.clampedUTF16Range(NSRange(location: 4, length: 0), in: rockets)
        == NSRange(location: 4, length: 0))
    #expect(UndoGrouping.utf8Offset(forUTF16Location: 4, in: rockets) == 8)
    // Selection spanning mid-rocket 1 to mid-rocket 2 expands cleanly to cover both rockets (0..<4).
    #expect(
      UndoGrouping.clampedUTF16Range(NSRange(location: 1, length: 2), in: rockets)
        == NSRange(location: 0, length: 4))
    // Mid-ZWJ emoji snaps to 0; mid-CRLF snaps before \r\n; extreme NSRange clamps safely.
    #expect(
      UndoGrouping.clampedUTF16Range(NSRange(location: 4, length: 0), in: text)
        == NSRange(location: 0, length: 0))
    let crlfStart = ("👩🏽‍💻 e\u{301}" as NSString).length
    #expect(
      UndoGrouping.clampedUTF16Range(NSRange(location: crlfStart + 1, length: 0), in: text)
        == NSRange(location: crlfStart, length: 0))
    #expect(
      UndoGrouping.clampedUTF16Range(NSRange(location: NSNotFound, length: 0), in: rockets)
        == NSRange(location: 0, length: 0))
    #expect(
      UndoGrouping.clampedUTF16Range(NSRange(location: 50, length: Int.max), in: rockets)
        == NSRange(location: 10, length: 0))
    #expect(
      UndoGrouping.clampedUTF16Range(NSRange(location: 5, length: 3), in: "")
        == NSRange(location: 0, length: 0))

    // Regional indicator flag: UTF-8 offset 5 lies between 🇺 and 🇸 in "A🇺🇸B".
    // utf16CursorRange must snap onto the grapheme boundary before 🇺🇸 (UTF-16 offset 1)
    // so neither editor nor assistant splits the displayed flag.
    let flagText = "A\u{1F1FA}\u{1F1F8}B"
    let betweenIndicatorsUTF8 = "A\u{1F1FA}".utf8.count
    let snappedFlagCursor = UndoGrouping.utf16CursorRange(
      forUTF8Offset: betweenIndicatorsUTF8, in: flagText)
    #expect(snappedFlagCursor == NSRange(location: 1, length: 0))

    var flagBook = Notebook()
    try flagBook.commit([.between("", flagText)], base: flagBook.head, origin: .writer)
    var flagRunner = AgentToolRunner(book: flagBook, selection: snappedFlagCursor)
    _ = await flagRunner.execute(
      name: "propose_edits",
      argumentsJSON:
        "{\"edits\":[{\"old_text\":\"\",\"new_text\":\"X\",\"insert_at\":\"after_selection\"}]}")
    let flagProposal = try #require(flagRunner.stagedProposal)
    try flagBook.commit(flagProposal.edits, base: flagProposal.base, origin: .assistant)
    #expect(flagBook.text == "AX\u{1F1FA}\u{1F1F8}B")
  }

  @Test func testExhaustiveMixedDeletionUndoRedoSymmetry() throws {
    // Exhaustively check all 56 combinations of forward-delete (F) and backspace (B) of lengths 3..5.
    for length in 3...5 {
      for mask in 0..<(1 << length) {
        var book = Notebook()
        var time = Date(timeIntervalSinceReferenceDate: 5_000)
        try book.commit([.between("", "abcdefghij")], base: book.head, origin: .writer, date: time)
        let startHead = book.head
        time = time.addingTimeInterval(2.0)

        var caret = 5  // abcde|fghij
        for bit in 0..<length {
          let isForward = ((mask >> bit) & 1) == 0
          let bytes = Array(book.text.utf8)
          if isForward {
            let removed = String(decoding: [bytes[caret]], as: UTF8.self)
            try book.commit(
              [Edit(offset: caret, removed: removed, inserted: "")],
              base: book.head, origin: .writer, date: time)
          } else {
            caret -= 1
            let removed = String(decoding: [bytes[caret]], as: UTF8.self)
            try book.commit(
              [Edit(offset: caret, removed: removed, inserted: "")],
              base: book.head, origin: .writer, date: time)
          }
          time = time.addingTimeInterval(0.1)
        }

        // Undo back to startHead, collecting visited revision IDs.
        var undoPath: [UUID] = [book.head]
        var trail: [UUID: UUID] = [:]
        while book.head != startHead {
          let step = try #require(UndoGrouping.undoStep(in: book))
          for edge in step.traversedEdges { trail[edge.parent] = edge.child }
          try book.checkout(step.target)
          undoPath.append(book.head)
        }

        // Redo forward, verifying exact symmetry with undoPath.
        var redoPath: [UUID] = [book.head]
        while let step = UndoGrouping.redoStep(in: book, preferredChild: trail) {
          try book.checkout(step.target)
          redoPath.append(book.head)
        }

        #expect(redoPath == undoPath.reversed())
      }
    }
  }

  @Test func testEditBetweenDisambiguatesRepeatedCharactersWithCaret() throws {
    // Insert 'a' at offset 1 in "aaaa" (post-edit caret at offset 2).
    let insertEdit = Edit.between("aaaa", "aaaaa", preferredEndUTF8: 2)
    #expect(insertEdit == Edit(offset: 1, removed: "", inserted: "a"))
    #expect(try insertEdit.apply(to: "aaaa") == "aaaaa")

    // Backspace at offset 2 in "aaaa" (post-edit caret at offset 1).
    let deleteEdit = Edit.between("aaaa", "aaa", preferredEndUTF8: 1)
    #expect(deleteEdit == Edit(offset: 1, removed: "a", inserted: ""))
    #expect(try deleteEdit.apply(to: "aaaa") == "aaa")

    // Repeated multi-byte emoji insertion at second position.
    let e = "👩🏽‍💻"
    let three = e + e + e
    let four = three + e
    let emojiInsert = Edit.between(three, four, preferredEndUTF8: e.utf8.count * 2)
    #expect(emojiInsert == Edit(offset: e.utf8.count, removed: "", inserted: e))
    #expect(try emojiInsert.apply(to: three) == four)
  }
}
