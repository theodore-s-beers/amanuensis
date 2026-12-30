import Foundation
import SQLite3
import Testing

@testable import AmanuensisCore

struct ProposalPreviewTests {
  @Test func testProposalPreviewLifecycleStatusesAndHistoricalDiff() throws {
    var book = Notebook()
    try book.commit(
      [.between("", "first line\nsecond line\nthird line")],
      base: book.head, origin: .writer)
    let baseHead = book.head

    let proposal = Proposal(
      base: baseHead,
      edits: [
        Edit(offset: 0, removed: "first", inserted: "First"),
        Edit(offset: 11, removed: "second", inserted: "Second"),
      ])

    // 1) Ready against current head.
    let readyEval = try ProposalPreview.evaluate(proposal, in: book)
    #expect(readyEval.status == .ready)
    #expect(readyEval.appliedRevisionID == nil)
    #expect(readyEval.baseText == "first line\nsecond line\nthird line")
    #expect(readyEval.proposedText == "First line\nSecond line\nthird line")
    #expect(readyEval.diff.linesAdded == 2)
    #expect(readyEval.diff.linesRemoved == 2)
    #expect(readyEval.snippet.contains("+1 more"))

    // 2) Outdated when writer edits without applying the proposal, yet diff still evaluates
    // accurately against proposal.base.
    try book.commit(
      [.between(book.text, "first line\nsecond line\nthird line!")],
      base: baseHead, origin: .writer)
    let outdatedEval = try ProposalPreview.evaluate(proposal, in: book)
    #expect(outdatedEval.status == .outdated)
    #expect(outdatedEval.appliedRevisionID == nil)
    #expect(outdatedEval.proposedText == "First line\nSecond line\nthird line")

    // 3) Return to baseHead -> ready again; apply -> applied (even after further edits on top).
    try book.checkout(baseHead)
    #expect(ProposalPreview.status(of: proposal, in: book).status == .ready)
    try book.commit(proposal.edits, base: proposal.base, origin: .assistant)
    let appliedRev = book.head
    let appliedDirect = ProposalPreview.status(of: proposal, in: book)
    #expect(appliedDirect.status == .applied)
    #expect(appliedDirect.appliedRevisionID == appliedRev)

    try book.commit(
      [.between(book.text, book.text + "\nfourth line")],
      base: appliedRev, origin: .writer)
    let appliedAncestor = ProposalPreview.status(of: proposal, in: book)
    #expect(appliedAncestor.status == .applied)
    #expect(appliedAncestor.appliedRevisionID == appliedRev)

    // 4) Undo back to baseHead and branch away -> appliedEarlier.
    try book.checkout(baseHead)
    #expect(ProposalPreview.status(of: proposal, in: book).status == .ready)
    try book.commit(
      [.between(book.text, "different branch")],
      base: baseHead, origin: .writer)
    let appliedEarlier = ProposalPreview.status(of: proposal, in: book)
    #expect(appliedEarlier.status == .appliedEarlier)
    #expect(appliedEarlier.appliedRevisionID == appliedRev)

    // 5) Byte-exact detection: applying an NFC "café" proposal must not mark an NFD "café"
    // proposal against the same base as applied.
    var unicodeBook = Notebook()
    try unicodeBook.commit([.between("", "drink")], base: unicodeBook.head, origin: .writer)
    let unicodeBase = unicodeBook.head
    let nfcProposal = Proposal(
      base: unicodeBase, edits: [Edit(offset: 0, removed: "drink", inserted: "caf\u{00E9}")])
    let nfdProposal = Proposal(
      base: unicodeBase, edits: [Edit(offset: 0, removed: "drink", inserted: "cafe\u{0301}")])

    try unicodeBook.commit(nfcProposal.edits, base: unicodeBase, origin: .assistant)
    #expect(ProposalPreview.status(of: nfcProposal, in: unicodeBook).status == .applied)
    #expect(ProposalPreview.status(of: nfdProposal, in: unicodeBook).status == .outdated)
  }

  @Test func testAssistantClientProgressCallbacksAndCancellation() async throws {
    var book = Notebook()
    try book.commit([.between("", "The cedar grove.")], base: book.head, origin: .writer)
    book.messages.append(Message(fromWriter: true, text: "Find cedar and capitalize grove"))

    final class Box<T>: @unchecked Sendable {
      private let lock = NSLock()
      var value: T
      init(_ value: T) { self.value = value }
      func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
      }
    }

