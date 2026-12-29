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

struct DocumentSummary: Identifiable, Equatable, Sendable {
  let id: UUID
  let customTitle: String?
  let autoTitle: String
  let subtitlePreview: String
  let isTextEmpty: Bool
  let createdAt: Date
  let updatedAt: Date
  let deletedAt: Date?
  let revisionCount: Int
  let messageCount: Int

  var displayTitle: String {
    if let custom = Self.normalizedTitle(customTitle) {
      return custom
    }
    return autoTitle
  }

  var isTrashed: Bool { deletedAt != nil }

  var isPristineBlank: Bool {
    Self.normalizedTitle(customTitle) == nil
      && isTextEmpty
      && revisionCount <= 1
      && messageCount == 0
  }

  func daysUntilPermanentDeletion(
    now: Date = Date(),
    retentionDays: Int = NotebookDatabase.trashRetentionDays
  ) -> Int? {
    guard let deletedAt else { return nil }
    let expiration = deletedAt.addingTimeInterval(TimeInterval(retentionDays) * 86_400)
    let remaining = expiration.timeIntervalSince(now)
    if remaining <= 0 { return 0 }
    return max(1, Int(ceil(remaining / 86_400)))
  }

  static func normalizedTitle(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let collapsed = collapsedWhitespace(raw)
    return collapsed.isEmpty ? nil : collapsed
  }

  struct SearchableTitle: Equatable, Sendable {
    let text: String
    let visibleUTF8End: Int
  }

  static func derivedTitle(from text: String, maxCharacters: Int = 80) -> String? {
    var lineStart = text.startIndex
    var index = text.startIndex
    while index < text.endIndex {
      if text[index].isNewline {
        let cleaned = collapsedPrefix(text[lineStart..<index], maxCharacters: maxCharacters)
        if !cleaned.isEmpty {
          return cleaned
        }
        index = text.index(after: index)
        lineStart = index
      } else {
        index = text.index(after: index)
      }
    }
    if lineStart < text.endIndex {
      let cleaned = collapsedPrefix(text[lineStart..<text.endIndex], maxCharacters: maxCharacters)
      if !cleaned.isEmpty {
        return cleaned
      }
    }
    return nil
  }

  /// Title text eligible for literal search: the normalized custom title if set, or the visible
  /// auto-derived title retaining the first omitted character when truncated so whole-word
  /// matching does not treat the truncation cutoff as an artificial word boundary.
  static func searchableTitle(
    customTitle: String?,
    text: String,
    maxCharacters: Int = 80
  ) -> SearchableTitle? {
    if let custom = normalizedTitle(customTitle) {
      return SearchableTitle(text: custom, visibleUTF8End: custom.utf8.count)
    }

    func searchableSegment(_ line: Substring) -> SearchableTitle? {
      let (segment, truncated) = collapsedSegment(line, maxCharacters: maxCharacters)
      guard !segment.isEmpty else { return nil }
      if !truncated {
        return SearchableTitle(text: segment, visibleUTF8End: segment.utf8.count)
      }
      let visibleEnd = segment.prefix(max(0, maxCharacters - 1)).utf8.count
      return SearchableTitle(text: segment, visibleUTF8End: visibleEnd)
    }

    var lineStart = text.startIndex
    var index = text.startIndex
    while index < text.endIndex {
      if text[index].isNewline {
        if let result = searchableSegment(text[lineStart..<index]) {
          return result
        }
        index = text.index(after: index)
        lineStart = index
      } else {
        index = text.index(after: index)
      }
    }
    if lineStart < text.endIndex {
      return searchableSegment(text[lineStart..<text.endIndex])
    }
    return nil
  }

  static func deriveTitleAndSubtitle(
    from text: String,
    hasCustomTitle: Bool,
    maxTitleCharacters: Int = 80,
    maxSubtitleCharacters: Int = 120
  ) -> (autoTitle: String, subtitlePreview: String) {
    var firstNonEmptyLine: String?
    var subtitle = ""
    var subtitleTruncated = false

    func processLine(_ line: Substring) {
      if firstNonEmptyLine == nil {
        let titleCandidate = collapsedPrefix(line, maxCharacters: maxTitleCharacters)
        guard !titleCandidate.isEmpty else { return }
        firstNonEmptyLine = titleCandidate
        if !hasCustomTitle { return }
      }
      guard !subtitleTruncated else { return }
      let needsSpace = !subtitle.isEmpty
      let spaceCount = needsSpace ? 1 : 0
      let remaining = maxSubtitleCharacters - subtitle.count - spaceCount
      if remaining <= 0 {
        // Only truncate if this line actually has non-whitespace content.
        if line.contains(where: { !$0.isWhitespace && !$0.isNewline }) {
          if subtitle.count >= maxSubtitleCharacters {
            subtitle = String(subtitle.prefix(maxSubtitleCharacters - 1))
          }
          subtitle.append("…")
          subtitleTruncated = true
        }
        return
      }
      let (fragment, wasTruncated) = collapsedSegment(line, maxCharacters: remaining)
      guard !fragment.isEmpty else { return }
      if wasTruncated {
        if needsSpace && remaining > 1 {
          subtitle.append(" ")
          subtitle.append(contentsOf: fragment.prefix(remaining - 1))
        } else if !needsSpace {
          subtitle.append(contentsOf: fragment.prefix(max(0, remaining - 1)))
        }
        subtitle.append("…")
        subtitleTruncated = true
      } else {
        if needsSpace { subtitle.append(" ") }
        subtitle.append(fragment)
      }
    }

    var lineStart = text.startIndex
    var index = text.startIndex
    while index < text.endIndex {
      if text[index].isNewline {
        processLine(text[lineStart..<index])
        if firstNonEmptyLine != nil && subtitleTruncated { break }
        index = text.index(after: index)
        lineStart = index
      } else {
        index = text.index(after: index)
      }
    }
    if !(firstNonEmptyLine != nil && subtitleTruncated), lineStart < text.endIndex {
      processLine(text[lineStart..<text.endIndex])
    }

    return (firstNonEmptyLine ?? "Untitled", subtitle)
  }

  private static func collapsedPrefix(_ text: Substring, maxCharacters: Int) -> String {
    let (segment, truncated) = collapsedSegment(text, maxCharacters: maxCharacters)
    guard truncated else { return segment }
    return String(segment.prefix(max(0, maxCharacters - 1))) + "…"
  }

  private static func collapsedSegment(
    _ text: Substring,
    maxCharacters: Int
  ) -> (text: String, truncated: Bool) {
    var result = ""
    result.reserveCapacity(min(maxCharacters, 128))
    var count = 0
    var sawSpace = false
    for ch in text {
      if ch.isWhitespace || ch.isNewline {
        if count > 0 { sawSpace = true }
      } else {
        if sawSpace {
          if count >= maxCharacters { return (result, true) }
          result.append(" ")
          count += 1
          sawSpace = false
        }
        if count >= maxCharacters { return (result, true) }
        result.append(ch)
        count += 1
      }
    }
    return (result, false)
  }

