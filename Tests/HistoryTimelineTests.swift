import Foundation
import Testing

@testable import AmanuensisCore

struct HistoryTimelineTests {
  @Test func testSessionGroupingPausesOriginsAndTypoFreeSnippets() throws {
    var book = Notebook()
    let rootID = book.head
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    // Session 1: type "helo", fix typo to "hello" within a few seconds.
    for (i, next) in ["h", "he", "hel", "helo", "hel", "hell", "hello"].enumerated() {
      try book.commit(
        [.between(book.text, next)],
        base: book.head,
        origin: .writer,
        date: t0.addingTimeInterval(Double(i)))
    }
    let session1Tail = book.head

    // Session 2: pause > 60s, then add " world".
    try book.commit(
      [.between(book.text, "hello ")],
      base: book.head,
      origin: .writer,
      date: t0.addingTimeInterval(120))
    try book.commit(
      [.between(book.text, "hello world")],
      base: book.head,
      origin: .writer,
      date: t0.addingTimeInterval(125))
    let session2Tail = book.head

    // Assistant edit immediately afterwards (1s later) must stay its own entry.
    try book.commit(
      [Edit(offset: 0, removed: "h", inserted: "H")],
      base: book.head,
      origin: .assistant,
      date: t0.addingTimeInterval(126))
    let assistantID = book.head

    // Writer edit 1s after assistant must NOT merge into the assistant entry.
    try book.commit(
      [.between(book.text, "Hello world!")],
      base: book.head,
      origin: .writer,
      date: t0.addingTimeInterval(127))
    let finalWriterID = book.head

    let sessions = HistoryTimeline.entries(in: book, granularity: .sessions, branchFilter: .currentBranch)
    // Expected newest-first: finalWriter, assistant, session2, session1, root.
    #expect(sessions.count == 5)
    #expect(sessions[0].revisionID == finalWriterID)
    #expect(sessions[0].isHead)
    #expect(sessions[0].snippet == "+ !")

    #expect(sessions[1].revisionID == assistantID)
    #expect(sessions[1].origin == .assistant)
    #expect(sessions[1].revisionCount == 1)
    #expect(sessions[1].snippet == "h → H")

    #expect(sessions[2].revisionID == session2Tail)
    #expect(sessions[2].baseRevisionID == session1Tail)
    #expect(sessions[2].revisionCount == 2)
    #expect(sessions[2].snippet == "+ world")

    #expect(sessions[3].revisionID == session1Tail)
    #expect(sessions[3].baseRevisionID == rootID)
    #expect(sessions[3].revisionCount == 7)
    #expect(sessions[3].snippet == "+ hello")
    #expect(sessions[3].bytesInserted == 5)
    #expect(sessions[3].bytesRemoved == 0)

    #expect(sessions[4].revisionID == rootID)
    #expect(sessions[4].isRoot)
    #expect(sessions[4].baseRevisionID == nil)

    // Raw mode exposes all 12 revisions individually.
    let raw = HistoryTimeline.entries(in: book, granularity: .raw, branchFilter: .currentBranch)
    #expect(raw.count == 12)
    #expect(raw.allSatisfy { $0.revisionCount == 1 })
  }

