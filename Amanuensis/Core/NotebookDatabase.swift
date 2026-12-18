import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum StorageError: LocalizedError {
  case sqlite(code: Int32, message: String)

  var errorDescription: String? {
    switch self {
    case .sqlite(_, let message):
      return "Database error: \(message)"
    }
  }
}

final class NotebookDatabase {
  private static let schemaVersion: Int32 = 2

  let url: URL
  private let legacyJSONURL: URL?
  private let db: OpaquePointer
  private(set) var needsPurge = false

  init(url: URL, legacyJSONURL: URL? = nil, busyTimeoutMs: Int32 = 5000) throws {
    self.url = url
    self.legacyJSONURL = legacyJSONURL
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

    var handle: OpaquePointer?
    let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
    let openCode = sqlite3_open_v2(url.path, &handle, flags, nil)
    guard openCode == SQLITE_OK, let handle else {
      let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Could not open database."
      if let handle { sqlite3_close_v2(handle) }
      throw Self.mapError(code: openCode, message: message)
    }

    self.db = handle
    try configure(busyTimeoutMs: busyTimeoutMs)
    try migrateSchema()
  }

  deinit {
    sqlite3_close_v2(db)
  }

  static func open(
    url: URL, migratingLegacyJSON legacyURL: URL? = nil, busyTimeoutMs: Int32 = 5000
  ) throws -> (NotebookDatabase, Notebook) {
    let database = try NotebookDatabase(
      url: url, legacyJSONURL: legacyURL, busyTimeoutMs: busyTimeoutMs)
    let hasLegacy = legacyURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    if hasLegacy, let legacyURL, try database.isUninitialized() {
      let legacyData = try Data(contentsOf: legacyURL)
      let decoded: Notebook
      do {
        decoded = try JSONDecoder().decode(Notebook.self, from: legacyData)
      } catch {
        throw NotebookError.invalidHistory
      }
      let validated = try Notebook(
        revisions: decoded.revisions, head: decoded.head,
        text: decoded.text, messages: decoded.messages)
      try database.replace(with: validated)
      try? database.removeFileIfPresent(at: legacyURL)
      return (database, validated)
    }

    let book = try database.load()
    if hasLegacy, let legacyURL {
      try? database.removeFileIfPresent(at: legacyURL)
    }
    if database.needsPurge {
      try? database.purgePendingDeletedData()
    }
    return (database, book)
  }