  private static func collapsedWhitespace(_ text: String) -> String {
    var result = ""
    result.reserveCapacity(min(text.count, 128))
    var sawSpace = false
    for ch in text {
      if ch.isWhitespace || ch.isNewline {
        if !result.isEmpty { sawSpace = true }
      } else {
        if sawSpace {
          result.append(" ")
          sawSpace = false
        }
        result.append(ch)
      }
    }
    return result
  }
}

struct LibraryDocument: Identifiable, Equatable, Sendable {
  let id: UUID
  let customTitle: String?
  let text: String
  let createdAt: Date
  let updatedAt: Date

  var normalizedCustomTitle: String? {
    DocumentSummary.normalizedTitle(customTitle)
  }

  var displayTitle: String {
    normalizedCustomTitle ?? DocumentSummary.derivedTitle(from: text) ?? "Untitled"
  }

  var searchableTitle: DocumentSummary.SearchableTitle? {
    DocumentSummary.searchableTitle(customTitle: customTitle, text: text)
  }
}

struct LibraryDocumentSummaryPage: Equatable, Sendable {
  let summaries: [LibraryDocumentSummary]
  let totalCount: Int
}

struct LibraryDocumentSummary: Identifiable, Equatable, Sendable {
  let id: UUID
  let customTitle: String?
  let autoTitle: String
  let subtitlePreview: String
  let isTextEmpty: Bool
  let utf8Bytes: Int
  let lineCount: Int
  let createdAt: Date
  let updatedAt: Date

  var normalizedCustomTitle: String? {
    DocumentSummary.normalizedTitle(customTitle)
  }

  var displayTitle: String {
    normalizedCustomTitle ?? autoTitle
  }

  init(
    id: UUID,
    customTitle: String?,
    text: String,
    createdAt: Date,
    updatedAt: Date
  ) {
    let normalized = DocumentSummary.normalizedTitle(customTitle)
    let derived = DocumentSummary.deriveTitleAndSubtitle(
      from: text, hasCustomTitle: normalized != nil)
    self.id = id
    self.customTitle = normalized
    self.autoTitle = derived.autoTitle
    self.subtitlePreview = derived.subtitlePreview
    self.isTextEmpty = text.isEmpty
    self.utf8Bytes = text.utf8.count
    self.lineCount = HistorySearch.lineCount(in: text)
    self.createdAt = createdAt
    self.updatedAt = updatedAt
  }

  init(document: LibraryDocument) {
    self.init(
      id: document.id,
      customTitle: document.customTitle,
      text: document.text,
      createdAt: document.createdAt,
      updatedAt: document.updatedAt)
  }
}

final class NotebookDatabase {
  private static let schemaVersion: Int32 = 4
  static let trashRetentionDays = 30

