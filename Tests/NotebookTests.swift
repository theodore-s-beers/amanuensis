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
      sqlite3_exec(rawDB, "UPDATE documents SET text = 'Tampered';", nil, nil, nil)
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
      sqlite3_exec(rawDB, "UPDATE documents SET text = 'Corrupted';", nil, nil, nil)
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
        sqlite3_exec(
          rawDB, "DELETE FROM app_state; DELETE FROM documents; DELETE FROM revisions;",
          nil, nil, nil) == SQLITE_OK)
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
        BEFORE UPDATE ON documents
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

  @Test func testSQLiteMigratesSchemaV2ToV3PreservingBranchesProposalsAndNeedsPurge() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let dbURL = directory.appendingPathComponent("v2.sqlite")

    let rootID = UUID()
    let branchAID = UUID()
    let branchBID = UUID()
    let messageID = UUID()

    do {
      var rawDB: OpaquePointer?
      #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
      defer { if let rawDB { sqlite3_close(rawDB) } }
      let v2SQL = """
        PRAGMA foreign_keys = ON;
        CREATE TABLE revisions (
          seq INTEGER PRIMARY KEY AUTOINCREMENT,
          id TEXT NOT NULL UNIQUE,
          parent_id TEXT REFERENCES revisions(id),
          timestamp REAL NOT NULL,
          origin TEXT NOT NULL CHECK (origin IN ('writer', 'assistant', 'restoration')),
          edit_count INTEGER NOT NULL CHECK (edit_count >= 0)
        );
        CREATE INDEX idx_revisions_parent ON revisions(parent_id);
        CREATE TABLE edits (
          revision_id TEXT NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
          position INTEGER NOT NULL,
          utf8_offset INTEGER NOT NULL CHECK (utf8_offset >= 0),
          removed TEXT NOT NULL,
          inserted TEXT NOT NULL,
          PRIMARY KEY (revision_id, position)
        );
        CREATE TABLE messages (
          seq INTEGER PRIMARY KEY AUTOINCREMENT,
          id TEXT NOT NULL UNIQUE,
          from_writer INTEGER NOT NULL CHECK (from_writer IN (0, 1)),
          text TEXT NOT NULL,
          proposal_base_id TEXT REFERENCES revisions(id),
          proposal_edit_count INTEGER
        );
        CREATE TABLE proposal_edits (
          message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
          position INTEGER NOT NULL,
          utf8_offset INTEGER NOT NULL CHECK (utf8_offset >= 0),
          removed TEXT NOT NULL,
          inserted TEXT NOT NULL,
          PRIMARY KEY (message_id, position)
        );
        CREATE TABLE notebook_state (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          head_id TEXT NOT NULL REFERENCES revisions(id),
          text TEXT NOT NULL,
          needs_purge INTEGER NOT NULL DEFAULT 0 CHECK (needs_purge IN (0, 1))
        );
        INSERT INTO revisions (id, parent_id, timestamp, origin, edit_count)
          VALUES ('\(rootID.uuidString)', NULL, 100.0, 'writer', 0);
        INSERT INTO revisions (id, parent_id, timestamp, origin, edit_count)
          VALUES ('\(branchAID.uuidString)', '\(rootID.uuidString)', 110.0, 'writer', 1);
        INSERT INTO edits (revision_id, position, utf8_offset, removed, inserted)
          VALUES ('\(branchAID.uuidString)', 0, 0, '', 'Branch A draft');
        INSERT INTO revisions (id, parent_id, timestamp, origin, edit_count)
          VALUES ('\(branchBID.uuidString)', '\(rootID.uuidString)', 120.0, 'writer', 1);
        INSERT INTO edits (revision_id, position, utf8_offset, removed, inserted)
          VALUES ('\(branchBID.uuidString)', 0, 0, '', 'Branch B draft');
        INSERT INTO messages (id, from_writer, text, proposal_base_id, proposal_edit_count)
          VALUES ('\(messageID.uuidString)', 0, 'Capitalize it', '\(branchBID.uuidString)', 2);
        INSERT INTO proposal_edits (message_id, position, utf8_offset, removed, inserted)
          VALUES ('\(messageID.uuidString)', 0, 0, 'B', 'b'),
                 ('\(messageID.uuidString)', 1, 9, 'd', 'D');
        INSERT INTO notebook_state (id, head_id, text, needs_purge)
          VALUES (1, '\(branchBID.uuidString)', 'Branch B draft', 1);
        PRAGMA user_version = 2;
        """
      #expect(sqlite3_exec(rawDB, v2SQL, nil, nil, nil) == SQLITE_OK)
    }

    // Verify migrateSchema preserves needs_purge before open() runs purgePendingDeletedData().
    let db = try NotebookDatabase(url: dbURL)
    let migrated = try db.load()
    #expect(db.needsPurge == true)
    #expect(migrated.head == branchBID)
    #expect(migrated.text == "Branch B draft")
    #expect(try migrated.content(at: branchAID) == "Branch A draft")
    #expect(migrated.messages.count == 1)
    #expect(migrated.messages[0].proposal?.base == branchBID)
    #expect(migrated.messages[0].proposal?.edits.count == 2)

    let docs = try db.listDocuments()
    #expect(docs.count == 1)
    #expect(docs[0].id == db.activeDocumentID)
    #expect(docs[0].displayTitle == "Branch B draft")
    #expect(docs[0].revisionCount == 3)
    #expect(docs[0].messageCount == 1)
    #expect(docs[0].createdAt == Date(timeIntervalSinceReferenceDate: 100.0))
    #expect(docs[0].updatedAt == Date(timeIntervalSinceReferenceDate: 120.0))

    // Opening normally clears pending purge and upgrades cleanly.
    let (reopenedDB, reopenedBook) = try NotebookDatabase.open(url: dbURL)
    #expect(reopenedDB.needsPurge == false)
    #expect(reopenedBook.text == "Branch B draft")
  }

  @Test func testSQLiteMultiDocumentCRUDTitlesSearchAndIsolation() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dbURL = directory.appendingPathComponent("library.sqlite")

    let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
    var (db, doc1Book) = try NotebookDatabase.open(url: dbURL, now: t0)
    let doc1ID = try #require(db.activeDocumentID)
    let initialSummary = try db.documentSummary(for: doc1ID)
    #expect(initialSummary.isPristineBlank)
    #expect(initialSummary.displayTitle == "Untitled")
    #expect(initialSummary.subtitlePreview.isEmpty)

    let longFiller = String(repeating: "alpha ", count: 90)
    let doc1Text = "  \n  First   Chapter  \nSecond line\n\(longFiller)deepneedle"
    try db.commit(
      [.between("", doc1Text)], base: doc1Book.head, origin: .writer, in: &doc1Book,
      now: t0.addingTimeInterval(10))
    try db.appendMessage(
      Message(fromWriter: true, text: "Doc 1 question"), in: &doc1Book,
      now: t0.addingTimeInterval(20))

    let doc1Summary = try db.documentSummary(for: doc1ID)
    #expect(!doc1Summary.isPristineBlank)
    #expect(doc1Summary.displayTitle == "First Chapter")
    #expect(doc1Summary.subtitlePreview.hasPrefix("Second line"))
    #expect(doc1Summary.revisionCount == 2)
    #expect(doc1Summary.messageCount == 1)

    // Create and edit a second document.
    var (doc2ID, doc2Book) = try db.createDocument(now: t0.addingTimeInterval(30))
    #expect(db.activeDocumentID == doc2ID)
    #expect(doc2Book.text.isEmpty)
    #expect(doc2Book.messages.isEmpty)
    try db.commit(
      [.between("", "Café Notes\nÜber detailed body")], base: doc2Book.head, origin: .writer,
      in: &doc2Book, now: t0.addingTimeInterval(40))

    // Custom rename overrides display title and shows first line in subtitle preview.
    try db.renameDocument(doc2ID, title: "  Summer   Journal ", now: t0.addingTimeInterval(50))
    let renamedSummary = try db.documentSummary(for: doc2ID)
    #expect(renamedSummary.customTitle == "Summer Journal")
    #expect(renamedSummary.displayTitle == "Summer Journal")
    #expect(renamedSummary.autoTitle == "Café Notes")
    #expect(renamedSummary.subtitlePreview == "Café Notes Über detailed body")

    // Search matches custom titles, auto titles, Unicode body text, and text beyond the 400-char preview.
    #expect(try db.searchActiveDocumentIDs(query: "summer") == [doc2ID])
    #expect(try db.searchActiveDocumentIDs(query: "café") == [doc2ID])
    #expect(try db.searchActiveDocumentIDs(query: "DEEPNEEDLE") == [doc1ID])
    #expect(try db.searchActiveDocumentIDs(query: "nonexistent").isEmpty)

    // Leading whitespace exceeding 400 characters still agrees between list title and search.
    var (doc3ID, doc3Book) = try db.createDocument(now: t0.addingTimeInterval(55))
    let paddedText = String(repeating: " \n", count: 250) + "North Star\nFollowing line"
    try db.commit(
      [.between("", paddedText)], base: doc3Book.head, origin: .writer, in: &doc3Book,
      now: t0.addingTimeInterval(56))
    let doc3Summary = try db.documentSummary(for: doc3ID)
    #expect(doc3Summary.displayTitle == "North Star")
    #expect(doc3Summary.subtitlePreview == "Following line")
    #expect(try db.listDocuments().first(where: { $0.id == doc3ID })?.displayTitle == "North Star")
    #expect(try db.searchActiveDocumentIDs(query: "North Star") == [doc3ID])
    #expect(!((try db.searchActiveDocumentIDs(query: "Untitled")).contains(doc3ID)))
    try db.trashDocument(doc3ID, now: t0.addingTimeInterval(57))
    try db.permanentlyDeleteTrashedDocument(doc3ID)

    // An empty document explicitly renamed must match its custom title and NOT "Untitled".
    let (doc4ID, _) = try db.createDocument(title: "Research notes", now: t0.addingTimeInterval(58))
    #expect(try db.searchActiveDocumentIDs(query: "Research") == [doc4ID])
    #expect(!((try db.searchActiveDocumentIDs(query: "Untitled")).contains(doc4ID)))
    try db.trashDocument(doc4ID, now: t0.addingTimeInterval(59))
    try db.permanentlyDeleteTrashedDocument(doc4ID)

    // Clearing custom title reverts to auto-derived title.
    try db.renameDocument(doc2ID, title: "   \n ", now: t0.addingTimeInterval(60))
    let revertedSummary = try db.documentSummary(for: doc2ID)
    #expect(revertedSummary.customTitle == nil)
    #expect(revertedSummary.displayTitle == "Café Notes")
    #expect(revertedSummary.subtitlePreview == "Über detailed body")

    // Active list is sorted by most recently updated first.
    let activeList = try db.listDocuments(trashed: false)
    #expect(activeList.map(\.id) == [doc2ID, doc1ID])

    // Switching back to doc 1 isolates revisions and messages cleanly.
    let reloadedDoc1 = try db.openDocument(doc1ID)
    #expect(reloadedDoc1.text == doc1Text)
    #expect(reloadedDoc1.messages.map(\.text) == ["Doc 1 question"])

    // Reopening from disk launches straight into the last active document (doc 1).
    let (reopenedDB, reopenedBook) = try NotebookDatabase.open(url: dbURL, now: t0.addingTimeInterval(70))
    #expect(reopenedDB.activeDocumentID == doc1ID)
    #expect(reopenedBook.text == doc1Text)
    #expect(reopenedBook.messages.count == 1)
  }

  @Test func testSQLiteTrashRestorePermanentDeleteAndAutoPurge() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dbURL = directory.appendingPathComponent("trash.sqlite")

    let day: TimeInterval = 86_400
    let t0 = Date(timeIntervalSinceReferenceDate: 100_000)

    let secretA = "SECRET-DOC-A-PURGE-CHECK-9182"
    let secretB = "SECRET-DOC-B-EXPIRED-CHECK-7364"
    let secretC = "SECRET-DOC-C-EMPTY-CHECK-5519"

    var (db, bookA) = try NotebookDatabase.open(url: dbURL, now: t0)
    let docA = try #require(db.activeDocumentID)
    try db.commit([.between("", secretA)], base: bookA.head, origin: .writer, in: &bookA, now: t0)
    try db.appendMessage(Message(fromWriter: true, text: "Msg \(secretA)"), in: &bookA, now: t0)

    var (docB, bookB) = try db.createDocument(now: t0.addingTimeInterval(10))
    try db.commit(
      [.between("", secretB)], base: bookB.head, origin: .writer, in: &bookB,
      now: t0.addingTimeInterval(20))

    var (docC, bookC) = try db.createDocument(now: t0.addingTimeInterval(30))
    try db.commit(
      [.between("", secretC)], base: bookC.head, origin: .writer, in: &bookC,
      now: t0.addingTimeInterval(40))

    // Active is docC. Trashing inactive docA leaves docC active and hides docA from search.
    let switchedInactive = try db.trashDocument(docA, now: t0.addingTimeInterval(50))
    #expect(switchedInactive == nil)
    #expect(db.activeDocumentID == docC)
    #expect(try db.searchActiveDocumentIDs(query: secretA).isEmpty)
    #expect(try db.listDocuments(trashed: true).map(\.id) == [docA])
    #expect(
      try db.documentSummary(for: docA).daysUntilPermanentDeletion(now: t0.addingTimeInterval(50))
        == 30)

    // Restoring docA brings it back intact with its conversation.
    try db.restoreDocumentFromTrash(docA, now: t0.addingTimeInterval(60))
    #expect(try db.listDocuments(trashed: true).isEmpty)
    let restoredA = try db.openDocument(docA)
    #expect(restoredA.text == secretA)
    #expect(restoredA.messages.count == 1)

    // Trashing the active document (docA) switches to most recently updated remaining doc (docC).
    let switchedAfterActive = try #require(try db.trashDocument(docA, now: t0.addingTimeInterval(70)))
    #expect(switchedAfterActive.activeID == docC)
    #expect(switchedAfterActive.activeBook.text == secretC)
    #expect(db.activeDocumentID == docC)

    // Permanently deleting docA scrubs secretA from both DB and WAL while preserving docB and docC.
    try db.permanentlyDeleteTrashedDocument(docA)
    #expect(try db.listDocuments(trashed: true).isEmpty)
    let dbBytesAfterA = try Data(contentsOf: dbURL)
    #expect(dbBytesAfterA.range(of: Data(secretA.utf8)) == nil)
    if let walBytes = try? Data(contentsOf: URL(fileURLWithPath: dbURL.path + "-wal")) {
      #expect(walBytes.range(of: Data(secretA.utf8)) == nil)
    }

    // Trash docB at day 0 and docC at day 2; trashing last active docC creates a fresh blank doc.
    try db.trashDocument(docB, now: t0.addingTimeInterval(100))
    let freshAfterLast = try #require(
      try db.trashDocument(docC, now: t0.addingTimeInterval(2 * day + 100)))
    #expect(freshAfterLast.activeID != docB && freshAfterLast.activeID != docC)
    #expect(freshAfterLast.activeBook.text.isEmpty)
    #expect(try db.listDocuments(trashed: false).count == 1)
    #expect(try db.listDocuments(trashed: true).count == 2)

    // At day 31: docB (31 days in Trash) is auto-purged; docC (29 days in Trash) stays with 1 day left.
    let day31 = t0.addingTimeInterval(31 * day + 100)
    let purgedCount = try db.purgeExpiredTrash(now: day31)
    #expect(purgedCount == 1)
    let remainingTrash = try db.listDocuments(trashed: true)
    #expect(remainingTrash.map(\.id) == [docC])
    #expect(remainingTrash[0].daysUntilPermanentDeletion(now: day31) == 1)
    let dbBytesAfterAutoPurge = try Data(contentsOf: dbURL)
    #expect(dbBytesAfterAutoPurge.range(of: Data(secretB.utf8)) == nil)

    // Empty Trash removes docC and scrubs secretC from disk.
    let emptied = try db.emptyTrash()
    #expect(emptied == 1)
    #expect(try db.listDocuments(trashed: true).isEmpty)
    let dbBytesAfterEmpty = try Data(contentsOf: dbURL)
    #expect(dbBytesAfterEmpty.range(of: Data(secretC.utf8)) == nil)
    if let walBytes = try? Data(contentsOf: URL(fileURLWithPath: dbURL.path + "-wal")) {
      #expect(walBytes.range(of: Data(secretC.utf8)) == nil)
    }
  }

  @Test func testSQLiteRejectsCrossDocumentBookMutationsAndScopedEmptyTrash() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dbURL = directory.appendingPathComponent("isolation.sqlite")

    var (db, doc1Book) = try NotebookDatabase.open(url: dbURL)
    let doc1ID = try #require(db.activeDocumentID)
    let doc1Root = doc1Book.head
    try db.commit([.between("", "Alpha")], base: doc1Root, origin: .writer, in: &doc1Book)
    try db.appendMessage(Message(fromWriter: true, text: "Alpha message"), in: &doc1Book)

    var (doc2ID, doc2Book) = try db.createDocument()
    try db.commit([.between("", "Beta")], base: doc2Book.head, origin: .writer, in: &doc2Book)
    try db.appendMessage(Message(fromWriter: true, text: "Beta message"), in: &doc2Book)

    // doc2 is active; mutating with doc1's stale Notebook must be rejected without touching doc2.
    #expect(throws: NotebookError.self) {
      try db.appendMessage(Message(fromWriter: true, text: "Leak"), in: &doc1Book)
    }
    #expect(throws: NotebookError.self) {
      try db.clearMessages(in: &doc1Book)
    }
    #expect(throws: NotebookError.self) {
      try db.commit([.between("Alpha", "Alpha2")], base: doc1Book.head, origin: .writer, in: &doc1Book)
    }
    #expect(throws: NotebookError.self) {
      try db.checkout(doc1Root, in: &doc1Book)
    }
    #expect(throws: NotebookError.self) {
      try db.restore(doc1Root, in: &doc1Book)
    }

    let reloadedDoc2 = try db.loadDocument(id: doc2ID)
    #expect(reloadedDoc2.text == "Beta")
    #expect(reloadedDoc2.messages.map(\.text) == ["Beta message"])

    // Scoped emptyTrash deletes only the specified trashed document IDs and never deletes restored ones.
    try db.trashDocument(doc1ID)
    try db.trashDocument(doc2ID)
    #expect(try db.listDocuments(trashed: true).count == 2)

    let deletedOnlyDoc1 = try db.emptyTrash(documentIDs: [doc1ID])
    #expect(deletedOnlyDoc1 == 1)
    #expect(try db.listDocuments(trashed: true).map(\.id) == [doc2ID])

    try db.restoreDocumentFromTrash(doc2ID)
    let deletedRestored = try db.emptyTrash(documentIDs: [doc2ID])
    #expect(deletedRestored == 0)
    #expect(try db.listDocuments(trashed: false).contains(where: { $0.id == doc2ID }))
  }

  @Test func testSQLiteAutoDiscardsOnlyPristineBlankDraftWhenSwitchingAway() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let dbURL = directory.appendingPathComponent("auto-discard.sqlite")

    var (db, mainBook) = try NotebookDatabase.open(url: dbURL)
    let mainID = try #require(db.activeDocumentID)
    try db.commit([.between("", "Main draft")], base: mainBook.head, origin: .writer, in: &mainBook)

    // 1) Untouched blank draft is silently discarded (not moved to Trash) when switching back.
    let (blankID, _) = try db.createDocument()
    #expect(try db.listDocuments(trashed: false).count == 2)
    _ = try db.openDocument(mainID)
    #expect(try db.listDocuments(trashed: false).map(\.id) == [mainID])
    #expect(try db.listDocuments(trashed: true).isEmpty)
    #expect(throws: NotebookError.self) {
      _ = try db.documentSummary(for: blankID)
    }

    // 2) An empty document with revision history (typed then deleted) is preserved.
    var (editedEmptyID, editedEmptyBook) = try db.createDocument()
    try db.commit(
      [.between("", "Temp")], base: editedEmptyBook.head, origin: .writer, in: &editedEmptyBook)
    try db.commit(
      [.between("Temp", "")], base: editedEmptyBook.head, origin: .writer, in: &editedEmptyBook)
    _ = try db.openDocument(mainID)
    #expect(try db.listDocuments(trashed: false).contains(where: { $0.id == editedEmptyID }))

    // 3) An empty document with a custom title is preserved.
    let (namedEmptyID, _) = try db.createDocument(title: "Outline")
    _ = try db.openDocument(mainID)
    #expect(try db.listDocuments(trashed: false).contains(where: { $0.id == namedEmptyID }))

    // 4) An empty document with an assistant message is preserved.
    var (messagedEmptyID, messagedEmptyBook) = try db.createDocument()
    try db.appendMessage(Message(fromWriter: true, text: "Brainstorm ideas"), in: &messagedEmptyBook)
    _ = try db.openDocument(mainID)
    #expect(try db.listDocuments(trashed: false).contains(where: { $0.id == messagedEmptyID }))
  }

  @Test func testSQLitePersistsRenameProposalsAndMigratesV3ToV4() throws {
    let directory = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let dbURL = directory.appendingPathComponent("v3-to-v4.sqlite")

    let docID = UUID()
    let rootID = UUID()
    let revID = UUID()
    let existingMsgID = UUID()

    // Create a schema v3 database directly, then open via NotebookDatabase to test v3 -> v4 migration.
    do {
      var rawDB: OpaquePointer?
      #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
      defer { sqlite3_close(rawDB) }
      let v3SQL = """
        PRAGMA foreign_keys = ON;
        CREATE TABLE documents (
          id TEXT PRIMARY KEY,
          title TEXT,
          head_id TEXT,
          text TEXT NOT NULL,
          created_at REAL NOT NULL,
          updated_at REAL NOT NULL,
          deleted_at REAL,
          FOREIGN KEY (id, head_id) REFERENCES revisions(document_id, id)
        );
        CREATE TABLE revisions (
          seq INTEGER PRIMARY KEY AUTOINCREMENT,
          id TEXT NOT NULL UNIQUE,
          document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
          parent_id TEXT,
          timestamp REAL NOT NULL,
          origin TEXT NOT NULL CHECK (origin IN ('writer', 'assistant', 'restoration')),
          edit_count INTEGER NOT NULL CHECK (edit_count >= 0),
          UNIQUE (document_id, id),
          FOREIGN KEY (document_id, parent_id) REFERENCES revisions(document_id, id)
        );
        CREATE TABLE edits (
          revision_id TEXT NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
          position INTEGER NOT NULL,
          utf8_offset INTEGER NOT NULL CHECK (utf8_offset >= 0),
          removed TEXT NOT NULL,
          inserted TEXT NOT NULL,
          PRIMARY KEY (revision_id, position)
        );
        CREATE TABLE messages (
          seq INTEGER PRIMARY KEY AUTOINCREMENT,
          id TEXT NOT NULL UNIQUE,
          document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
          from_writer INTEGER NOT NULL CHECK (from_writer IN (0, 1)),
          text TEXT NOT NULL,
          proposal_base_id TEXT,
          proposal_edit_count INTEGER,
          CHECK (
            (proposal_base_id IS NULL AND proposal_edit_count IS NULL)
            OR
            (proposal_base_id IS NOT NULL AND proposal_edit_count > 0)
          ),
          FOREIGN KEY (document_id, proposal_base_id) REFERENCES revisions(document_id, id)
        );
        CREATE TABLE proposal_edits (
          message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
          position INTEGER NOT NULL,
          utf8_offset INTEGER NOT NULL CHECK (utf8_offset >= 0),
          removed TEXT NOT NULL,
          inserted TEXT NOT NULL,
          PRIMARY KEY (message_id, position)
        );
        CREATE TABLE app_state (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          active_document_id TEXT REFERENCES documents(id) ON DELETE SET NULL,
          needs_purge INTEGER NOT NULL DEFAULT 0 CHECK (needs_purge IN (0, 1))
        );
        INSERT INTO documents (id, title, head_id, text, created_at, updated_at, deleted_at)
          VALUES ('\(docID.uuidString)', 'Old Title', NULL, 'Draft body', 100.0, 110.0, NULL);
        INSERT INTO revisions (id, document_id, parent_id, timestamp, origin, edit_count)
          VALUES ('\(rootID.uuidString)', '\(docID.uuidString)', NULL, 100.0, 'writer', 0);
        INSERT INTO revisions (id, document_id, parent_id, timestamp, origin, edit_count)
          VALUES ('\(revID.uuidString)', '\(docID.uuidString)', '\(rootID.uuidString)', 110.0, 'writer', 1);
        INSERT INTO edits (revision_id, position, utf8_offset, removed, inserted)
          VALUES ('\(revID.uuidString)', 0, 0, '', 'Draft body');
        UPDATE documents SET head_id = '\(revID.uuidString)' WHERE id = '\(docID.uuidString)';
        INSERT INTO messages (id, document_id, from_writer, text, proposal_base_id, proposal_edit_count)
          VALUES ('\(existingMsgID.uuidString)', '\(docID.uuidString)', 0, 'Existing reply', NULL, NULL);
        INSERT INTO app_state (id, active_document_id, needs_purge)
          VALUES (1, '\(docID.uuidString)', 0);
        PRAGMA user_version = 3;
        """
      #expect(sqlite3_exec(rawDB, v3SQL, nil, nil, nil) == SQLITE_OK)
    }

    var (db, book) = try NotebookDatabase.open(url: dbURL)
    #expect(db.activeDocumentID == docID)
    #expect(book.messages.count == 1)
    #expect(book.messages[0].renameProposal == nil)

    // Append custom rename proposal, clear-title proposal, and combined edit + rename proposal.
    let editProposal = Proposal(base: book.head, edit: .between(book.text, "Polished body"))
    try db.appendMessage(
      Message(
        fromWriter: false,
        text: "Rename and polish",
        proposal: editProposal,
        renameProposal: RenameProposal(title: "Polished Essay")),
      in: &book)
    try db.appendMessage(
      Message(
        fromWriter: false,
        text: "Revert to auto title",
        proposal: nil,
        renameProposal: RenameProposal(title: nil)),
      in: &book)

    // Invalid rename proposals (writer message or unnormalized whitespace) are rejected.
    #expect(throws: NotebookError.self) {
      try db.appendMessage(
        Message(
          fromWriter: true,
          text: "Writer rename",
          renameProposal: RenameProposal(title: "Nope")),
        in: &book)
    }
    #expect(throws: NotebookError.self) {
      try db.appendMessage(
        Message(
          fromWriter: false,
          text: "Unnormalized",
          renameProposal: RenameProposal(title: "  Bad  Spacing ")),
        in: &book)
    }

    let (_, reloaded) = try NotebookDatabase.open(url: dbURL)
    #expect(reloaded.messages.count == 3)
    #expect(reloaded.messages[0].renameProposal == nil)
    #expect(reloaded.messages[1].proposal?.edits == editProposal.edits)
    #expect(reloaded.messages[1].renameProposal == RenameProposal(title: "Polished Essay"))
    #expect(reloaded.messages[2].proposal == nil)
    #expect(reloaded.messages[2].renameProposal == RenameProposal(title: nil))
  }

  @Test func testDocumentStatsCountsWordsAndCharacters() {
    let empty = DocumentStats(text: "")
    #expect(empty == .empty)
    let zero = 0.formatted(.number)
    #expect(empty.accessibilitySummary == "\(zero) words, \(zero) characters")

    let single = DocumentStats(text: "A")
    #expect(single == DocumentStats(words: 1, characters: 1))
    let one = 1.formatted(.number)
    #expect(single.accessibilitySummary == "\(one) word, \(one) character")

    // Punctuation-only tokens (em-dash) do not inflate word count; contractions stay one word.
    let prose = DocumentStats(text: "Don't stop — keep writing!\nSecond line 👩🏽‍💻")
    #expect(prose.words == 6)
    #expect(prose.characters == 40)

    // CRLF counts as 1 grapheme cluster per break.
    let crlf = DocumentStats(text: "Line 1\r\nLine 2\r\n")
    #expect(crlf.words == 4)
    #expect(crlf.characters == 14)

    // Whitespace-only text has 0 words while preserving character count.
    let whitespace = DocumentStats(text: "  \n ")
    #expect(whitespace.words == 0)
    #expect(whitespace.characters == 4)
  }
}