  @Test func testBranchPointsAbandonedFilterAndMidSessionHeadSplit() throws {
    var book = Notebook()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    try book.commit([.between("", "a")], base: book.head, origin: .writer, date: t0.addingTimeInterval(1))
    try book.commit([.between("a", "ab")], base: book.head, origin: .writer, date: t0.addingTimeInterval(2))
    let branchPoint = book.head

    // Branch A (will become abandoned).
    try book.commit([.between("ab", "abX")], base: book.head, origin: .writer, date: t0.addingTimeInterval(3))
    try book.commit(
      [.between("abX", "abXY")], base: book.head, origin: .writer, date: t0.addingTimeInterval(4))
    let abandonedLeaf = book.head

    // Return to branchPoint and create Branch B (linear 3-edit burst).
    try book.checkout(branchPoint)
    try book.commit(
      [.between("ab", "ab1")], base: book.head, origin: .writer, date: t0.addingTimeInterval(10))
    let midHead = book.head
    try book.commit(
      [.between("ab1", "ab12")], base: book.head, origin: .writer, date: t0.addingTimeInterval(11))
    let branchBLeaf = book.head

    // While head is at branchBLeaf:
    // - Current branch hides abandonedLeaf, but still breaks & marks branchPoint.
    let currentOnly = HistoryTimeline.entries(in: book, granularity: .sessions, branchFilter: .currentBranch)
    #expect(currentOnly.allSatisfy { $0.onCurrentBranch })
    #expect(!currentOnly.contains { $0.revisionID == abandonedLeaf })
    let bpEntry = try #require(currentOnly.first { $0.revisionID == branchPoint })
    #expect(bpEntry.isBranchPoint)
    #expect(bpEntry.revisionCount == 2)

    // - All branches includes the abandoned session with onCurrentBranch == false.
    let allBranches = HistoryTimeline.entries(in: book, granularity: .sessions, branchFilter: .allBranches)
    let abandonedEntry = try #require(allBranches.first { $0.revisionID == abandonedLeaf })
    #expect(!abandonedEntry.onCurrentBranch)
    #expect(abandonedEntry.baseRevisionID == branchPoint)
    #expect(abandonedEntry.revisionCount == 2)
    #expect(abandonedEntry.snippet == "+ XY")

    // Checkout midHead (middle of Branch B's 2-edit burst): head must split out as its own entry.
    try book.checkout(midHead)
    let afterUndo = HistoryTimeline.entries(in: book, granularity: .sessions, branchFilter: .allBranches)
    let headEntry = try #require(afterUndo.first { $0.isHead })
    #expect(headEntry.revisionID == midHead)
    #expect(headEntry.onCurrentBranch)
    let undoneChildEntry = try #require(afterUndo.first { $0.revisionID == branchBLeaf })
    #expect(!undoneChildEntry.onCurrentBranch)
    #expect(undoneChildEntry.baseRevisionID == midHead)
  }

  @Test func testNetNoOpSessionAndDirectEntryLookup() throws {
    var book = Notebook()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    try book.commit([.between("", "draft")], base: book.head, origin: .writer, date: t0.addingTimeInterval(1))
    let draftID = book.head
    // Pause > 60s, then add and immediately erase "temp" in one session.
    try book.commit(
      [.between("draft", "draft temp")], base: book.head, origin: .writer,
      date: t0.addingTimeInterval(120))
    try book.commit(
      [.between("draft temp", "draft")], base: book.head, origin: .writer,
      date: t0.addingTimeInterval(122))
    let headID = book.head

    let sessions = HistoryTimeline.entries(in: book, granularity: .sessions, branchFilter: .currentBranch)
    #expect(sessions.first?.revisionID == headID)
    #expect(sessions.first?.snippet == "No net change")
    #expect(sessions.first?.bytesInserted == 0)
    #expect(sessions.first?.bytesRemoved == 0)

    let lookedUp = try #require(HistoryTimeline.entry(for: draftID, in: book))
    #expect(lookedUp.revisionID == draftID)
    #expect(lookedUp.snippet == "+ draft")
    #expect(lookedUp.onCurrentBranch)
    #expect(!lookedUp.isHead)
  }