  let url: URL
  private let legacyJSONURL: URL?
  private let db: OpaquePointer
  private(set) var needsPurge = false
  private(set) var activeDocumentID: UUID?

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
    url: URL,
    migratingLegacyJSON legacyURL: URL? = nil,
    busyTimeoutMs: Int32 = 5000,
    now: Date = Date()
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
      try database.replace(with: validated, now: now)
      try? database.removeFileIfPresent(at: legacyURL)
      return (database, validated)
    }

    let book = try database.load(now: now)
    _ = try? database.purgeExpiredTrash(now: now)
    if hasLegacy, let legacyURL {
      try? database.removeFileIfPresent(at: legacyURL)
    }
    if database.needsPurge {
      try? database.purgePendingDeletedData()
    }
    return (database, book)
  }

  // MARK: - Loading & Document Library Queries

  func load(now: Date = Date()) throws -> Notebook {
    let appState = try readAppState()

    if let appState {
      needsPurge = appState.needsPurge
      if let activeID = appState.activeDocumentID,
        try isActiveDocument(activeID)
      {
        activeDocumentID = activeID
        return try loadDocument(id: activeID)
      }
    } else if try isUninitialized() {
      let (docID, fresh) = try createDocument(title: nil, activate: true, now: now)
      activeDocumentID = docID
      needsPurge = false
      return fresh
    }

    // Active pointer is nil or points to a trashed document: open most recent active doc or create one.
    if let fallbackID = try mostRecentActiveDocumentID() {
      try setActiveDocumentID(fallbackID)
      activeDocumentID = fallbackID
      return try loadDocument(id: fallbackID)
    }

    // Only allow creating a fresh document if the existing database is otherwise valid.
    if appState == nil {
      throw NotebookError.invalidHistory
    }
    try verifyNoOrphanedRows()
    let (docID, fresh) = try createDocument(title: nil, activate: true, now: now)
    activeDocumentID = docID
    return fresh
  }

  func loadDocument(id documentID: UUID) throws -> Notebook {
    let docRow: (head: UUID, text: String)? = try querySingle(
      "SELECT head_id, text FROM documents WHERE id = ?;",
      bind: { stmt in
        try bindText(stmt, 1, documentID.uuidString)
      }
    ) { stmt in
      let headString = try columnText(stmt, 0)
      guard let head = UUID(uuidString: headString) else { throw NotebookError.invalidHistory }
      let text = try columnText(stmt, 1)
      return (head, text)
    }
    guard let docRow else { throw NotebookError.invalidHistory }

    var editsByRevision: [UUID: [Edit]] = [:]
    try queryEach(
      """
      SELECT e.revision_id, e.position, e.utf8_offset, e.removed, e.inserted
      FROM edits e
      INNER JOIN revisions r ON r.id = e.revision_id
      WHERE r.document_id = ?
      ORDER BY e.revision_id, e.position ASC;
      """,
      bind: { stmt in
        try bindText(stmt, 1, documentID.uuidString)
      }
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
      """
      SELECT id, parent_id, timestamp, origin, edit_count
      FROM revisions
      WHERE document_id = ?
      ORDER BY seq ASC;
      """,
      bind: { stmt in
        try bindText(stmt, 1, documentID.uuidString)
      }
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
      """
      SELECT pe.message_id, pe.position, pe.utf8_offset, pe.removed, pe.inserted
      FROM proposal_edits pe
      INNER JOIN messages m ON m.id = pe.message_id
      WHERE m.document_id = ?
      ORDER BY pe.message_id, pe.position ASC;
      """,
      bind: { stmt in
        try bindText(stmt, 1, documentID.uuidString)
      }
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
      SELECT id, from_writer, text, proposal_base_id, proposal_edit_count, rename_proposal_title
      FROM messages
      WHERE document_id = ?
      ORDER BY seq ASC;
      """,
      bind: { stmt in
        try bindText(stmt, 1, documentID.uuidString)
      }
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

      let renameProposal: RenameProposal?
      if let rawRename = columnOptionalText(stmt, 5) {
        guard !fromWriter else { throw NotebookError.invalidHistory }
        if rawRename.isEmpty {
          renameProposal = RenameProposal(title: nil)
        } else {
          guard DocumentSummary.normalizedTitle(rawRename) == rawRename else {
            throw NotebookError.invalidHistory
          }
          renameProposal = RenameProposal(title: rawRename)
        }
      } else {
        renameProposal = nil
      }

      messages.append(
        Message(
          id: id, fromWriter: fromWriter, text: text,
          proposal: proposal, renameProposal: renameProposal))
    }
    guard proposalEditsByMessage.isEmpty else { throw NotebookError.invalidHistory }

    try verifyNoOrphanedRows()

    return try Notebook(
      revisions: revisions, head: docRow.head, text: docRow.text, messages: messages)
  }

  func listDocuments(trashed: Bool = false) throws -> [DocumentSummary] {
    let filter = trashed ? "d.deleted_at IS NOT NULL" : "d.deleted_at IS NULL"
    let order = trashed ? "d.deleted_at DESC, d.updated_at DESC" : "d.updated_at DESC, d.created_at DESC"
    var results: [DocumentSummary] = []
    try queryEach(
      """
      SELECT
        d.id,
        d.title,
        d.text,
        d.created_at,
        d.updated_at,
        d.deleted_at,
        (SELECT COUNT(*) FROM revisions r WHERE r.document_id = d.id),
        (SELECT COUNT(*) FROM messages m WHERE m.document_id = d.id)
      FROM documents d
      WHERE \(filter)
      ORDER BY \(order);
      """
    ) { stmt in
      results.append(try parseDocumentSummary(stmt))
    }
    return results
  }

  func documentSummary(for documentID: UUID) throws -> DocumentSummary {
    let summary: DocumentSummary? = try querySingle(
      """
      SELECT
        d.id,
        d.title,
        d.text,
        d.created_at,
        d.updated_at,
        d.deleted_at,
        (SELECT COUNT(*) FROM revisions r WHERE r.document_id = d.id),
        (SELECT COUNT(*) FROM messages m WHERE m.document_id = d.id)
      FROM documents d
      WHERE d.id = ?;
      """,
      bind: { stmt in
        try bindText(stmt, 1, documentID.uuidString)
      }
    ) { stmt in
      try parseDocumentSummary(stmt)
    }
    guard let summary else { throw NotebookError.invalidHistory }
    return summary
  }

  /// Unicode-aware search across titles and full document text for active (non-trashed) documents.
  func searchActiveDocumentIDs(query: String) throws -> Set<UUID> {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }
    var matches: Set<UUID> = []
    try queryEach(
      "SELECT id, title, text FROM documents WHERE deleted_at IS NULL;"
    ) { stmt in
      let idString = try columnText(stmt, 0)
      guard let id = UUID(uuidString: idString) else { throw NotebookError.invalidHistory }
      let title = columnOptionalText(stmt, 1)
      let text = try columnText(stmt, 2)
      let displayTitle =
        DocumentSummary.normalizedTitle(title)
        ?? DocumentSummary.derivedTitle(from: text)
        ?? "Untitled"
      if displayTitle.localizedCaseInsensitiveContains(trimmed)
        || text.localizedCaseInsensitiveContains(trimmed)
      {
        matches.insert(id)
      }
    }
    return matches
  }

  func activeLibraryDocumentSummaries(
    limit: Int,
    offset: Int
  ) throws -> LibraryDocumentSummaryPage {
    let clampedLimit = max(0, limit)
    let clampedOffset = max(0, offset)
    let totalCount =
      try querySingle(
        "SELECT COUNT(*) FROM documents WHERE deleted_at IS NULL;"
      ) { stmt in
        Int(sqlite3_column_int64(stmt, 0))
      } ?? 0
    guard clampedLimit > 0, clampedOffset < totalCount else {
      return LibraryDocumentSummaryPage(summaries: [], totalCount: totalCount)
    }
    var results: [LibraryDocumentSummary] = []
    results.reserveCapacity(min(clampedLimit, totalCount - clampedOffset))
    try queryEach(
      """
      SELECT id, title, text, created_at, updated_at
      FROM documents
      WHERE deleted_at IS NULL
      ORDER BY updated_at DESC, created_at DESC, id ASC
      LIMIT ? OFFSET ?;
      """,
      bind: { stmt in
        try bindInt64(stmt, 1, Int64(clampedLimit))
        try bindInt64(stmt, 2, Int64(clampedOffset))
      }
    ) { stmt in
      let doc = try parseLibraryDocument(stmt)
      results.append(LibraryDocumentSummary(document: doc))
    }
    return LibraryDocumentSummaryPage(summaries: results, totalCount: totalCount)
  }

  func activeLibraryDocumentIDs() throws -> [UUID] {
    var results: [UUID] = []
    try queryEach(
      """
      SELECT id
      FROM documents
      WHERE deleted_at IS NULL
      ORDER BY updated_at DESC, created_at DESC, id ASC;
      """
    ) { stmt in
      let idString = try columnText(stmt, 0)
      guard let id = UUID(uuidString: idString) else { throw NotebookError.invalidHistory }
      results.append(id)
    }
    return results
  }

  /// Look up each document individually by primary key rather than `WHERE deleted_at IS NULL AND
  /// id IN (...)`, which can cause SQLite's planner to scan `idx_documents_active_updated` per batch.
  func activeLibraryDocuments(ids: [UUID]) throws -> [LibraryDocument] {
    try ids.compactMap { try activeLibraryDocument(id: $0) }
  }

  func activeLibraryDocument(id documentID: UUID) throws -> LibraryDocument? {
    try querySingle(
      """
      SELECT id, title, text, created_at, updated_at
      FROM documents
      WHERE id = ? AND deleted_at IS NULL;
      """,
      bind: { stmt in
        try bindText(stmt, 1, documentID.uuidString)
      }
    ) { stmt in
      try parseLibraryDocument(stmt)
    }
  }

  private func parseLibraryDocument(_ stmt: OpaquePointer) throws -> LibraryDocument {
    let idString = try columnText(stmt, 0)
    guard let id = UUID(uuidString: idString) else { throw NotebookError.invalidHistory }
    let customTitle = columnOptionalText(stmt, 1)
    let text = try columnText(stmt, 2)
    let createdAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 3))
    let updatedAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 4))
    return LibraryDocument(
      id: id,
      customTitle: customTitle,
      text: text,
      createdAt: createdAt,
      updatedAt: updatedAt)
  }

  // MARK: - Multi-Document Lifecycle

  @discardableResult
  func createDocument(
    title: String? = nil,
    activate: Bool = true,
    cancellationMessage: Message? = nil,
    now: Date = Date()
  ) throws -> (id: UUID, book: Notebook) {
    let docID = UUID()
    let fresh = Notebook()
    let normalizedTitle = DocumentSummary.normalizedTitle(title)
    try transaction {
      if activate,
        let cancellationMessage,
        let previousID = try readAppState()?.activeDocumentID ?? activeDocumentID,
        try isActiveDocument(previousID)
      {
        try insertMessage(cancellationMessage, documentID: previousID)
      }
      try insertDocument(
        id: docID,
        book: fresh,
        title: normalizedTitle,
        createdAt: now,
        updatedAt: now,
        deletedAt: nil)
      if activate {
        try upsertAppState(activeDocumentID: docID, needsPurge: needsPurge)
      } else {
        try ensureAppStateRowExists()
      }
    }
    if activate {
      activeDocumentID = docID
    }
    return (docID, fresh)
  }

  func openDocument(
    _ documentID: UUID,
    cancellationMessage: Message? = nil,
    discardPristinePrevious: Bool = true
  ) throws -> Notebook {
    var loaded: Notebook?
    try transaction {
      guard try isActiveDocument(documentID) else {
        throw NotebookError.invalidHistory
      }
      let book = try loadDocument(id: documentID)
      let previousID = try readAppState()?.activeDocumentID ?? activeDocumentID
      try upsertAppState(activeDocumentID: documentID, needsPurge: needsPurge)
      if let previousID,
        previousID != documentID,
        try isActiveDocument(previousID)
      {
        if discardPristinePrevious,
          cancellationMessage == nil,
          previousID == activeDocumentID,
          try documentSummary(for: previousID).isPristineBlank
        {
          try deleteDocumentRows(id: previousID)
        } else if let cancellationMessage {
          try insertMessage(cancellationMessage, documentID: previousID)
        }
      }
      loaded = book
    }
    activeDocumentID = documentID
    return loaded!
  }

  func renameDocument(_ documentID: UUID, title: String?, now: Date = Date()) throws {
    let normalized = DocumentSummary.normalizedTitle(title)
    try transaction {
      try withStatement(
        "UPDATE documents SET title = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL;"
      ) { stmt in
        if let normalized {
          try bindText(stmt, 1, normalized)
        } else {
          try bindNull(stmt, 1)
        }
        try bindDouble(stmt, 2, now.timeIntervalSinceReferenceDate)
        try bindText(stmt, 3, documentID.uuidString)
        try stepDone(stmt)
      }
      guard sqlite3_changes(db) == 1 else { throw NotebookError.invalidHistory }
    }
  }

  /// Soft-deletes a document into Trash. If it was the active document, switches to the next most
  /// recently updated active document (or creates a fresh blank document if none remain) and returns it.
  @discardableResult
  func trashDocument(
    _ documentID: UUID,
    cancellationMessage: Message? = nil,
    now: Date = Date()
  ) throws -> (activeID: UUID, activeBook: Notebook)? {
    var nextActive: (UUID, Notebook)?

    try transaction {
      let currentActive = try readAppState()?.activeDocumentID ?? activeDocumentID
      let wasActive = (documentID == currentActive)

      try withStatement(
        "UPDATE documents SET deleted_at = ? WHERE id = ? AND deleted_at IS NULL;"
      ) { stmt in
        try bindDouble(stmt, 1, now.timeIntervalSinceReferenceDate)
        try bindText(stmt, 2, documentID.uuidString)
        try stepDone(stmt)
      }
      guard sqlite3_changes(db) == 1 else { throw NotebookError.invalidHistory }

      if wasActive {
        if let cancellationMessage {
          try insertMessage(cancellationMessage, documentID: documentID)
        }
        if let fallbackID = try mostRecentActiveDocumentID() {
          try upsertAppState(activeDocumentID: fallbackID, needsPurge: needsPurge)
          nextActive = (fallbackID, try loadDocument(id: fallbackID))
        } else {
          let freshID = UUID()
          let freshBook = Notebook()
          try insertDocument(
            id: freshID,
            book: freshBook,
            title: nil,
            createdAt: now,
            updatedAt: now,
            deletedAt: nil)
          try upsertAppState(activeDocumentID: freshID, needsPurge: needsPurge)
          nextActive = (freshID, freshBook)
        }
      }
    }

    if let nextActive {
      activeDocumentID = nextActive.0
    }
    return nextActive
  }

  func restoreDocumentFromTrash(_ documentID: UUID, now: Date = Date()) throws {
    try transaction {
      try withStatement(
        "UPDATE documents SET deleted_at = NULL, updated_at = ? WHERE id = ? AND deleted_at IS NOT NULL;"
      ) { stmt in
        try bindDouble(stmt, 1, now.timeIntervalSinceReferenceDate)
        try bindText(stmt, 2, documentID.uuidString)
        try stepDone(stmt)
      }
      guard sqlite3_changes(db) == 1 else { throw NotebookError.invalidHistory }
    }
  }

  func permanentlyDeleteTrashedDocument(_ documentID: UUID) throws {
    try transaction {
      let isTrashed: Bool =
        try querySingle(
          "SELECT 1 FROM documents WHERE id = ? AND deleted_at IS NOT NULL;",
          bind: { stmt in try bindText(stmt, 1, documentID.uuidString) }
        ) { _ in true } ?? false
      guard isTrashed else { throw NotebookError.invalidHistory }
      try deleteDocumentRows(id: documentID)
      try setNeedsPurgeFlag(true)
    }
    needsPurge = true
    try purgeDeletedData()
  }

  @discardableResult
  func emptyTrash(documentIDs: [UUID]? = nil) throws -> Int {
    var deletedCount = 0
    try transaction {
      let trashedIDs: [UUID]
      if let documentIDs {
        trashedIDs = try filterTrashedDocumentIDs(documentIDs)
      } else {
        trashedIDs = try queryTrashedDocumentIDs(olderThan: nil)
      }
      guard !trashedIDs.isEmpty else { return }
      for id in trashedIDs {
        try deleteDocumentRows(id: id)
      }
      try setNeedsPurgeFlag(true)
      deletedCount = trashedIDs.count
    }
    guard deletedCount > 0 else { return 0 }
    needsPurge = true
    try purgeDeletedData()
    return deletedCount
  }

  @discardableResult
  func purgeExpiredTrash(
    now: Date = Date(),
    retentionDays: Int = NotebookDatabase.trashRetentionDays
  ) throws -> Int {
    let cutoff = now.addingTimeInterval(-TimeInterval(retentionDays) * 86_400)
    var deletedCount = 0
    try transaction {
      let expiredIDs = try queryTrashedDocumentIDs(olderThan: cutoff)
      guard !expiredIDs.isEmpty else { return }
      for id in expiredIDs {
        try deleteDocumentRows(id: id)
      }
      try setNeedsPurgeFlag(true)
      deletedCount = expiredIDs.count
    }
    guard deletedCount > 0 else { return 0 }
    needsPurge = true
    try purgeDeletedData()
    return deletedCount
  }

  // MARK: - Active Document Mutations

  @discardableResult
  func commit(
    _ edits: [Edit],
    base: UUID,
    origin: Origin,
    in book: inout Notebook,
    now: Date = Date()
  ) throws -> Bool {
    let docID = try requireActiveDocumentID()
    let expectedHead = book.head
    var next = book
    guard let revision = try next.commit(edits, base: base, origin: origin) else { return false }
    try transaction {
      try assertActiveDocumentHead(expectedHead, documentID: docID)
      try insertRevision(revision, documentID: docID)
      try updateDocumentState(documentID: docID, head: next.head, text: next.text, updatedAt: now)
    }
    book = next
    return true
  }

  func checkout(_ id: UUID, in book: inout Notebook, now: Date = Date()) throws {
    let docID = try requireActiveDocumentID()
    let expectedHead = book.head
    var next = book
    try next.checkout(id)
    try transaction {
      try assertActiveDocumentHead(expectedHead, documentID: docID)
      try updateDocumentState(documentID: docID, head: next.head, text: next.text, updatedAt: now)
    }
    book = next
  }

  @discardableResult
  func restore(_ id: UUID, in book: inout Notebook, now: Date = Date()) throws -> Bool {
    let docID = try requireActiveDocumentID()
    let expectedHead = book.head
    var next = book
    guard let revision = try next.restore(id) else { return false }
    try transaction {
      try assertActiveDocumentHead(expectedHead, documentID: docID)
      try insertRevision(revision, documentID: docID)
      try updateDocumentState(documentID: docID, head: next.head, text: next.text, updatedAt: now)
    }
    book = next
    return true
  }

  func appendMessage(_ message: Message, in book: inout Notebook, now: Date = Date()) throws {
    let docID = try requireActiveDocumentID()
    let expectedHead = book.head
    var next = book
    next.messages.append(message)
    try transaction {
      try assertActiveDocumentHead(expectedHead, documentID: docID)
      try insertMessage(message, documentID: docID)
      try touchDocument(documentID: docID, updatedAt: now)
    }
    book = next
  }

  func clearMessages(in book: inout Notebook, now: Date = Date()) throws {
    let docID = try requireActiveDocumentID()
    let expectedHead = book.head
    var next = book
    next.messages.removeAll()
    try transaction {
      try assertActiveDocumentHead(expectedHead, documentID: docID)
      try withStatement("DELETE FROM messages WHERE document_id = ?;") { stmt in
        try bindText(stmt, 1, docID.uuidString)
        try stepDone(stmt)
      }
      try touchDocument(documentID: docID, updatedAt: now)
      try setNeedsPurgeFlag(true)
    }
    needsPurge = true
    book = next
    try purgeDeletedData()
  }

  func purgePendingDeletedData() throws {
    guard needsPurge else { return }
    try purgeDeletedData()
  }

  func replace(with book: Notebook, now: Date = Date()) throws {
    _ = try Notebook(
      revisions: book.revisions, head: book.head, text: book.text, messages: book.messages)
    let docID = UUID()
    let createdAt = book.revisions.map(\.date).min() ?? now
    let updatedAt = book.revisions.map(\.date).max() ?? now
    try transaction {
      try clearAllTables()
      try insertDocument(
        id: docID,
        book: book,
        title: nil,
        createdAt: createdAt,
        updatedAt: updatedAt,
        deletedAt: nil)
      try upsertAppState(activeDocumentID: docID, needsPurge: false)
    }
    activeDocumentID = docID
    needsPurge = false
  }

  func reset(in book: inout Notebook, now: Date = Date()) throws {
    let freshID = UUID()
    let fresh = Notebook()
    try transaction {
      try clearAllTables()
      try insertDocument(
        id: freshID,
        book: fresh,
        title: nil,
        createdAt: now,
        updatedAt: now,
        deletedAt: nil)
      try upsertAppState(activeDocumentID: freshID, needsPurge: true)
    }
    activeDocumentID = freshID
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
    if try tableRowCount("documents") > 0 || tableRowCount("app_state") > 0 { return false }
    let leftover =
      try tableRowCount("revisions")
      + tableRowCount("edits")
      + tableRowCount("messages")
      + tableRowCount("proposal_edits")
    guard leftover == 0 else { throw NotebookError.invalidHistory }
    return true
  }

  private func verifyNoOrphanedRows() throws {
    let orphanCount =
      try querySingle(
        """
        SELECT
          (SELECT COUNT(*) FROM revisions WHERE document_id NOT IN (SELECT id FROM documents))
          + (SELECT COUNT(*) FROM messages WHERE document_id NOT IN (SELECT id FROM documents))
          + (SELECT COUNT(*) FROM edits WHERE revision_id NOT IN (SELECT id FROM revisions))
          + (SELECT COUNT(*) FROM proposal_edits WHERE message_id NOT IN (SELECT id FROM messages));
        """
      ) { stmt in
        sqlite3_column_int64(stmt, 0)
      } ?? 0
    guard orphanCount == 0 else { throw NotebookError.invalidHistory }
  }

  private func tableRowCount(_ table: String) throws -> Int64 {
    try querySingle("SELECT COUNT(*) FROM \(table);") { stmt in
      sqlite3_column_int64(stmt, 0)
    } ?? 0
  }

  private func migrateSchema() throws {
    var version =
      try querySingle("PRAGMA user_version;") { stmt in
        sqlite3_column_int(stmt, 0)
      } ?? 0

    if version == 0 {
      try transaction {
        try createV3Schema()
        try addV4RenameProposalColumn()
        try execute("PRAGMA user_version = \(Self.schemaVersion);")
      }
      return
    }

    if version == 1 {
      try transaction {
        try execute(
          """
          ALTER TABLE notebook_state
            ADD COLUMN needs_purge INTEGER NOT NULL DEFAULT 0 CHECK (needs_purge IN (0, 1));
          PRAGMA user_version = 2;
          """)
      }
      version = 2
    }

    if version == 2 {
      try migrateV2ToV3()
      version = 3
    }

    if version == 3 {
      try migrateV3ToV4()
      version = 4
    }

    guard version == Self.schemaVersion else {
      throw NotebookError.invalidHistory
    }

    // Ensure the library-order index exists on both new and previously created v4 databases.
    try execute(
      """
      CREATE INDEX IF NOT EXISTS idx_documents_library_order
        ON documents(deleted_at, updated_at DESC, created_at DESC, id ASC);
      """)
  }

  private func createV3Schema() throws {
    try execute(
      """
      CREATE TABLE IF NOT EXISTS documents (
        id TEXT PRIMARY KEY,
        title TEXT,
        head_id TEXT,
        text TEXT NOT NULL,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL,
        deleted_at REAL,
        FOREIGN KEY (id, head_id) REFERENCES revisions(document_id, id)
      );

      CREATE INDEX IF NOT EXISTS idx_documents_active_updated
        ON documents(deleted_at, updated_at DESC);

      CREATE INDEX IF NOT EXISTS idx_documents_library_order
        ON documents(deleted_at, updated_at DESC, created_at DESC, id ASC);

      CREATE TABLE IF NOT EXISTS revisions (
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

      CREATE INDEX IF NOT EXISTS idx_revisions_doc_seq ON revisions(document_id, seq);
      CREATE INDEX IF NOT EXISTS idx_revisions_doc_parent ON revisions(document_id, parent_id);

      CREATE TABLE IF NOT EXISTS edits (
        revision_id TEXT NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
        position INTEGER NOT NULL,
        utf8_offset INTEGER NOT NULL CHECK (utf8_offset >= 0),
        removed TEXT NOT NULL,
        inserted TEXT NOT NULL,
        PRIMARY KEY (revision_id, position)
      );

      CREATE TABLE IF NOT EXISTS messages (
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

      CREATE INDEX IF NOT EXISTS idx_messages_doc_seq ON messages(document_id, seq);

      CREATE TABLE IF NOT EXISTS proposal_edits (
        message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
        position INTEGER NOT NULL,
        utf8_offset INTEGER NOT NULL CHECK (utf8_offset >= 0),
        removed TEXT NOT NULL,
        inserted TEXT NOT NULL,
        PRIMARY KEY (message_id, position)
      );

      CREATE TABLE IF NOT EXISTS app_state (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        active_document_id TEXT REFERENCES documents(id) ON DELETE SET NULL,
        needs_purge INTEGER NOT NULL DEFAULT 0 CHECK (needs_purge IN (0, 1))
      );
      """)
  }

  private func migrateV2ToV3() throws {
    try execute("PRAGMA foreign_keys = OFF;")
    defer { try? execute("PRAGMA foreign_keys = ON;") }

    try transaction {
      try execute(
        """
        ALTER TABLE revisions RENAME TO _v2_revisions;
        ALTER TABLE edits RENAME TO _v2_edits;
        ALTER TABLE messages RENAME TO _v2_messages;
        ALTER TABLE proposal_edits RENAME TO _v2_proposal_edits;
        ALTER TABLE notebook_state RENAME TO _v2_notebook_state;
        DROP INDEX IF EXISTS idx_revisions_parent;
        """)

      try createV3Schema()

      let state: (head: String, text: String, needsPurge: Int64)? = try querySingle(
        "SELECT head_id, text, needs_purge FROM _v2_notebook_state WHERE id = 1;"
      ) { stmt in
        let head = try columnText(stmt, 0)
        let text = try columnText(stmt, 1)
        let purge = sqlite3_column_int64(stmt, 2)
        return (head, text, purge)
      }

      if let state {
        let docID = UUID().uuidString
        let timestamps: (minTS: Double, maxTS: Double)? = try querySingle(
          "SELECT MIN(timestamp), MAX(timestamp) FROM _v2_revisions;"
        ) { stmt in
          guard sqlite3_column_type(stmt, 0) != SQLITE_NULL else {
            let now = Date().timeIntervalSinceReferenceDate
            return (now, now)
          }
          return (sqlite3_column_double(stmt, 0), sqlite3_column_double(stmt, 1))
        }
        let now = Date().timeIntervalSinceReferenceDate
        let createdAt = timestamps?.minTS ?? now
        let updatedAt = timestamps?.maxTS ?? createdAt

        try withStatement(
          """
          INSERT INTO documents (id, title, head_id, text, created_at, updated_at, deleted_at)
          VALUES (?, NULL, ?, ?, ?, ?, NULL);
          """
        ) { stmt in
          try bindText(stmt, 1, docID)
          try bindText(stmt, 2, state.head)
          try bindText(stmt, 3, state.text)
          try bindDouble(stmt, 4, createdAt)
          try bindDouble(stmt, 5, updatedAt)
          try stepDone(stmt)
        }

        try withStatement(
          """
          INSERT INTO revisions (seq, id, document_id, parent_id, timestamp, origin, edit_count)
          SELECT seq, id, ?, parent_id, timestamp, origin, edit_count
          FROM _v2_revisions
          ORDER BY seq ASC;
          """
        ) { stmt in
          try bindText(stmt, 1, docID)
          try stepDone(stmt)
        }

        try execute(
          """
          INSERT INTO edits (revision_id, position, utf8_offset, removed, inserted)
          SELECT revision_id, position, utf8_offset, removed, inserted
          FROM _v2_edits;
          """)

        try withStatement(
          """
          INSERT INTO messages (seq, id, document_id, from_writer, text, proposal_base_id, proposal_edit_count)
          SELECT seq, id, ?, from_writer, text, proposal_base_id, proposal_edit_count
          FROM _v2_messages
          ORDER BY seq ASC;
          """
        ) { stmt in
          try bindText(stmt, 1, docID)
          try stepDone(stmt)
        }

        try execute(
          """
          INSERT INTO proposal_edits (message_id, position, utf8_offset, removed, inserted)
          SELECT message_id, position, utf8_offset, removed, inserted
          FROM _v2_proposal_edits;
          """)

        try withStatement(
          "INSERT INTO app_state (id, active_document_id, needs_purge) VALUES (1, ?, ?);"
        ) { stmt in
          try bindText(stmt, 1, docID)
          try bindInt64(stmt, 2, state.needsPurge)
          try stepDone(stmt)
        }
      } else {
        let leftover =
          try tableRowCount("_v2_revisions")
          + tableRowCount("_v2_edits")
          + tableRowCount("_v2_messages")
          + tableRowCount("_v2_proposal_edits")
        guard leftover == 0 else { throw NotebookError.invalidHistory }
      }

      try execute(
        """
        DROP TABLE _v2_proposal_edits;
        DROP TABLE _v2_messages;
        DROP TABLE _v2_notebook_state;
        DROP TABLE _v2_edits;
        DROP TABLE _v2_revisions;
        PRAGMA user_version = 3;
        """)

      let fkViolation = try querySingle("PRAGMA foreign_key_check;") { _ in true } ?? false
      guard !fkViolation else { throw NotebookError.invalidHistory }
    }
  }

  private func addV4RenameProposalColumn() throws {
    try execute(
      """
      ALTER TABLE messages
        ADD COLUMN rename_proposal_title TEXT
        CHECK (
          rename_proposal_title IS NULL
          OR (from_writer = 0 AND (rename_proposal_title = '' OR trim(rename_proposal_title) != ''))
        );
      """)
  }

  private func migrateV3ToV4() throws {
    try transaction {
      try addV4RenameProposalColumn()
      try execute("PRAGMA user_version = 4;")
    }
  }

  // MARK: - Row Operations

  private func requireActiveDocumentID() throws -> UUID {
    if let activeDocumentID { return activeDocumentID }
    if let state = try readAppState(), let id = state.activeDocumentID {
      activeDocumentID = id
      return id
    }
    throw NotebookError.invalidHistory
  }

  private func readAppState() throws -> (activeDocumentID: UUID?, needsPurge: Bool)? {
    try querySingle("SELECT active_document_id, needs_purge FROM app_state WHERE id = 1;") {
      stmt in
      let activeID: UUID?
      if let raw = columnOptionalText(stmt, 0) {
        guard let parsed = UUID(uuidString: raw) else { throw NotebookError.invalidHistory }
        activeID = parsed
      } else {
        activeID = nil
      }
      let purgeValue = sqlite3_column_int64(stmt, 1)
      guard purgeValue == 0 || purgeValue == 1 else { throw NotebookError.invalidHistory }
      return (activeID, purgeValue == 1)
    }
  }

  private func isActiveDocument(_ id: UUID) throws -> Bool {
    try querySingle(
      "SELECT 1 FROM documents WHERE id = ? AND deleted_at IS NULL;",
      bind: { stmt in try bindText(stmt, 1, id.uuidString) }
    ) { _ in true } ?? false
  }

  private func mostRecentActiveDocumentID() throws -> UUID? {
    try querySingle(
      "SELECT id FROM documents WHERE deleted_at IS NULL ORDER BY updated_at DESC, created_at DESC LIMIT 1;"
    ) { stmt in
      let raw = try columnText(stmt, 0)
      guard let id = UUID(uuidString: raw) else { throw NotebookError.invalidHistory }
      return id
    }
  }

  private func assertActiveDocumentHead(_ expectedHead: UUID, documentID: UUID) throws {
    let actualHead: String? = try querySingle(
      "SELECT head_id FROM documents WHERE id = ? AND deleted_at IS NULL;",
      bind: { stmt in try bindText(stmt, 1, documentID.uuidString) }
    ) { stmt in
      try columnText(stmt, 0)
    }
    guard actualHead == expectedHead.uuidString else {
      throw NotebookError.invalidHistory
    }
  }

  private func filterTrashedDocumentIDs(_ candidateIDs: [UUID]) throws -> [UUID] {
    var seen: Set<UUID> = []
    var matching: [UUID] = []
    for id in candidateIDs where seen.insert(id).inserted {
      let isTrashed: Bool =
        try querySingle(
          "SELECT 1 FROM documents WHERE id = ? AND deleted_at IS NOT NULL;",
          bind: { stmt in try bindText(stmt, 1, id.uuidString) }
        ) { _ in true } ?? false
      if isTrashed {
        matching.append(id)
      }
    }
    return matching
  }

  private func queryTrashedDocumentIDs(olderThan cutoff: Date?) throws -> [UUID] {
    var ids: [UUID] = []
    if let cutoff {
      try queryEach(
        "SELECT id FROM documents WHERE deleted_at IS NOT NULL AND deleted_at <= ?;",
        bind: { stmt in try bindDouble(stmt, 1, cutoff.timeIntervalSinceReferenceDate) }
      ) { stmt in
        let raw = try columnText(stmt, 0)
        guard let id = UUID(uuidString: raw) else { throw NotebookError.invalidHistory }
        ids.append(id)
      }
    } else {
      try queryEach("SELECT id FROM documents WHERE deleted_at IS NOT NULL;") { stmt in
        let raw = try columnText(stmt, 0)
        guard let id = UUID(uuidString: raw) else { throw NotebookError.invalidHistory }
        ids.append(id)
      }
    }
    return ids
  }

  private func parseDocumentSummary(_ stmt: OpaquePointer) throws -> DocumentSummary {
    let idString = try columnText(stmt, 0)
    guard let id = UUID(uuidString: idString) else { throw NotebookError.invalidHistory }
    let customTitle = columnOptionalText(stmt, 1)
    let text = try columnText(stmt, 2)
    let createdAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 3))
    let updatedAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 4))
    let deletedAt: Date? =
      sqlite3_column_type(stmt, 5) == SQLITE_NULL
      ? nil
      : Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 5))
    let revisionCount = Int(sqlite3_column_int64(stmt, 6))
    let messageCount = Int(sqlite3_column_int64(stmt, 7))
    let hasCustom = DocumentSummary.normalizedTitle(customTitle) != nil
    let derived = DocumentSummary.deriveTitleAndSubtitle(from: text, hasCustomTitle: hasCustom)
    return DocumentSummary(
      id: id,
      customTitle: customTitle,
      autoTitle: derived.autoTitle,
      subtitlePreview: derived.subtitlePreview,
      isTextEmpty: text.isEmpty,
      createdAt: createdAt,
      updatedAt: updatedAt,
      deletedAt: deletedAt,
      revisionCount: revisionCount,
      messageCount: messageCount)
  }

  private func clearAllTables() throws {
    try execute("DELETE FROM app_state;")
    try execute("DELETE FROM proposal_edits;")
    try execute("DELETE FROM messages;")
    try execute("UPDATE documents SET head_id = NULL;")
    try execute("DELETE FROM edits;")
    try execute("UPDATE revisions SET parent_id = NULL;")
    try execute("DELETE FROM revisions;")
    try execute("DELETE FROM documents;")
  }

  private func deleteDocumentRows(id documentID: UUID) throws {
    try withStatement("DELETE FROM messages WHERE document_id = ?;") { stmt in
      try bindText(stmt, 1, documentID.uuidString)
      try stepDone(stmt)
    }
    try withStatement("UPDATE documents SET head_id = NULL WHERE id = ?;") { stmt in
      try bindText(stmt, 1, documentID.uuidString)
      try stepDone(stmt)
    }
    try withStatement("UPDATE revisions SET parent_id = NULL WHERE document_id = ?;") { stmt in
      try bindText(stmt, 1, documentID.uuidString)
      try stepDone(stmt)
    }
    try withStatement("DELETE FROM revisions WHERE document_id = ?;") { stmt in
      try bindText(stmt, 1, documentID.uuidString)
      try stepDone(stmt)
    }
    try withStatement("DELETE FROM documents WHERE id = ?;") { stmt in
      try bindText(stmt, 1, documentID.uuidString)
      try stepDone(stmt)
    }
  }

  private func insertDocument(
    id documentID: UUID,
    book: Notebook,
    title: String?,
    createdAt: Date,
    updatedAt: Date,
    deletedAt: Date?
  ) throws {
    try withStatement(
      """
      INSERT INTO documents (id, title, head_id, text, created_at, updated_at, deleted_at)
      VALUES (?, ?, NULL, ?, ?, ?, ?);
      """
    ) { stmt in
      try bindText(stmt, 1, documentID.uuidString)
      if let title {
        try bindText(stmt, 2, title)
      } else {
        try bindNull(stmt, 2)
      }
      try bindText(stmt, 3, book.text)
      try bindDouble(stmt, 4, createdAt.timeIntervalSinceReferenceDate)
      try bindDouble(stmt, 5, updatedAt.timeIntervalSinceReferenceDate)
      if let deletedAt {
        try bindDouble(stmt, 6, deletedAt.timeIntervalSinceReferenceDate)
      } else {
        try bindNull(stmt, 6)
      }
      try stepDone(stmt)
    }

    for revision in book.revisions {
      try insertRevision(revision, documentID: documentID)
    }

    try withStatement("UPDATE documents SET head_id = ? WHERE id = ?;") { stmt in
      try bindText(stmt, 1, book.head.uuidString)
      try bindText(stmt, 2, documentID.uuidString)
      try stepDone(stmt)
    }

    for message in book.messages {
      try insertMessage(message, documentID: documentID)
    }
  }

  private func insertRevision(_ revision: Revision, documentID: UUID) throws {
    try withStatement(
      """
      INSERT INTO revisions (id, document_id, parent_id, timestamp, origin, edit_count)
      VALUES (?, ?, ?, ?, ?, ?);
      """
    ) { stmt in
      try bindText(stmt, 1, revision.id.uuidString)
      try bindText(stmt, 2, documentID.uuidString)
      if let parent = revision.parent {
        try bindText(stmt, 3, parent.uuidString)
      } else {
        try bindNull(stmt, 3)
      }
      try bindDouble(stmt, 4, revision.date.timeIntervalSinceReferenceDate)
      try bindText(stmt, 5, revision.origin.rawValue)
      try bindInt64(stmt, 6, Int64(revision.edits.count))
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

  private func updateDocumentState(
    documentID: UUID,
    head: UUID,
    text: String,
    updatedAt: Date
  ) throws {
    try withStatement(
      "UPDATE documents SET head_id = ?, text = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL;"
    ) { stmt in
      try bindText(stmt, 1, head.uuidString)
      try bindText(stmt, 2, text)
      try bindDouble(stmt, 3, updatedAt.timeIntervalSinceReferenceDate)
      try bindText(stmt, 4, documentID.uuidString)
      try stepDone(stmt)
    }
    guard sqlite3_changes(db) == 1 else { throw NotebookError.invalidHistory }
  }

  private func touchDocument(documentID: UUID, updatedAt: Date) throws {
    try withStatement(
      "UPDATE documents SET updated_at = ? WHERE id = ? AND deleted_at IS NULL;"
    ) { stmt in
      try bindDouble(stmt, 1, updatedAt.timeIntervalSinceReferenceDate)
      try bindText(stmt, 2, documentID.uuidString)
      try stepDone(stmt)
    }
    guard sqlite3_changes(db) == 1 else { throw NotebookError.invalidHistory }
  }

  private func upsertAppState(activeDocumentID: UUID?, needsPurge: Bool) throws {
    try withStatement(
      """
      INSERT INTO app_state (id, active_document_id, needs_purge)
      VALUES (1, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        active_document_id = excluded.active_document_id,
        needs_purge = excluded.needs_purge;
      """
    ) { stmt in
      if let activeDocumentID {
        try bindText(stmt, 1, activeDocumentID.uuidString)
      } else {
        try bindNull(stmt, 1)
      }
      try bindInt64(stmt, 2, needsPurge ? 1 : 0)
      try stepDone(stmt)
    }
  }

  private func ensureAppStateRowExists() throws {
    try execute(
      "INSERT OR IGNORE INTO app_state (id, active_document_id, needs_purge) VALUES (1, NULL, 0);")
  }

  private func setActiveDocumentID(_ documentID: UUID) throws {
    try transaction {
      try upsertAppState(activeDocumentID: documentID, needsPurge: needsPurge)
    }
  }

  private func setNeedsPurgeFlag(_ flag: Bool) throws {
    try ensureAppStateRowExists()
    try withStatement("UPDATE app_state SET needs_purge = ? WHERE id = 1;") { stmt in
      try bindInt64(stmt, 1, flag ? 1 : 0)
      try stepDone(stmt)
    }
  }

  private func insertMessage(_ message: Message, documentID: UUID) throws {
    if let proposal = message.proposal, proposal.edits.isEmpty {
      throw NotebookError.invalidHistory
    }
    if let renameProposal = message.renameProposal {
      guard !message.fromWriter else { throw NotebookError.invalidHistory }
      if let title = renameProposal.title {
        guard DocumentSummary.normalizedTitle(title) == title else {
          throw NotebookError.invalidHistory
        }
      }
    }
    try withStatement(
      """
      INSERT INTO messages (
        id, document_id, from_writer, text, proposal_base_id, proposal_edit_count,
        rename_proposal_title
      ) VALUES (?, ?, ?, ?, ?, ?, ?);
      """
    ) { stmt in
      try bindText(stmt, 1, message.id.uuidString)
      try bindText(stmt, 2, documentID.uuidString)
      try bindInt64(stmt, 3, message.fromWriter ? 1 : 0)
      try bindText(stmt, 4, message.text)
      if let proposal = message.proposal {
        try bindText(stmt, 5, proposal.base.uuidString)
        try bindInt64(stmt, 6, Int64(proposal.edits.count))
      } else {
        try bindNull(stmt, 5)
        try bindNull(stmt, 6)
      }
      if let renameProposal = message.renameProposal {
        try bindText(stmt, 7, renameProposal.title ?? "")
      } else {
        try bindNull(stmt, 7)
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
    try setNeedsPurgeFlag(false)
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

  private func querySingle<T>(
    _ sql: String,
    bind: (OpaquePointer) throws -> Void = { _ in },
    _ parse: (OpaquePointer) throws -> T
  ) throws -> T? {
    try withStatement(sql) { stmt in
      try bind(stmt)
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

  private func queryEach(
    _ sql: String,
    bind: (OpaquePointer) throws -> Void = { _ in },
    _ parse: (OpaquePointer) throws -> Void
  ) throws {
    try withStatement(sql) { stmt in
      try bind(stmt)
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