    let progressEvents = Box<[AssistantClient.Progress]>([])
    let round = Box(0)

    let client = AssistantClient(
      provider: .openAI,
      model: "gpt-test",
      key: "test-key",
      hasConsent: { $0 == .openAI },
      transport: { request in
        let step = round.withLock { r -> Int in
          r += 1
          return r
        }
        let body: String
        if step == 1 {
          body = """
            {"choices":[{"message":{"role":"assistant","content":null,"tool_calls":[
              {"id":"c1","type":"function","function":{"name":"search_history","arguments":"{\\"query\\":\\"cedar\\"}"}},
              {"id":"c2","type":"function","function":{"name":"propose_edits","arguments":"{\\"edits\\":[{\\"old_text\\":\\"grove\\",\\"new_text\\":\\"Grove\\"}]}"}}
            ]}}]}
            """
        } else {
          body = """
            {"choices":[{"message":{"role":"assistant","content":"Done."}}]}
            """
        }
        let response = HTTPURLResponse(
          url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
      })

    let reply = try await client.reply(
      in: book,
      selection: NSRange(location: 0, length: 0),
      onProgress: { event in
        progressEvents.withLock { $0.append(event) }
      })
    #expect(reply.text == "Done.")
    #expect(reply.proposal?.edits.count == 1)

    let recorded = progressEvents.withLock { $0 }
    #expect(
      recorded == [
        .thinking,
        .runningTool(name: "search_history", detail: "cedar"),
        .runningTool(name: "propose_edits", detail: nil),
        .thinking,
      ])
    #expect(recorded[1].displayText == "Searching history for “cedar”…")

    // Verify URLError.cancelled maps cleanly to CancellationError.
    let canceledClient = AssistantClient(
      provider: .openAI,
      model: "gpt-test",
      key: "test-key",
      hasConsent: { $0 == .openAI },
      transport: { _ in throw URLError(.cancelled) })

