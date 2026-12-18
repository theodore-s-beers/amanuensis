import Foundation
import SQLite3
import Testing

@testable import AmanuensisCore

struct NotebookTests {
  private func makeTempDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  @Test func testExactUnicodeRoundTrips() throws {
    let samples = ["", "a", "é", "e\u{301}", "🇺🇳 👩🏽‍💻", "\r\n\0", "नमस्ते"]
    for a in samples {
      for b in samples {
        let edit = Edit.between(a, b)
        #expect(Array(try edit.apply(to: a).utf8) == Array(b.utf8))
        #expect(Array(try edit.inverse.apply(to: b).utf8) == Array(a.utf8))
      }
    }
  }

  @Test func testInvalidTransactionAndStaleProposal() throws {
    var book = Notebook()
    let base = book.head
    try book.commit([.between("", "é")], base: base, origin: .writer)
    let saved = book.head
    #expect(throws: NotebookError.self) {
      try book.commit([.between("é", "abc")], base: base, origin: .assistant)
    }
    #expect(throws: NotebookError.self) {
      try book.commit(
        [.between("é", "aé"), Edit(offset: 2, removed: "", inserted: "x")], base: saved,
        origin: .assistant)
    }
    #expect(book.head == saved)
    #expect(book.text == "é")
  }

  @Test func testBranchesRecoveryAndSQLiteReload() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dbURL = directory.appendingPathComponent("notebook.sqlite")

    var (db, book) = try NotebookDatabase.open(url: dbURL)
    let root = book.head
    try db.commit([.between("", "Lost line")], base: root, origin: .writer, in: &book)
    let old = book.head
    try db.checkout(root, in: &book)
    try db.commit([.between("", "New line")], base: root, origin: .writer, in: &book)
    let alternate = book.head

    let matches = try HistorySearch.search(query: "lost", in: book).matches
    let found = try #require(matches.first)
    #expect(found.text == "Lost line")
    #expect(found.lastPresentRevisionID == old)
    #expect(!found.inCurrentDocument)
    #expect(!found.onCurrentBranch)

    let proposal = Proposal(
      base: alternate,
      edits: [
        Edit(offset: book.text.utf8.count, removed: "", inserted: "\n"),
        Edit(offset: book.text.utf8.count + 1, removed: "", inserted: found.text),
      ])
    let reply = Message(fromWriter: false, text: "Found earlier line.", proposal: proposal)
    try db.appendMessage(Message(fromWriter: true, text: "Find lost"), in: &book)
    try db.appendMessage(reply, in: &book)
    try db.commit(proposal.edits, base: proposal.base, origin: .assistant, in: &book)
    #expect(book.text == "New line\nLost line")

    let beforeRestore = book.head
    try db.restore(old, in: &book)
    #expect(book.current.parent == beforeRestore)
    #expect(book.current.origin == .restoration)

    // Reopen from disk in a fresh connection.
    let reloaded = try NotebookDatabase(url: dbURL).load()
    #expect(reloaded.head == book.head)
    #expect(reloaded.text == "Lost line")
    #expect(reloaded.revisions.count == book.revisions.count)
    #expect(try reloaded.content(at: alternate) == "New line")
    #expect(try reloaded.content(at: beforeRestore) == "New line\nLost line")
    #expect(reloaded.messages.count == 2)
    #expect(reloaded.messages[0].fromWriter)
    #expect(reloaded.messages[0].proposal == nil)
    #expect(reloaded.messages[1].proposal?.base == alternate)
    #expect(reloaded.messages[1].proposal?.edits.count == 2)
    #expect(reloaded.messages[1].proposal?.edits[0].inserted == "\n")
    #expect(reloaded.messages[1].proposal?.edits[1].inserted == "Lost line")
  }

  @Test func testSQLitePreservesUnicodeAndEmbeddedNUL() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dbURL = directory.appendingPathComponent("unicode.sqlite")

    let samples = ["", "e\u{301}", "🇺🇳 👩🏽‍💻", "before\r\n\0after", "नमस्ते"]
    var (db, book) = try NotebookDatabase.open(url: dbURL)
    var expectedStates: [(UUID, String)] = [(book.head, "")]

    for sample in samples {
      try db.commit([.between(book.text, sample)], base: book.head, origin: .writer, in: &book)
      expectedStates.append((book.head, sample))
    }

    let nulProposal = Proposal(
      base: book.head,
      edit: Edit(offset: 0, removed: "", inserted: "x\0y"))
    try db.appendMessage(
      Message(fromWriter: false, text: "a\0b e\u{301}", proposal: nulProposal), in: &book)

    let reloaded = try NotebookDatabase(url: dbURL).load()
    #expect(Array(reloaded.text.utf8) == Array(samples.last!.utf8))
    for (id, expected) in expectedStates {
      #expect(Array(try reloaded.content(at: id).utf8) == Array(expected.utf8))
    }
    let msg = try #require(reloaded.messages.first)
    #expect(Array(msg.text.utf8) == Array("a\0b e\u{301}".utf8))
    #expect(Array((msg.proposal?.edits.first?.inserted ?? "").utf8) == Array("x\0y".utf8))
  }

  @Test func testSQLiteResetPurgesDeletedContent() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dbURL = directory.appendingPathComponent("purge.sqlite")

    let secret = "SENSITIVE_SECRET_PASSAGE_987654321"
    var (db, book) = try NotebookDatabase.open(url: dbURL)
    try db.commit([.between("", secret)], base: book.head, origin: .writer, in: &book)
    try db.appendMessage(Message(fromWriter: true, text: secret), in: &book)

    try db.reset(in: &book)
    #expect(book.text.isEmpty)
    #expect(book.revisions.count == 1)
    #expect(book.messages.isEmpty)

    let reloaded = try NotebookDatabase(url: dbURL).load()
    #expect(reloaded.head == book.head)
    #expect(reloaded.text.isEmpty)
    #expect(reloaded.revisions.count == 1)
    #expect(reloaded.messages.isEmpty)

    let secretBytes = Data(secret.utf8)
    let dbBytes = try Data(contentsOf: dbURL)
    #expect(dbBytes.range(of: secretBytes) == nil)
    let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
    if let walBytes = try? Data(contentsOf: walURL) {
      #expect(walBytes.range(of: secretBytes) == nil)
    }
  }

  @Test func testSQLiteRejectsCorruptOrInconsistentDatabase() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    // Non-SQLite file.
    let garbageURL = directory.appendingPathComponent("garbage.sqlite")
    try Data("not a sqlite database".utf8).write(to: garbageURL)
    #expect(throws: NotebookError.self) {
      _ = try NotebookDatabase(url: garbageURL)
    }

    // Materialized text disagrees with recorded history.
    let tamperedURL = directory.appendingPathComponent("tampered.sqlite")
    do {
      var (db, book) = try NotebookDatabase.open(url: tamperedURL)
      try db.commit([.between("", "Original")], base: book.head, origin: .writer, in: &book)
    }
    var rawDB: OpaquePointer?
    #expect(sqlite3_open(tamperedURL.path, &rawDB) == SQLITE_OK)
    defer { if let rawDB { sqlite3_close(rawDB) } }
    #expect(
      sqlite3_exec(rawDB, "UPDATE notebook_state SET text = 'Tampered' WHERE id = 1;", nil, nil, nil)
        == SQLITE_OK)

    #expect(throws: NotebookError.self) {
      _ = try NotebookDatabase(url: tamperedURL).load()
    }
  }

  @Test func testSQLiteMigratesLegacyJSON() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    var legacy = Notebook()
    let root = legacy.head
    try legacy.commit([.between("", "Draft 1")], base: root, origin: .writer)
    let branchA = legacy.head
    try legacy.checkout(root)
    try legacy.commit([.between("", "Draft 2")], base: root, origin: .writer)
    legacy.messages.append(Message(fromWriter: true, text: "Keep going"))

    let legacyURL = directory.appendingPathComponent("notebook.json")
    // Verify legacy single-edit JSON proposal encoding also migrates cleanly.
    let legacyJSON = """
      {
        "revisions": \(String(decoding: try JSONEncoder().encode(legacy.revisions), as: UTF8.self)),
        "head": "\(legacy.head.uuidString)",
        "text": "Draft 2",
        "messages": [
          {
            "id": "\(UUID().uuidString)",
            "fromWriter": false,
            "text": "Keep going",
            "proposal": {
              "base": "\(branchA.uuidString)",
              "edit": { "offset": 0, "removed": "Draft 1", "inserted": "Draft 2" }
            }
          }
        ]
      }
      """
    try Data(legacyJSON.utf8).write(to: legacyURL, options: .atomic)

    let dbURL = directory.appendingPathComponent("notebook.sqlite")
    let (_, migrated) = try NotebookDatabase.open(url: dbURL, migratingLegacyJSON: legacyURL)
    #expect(migrated.head == legacy.head)
    #expect(migrated.text == "Draft 2")
    #expect(try migrated.content(at: branchA) == "Draft 1")
    #expect(migrated.messages.count == 1)
    #expect(migrated.messages[0].proposal?.edits.count == 1)
    #expect(migrated.messages[0].proposal?.edits[0].inserted == "Draft 2")
    #expect(!FileManager.default.fileExists(atPath: legacyURL.path))

    let reopened = try NotebookDatabase(url: dbURL).load()
    #expect(reopened.head == legacy.head)
    #expect(reopened.text == "Draft 2")
    #expect(try reopened.content(at: branchA) == "Draft 1")
    #expect(reopened.messages.count == 1)
    #expect(reopened.messages[0].proposal?.edits.count == 1)
  }

  @Test func testSQLiteRecoversFromInterruptedLegacyMigration() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    var legacy = Notebook()
    try legacy.commit([.between("", "Survives interrupted migration")], base: legacy.head, origin: .writer)
    let legacyURL = directory.appendingPathComponent("notebook.json")
    try JSONEncoder().encode(legacy).write(to: legacyURL, options: .atomic)

    // Simulate a crash after creating the empty SQLite schema but before importing JSON.
    let dbURL = directory.appendingPathComponent("notebook.sqlite")
    _ = try NotebookDatabase(url: dbURL)

    let (_, migrated) = try NotebookDatabase.open(url: dbURL, migratingLegacyJSON: legacyURL)
    #expect(migrated.head == legacy.head)
    #expect(migrated.text == "Survives interrupted migration")
    #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
  }

  @Test func testSQLiteCleansUpLeftoverLegacyJSONOnLaunchAndReset() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let dbURL = directory.appendingPathComponent("notebook.sqlite")
    let legacyURL = directory.appendingPathComponent("notebook.json")

    var (db, book) = try NotebookDatabase.open(url: dbURL, migratingLegacyJSON: legacyURL)
    try db.commit([.between("", "Current text")], base: book.head, origin: .writer, in: &book)

    // Simulate a leftover legacy JSON surviving a previous migration.
    try Data("{\"stale\":true}".utf8).write(to: legacyURL)
    let (reopenedDB, reopenedBook) = try NotebookDatabase.open(
      url: dbURL, migratingLegacyJSON: legacyURL)
    #expect(reopenedBook.text == "Current text")
    #expect(!FileManager.default.fileExists(atPath: legacyURL.path))

    // Also verify reset() removes a legacy JSON file if one is still present.
    var mutableBook = reopenedBook
    try Data("{\"secret\":\"must be deleted\"}".utf8).write(to: legacyURL)
    try reopenedDB.reset(in: &mutableBook)
    #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
  }

  @Test func testSQLitePreservesLegacyJSONWhenExistingDatabaseIsCorrupt() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let dbURL = directory.appendingPathComponent("notebook.sqlite")
    let legacyURL = directory.appendingPathComponent("notebook.json")

    var backupBook: Notebook
    do {
      var (db, book) = try NotebookDatabase.open(url: dbURL)
      try db.commit([.between("", "Recoverable")], base: book.head, origin: .writer, in: &book)
      backupBook = book
    }
    let backupBytes = try JSONEncoder().encode(backupBook)
    try backupBytes.write(to: legacyURL, options: .atomic)

    var rawDB: OpaquePointer?
    #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
    defer { if let rawDB { sqlite3_close(rawDB) } }
    #expect(
      sqlite3_exec(rawDB, "UPDATE notebook_state SET text = 'Corrupted' WHERE id = 1;", nil, nil, nil)
        == SQLITE_OK)

    #expect(throws: NotebookError.self) {
      _ = try NotebookDatabase.open(url: dbURL, migratingLegacyJSON: legacyURL)
    }
    #expect(FileManager.default.fileExists(atPath: legacyURL.path))
    #expect(try Data(contentsOf: legacyURL) == backupBytes)
  }

  @Test func testSQLiteDetectsCorruptionOnAbandonedBranch() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dbURL = directory.appendingPathComponent("abandoned-corrupt.sqlite")

    let abandonedID: UUID
    do {
      var (db, book) = try NotebookDatabase.open(url: dbURL)
      let root = book.head
      try db.commit([.between("", "Abandoned text")], base: root, origin: .writer, in: &book)
      abandonedID = book.head
      try db.checkout(root, in: &book)
      try db.commit([.between("", "Active text")], base: root, origin: .writer, in: &book)
    }

    var rawDB: OpaquePointer?
    #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
    defer { if let rawDB { sqlite3_close(rawDB) } }
    #expect(
      sqlite3_exec(
        rawDB, "DELETE FROM edits WHERE revision_id = '\(abandonedID.uuidString)';", nil, nil, nil)
        == SQLITE_OK)

    #expect(throws: NotebookError.self) {
      _ = try NotebookDatabase(url: dbURL).load()
    }
  }

  @Test func testSQLiteDetectsOrphanedEditsAndMissingTrailingEdits() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    // Case 1: Revision row removed while its edit row survives (orphaned edit).
    let orphanURL = directory.appendingPathComponent("orphan-edits.sqlite")
    let orphanLegacyURL = directory.appendingPathComponent("notebook.json")
    let abandonedID: UUID
    do {
      var (db, book) = try NotebookDatabase.open(url: orphanURL)
      let root = book.head
      try db.commit([.between("", "Abandoned")], base: root, origin: .writer, in: &book)
      abandonedID = book.head
      try db.checkout(root, in: &book)
      try db.commit([.between("", "Active")], base: root, origin: .writer, in: &book)
      try JSONEncoder().encode(book).write(to: orphanLegacyURL, options: .atomic)
    }

    do {
      var rawDB: OpaquePointer?
      #expect(sqlite3_open(orphanURL.path, &rawDB) == SQLITE_OK)
      defer { if let rawDB { sqlite3_close(rawDB) } }
      // SQLite defaults to foreign_keys = OFF on raw connections, simulating external corruption.
      #expect(
        sqlite3_exec(
          rawDB, "DELETE FROM revisions WHERE id = '\(abandonedID.uuidString)';", nil, nil, nil)
          == SQLITE_OK)
    }

    #expect(throws: NotebookError.self) {
      _ = try NotebookDatabase.open(url: orphanURL, migratingLegacyJSON: orphanLegacyURL)
    }
    #expect(FileManager.default.fileExists(atPath: orphanLegacyURL.path))

    // Case 2: Trailing edit removed from a multi-edit revision on an abandoned branch.
    let trailingURL = directory.appendingPathComponent("missing-trailing-edit.sqlite")
    let multiEditID: UUID
    do {
      var (db, book) = try NotebookDatabase.open(url: trailingURL)
      let root = book.head
      try db.commit(
        [
          Edit(offset: 0, removed: "", inserted: "A"),
          Edit(offset: 1, removed: "", inserted: "B"),
        ],
        base: root, origin: .assistant, in: &book)
      multiEditID = book.head
      try db.checkout(root, in: &book)
      try db.commit([.between("", "Current")], base: root, origin: .writer, in: &book)
    }

    do {
      var rawDB: OpaquePointer?
      #expect(sqlite3_open(trailingURL.path, &rawDB) == SQLITE_OK)
      defer { if let rawDB { sqlite3_close(rawDB) } }
      #expect(
        sqlite3_exec(
          rawDB,
          "DELETE FROM edits WHERE revision_id = '\(multiEditID.uuidString)' AND position = 1;",
          nil, nil, nil) == SQLITE_OK)
    }

    #expect(throws: NotebookError.self) {
      _ = try NotebookDatabase(url: trailingURL).load()
    }

    // Case 3: State and revisions missing while edits/messages survive.
    let leftoverURL = directory.appendingPathComponent("leftover-rows.sqlite")
    let leftoverLegacyURL = directory.appendingPathComponent("leftover-notebook.json")
    do {
      var (db, book) = try NotebookDatabase.open(url: leftoverURL)
      try db.commit([.between("", "Some text")], base: book.head, origin: .writer, in: &book)
      try db.appendMessage(Message(fromWriter: true, text: "A message"), in: &book)
      try JSONEncoder().encode(book).write(to: leftoverLegacyURL, options: .atomic)
    }

    do {
      var rawDB: OpaquePointer?
      #expect(sqlite3_open(leftoverURL.path, &rawDB) == SQLITE_OK)
      defer { if let rawDB { sqlite3_close(rawDB) } }
      #expect(
        sqlite3_exec(rawDB, "DELETE FROM notebook_state; DELETE FROM revisions;", nil, nil, nil)
          == SQLITE_OK)
    }

    #expect(throws: NotebookError.self) {
      _ = try NotebookDatabase.open(url: leftoverURL, migratingLegacyJSON: leftoverLegacyURL)
    }
    #expect(FileManager.default.fileExists(atPath: leftoverLegacyURL.path))
    #expect(throws: NotebookError.self) {
      _ = try NotebookDatabase(url: leftoverURL).load()
    }

    // Case 4: Missing trailing edit in proposal_edits.
    let proposalURL = directory.appendingPathComponent("missing-proposal-edit.sqlite")
    let msgID: UUID
    do {
      var (db, book) = try NotebookDatabase.open(url: proposalURL)
      try db.commit([.between("", "ab")], base: book.head, origin: .writer, in: &book)
      let msg = Message(
        fromWriter: false,
        text: "Multi-edit proposal",
        proposal: Proposal(
          base: book.head,
          edits: [
            Edit(offset: 0, removed: "a", inserted: "A"),
            Edit(offset: 1, removed: "b", inserted: "B"),
          ]))
      msgID = msg.id
      try db.appendMessage(msg, in: &book)
    }

    do {
      var rawDB: OpaquePointer?
      #expect(sqlite3_open(proposalURL.path, &rawDB) == SQLITE_OK)
      defer { if let rawDB { sqlite3_close(rawDB) } }
      #expect(
        sqlite3_exec(
          rawDB,
          "DELETE FROM proposal_edits WHERE message_id = '\(msgID.uuidString)' AND position = 1;",
          nil, nil, nil) == SQLITE_OK)
    }

    #expect(throws: NotebookError.self) {
      _ = try NotebookDatabase(url: proposalURL).load()
    }
  }

  @Test func testSQLiteResetReportsBlockedCheckpointAndKeepsBookConsistent() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dbURL = directory.appendingPathComponent("blocked-reset.sqlite")

    var (db, book) = try NotebookDatabase.open(url: dbURL, busyTimeoutMs: 50)
    try db.commit([.between("", "Secret before reset")], base: book.head, origin: .writer, in: &book)
    let oldHead = book.head

    // Hold an open read transaction on a second connection to block WAL truncation.
    var reader: OpaquePointer?
    #expect(sqlite3_open(dbURL.path, &reader) == SQLITE_OK)
    var readerClosed = false
    defer { if !readerClosed, let reader { sqlite3_close(reader) } }
    #expect(sqlite3_exec(reader, "BEGIN;", nil, nil, nil) == SQLITE_OK)
    var stmt: OpaquePointer?
    #expect(sqlite3_prepare_v2(reader, "SELECT COUNT(*) FROM revisions;", -1, &stmt, nil) == SQLITE_OK)
    #expect(sqlite3_step(stmt) == SQLITE_ROW)
    sqlite3_finalize(stmt)

    // Reset commits the new empty notebook, then fails during WAL truncation.
    #expect(throws: StorageError.self) {
      try db.reset(in: &book)
    }
    #expect(book.head != oldHead)
    #expect(book.text.isEmpty)
    #expect(book.revisions.count == 1)

    // Release the reader and verify subsequent edits succeed without FK errors.
    #expect(sqlite3_exec(reader, "COMMIT;", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(reader)
    readerClosed = true

    try db.commit([.between("", "Fresh edit")], base: book.head, origin: .writer, in: &book)
    let reloaded = try NotebookDatabase(url: dbURL).load()
    #expect(reloaded.head == book.head)
    #expect(reloaded.text == "Fresh edit")
    #expect(reloaded.revisions.count == 2)
  }

  @Test func testSQLiteFailedCommitLeavesDatabaseUnchanged() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dbURL = directory.appendingPathComponent("atomic.sqlite")

    var (db, book) = try NotebookDatabase.open(url: dbURL)
    let root = book.head
    try db.commit([.between("", "Hello")], base: root, origin: .writer, in: &book)
    let savedHead = book.head

    #expect(throws: NotebookError.self) {
      try db.commit([.between("Hello", "Stale")], base: root, origin: .assistant, in: &book)
    }
    #expect(throws: NotebookError.self) {
      try db.commit(
        [Edit(offset: 99, removed: "", inserted: "x")], base: savedHead, origin: .assistant,
        in: &book)
    }

    // Force a mid-transaction SQLite failure after inserting the revision/edits.
    var rawDB: OpaquePointer?
    #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
    defer { if let rawDB { sqlite3_close(rawDB) } }
    #expect(
      sqlite3_exec(
        rawDB,
        """
        CREATE TRIGGER abort_state_update
        BEFORE UPDATE ON notebook_state
        BEGIN
          SELECT RAISE(ABORT, 'simulated mid-transaction failure');
        END;
        """,
        nil, nil, nil) == SQLITE_OK)

    #expect(throws: StorageError.self) {
      try db.commit([.between("Hello", "World")], base: savedHead, origin: .writer, in: &book)
    }
    #expect(book.head == savedHead)
    #expect(book.text == "Hello")
    #expect(book.revisions.count == 2)

    // Verify rollback left no orphan rows in revisions or edits on disk.
    #expect(sqlite3_exec(rawDB, "DROP TRIGGER abort_state_update;", nil, nil, nil) == SQLITE_OK)
    let reloaded = try NotebookDatabase(url: dbURL).load()
    #expect(reloaded.head == savedHead)
    #expect(reloaded.text == "Hello")
    #expect(reloaded.revisions.count == 2)

    // Subsequent commit succeeds cleanly.
    try db.commit([.between("Hello", "World")], base: savedHead, origin: .writer, in: &book)
    let afterNext = try NotebookDatabase(url: dbURL).load()
    #expect(afterNext.text == "World")
    #expect(afterNext.revisions.count == 3)
  }
}