  @Test func testStructuredDiffLineNumbersCRLFAndUnicodeNormalization() {
    let oldText = "one\ntwo\nthree\nfour"
    let newText = "one\nTWO\nthree\nfour\nfive"
    let structured = HistorySearch.structuredDiff(from: oldText, to: newText, contextLines: 1)
    let unified = HistorySearch.diff(from: oldText, to: newText, contextLines: 1)

    #expect(!structured.identical)
    #expect(structured.linesAdded == 2)
    #expect(structured.linesRemoved == 1)
    #expect(unified.linesAdded == 2)
    #expect(unified.linesRemoved == 1)

    let removed = structured.lines.filter { $0.kind == .removed }
    #expect(removed.count == 1)
    #expect(removed[0].oldLineNumber == 2)
    #expect(removed[0].newLineNumber == nil)
    #expect(removed[0].text == "two")

    let added = structured.lines.filter { $0.kind == .added }
    #expect(added.map(\.text) == ["TWO", "five"])
    #expect(added.map(\.newLineNumber) == [2, 5])
    #expect(added.allSatisfy { $0.oldLineNumber == nil })

    // Rebuilding unified string from structured lines matches HistorySearch.diff verbatim.
    let rebuilt = structured.lines.map { line -> String in
      switch line.kind {
      case .hunkHeader: return line.text
      case .context: return " " + line.text
      case .removed: return "-" + line.text
      case .added: return "+" + line.text
      }
    }.joined(separator: "\n")
    #expect(rebuilt == unified.unified)

    // Identical strings produce empty structured diff with identical == true.
    let same = HistorySearch.structuredDiff(from: "hello", to: "hello")
    #expect(same.identical)
    #expect(same.lines.isEmpty)

    // CRLF multi-line diff and CRLF-to-LF line-ending diff preserve CR distinctly.
    let crlfOld = "one\r\ntwo\r\nthree"
    let crlfNew = "one\r\nTWO\r\nthree"
    let crlfDiff = HistorySearch.structuredDiff(from: crlfOld, to: crlfNew, contextLines: 1)
    #expect(!crlfDiff.identical)
    #expect(crlfDiff.linesRemoved == 1)
    #expect(crlfDiff.linesAdded == 1)
    #expect(crlfDiff.lines.first { $0.kind == .removed }?.text == "two\r")
    #expect(crlfDiff.lines.first { $0.kind == .added }?.text == "TWO\r")

    let crlfToLf = HistorySearch.structuredDiff(from: "one\r\ntwo", to: "one\ntwo")
    #expect(!crlfToLf.identical)
    #expect(crlfToLf.linesRemoved == 1)
    #expect(crlfToLf.linesAdded == 1)
    #expect(crlfToLf.lines.first { $0.kind == .removed }?.text == "one\r")
    #expect(crlfToLf.lines.first { $0.kind == .added }?.text == "one")

    // NFC vs NFD differs at UTF-8 level even though line bytes match under Swift String equality.
    let nfc = "Caf\u{00E9}"
    let nfd = "Cafe\u{0301}"
    let normDiff = HistorySearch.structuredDiff(from: nfc, to: nfd)
    #expect(!normDiff.identical)
    #expect(normDiff.linesAdded == 1)
    #expect(normDiff.linesRemoved == 1)
  }

  @Test func testHistorySearchBranchFiltering() throws {
    var book = Notebook()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    try book.commit(
      [.between("", "Cedar on trunk.")], base: book.head, origin: .writer,
      date: t0.addingTimeInterval(1))
    let branchPoint = book.head

    // Abandoned branch deletes trunk cedar and adds an abandoned cedar sentence.
    try book.commit(
      [.between(book.text, "Cedar on abandoned branch.")], base: book.head, origin: .writer,
      date: t0.addingTimeInterval(2))

    // Current branch keeps trunk cedar and appends another line.
    try book.checkout(branchPoint)
    try book.commit(
      [.between(book.text, "Cedar on trunk.\nSecond line.")], base: book.head, origin: .writer,
      date: t0.addingTimeInterval(3))

    let allResults = try HistorySearch.search(
      query: "cedar", in: book, includeAbandonedBranches: true)
    #expect(allResults.matches.contains { $0.text == "Cedar on abandoned branch." })

    let currentResults = try HistorySearch.search(
      query: "cedar", in: book, includeAbandonedBranches: false)
    #expect(currentResults.matches.count == 1)
    #expect(currentResults.matches[0].text == "Cedar on trunk.")
    #expect(currentResults.matches[0].onCurrentBranch)
    #expect(currentResults.matches[0].inCurrentDocument)
    #expect(currentResults.matches[0].deletedInRevisionID == nil)
  }