    await #expect(throws: CancellationError.self) {
      _ = try await canceledClient.reply(in: book, selection: NSRange(location: 0, length: 0))
    }

    // Verify cooperative Swift Task cancellation aborts an in-flight request.
    let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
    let hangingClient = AssistantClient(
      provider: .openAI,
      model: "gpt-test",
      key: "test-key",
      hasConsent: { $0 == .openAI },
      transport: { _ in
        startedContinuation.yield()
        try await Task.sleep(for: .seconds(30))
        throw URLError(.timedOut)
      })
    let task = Task {
      defer { startedContinuation.finish() }
      return try await hangingClient.reply(in: book, selection: NSRange(location: 0, length: 0))
    }
    var started = false
    for await _ in startedStream {
      started = true
      break
    }
    #expect(started)
    task.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
  }

  @Test func testSQLiteClearMessagesPurgesConversationAndPreservesHistory() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("amanuensis-clear-msg-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let dbURL = dir.appendingPathComponent("notebook.sqlite")

    let secretPrompt = "UNIQUE_CONVERSATION_SECRET_49201"
    let proposalText = "UNIQUE_PROPOSAL_SECRET_88123"

    let savedHead: UUID
    let savedRevisionCount: Int
    do {
      var (db, book) = try NotebookDatabase.open(url: dbURL)
      try db.commit([.between("", "First draft")], base: book.head, origin: .writer, in: &book)
      let rev1 = book.head
      try db.commit([.between("First draft", "Branch A")], base: rev1, origin: .writer, in: &book)
      try db.checkout(rev1, in: &book)
      try db.commit([.between("First draft", "Branch B")], base: rev1, origin: .writer, in: &book)
      savedHead = book.head
      savedRevisionCount = book.revisions.count

      try db.appendMessage(Message(fromWriter: true, text: secretPrompt), in: &book)
      try db.appendMessage(
        Message(
          fromWriter: false,
          text: "Suggestion",
          proposal: Proposal(
            base: book.head,
            edits: [Edit(offset: 0, removed: "Branch B", inserted: proposalText)])),
        in: &book)
      #expect(book.messages.count == 2)

      try db.clearMessages(in: &book)
      #expect(book.messages.isEmpty)
      #expect(book.text == "Branch B")
      #expect(book.head == savedHead)
      #expect(book.revisions.count == savedRevisionCount)
    }

    // Reopen from disk and confirm document + branching history survive while messages are gone.
    let (_, reloaded) = try NotebookDatabase.open(url: dbURL)
    #expect(reloaded.messages.isEmpty)
    #expect(reloaded.text == "Branch B")
    #expect(reloaded.head == savedHead)
    #expect(reloaded.revisions.count == savedRevisionCount)

    // Confirm purged conversation secrets no longer appear in the SQLite file or WAL.
    for suffix in ["", "-wal"] {
      let path = dbURL.path + suffix
      if FileManager.default.fileExists(atPath: path) {
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        #expect(bytes.range(of: Data(secretPrompt.utf8)) == nil)
        #expect(bytes.range(of: Data(proposalText.utf8)) == nil)
      }
    }

    // Confirm a blocked WAL checkpoint fails, persists needsPurge across restarts,
    // keeps needsPurge true if still blocked on reopen, and finishes purging once unblocked.
    let retrySecret = "RETRY_CONVERSATION_PURGE_SECRET_7721"
    var (retryDB, retryBook) = try NotebookDatabase.open(url: dbURL, busyTimeoutMs: 50)
    try retryDB.appendMessage(Message(fromWriter: true, text: retrySecret), in: &retryBook)

    var reader: OpaquePointer?
    #expect(sqlite3_open_v2(dbURL.path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    defer { if let reader { sqlite3_close_v2(reader) } }
    #expect(
      sqlite3_exec(reader, "BEGIN TRANSACTION; SELECT COUNT(*) FROM messages;", nil, nil, nil) == SQLITE_OK)

    #expect(throws: StorageError.self) {
      try retryDB.clearMessages(in: &retryBook)
    }
    // The deletion committed in memory & SQLite even though WAL truncation was blocked.
    #expect(retryBook.messages.isEmpty)
    #expect(retryDB.needsPurge)

    // Reopening while the reader is still blocking preserves needsPurge instead of forgetting it.
    let (stillBlockedDB, stillBlockedBook) = try NotebookDatabase.open(url: dbURL, busyTimeoutMs: 50)
    #expect(stillBlockedBook.messages.isEmpty)
    #expect(stillBlockedDB.needsPurge)

    // Release the reader and finish purging pending deleted data.
    #expect(sqlite3_exec(reader, "COMMIT;", nil, nil, nil) == SQLITE_OK)
    try stillBlockedDB.purgePendingDeletedData()
    #expect(!stillBlockedDB.needsPurge)

    for suffix in ["", "-wal"] {
      let path = dbURL.path + suffix
      if FileManager.default.fileExists(atPath: path) {
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        #expect(bytes.range(of: Data(retrySecret.utf8)) == nil)
      }
    }

    // Confirm a blocked purge is also retried automatically when reopening once the lock clears.
    let autoPurgeSecret = "AUTO_PURGE_ON_REOPEN_SECRET_9914"
    try stillBlockedDB.appendMessage(
      Message(fromWriter: true, text: autoPurgeSecret), in: &retryBook)
    #expect(
      sqlite3_exec(reader, "BEGIN TRANSACTION; SELECT COUNT(*) FROM messages;", nil, nil, nil) == SQLITE_OK)
    #expect(throws: StorageError.self) {
      try stillBlockedDB.clearMessages(in: &retryBook)
    }
    #expect(stillBlockedDB.needsPurge)
    #expect(sqlite3_exec(reader, "COMMIT;", nil, nil, nil) == SQLITE_OK)

    let (autoPurgedDB, autoPurgedBook) = try NotebookDatabase.open(url: dbURL, busyTimeoutMs: 50)
    #expect(autoPurgedBook.messages.isEmpty)
    #expect(!autoPurgedDB.needsPurge)
    for suffix in ["", "-wal"] {
      let path = dbURL.path + suffix
      if FileManager.default.fileExists(atPath: path) {
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        #expect(bytes.range(of: Data(autoPurgeSecret.utf8)) == nil)
      }
    }
  }

  @Test func testSQLiteMigratesSchemaV1ToV2() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("amanuensis-v1-migration-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let dbURL = dir.appendingPathComponent("notebook.sqlite")
    let rootID = UUID().uuidString

    var rawDB: OpaquePointer?
    #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
    defer { if let rawDB { sqlite3_close_v2(rawDB) } }

    let v1SQL = """
      PRAGMA foreign_keys = ON;
      CREATE TABLE revisions (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        id TEXT NOT NULL UNIQUE,
        parent_id TEXT REFERENCES revisions(id),
        timestamp REAL NOT NULL,
        origin TEXT NOT NULL CHECK (origin IN ('writer', 'assistant', 'restoration')),
        edit_count INTEGER NOT NULL CHECK (edit_count >= 0)
      );
      CREATE TABLE edits (
        revision_id TEXT NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
        position INTEGER NOT NULL,
        utf8_offset INTEGER NOT NULL CHECK (utf8_offset >= 0),
        removed TEXT NOT NULL,
        inserted TEXT NOT NULL,
        PRIMARY KEY (revision_id, position)
      );
      CREATE TABLE notebook_state (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        head_id TEXT NOT NULL REFERENCES revisions(id),
        text TEXT NOT NULL
      );
      CREATE TABLE messages (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        id TEXT NOT NULL UNIQUE,
        from_writer INTEGER NOT NULL CHECK (from_writer IN (0, 1)),
        text TEXT NOT NULL,
        proposal_base_id TEXT REFERENCES revisions(id),
        proposal_edit_count INTEGER,
        CHECK (
          (proposal_base_id IS NULL AND proposal_edit_count IS NULL)
          OR (proposal_base_id IS NOT NULL AND proposal_edit_count > 0)
        )
      );
      CREATE TABLE proposal_edits (
        message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
        position INTEGER NOT NULL,
        utf8_offset INTEGER NOT NULL CHECK (utf8_offset >= 0),
        removed TEXT NOT NULL,
        inserted TEXT NOT NULL,
        PRIMARY KEY (message_id, position)
      );
      INSERT INTO revisions (id, parent_id, timestamp, origin, edit_count)
        VALUES ('\(rootID)', NULL, 0, 'writer', 0);
      INSERT INTO notebook_state (id, head_id, text)
        VALUES (1, '\(rootID)', '');
      PRAGMA user_version = 1;
      """
    #expect(sqlite3_exec(rawDB, v1SQL, nil, nil, nil) == SQLITE_OK)
    sqlite3_close_v2(rawDB)
    rawDB = nil

    let (migratedDB, book) = try NotebookDatabase.open(url: dbURL, busyTimeoutMs: 50)
    #expect(book.head.uuidString == rootID)
    #expect(!migratedDB.needsPurge)
  }

  @Test func testAppliedHighlightRangesTrackSequentialEditsDeletionsAndUnicode() throws {
    // Multi-edit in reverse document order: second edit shifts the earlier tracked range.
    let base = "alpha beta gamma"
    let edits = [
      Edit(offset: 11, removed: "gamma", inserted: "G"),
      Edit(offset: 0, removed: "alpha", inserted: "ALPHA_1"),
    ]
    var bytes = Array(base.utf8)
    for edit in edits {
      try edit.apply(to: &bytes)
    }
    let finalText = String(decoding: bytes, as: UTF8.self)
    #expect(finalText == "ALPHA_1 beta G")

    let utf8Ranges = ProposalPreview.appliedUTF8Ranges(for: edits)
    #expect(utf8Ranges == [0..<7, 13..<14])
    let utf16Ranges = utf8Ranges.map { UndoGrouping.utf16Range(forUTF8Range: $0, in: finalText) }
    #expect(utf16Ranges == [NSRange(location: 0, length: 7), NSRange(location: 13, length: 1)])

    // Pure deletion produces a zero-length indicator at the deletion point.
    let deletionRanges = ProposalPreview.appliedUTF8Ranges(for: [
      Edit(offset: 5, removed: " world", inserted: "")
    ])
    #expect(deletionRanges == [5..<5])
    #expect(
      UndoGrouping.utf16Range(forUTF8Range: deletionRanges[0], in: "hello")
        == NSRange(location: 5, length: 0))

    // Unicode / emoji UTF-8 ranges map cleanly to valid UTF-16 grapheme boundaries.
    let emojiText = "A🇺🇸B café"
    let flagStart = "A".utf8.count
    let flagEnd = "A🇺🇸".utf8.count
    let flagRange = UndoGrouping.utf16Range(forUTF8Range: flagStart..<flagEnd, in: emojiText)
    #expect(flagRange == NSRange(location: 1, length: 4))
    // Mid-flag UTF-8 range snaps to cover the full regional-indicator grapheme cluster.
    let midFlagRange = UndoGrouping.utf16Range(
      forUTF8Range: (flagStart + 2)..<(flagStart + 6), in: emojiText)
    #expect(midFlagRange == NSRange(location: 1, length: 4))
  }
}