  func load() throws -> Notebook {
    let state: (head: UUID, text: String, needsPurge: Bool)? = try querySingle(
      "SELECT head_id, text, needs_purge FROM notebook_state WHERE id = 1;"
    ) { stmt in
      let headString = try columnText(stmt, 0)
      guard let head = UUID(uuidString: headString) else { throw NotebookError.invalidHistory }
      let text = try columnText(stmt, 1)
      let needsPurgeValue = sqlite3_column_int64(stmt, 2)
      guard needsPurgeValue == 0 || needsPurgeValue == 1 else {
        throw NotebookError.invalidHistory
      }
      return (head, text, needsPurgeValue == 1)
    }

    guard let state else {
      guard try isUninitialized() else { throw NotebookError.invalidHistory }
      let fresh = Notebook()
      try transaction {
        try insertNotebookContents(fresh, needsPurge: false)
      }
      needsPurge = false
      return fresh
    }

    var editsByRevision: [UUID: [Edit]] = [:]
    try queryEach(
      "SELECT revision_id, position, utf8_offset, removed, inserted FROM edits ORDER BY revision_id, position ASC;"
    ) { stmt in
      let revString = try columnText(stmt, 0)
      guard let revID = UUID(uuidString: revString) else { throw NotebookError.invalidHistory }
      let position = Int(sqlite3_column_int64(stmt, 1))
      guard position == editsByRevision[revID, default: []].count else {
        throw NotebookError.invalidHistory
      }
      let offset = Int(sqlite3_column_int64(stmt, 2))
      let removed = try columnText(stmt, 3)
      let inserted = try columnText(stmt, 4)
      editsByRevision[revID, default: []].append(
        Edit(offset: offset, removed: removed, inserted: inserted))
    }

    var revisions: [Revision] = []
    try queryEach(
      "SELECT id, parent_id, timestamp, origin, edit_count FROM revisions ORDER BY seq ASC;"
    ) { stmt in
      let idString = try columnText(stmt, 0)
      guard let id = UUID(uuidString: idString) else { throw NotebookError.invalidHistory }
      let parent: UUID?
      if let parentString = columnOptionalText(stmt, 1) {
        guard let parsed = UUID(uuidString: parentString) else {
          throw NotebookError.invalidHistory
        }
        parent = parsed
      } else {
        parent = nil
      }
      let date = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 2))
      let originRaw = try columnText(stmt, 3)
      guard let origin = Origin(rawValue: originRaw) else { throw NotebookError.invalidHistory }
      let expectedEditCount = Int(sqlite3_column_int64(stmt, 4))
      let edits = editsByRevision.removeValue(forKey: id) ?? []
      guard edits.count == expectedEditCount else { throw NotebookError.invalidHistory }
      revisions.append(
        Revision(
          id: id, parent: parent, date: date, origin: origin,
          edits: edits))
    }
    guard editsByRevision.isEmpty else { throw NotebookError.invalidHistory }

    var proposalEditsByMessage: [UUID: [Edit]] = [:]
    try queryEach(
      "SELECT message_id, position, utf8_offset, removed, inserted FROM proposal_edits ORDER BY message_id, position ASC;"
    ) { stmt in
      let msgString = try columnText(stmt, 0)
      guard let msgID = UUID(uuidString: msgString) else { throw NotebookError.invalidHistory }
      let position = Int(sqlite3_column_int64(stmt, 1))
      guard position == proposalEditsByMessage[msgID, default: []].count else {
        throw NotebookError.invalidHistory
      }
      let offset = Int(sqlite3_column_int64(stmt, 2))
      let removed = try columnText(stmt, 3)
      let inserted = try columnText(stmt, 4)
      proposalEditsByMessage[msgID, default: []].append(
        Edit(offset: offset, removed: removed, inserted: inserted))
    }

    var messages: [Message] = []
    try queryEach(
      """
      SELECT id, from_writer, text, proposal_base_id, proposal_edit_count
      FROM messages
      ORDER BY seq ASC;
      """
    ) { stmt in
      let idString = try columnText(stmt, 0)
      guard let id = UUID(uuidString: idString) else { throw NotebookError.invalidHistory }
      let fromWriter = sqlite3_column_int64(stmt, 1) != 0
      let text = try columnText(stmt, 2)

      let proposal: Proposal?
      if let baseString = columnOptionalText(stmt, 3) {
        guard
          let base = UUID(uuidString: baseString),
          sqlite3_column_type(stmt, 4) != SQLITE_NULL
        else {
          throw NotebookError.invalidHistory
        }
        let expectedCount = Int(sqlite3_column_int64(stmt, 4))
        let edits = proposalEditsByMessage.removeValue(forKey: id) ?? []
        guard expectedCount > 0, edits.count == expectedCount else {
          throw NotebookError.invalidHistory
        }
        proposal = Proposal(base: base, edits: edits)
      } else {
        guard sqlite3_column_type(stmt, 4) == SQLITE_NULL else {
          throw NotebookError.invalidHistory
        }
        proposal = nil
      }
      messages.append(Message(id: id, fromWriter: fromWriter, text: text, proposal: proposal))
    }
    guard proposalEditsByMessage.isEmpty else { throw NotebookError.invalidHistory }

    let book = try Notebook(
      revisions: revisions, head: state.head, text: state.text, messages: messages)
    needsPurge = state.needsPurge
    return book
  }

  @discardableResult
  func commit(_ edits: [Edit], base: UUID, origin: Origin, in book: inout Notebook) throws -> Bool {
    var next = book
    guard let revision = try next.commit(edits, base: base, origin: origin) else { return false }
    try transaction {
      try insertRevision(revision)
      try updateState(head: next.head, text: next.text)
    }
    book = next
    return true
  }

  func checkout(_ id: UUID, in book: inout Notebook) throws {
    var next = book
    try next.checkout(id)
    try transaction {
      try updateState(head: next.head, text: next.text)
    }
    book = next
  }

  @discardableResult
  func restore(_ id: UUID, in book: inout Notebook) throws -> Bool {
    var next = book
    guard let revision = try next.restore(id) else { return false }
    try transaction {
      try insertRevision(revision)
      try updateState(head: next.head, text: next.text)
    }
    book = next
    return true
  }

  func appendMessage(_ message: Message, in book: inout Notebook) throws {
    var next = book
    next.messages.append(message)
    try transaction {
      try insertMessage(message)
    }
    book = next
  }

  func clearMessages(in book: inout Notebook) throws {
    var next = book
    next.messages.removeAll()
    try transaction {
      try execute("DELETE FROM proposal_edits;")
      try execute("DELETE FROM messages;")
      try execute("UPDATE notebook_state SET needs_purge = 1 WHERE id = 1;")
    }
    needsPurge = true
    book = next
    try purgeDeletedData()
  }

  func purgePendingDeletedData() throws {
    guard needsPurge else { return }
    try purgeDeletedData()
  }

  func replace(with book: Notebook) throws {
    _ = try Notebook(
      revisions: book.revisions, head: book.head, text: book.text, messages: book.messages)
    try transaction {
      try clearAllTables()
      try insertNotebookContents(book, needsPurge: false)
    }
    needsPurge = false
  }

  func reset(in book: inout Notebook) throws {
    let fresh = Notebook()
    try transaction {
      try clearAllTables()
      try insertNotebookContents(fresh, needsPurge: true)
    }
    needsPurge = true
    book = fresh
    try purgeDeletedData()
  }

  // MARK: - Schema & Configuration

  private func configure(busyTimeoutMs: Int32) throws {
    try execute("PRAGMA foreign_keys = ON;")
    try execute("PRAGMA busy_timeout = \(max(0, busyTimeoutMs));")
    try execute("PRAGMA journal_mode = WAL;")
    try execute("PRAGMA synchronous = FULL;")
    try execute("PRAGMA secure_delete = ON;")
  }

  private func isUninitialized() throws -> Bool {
    if try tableRowCount("notebook_state") > 0 { return false }
    let leftover =
      try tableRowCount("revisions")
      + tableRowCount("edits")
      + tableRowCount("messages")
      + tableRowCount("proposal_edits")
    guard leftover == 0 else { throw NotebookError.invalidHistory }
    return true
  }

  private func tableRowCount(_ table: String) throws -> Int64 {
    try querySingle("SELECT COUNT(*) FROM \(table);") { stmt in
      sqlite3_column_int64(stmt, 0)
    } ?? 0
  }

  private func migrateSchema() throws {
    let version = try querySingle("PRAGMA user_version;") { stmt in
      sqlite3_column_int(stmt, 0)
    } ?? 0

    switch version {
    case 0:
      try transaction {
        try execute(
          """
          CREATE TABLE IF NOT EXISTS revisions (
            seq INTEGER PRIMARY KEY AUTOINCREMENT,
            id TEXT NOT NULL UNIQUE,
            parent_id TEXT REFERENCES revisions(id),
            timestamp REAL NOT NULL,
            origin TEXT NOT NULL CHECK (origin IN ('writer', 'assistant', 'restoration')),
            edit_count INTEGER NOT NULL CHECK (edit_count >= 0)
          );

          CREATE INDEX IF NOT EXISTS idx_revisions_parent ON revisions(parent_id);

          CREATE TABLE IF NOT EXISTS edits (
            revision_id TEXT NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
            position INTEGER NOT NULL,
            utf8_offset INTEGER NOT NULL CHECK (utf8_offset >= 0),
            removed TEXT NOT NULL,
            inserted TEXT NOT NULL,
            PRIMARY KEY (revision_id, position)
          );

          CREATE TABLE IF NOT EXISTS notebook_state (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            head_id TEXT NOT NULL REFERENCES revisions(id),
            text TEXT NOT NULL,
            needs_purge INTEGER NOT NULL DEFAULT 0 CHECK (needs_purge IN (0, 1))
          );

          CREATE TABLE IF NOT EXISTS messages (
            seq INTEGER PRIMARY KEY AUTOINCREMENT,
            id TEXT NOT NULL UNIQUE,
            from_writer INTEGER NOT NULL CHECK (from_writer IN (0, 1)),
            text TEXT NOT NULL,
            proposal_base_id TEXT REFERENCES revisions(id),
            proposal_edit_count INTEGER,
            CHECK (
              (proposal_base_id IS NULL AND proposal_edit_count IS NULL)
              OR
              (proposal_base_id IS NOT NULL AND proposal_edit_count > 0)
            )
          );

          CREATE TABLE IF NOT EXISTS proposal_edits (
            message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
            position INTEGER NOT NULL,
            utf8_offset INTEGER NOT NULL CHECK (utf8_offset >= 0),
            removed TEXT NOT NULL,
            inserted TEXT NOT NULL,
            PRIMARY KEY (message_id, position)
          );

          PRAGMA user_version = \(Self.schemaVersion);
          """)
      }
    case 1:
      try transaction {
        try execute(
          """
          ALTER TABLE notebook_state
            ADD COLUMN needs_purge INTEGER NOT NULL DEFAULT 0 CHECK (needs_purge IN (0, 1));
          PRAGMA user_version = \(Self.schemaVersion);
          """)
      }
    case Self.schemaVersion:
      break
    default:
      throw NotebookError.invalidHistory
    }
  }

  // MARK: - Row Operations

  private func clearAllTables() throws {
    try execute("DELETE FROM proposal_edits;")
    try execute("DELETE FROM messages;")
    try execute("DELETE FROM notebook_state;")
    try execute("DELETE FROM edits;")
    try execute("UPDATE revisions SET parent_id = NULL;")
    try execute("DELETE FROM revisions;")
  }

  private func insertNotebookContents(_ book: Notebook, needsPurge: Bool) throws {
    for revision in book.revisions {
      try insertRevision(revision)
    }
    try insertState(head: book.head, text: book.text, needsPurge: needsPurge)
    for message in book.messages {
      try insertMessage(message)
    }
  }

  private func insertRevision(_ revision: Revision) throws {
    try withStatement(
      "INSERT INTO revisions (id, parent_id, timestamp, origin, edit_count) VALUES (?, ?, ?, ?, ?);"
    ) { stmt in
      try bindText(stmt, 1, revision.id.uuidString)
      if let parent = revision.parent {
        try bindText(stmt, 2, parent.uuidString)
      } else {
        try bindNull(stmt, 2)
      }
      try bindDouble(stmt, 3, revision.date.timeIntervalSinceReferenceDate)
      try bindText(stmt, 4, revision.origin.rawValue)
      try bindInt64(stmt, 5, Int64(revision.edits.count))
      try stepDone(stmt)
    }

    guard !revision.edits.isEmpty else { return }
    try withStatement(
      "INSERT INTO edits (revision_id, position, utf8_offset, removed, inserted) VALUES (?, ?, ?, ?, ?);"
    ) { stmt in
      for (index, edit) in revision.edits.enumerated() {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        try bindText(stmt, 1, revision.id.uuidString)
        try bindInt64(stmt, 2, Int64(index))
        try bindInt64(stmt, 3, Int64(edit.offset))
        try bindText(stmt, 4, edit.removed)
        try bindText(stmt, 5, edit.inserted)
        try stepDone(stmt)
      }
    }
  }

  private func insertState(head: UUID, text: String, needsPurge: Bool) throws {
    try withStatement(
      "INSERT INTO notebook_state (id, head_id, text, needs_purge) VALUES (1, ?, ?, ?);"
    ) { stmt in
      try bindText(stmt, 1, head.uuidString)
      try bindText(stmt, 2, text)
      try bindInt64(stmt, 3, needsPurge ? 1 : 0)
      try stepDone(stmt)
    }
  }

  private func updateState(head: UUID, text: String) throws {
    try withStatement("UPDATE notebook_state SET head_id = ?, text = ? WHERE id = 1;") { stmt in
      try bindText(stmt, 1, head.uuidString)
      try bindText(stmt, 2, text)
      try stepDone(stmt)
    }
    guard sqlite3_changes(db) == 1 else { throw NotebookError.invalidHistory }
  }

  private func insertMessage(_ message: Message) throws {
    if let proposal = message.proposal, proposal.edits.isEmpty {
      throw NotebookError.invalidHistory
    }
    try withStatement(
      """
      INSERT INTO messages (
        id, from_writer, text, proposal_base_id, proposal_edit_count
      ) VALUES (?, ?, ?, ?, ?);
      """
    ) { stmt in
      try bindText(stmt, 1, message.id.uuidString)
      try bindInt64(stmt, 2, message.fromWriter ? 1 : 0)
      try bindText(stmt, 3, message.text)
      if let proposal = message.proposal {
        try bindText(stmt, 4, proposal.base.uuidString)
        try bindInt64(stmt, 5, Int64(proposal.edits.count))
      } else {
        try bindNull(stmt, 4)
        try bindNull(stmt, 5)
      }
      try stepDone(stmt)
    }

    guard let proposal = message.proposal else { return }
    try withStatement(
      "INSERT INTO proposal_edits (message_id, position, utf8_offset, removed, inserted) VALUES (?, ?, ?, ?, ?);"
    ) { stmt in
      for (index, edit) in proposal.edits.enumerated() {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        try bindText(stmt, 1, message.id.uuidString)
        try bindInt64(stmt, 2, Int64(index))
        try bindInt64(stmt, 3, Int64(edit.offset))
        try bindText(stmt, 4, edit.removed)
        try bindText(stmt, 5, edit.inserted)
        try stepDone(stmt)
      }
    }
  }

  private func purgeDeletedData() throws {
    var firstError: Error?
    if let legacyJSONURL {
      do { try removeFileIfPresent(at: legacyJSONURL) } catch { firstError = firstError ?? error }
    }
    do { try execute("VACUUM;") } catch { firstError = firstError ?? error }
    do { try truncateWAL() } catch { firstError = firstError ?? error }
    if let firstError { throw firstError }
    try execute("UPDATE notebook_state SET needs_purge = 0 WHERE id = 1;")
    needsPurge = false
    try? truncateWAL()
  }

  private func truncateWAL() throws {
    var logFrames: Int32 = -1
    var checkpointedFrames: Int32 = -1
    let code = sqlite3_wal_checkpoint_v2(
      db, "main", SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &checkpointedFrames)
    guard code == SQLITE_OK, logFrames >= 0, checkpointedFrames == logFrames else {
      let message =
        code == SQLITE_OK
        ? "Could not finish truncating the write-ahead log."
        : String(cString: sqlite3_errmsg(db))
      throw Self.mapError(code: code == SQLITE_OK ? SQLITE_BUSY : code, message: message)
    }
  }

  private func removeFileIfPresent(at fileURL: URL) throws {
    do {
      try FileManager.default.removeItem(at: fileURL)
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      return
    } catch let error as NSError
      where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)
    {
      return
    }
  }

  // MARK: - SQLite Helpers

  private func transaction<T>(_ body: () throws -> T) throws -> T {
    try execute("BEGIN IMMEDIATE;")
    do {
      let result = try body()
      try execute("COMMIT;")
      return result
    } catch {
      if sqlite3_get_autocommit(db) == 0 {
        try? execute("ROLLBACK;")
      }
      throw error
    }
  }

  private func execute(_ sql: String) throws {
    var errorMessage: UnsafeMutablePointer<CChar>?
    let code = sqlite3_exec(db, sql, nil, nil, &errorMessage)
    if code != SQLITE_OK {
      let message = errorMessage.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
      sqlite3_free(errorMessage)
      throw Self.mapError(code: code, message: message)
    }
  }

  private func withStatement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
    var stmt: OpaquePointer?
    let code = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard code == SQLITE_OK, let stmt else {
      throw lastError(code)
    }
    defer { sqlite3_finalize(stmt) }
    return try body(stmt)
  }

  private func querySingle<T>(_ sql: String, _ parse: (OpaquePointer) throws -> T) throws -> T? {
    try withStatement(sql) { stmt in
      let code = sqlite3_step(stmt)
      switch code {
      case SQLITE_ROW:
        return try parse(stmt)
      case SQLITE_DONE:
        return nil
      default:
        throw lastError(code)
      }
    }
  }

  private func queryEach(_ sql: String, _ parse: (OpaquePointer) throws -> Void) throws {
    try withStatement(sql) { stmt in
      while true {
        let code = sqlite3_step(stmt)
        switch code {
        case SQLITE_ROW:
          try parse(stmt)
        case SQLITE_DONE:
          return
        default:
          throw lastError(code)
        }
      }
    }
  }

  private func stepDone(_ stmt: OpaquePointer) throws {
    let code = sqlite3_step(stmt)
    guard code == SQLITE_DONE else { throw lastError(code) }
  }

  private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) throws {
    let bytes = Array(value.utf8)
    let code: Int32
    if bytes.isEmpty {
      code = sqlite3_bind_text(stmt, index, "", 0, sqliteTransient)
    } else {
      code = bytes.withUnsafeBytes { raw in
        let ptr = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
        return sqlite3_bind_text(stmt, index, ptr, Int32(bytes.count), sqliteTransient)
      }
    }
    guard code == SQLITE_OK else { throw lastError(code) }
  }

  private func bindInt64(_ stmt: OpaquePointer, _ index: Int32, _ value: Int64) throws {
    let code = sqlite3_bind_int64(stmt, index, value)
    guard code == SQLITE_OK else { throw lastError(code) }
  }

  private func bindDouble(_ stmt: OpaquePointer, _ index: Int32, _ value: Double) throws {
    let code = sqlite3_bind_double(stmt, index, value)
    guard code == SQLITE_OK else { throw lastError(code) }
  }

  private func bindNull(_ stmt: OpaquePointer, _ index: Int32) throws {
    let code = sqlite3_bind_null(stmt, index)
    guard code == SQLITE_OK else { throw lastError(code) }
  }

  private func columnText(_ stmt: OpaquePointer, _ index: Int32) throws -> String {
    guard sqlite3_column_type(stmt, index) != SQLITE_NULL else {
      throw NotebookError.invalidHistory
    }
    let byteCount = Int(sqlite3_column_bytes(stmt, index))
    guard byteCount > 0, let ptr = sqlite3_column_text(stmt, index) else {
      return ""
    }
    return String(decoding: UnsafeBufferPointer(start: ptr, count: byteCount), as: UTF8.self)
  }

  private func columnOptionalText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
    guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
    let byteCount = Int(sqlite3_column_bytes(stmt, index))
    guard byteCount > 0, let ptr = sqlite3_column_text(stmt, index) else { return "" }
    return String(decoding: UnsafeBufferPointer(start: ptr, count: byteCount), as: UTF8.self)
  }

  private func lastError(_ code: Int32) -> Error {
    Self.mapError(code: code, message: String(cString: sqlite3_errmsg(db)))
  }

  private static func mapError(code: Int32, message: String) -> Error {
    if code == SQLITE_CORRUPT || code == SQLITE_NOTADB {
      return NotebookError.invalidHistory
    }
    return StorageError.sqlite(code: code, message: message)
  }
}