  @Test func testHistorySearchPrefersCurrentDraftAndBranchOverAbandonedOccurrence() throws {
    var book = Notebook()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    try book.commit([.between("", "cedar")], base: book.head, origin: .writer, date: t0)
    let currentRev = book.head

    // Prepend "intro\n" (pushing "cedar" to line 2), then undo back to currentRev.
    try book.commit(
      [.between("cedar", "intro\ncedar")], base: book.head, origin: .writer,
      date: t0.addingTimeInterval(1))
    try book.checkout(currentRev)

    let results = try HistorySearch.search(
      query: "cedar", in: book, includeAbandonedBranches: true)
    #expect(results.matches.count == 1)
    let match = try #require(results.matches.first)
    #expect(match.inCurrentDocument)
    #expect(match.onCurrentBranch)
    #expect(match.lastPresentRevisionID == currentRev)
    #expect(match.startLine == 1)
    #expect(match.endLine == 1)
    #expect(match.deletedInRevisionID == nil)

    // Also verify a deleted passage present on both current branch and an abandoned branch
    // keeps its current-branch revision and deletion metadata.
    try book.commit(
      [.between("cedar", "maple")], base: book.head, origin: .writer,
      date: t0.addingTimeInterval(2))
    let deletedOnCurrent = book.head

    let afterDelete = try HistorySearch.search(
      query: "cedar", in: book, includeAbandonedBranches: true)
    let deletedMatch = try #require(afterDelete.matches.first)
    #expect(!deletedMatch.inCurrentDocument)
    #expect(deletedMatch.onCurrentBranch)
    #expect(deletedMatch.lastPresentRevisionID == currentRev)
    #expect(deletedMatch.startLine == 1)
    #expect(deletedMatch.deletedInRevisionID == deletedOnCurrent)

    // Verify an abandoned branch's deletion does not attach a deletion timestamp to an earlier
    // current-branch passage that was merely extended (not deleted) on the current branch.
    var branchBook = Notebook()
    try branchBook.commit([.between("", "cedar")], base: branchBook.head, origin: .writer, date: t0)
    let cedarRev = branchBook.head
    try branchBook.commit(
      [.between("cedar", "maple")], base: branchBook.head, origin: .writer,
      date: t0.addingTimeInterval(1))
    try branchBook.checkout(cedarRev)
    try branchBook.commit(
      [.between("cedar", "cedar tree")], base: branchBook.head, origin: .writer,
      date: t0.addingTimeInterval(2))

    let extendedResults = try HistorySearch.search(
      query: "cedar", in: branchBook, includeAbandonedBranches: true)
    let earlierCedar = try #require(extendedResults.matches.first { $0.text == "cedar" })
    #expect(!earlierCedar.inCurrentDocument)
    #expect(earlierCedar.onCurrentBranch)
    #expect(earlierCedar.lastPresentRevisionID == cedarRev)
    #expect(earlierCedar.deletedInRevisionID == nil)
    #expect(earlierCedar.deletedDate == nil)

    // Retyped passage on the current branch must supersede an older deletion consistently
    // regardless of which substring query is used ("cedar", "tree", or "cedar tree").
    var retyped = Notebook()
    try retyped.commit([.between("", "cedar tree")], base: retyped.head, origin: .writer, date: t0)
    try retyped.commit(
      [.between("cedar tree", "")], base: retyped.head, origin: .writer,
      date: t0.addingTimeInterval(1))
    try retyped.commit(
      [.between("", "intro\ncedar")], base: retyped.head, origin: .writer,
      date: t0.addingTimeInterval(2))
    try retyped.commit(
      [.between("intro\ncedar", "intro\ncedar tree")], base: retyped.head, origin: .writer,
      date: t0.addingTimeInterval(3))
    let secondOccurrenceRev = retyped.head
    try retyped.commit(
      [.between("intro\ncedar tree", "")], base: retyped.head, origin: .writer,
      date: t0.addingTimeInterval(4))
    try retyped.checkout(secondOccurrenceRev)
    try retyped.commit(
      [.between("intro\ncedar tree", "intro\ncedar tree!")], base: retyped.head, origin: .writer,
      date: t0.addingTimeInterval(5))

    for includeAbandoned in [true, false] {
      for query in ["cedar", "tree", "cedar tree"] {
        let search = try HistorySearch.search(
          query: query, in: retyped, includeAbandonedBranches: includeAbandoned)
        let passage = try #require(search.matches.first { $0.text == "cedar tree" })
        #expect(passage.lastPresentRevisionID == secondOccurrenceRev)
        #expect(passage.startLine == 2)
        #expect(passage.endLine == 2)
        #expect(passage.onCurrentBranch)
        #expect(!passage.inCurrentDocument)
        #expect(passage.deletedInRevisionID == nil)
      }
    }

    // A later sibling revision shortening the shared parent must not clear the current branch's
    // newer deletion metadata for that parent passage.
    var siblingBook = Notebook()
    try siblingBook.commit(
      [.between("", "cedar tree")], base: siblingBook.head, origin: .writer, date: t0)
    let sharedParent = siblingBook.head
    try siblingBook.commit(
      [.between("cedar tree", "maple")], base: siblingBook.head, origin: .writer,
      date: t0.addingTimeInterval(1))
    let currentDeletion = siblingBook.head
    try siblingBook.checkout(sharedParent)
    try siblingBook.commit(
      [.between("cedar tree", "cedar tre")], base: siblingBook.head, origin: .writer,
      date: t0.addingTimeInterval(2))
    try siblingBook.checkout(currentDeletion)

    for query in ["cedar", "tree", "cedar tree"] {
      let search = try HistorySearch.search(
        query: query, in: siblingBook, includeAbandonedBranches: true)
      let passage = try #require(search.matches.first { $0.text == "cedar tree" })
      #expect(passage.lastPresentRevisionID == sharedParent)
      #expect(passage.onCurrentBranch)
      #expect(!passage.inCurrentDocument)
      #expect(passage.deletedInRevisionID == currentDeletion)
    }

    // Recreating a deleted passage via typo replacement, backspace, or newline split (without
    // branching) must also supersede the older deleted occurrence consistently across queries.
    func assertRecreatedPassage(
      setup: (inout Notebook, Date) throws -> UUID
    ) throws {
      var b = Notebook()
      try b.commit([.between("", "cedar tree")], base: b.head, origin: .writer, date: t0)
      try b.commit(
        [.between("cedar tree", "")], base: b.head, origin: .writer,
        date: t0.addingTimeInterval(1))
      let recreatedRev = try setup(&b, t0.addingTimeInterval(2))
      // Mutate "cedar tree" slightly so it's historical rather than in the current head.
      let mutated = b.text.replacingOccurrences(of: "cedar tree", with: "cedar tree!")
      try b.commit(
        [.between(b.text, mutated)], base: b.head, origin: .writer,
        date: t0.addingTimeInterval(10))

      for query in ["cedar", "tree", "cedar tree"] {
        let search = try HistorySearch.search(
          query: query, in: b, includeAbandonedBranches: false)
        let passage = try #require(search.matches.first { $0.text == "cedar tree" })
        #expect(passage.lastPresentRevisionID == recreatedRev)
        #expect(passage.startLine == 2)
        #expect(passage.deletedInRevisionID == nil)
      }
    }

    // 1) Typo replacement ("trpe" -> "tree").
    try assertRecreatedPassage { b, t in
      try b.commit([.between("", "intro\ncedar trpe")], base: b.head, origin: .writer, date: t)
      try b.commit(
        [.between("intro\ncedar trpe", "intro\ncedar tree")], base: b.head, origin: .writer,
        date: t.addingTimeInterval(1))
      return b.head
    }

    // 2) Backspacing an extra character ("cedar treex" -> "cedar tree").
    try assertRecreatedPassage { b, t in
      try b.commit([.between("", "intro\ncedar treex")], base: b.head, origin: .writer, date: t)
      try b.commit(
        [.between("intro\ncedar treex", "intro\ncedar tree")], base: b.head, origin: .writer,
        date: t.addingTimeInterval(1))
      return b.head
    }

    // 3) Splitting a line with a newline ("intro\ncedar treetail" -> "intro\ncedar tree\ntail").
    try assertRecreatedPassage { b, t in
      try b.commit([.between("", "intro\ncedar treetail")], base: b.head, origin: .writer, date: t)
      try b.commit(
        [.between("intro\ncedar treetail", "intro\ncedar tree\ntail")], base: b.head,
        origin: .writer, date: t.addingTimeInterval(1))
      return b.head
    }

    // Deleting a preceding matching line (including its newline) must not leave a surviving
    // matching line marked as deleted.
    var adjacent = Notebook()
    try adjacent.commit(
      [.between("", "cedar grove\ncedar tree")], base: adjacent.head, origin: .writer, date: t0)
    try adjacent.commit(
      [Edit(offset: 0, removed: "cedar grove\n", inserted: "")],
      base: adjacent.head, origin: .writer, date: t0.addingTimeInterval(1))
    let afterFirstLineDeleted = adjacent.head
    try adjacent.commit(
      [.between("cedar tree", "cedar tree!")], base: adjacent.head, origin: .writer,
      date: t0.addingTimeInterval(2))

    for includeAbandoned in [true, false] {
      for query in ["cedar", "tree", "cedar tree"] {
        let search = try HistorySearch.search(
          query: query, in: adjacent, includeAbandonedBranches: includeAbandoned)
        let surviving = try #require(search.matches.first { $0.text == "cedar tree" })
        #expect(surviving.lastPresentRevisionID == afterFirstLineDeleted)
        #expect(surviving.startLine == 1)
        #expect(surviving.endLine == 1)
        #expect(surviving.deletedInRevisionID == nil)
      }
    }
  }
}
