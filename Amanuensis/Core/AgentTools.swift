import Foundation

enum JSONValue: Codable, Sendable, Equatable {
  case null
  case bool(Bool)
  case int(Int)
  case double(Double)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Int.self) {
      self = .int(value)
    } else if let value = try? container.decode(Double.self) {
      self = .double(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([JSONValue].self) {
      self = .array(value)
    } else if let value = try? container.decode([String: JSONValue].self) {
      self = .object(value)
    } else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Unsupported JSON value.")
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null: try container.encodeNil()
    case .bool(let value): try container.encode(value)
    case .int(let value): try container.encode(value)
    case .double(let value): try container.encode(value)
    case .string(let value): try container.encode(value)
    case .array(let value): try container.encode(value)
    case .object(let value): try container.encode(value)
    }
  }
}

struct ToolDefinition: Encodable, Sendable {
  struct FunctionSpec: Encodable, Sendable {
    let name: String
    let description: String
    let parameters: JSONValue
  }

  let type = "function"
  let function: FunctionSpec

  init(name: String, description: String, parameters: JSONValue) {
    self.function = FunctionSpec(name: name, description: description, parameters: parameters)
  }
}

struct DocumentTitleContext: Sendable, Equatable {
  let customTitle: String?
  let displayTitle: String

  init(customTitle: String?, documentText: String) {
    let normalized = DocumentSummary.normalizedTitle(customTitle)
    self.customTitle = normalized
    self.displayTitle =
      normalized ?? DocumentSummary.derivedTitle(from: documentText) ?? "Untitled"
  }

  var isCustom: Bool { customTitle != nil }
}

struct SelectionContext: Sendable, Equatable {
  let utf8Start: Int
  let utf8End: Int
  let startLine: Int
  let endLine: Int
  let text: String

  var isEmpty: Bool { utf8Start == utf8End }

  init?(selection: NSRange?, in text: String) {
    guard
      let selection,
      let range = Range(selection, in: text),
      let lowerUTF8 = range.lowerBound.samePosition(in: text.utf8),
      let upperUTF8 = range.upperBound.samePosition(in: text.utf8)
    else {
      return nil
    }
    self.utf8Start = text.utf8.distance(from: text.utf8.startIndex, to: lowerUTF8)
    self.utf8End = text.utf8.distance(from: text.utf8.startIndex, to: upperUTF8)
    self.text = String(decoding: text.utf8[lowerUTF8..<upperUTF8], as: UTF8.self)
    self.startLine = Self.lineNumber(at: lowerUTF8, in: text)
    if lowerUTF8 == upperUTF8 {
      self.endLine = self.startLine
    } else {
      let lastIncluded = text.utf8.index(before: upperUTF8)
      self.endLine = Self.lineNumber(at: lastIncluded, in: text)
    }
  }

  private static func lineNumber(at index: String.UTF8View.Index, in text: String) -> Int {
    var line = 1
    for byte in text.utf8[..<index] where byte == 0x0A {
      line += 1
    }
    return line
  }
}

struct DocumentLibrary: Sendable {
  static let defaultSearchBatchSize = 16

  let currentDocumentID: UUID?
  let listSummaries: @Sendable (_ limit: Int, _ offset: Int) async throws -> LibraryDocumentSummaryPage
  let forEachDocument: @Sendable (_ visit: (LibraryDocument) throws -> Void) async throws -> Void
  let loadDocument: @Sendable (UUID) async throws -> LibraryDocument?

  /// Snapshots document order once via `loadDocumentIDs`, then loads each batch lazily from live
  /// storage (skipping documents trashed before their batch loads).
  static func batched(
    currentDocumentID: UUID?,
    batchSize: Int = defaultSearchBatchSize,
    listSummaries:
      @escaping @Sendable (_ limit: Int, _ offset: Int) async throws ->
      LibraryDocumentSummaryPage,
    loadDocumentIDs: @escaping @Sendable () async throws -> [UUID],
    loadDocuments: @escaping @Sendable ([UUID]) async throws -> [LibraryDocument],
    loadDocument: @escaping @Sendable (UUID) async throws -> LibraryDocument?
  ) -> DocumentLibrary {
    let clampedBatchSize = max(1, batchSize)
    return DocumentLibrary(
      currentDocumentID: currentDocumentID,
      listSummaries: listSummaries,
      forEachDocument: { visit in
        try Task.checkCancellation()
        let ids = try await loadDocumentIDs()
        var start = 0
        while start < ids.count {
          try Task.checkCancellation()
          let end = min(ids.count, start + clampedBatchSize)
          let batch = try await loadDocuments(Array(ids[start..<end]))
          for doc in batch {
            try autoreleasepool {
              try Task.checkCancellation()
              try visit(doc)
            }
          }
          start = end
        }
        try Task.checkCancellation()
      },
      loadDocument: loadDocument)
  }

  static func inMemory(
    currentDocumentID: UUID? = nil,
    documents: [LibraryDocument]
  ) -> DocumentLibrary {
    let sorted = documents.sorted { lhs, rhs in
      if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
      if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
      return lhs.id.uuidString < rhs.id.uuidString
    }
    let byID = Dictionary(uniqueKeysWithValues: sorted.map { ($0.id, $0) })
    let summaries = sorted.map(LibraryDocumentSummary.init(document:))
    return DocumentLibrary(
      currentDocumentID: currentDocumentID,
      listSummaries: { limit, offset in
        let clampedLimit = max(0, limit)
        let clampedOffset = max(0, offset)
        guard clampedLimit > 0, clampedOffset < summaries.count else {
          return LibraryDocumentSummaryPage(summaries: [], totalCount: summaries.count)
        }
        let end = min(summaries.count, clampedOffset + clampedLimit)
        return LibraryDocumentSummaryPage(
          summaries: Array(summaries[clampedOffset..<end]),
          totalCount: summaries.count)
      },
      forEachDocument: { visit in
        for document in sorted {
          try Task.checkCancellation()
          try visit(document)
        }
      },
      loadDocument: { id in byID[id] })
  }
}

struct AgentToolRunner: Sendable {
  static let maxProposedTitleCharacters = 200

  let book: Notebook
  let selectionContext: SelectionContext?
  let titleContext: DocumentTitleContext
  let library: DocumentLibrary?
  private(set) var stagedProposal: Proposal?
  private(set) var stagedRenameProposal: RenameProposal?

  private let branchIDs: Set<UUID>
  private let childCounts: [UUID: Int]

  init(
    book: Notebook,
    selection: NSRange?,
    customTitle: String? = nil,
    library: DocumentLibrary? = nil
  ) {
    self.book = book
    self.selectionContext = SelectionContext(selection: selection, in: book.text)
    self.titleContext = DocumentTitleContext(customTitle: customTitle, documentText: book.text)
    self.library = library
    self.branchIDs = HistorySearch.currentBranchIDs(in: book)
    self.childCounts = HistorySearch.childCounts(in: book)
  }

  var toolDefinitions: [ToolDefinition] {
    Self.definitions(includeLibraryTools: library != nil)
  }

  static func definitions(includeLibraryTools: Bool) -> [ToolDefinition] {
    includeLibraryTools ? definitions + libraryDefinitions : definitions
  }

  static let definitions: [ToolDefinition] = [
    ToolDefinition(
      name: "get_document",
      description:
        "Read the current document contents (or a 1-based line range), along with its revision ID and metadata.",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([
          "start_line": .object([
            "type": .string("integer"),
            "description": .string("Optional 1-based starting line number (inclusive)."),
          ]),
          "end_line": .object([
            "type": .string("integer"),
            "description": .string("Optional 1-based ending line number (inclusive)."),
          ]),
        ]),
      ])),
    ToolDefinition(
      name: "search_document",
      description:
        "Search the current document for a literal substring (no regular expressions). Returns matching line numbers, UTF-8 byte offsets, exact matched text, edit_occurrence (the 1-based occurrence index to pass to propose_edits with old_text = matched_text), and bounded surrounding context. Occurrence indices refer to the document before any edits; when replacing multiple independent matches in one proposal, apply them in descending utf8_start order.",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([
          "query": .object([
            "type": .string("string"),
            "description": .string("Literal substring to search for in the current document."),
          ]),
          "case_sensitive": .object([
            "type": .string("boolean"),
            "description": .string("Whether matching is case-sensitive (default false)."),
          ]),
          "whole_word": .object([
            "type": .string("boolean"),
            "description": .string(
              "Require non-word boundaries before and after the match (default false)."),
          ]),
          "context_lines": .object([
            "type": .string("integer"),
            "description": .string(
              "Number of surrounding lines to include before and after each match (0-5, default 0)."
            ),
          ]),
          "limit": .object([
            "type": .string("integer"),
            "description": .string("Maximum matches to return per page (1-50, default 20)."),
          ]),
          "offset": .object([
            "type": .string("integer"),
            "description": .string("Number of matches to skip for pagination (default 0)."),
          ]),
        ]),
        "required": .array([.string("query")]),
      ])),
    ToolDefinition(
      name: "analyze_document",
      description:
        "Run deterministic read-only text checks on the full current document, returning neutral factual counts and bounded samples for Unicode/NFC status, combining marks remaining after NFC, invisible or control characters, edge/line whitespace, line endings, unusual spaces, quotes, dashes, ellipses, and unusual hyphens. Sample utf8_start/utf8_end offsets are exact original-document byte ranges; for combining_marks_after_nfc, offsets identify the combining mark itself when the cluster is already NFC, or the full original grapheme cluster (marked span: \"cluster\") when non-NFC.",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([
          "sample_limit": .object([
            "type": .string("integer"),
            "description": .string(
              "Maximum sample entries or line numbers to include per check (1-20, default 5)."),
          ])
        ]),
      ])),
    ToolDefinition(
      name: "list_revisions",
      description:
        "List revision history metadata newest-first, including timestamps, origins, branch info, and change snippets.",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([
          "limit": .object([
            "type": .string("integer"),
            "description": .string("Maximum revisions to return (1-100, default 30)."),
          ]),
          "offset": .object([
            "type": .string("integer"),
            "description": .string("Number of newest revisions to skip (default 0)."),
          ]),
          "include_abandoned_branches": .object([
            "type": .string("boolean"),
            "description": .string(
              "Include revisions from abandoned history branches (default true)."),
          ]),
        ]),
      ])),
    ToolDefinition(
      name: "get_revision",
      description:
        "Reconstruct the exact full text (or a 1-based line slice) of any historical revision by ID.",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([
          "revision_id": .object([
            "type": .string("string"),
            "description": .string("UUID of the revision to reconstruct."),
          ]),
          "start_line": .object([
            "type": .string("integer"),
            "description": .string("Optional 1-based starting line number (inclusive)."),
          ]),
          "end_line": .object([
            "type": .string("integer"),
            "description": .string("Optional 1-based ending line number (inclusive)."),
          ]),
        ]),
        "required": .array([.string("revision_id")]),
      ])),
    ToolDefinition(
      name: "diff_revisions",
      description:
        "Compute a deterministic unified line diff between two revisions (to_revision_id defaults to the current head).",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([
          "from_revision_id": .object([
            "type": .string("string"),
            "description": .string("UUID of the earlier/base revision."),
          ]),
          "to_revision_id": .object([
            "type": .string("string"),
            "description": .string("Optional UUID of the target revision (defaults to current head)."),
          ]),
          "context_lines": .object([
            "type": .string("integer"),
            "description": .string("Unchanged context lines around each change (0-10, default 3)."),
          ]),
        ]),
        "required": .array([.string("from_revision_id")]),
      ])),
    ToolDefinition(
      name: "search_history",
      description:
        "Search all recorded document history (including deleted passages and abandoned branches) for a substring. Returns matching passages with revision IDs and 1-based line ranges.",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([
          "query": .object([
            "type": .string("string"),
            "description": .string("Literal substring to search for across historical versions."),
          ]),
          "case_sensitive": .object([
            "type": .string("boolean"),
            "description": .string("Whether matching is case-sensitive (default false)."),
          ]),
          "limit": .object([
            "type": .string("integer"),
            "description": .string("Maximum matches to return per page (1-50, default 20)."),
          ]),
          "offset": .object([
            "type": .string("integer"),
            "description": .string("Number of matches to skip for pagination (default 0)."),
          ]),
        ]),
        "required": .array([.string("query")]),
      ])),
    ToolDefinition(
      name: "propose_edits",
      description:
        "Stage one or more targeted edits as a single atomic proposal for the user to preview and apply. Each edit provides either new_text or source (to copy exact bytes deterministically from a historical revision). Combine multiple changes into one call; pass replace_existing: true only to replace an earlier proposal in this response.",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([
          "base_revision_id": .object([
            "type": .string("string"),
            "description": .string(
              "Optional UUID of the revision the edits target (defaults to current head)."),
          ]),
          "replace_existing": .object([
            "type": .string("boolean"),
            "description": .string(
              "Set true to intentionally replace a proposal already staged earlier in this response (default false)."
            ),
          ]),
          "edits": .object([
            "type": .string("array"),
            "description": .string("Ordered list of edits applied sequentially."),
            "items": .object([
              "type": .string("object"),
              "properties": .object([
                "target": .object([
                  "type": .string("string"),
                  "enum": .array([.string("selection")]),
                  "description": .string(
                    "Set to 'selection' to replace or delete the entire non-empty current selection directly (old_text must match its exact UTF-8 bytes after earlier edits; omit occurrence and insert_at). Omit for literal searches and insertions."
                  ),
                ]),
                "old_text": .object([
                  "type": .string("string"),
                  "description": .string(
                    "Exact literal text to replace or delete. Use empty string for pure insertion."),
                ]),
                "new_text": .object([
                  "type": .string("string"),
                  "description": .string(
                    "Replacement or inserted text. Omit when using source; use empty string for pure deletion."
                  ),
                ]),
                "source": .object([
                  "type": .string("object"),
                  "description": .string(
                    "Deterministic historical passage to copy verbatim instead of new_text. Specify either start_line/end_line (1-based inclusive) or utf8_start/utf8_end."
                  ),
                  "properties": .object([
                    "revision_id": .object([
                      "type": .string("string"),
                      "description": .string("UUID of the historical revision to copy from."),
                    ]),
                    "start_line": .object([
                      "type": .string("integer"),
                      "description": .string("1-based starting line number (inclusive)."),
                    ]),
                    "end_line": .object([
                      "type": .string("integer"),
                      "description": .string("1-based ending line number (inclusive)."),
                    ]),
                    "utf8_start": .object([
                      "type": .string("integer"),
                      "description": .string("Starting UTF-8 byte offset (inclusive)."),
                    ]),
                    "utf8_end": .object([
                      "type": .string("integer"),
                      "description": .string("Ending UTF-8 byte offset (exclusive)."),
                    ]),
                  ]),
                  "required": .array([.string("revision_id")]),
                ]),
                "occurrence": .object([
                  "type": .string("integer"),
                  "description": .string(
                    "1-based occurrence index when old_text appears more than once."),
                ]),
                "insert_at": .object([
                  "type": .string("string"),
                  "enum": .array([
                    .string("start"),
                    .string("end"),
                    .string("before_selection"),
                    .string("after_selection"),
                  ]),
                  "description": .string(
                    "Insertion position when old_text is empty: start, end, before_selection, or after_selection."
                  ),
                ]),
              ]),
              "required": .array([.string("old_text")]),
            ]),
          ]),
        ]),
        "required": .array([.string("edits")]),
      ])),
    ToolDefinition(
      name: "propose_restore_revision",
      description:
        "Stage a proposal to restore the exact full content of an earlier revision for the user to preview and apply.",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([
          "revision_id": .object([
            "type": .string("string"),
            "description": .string("UUID of the historical revision to restore."),
          ]),
          "base_revision_id": .object([
            "type": .string("string"),
            "description": .string(
              "Optional UUID of the current revision (defaults to current head)."),
          ]),
          "replace_existing": .object([
            "type": .string("boolean"),
            "description": .string(
              "Set true to intentionally replace a proposal already staged earlier in this response (default false)."
            ),
          ]),
        ]),
        "required": .array([.string("revision_id")]),
      ])),
    ToolDefinition(
      name: "propose_rename",
      description:
        "Stage a proposed title change for the current document so the user can apply it with one tap. Pass a concise title to set a custom title, or an empty string to clear the custom title and derive it from the document text.",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([
          "title": .object([
            "type": .string("string"),
            "description": .string(
              "Proposed document title, or an empty string to clear the custom title and revert to the auto-derived title."
            ),
          ]),
          "replace_existing": .object([
            "type": .string("boolean"),
            "description": .string(
              "Set true to intentionally replace a rename proposal already staged earlier in this response (default false)."
            ),
          ]),
        ]),
        "required": .array([.string("title")]),
      ])),
  ]

  static let libraryDefinitions: [ToolDefinition] = [
    ToolDefinition(
      name: "list_documents",
      description:
        "List active (non-trashed) documents in the library, newest updated first, with IDs, titles, previews, sizes, timestamps, and an is_current flag. All other documents are read-only; proposals apply only to the current document.",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([
          "limit": .object([
            "type": .string("integer"),
            "description": .string("Maximum documents to return (1-100, default 30)."),
          ]),
          "offset": .object([
            "type": .string("integer"),
            "description": .string("Number of documents to skip for pagination (default 0)."),
          ]),
        ]),
      ])),
    ToolDefinition(
      name: "search_documents",
      description:
        "Search all active (non-trashed) documents in the library — including the current document (flagged with is_current: true) — for a literal substring (no regular expressions) across titles and body text. Returns matching documents newest updated first with bounded context snippets. Read-only; trashed documents are excluded.",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([
          "query": .object([
            "type": .string("string"),
            "description": .string("Literal substring to search for across active documents."),
          ]),
          "case_sensitive": .object([
            "type": .string("boolean"),
            "description": .string("Whether matching is case-sensitive (default false)."),
          ]),
          "whole_word": .object([
            "type": .string("boolean"),
            "description": .string(
              "Require non-word boundaries before and after the match (default false)."),
          ]),
          "context_lines": .object([
            "type": .string("integer"),
            "description": .string(
              "Number of surrounding lines to include before and after each body match (0-5, default 0)."
            ),
          ]),
          "limit": .object([
            "type": .string("integer"),
            "description": .string(
              "Maximum matching documents to return per page (1-25, default 10)."),
          ]),
          "offset": .object([
            "type": .string("integer"),
            "description": .string(
              "Number of matching documents to skip for pagination (default 0)."),
          ]),
          "matches_per_document": .object([
            "type": .string("integer"),
            "description": .string(
              "Maximum body match snippets to include per matching document (1-5, default 3)."),
          ]),
        ]),
        "required": .array([.string("query")]),
      ])),
    ToolDefinition(
      name: "read_document",
      description:
        "Read the contents (or a 1-based line range) of an active (non-trashed) document in the library by document_id. Read-only; use start_line and end_line for large documents. Trashed documents cannot be read.",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([
          "document_id": .object([
            "type": .string("string"),
            "description": .string("UUID of the active document to read."),
          ]),
          "start_line": .object([
            "type": .string("integer"),
            "description": .string("Optional 1-based starting line number (inclusive)."),
          ]),
          "end_line": .object([
            "type": .string("integer"),
            "description": .string("Optional 1-based ending line number (inclusive)."),
          ]),
        ]),
        "required": .array([.string("document_id")]),
      ])),
  ]

  mutating func execute(name: String, argumentsJSON: String) async -> String {
    do {
      let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
      let normalized = (trimmed.isEmpty || trimmed == "null") ? "{}" : trimmed
      let data = Data(normalized.utf8)
      let payload: JSONValue
      switch name {
      case "get_document":
        try rejectUnexpectedDocumentID(in: data, toolName: name, scope: .currentRead)
        payload = try handleGetDocument(data)
      case "search_document":
        try rejectUnexpectedDocumentID(in: data, toolName: name, scope: .currentRead)
        payload = try handleSearchDocument(data)
      case "analyze_document":
        try rejectUnexpectedDocumentID(in: data, toolName: name, scope: .currentRead)
        payload = try handleAnalyzeDocument(data)
      case "list_documents":
        try rejectUnexpectedDocumentID(in: data, toolName: name, scope: .libraryList)
        payload = try await handleListDocuments(data)
      case "search_documents":
        try rejectUnexpectedDocumentID(in: data, toolName: name, scope: .librarySearch)
        payload = try await handleSearchDocuments(data)
      case "read_document":
        payload = try await handleReadDocument(data)
      case "list_revisions":
        try rejectUnexpectedDocumentID(in: data, toolName: name, scope: .currentRead)
        payload = try handleListRevisions(data)
      case "get_revision":
        try rejectUnexpectedDocumentID(in: data, toolName: name, scope: .currentRead)
        payload = try handleGetRevision(data)
      case "diff_revisions":
        try rejectUnexpectedDocumentID(in: data, toolName: name, scope: .currentRead)
        payload = try handleDiffRevisions(data)
      case "search_history":
        try rejectUnexpectedDocumentID(in: data, toolName: name, scope: .currentRead)
        payload = try handleSearchHistory(data)
      case "propose_edits":
        try rejectUnexpectedDocumentID(in: data, toolName: name, scope: .currentProposal)
        payload = try handleProposeEdits(data)
      case "propose_restore_revision":
        try rejectUnexpectedDocumentID(in: data, toolName: name, scope: .currentProposal)
        payload = try handleProposeRestoreRevision(data)
      case "propose_rename":
        try rejectUnexpectedDocumentID(in: data, toolName: name, scope: .currentProposal)
        payload = try handleProposeRename(data)
      default:
        payload = .object(["error": .string("Unknown tool '\(name)'.")])
      }
      return encodeJSON(payload)
    } catch let error as ToolArgumentError {
      return encodeJSON(.object(["error": .string(error.message)]))
    } catch {
      return encodeJSON(.object(["error": .string(error.localizedDescription)]))
    }
  }

  // MARK: - Tool Handlers

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct LineSliceArgs: Decodable {
    let start_line: Int?
    let end_line: Int?
  }

  private func handleGetDocument(_ data: Data) throws -> JSONValue {
    let args = try decodeArgs(LineSliceArgs.self, from: data)
    let sliced = try sliceText(book.text, startLine: args.start_line, endLine: args.end_line)
    return .object([
      "title": .string(titleContext.displayTitle),
      "custom_title": titleContext.customTitle.map(JSONValue.string) ?? .null,
      "has_custom_title": .bool(titleContext.isCustom),
      "revision_id": .string(book.head.uuidString),
      "text": .string(sliced.text),
      "utf8_bytes": .int(book.text.utf8.count),
      "line_count": .int(sliced.totalLines),
      "revision_count": .int(book.revisions.count),
      "sliced": .bool(sliced.sliced),
    ])
  }

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct SearchDocumentArgs: Decodable {
    let query: String
    let case_sensitive: Bool?
    let whole_word: Bool?
    let context_lines: Int?
    let limit: Int?
    let offset: Int?
  }

  private func handleSearchDocument(_ data: Data) throws -> JSONValue {
    let args = try decodeArgs(SearchDocumentArgs.self, from: data)
    guard !args.query.isEmpty else {
      throw ToolArgumentError("query must not be empty.")
    }
    let caseSensitive = args.case_sensitive ?? false
    let wholeWord = args.whole_word ?? false
    let contextLines = min(5, max(0, args.context_lines ?? 0))
    let limit = min(50, max(1, args.limit ?? 20))
    let offset = args.offset ?? 0
    guard offset >= 0 else {
      throw ToolArgumentError("offset must not be negative.")
    }

    let result = HistorySearch.searchDocument(
      query: args.query,
      in: book.text,
      caseSensitive: caseSensitive,
      wholeWord: wholeWord,
      contextLines: contextLines,
      limit: limit,
      offset: offset)

    let items: [JSONValue] = result.matches.map { match in
      .object([
        "matched_text": .string(match.matchedText),
        "utf8_start": .int(match.utf8Start),
        "utf8_end": .int(match.utf8End),
        "start_line": .int(match.startLine),
        "end_line": .int(match.endLine),
        "context_start_line": .int(match.contextStartLine),
        "context_end_line": .int(match.contextEndLine),
        "edit_occurrence": .int(match.editOccurrence),
        "edit_occurrence_count": .int(match.editOccurrenceCount),
        "text": .string(match.text),
        "text_truncated": .bool(match.textTruncated),
      ])
    }

    return .object([
      "revision_id": .string(book.head.uuidString),
      "query": .string(args.query),
      "case_sensitive": .bool(caseSensitive),
      "whole_word": .bool(wholeWord),
      "context_lines": .int(contextLines),
      "total_matches": .int(result.totalCount),
      "offset": .int(offset),
      "match_count": .int(items.count),
      "has_more": .bool(result.hasMore),
      "matches": .array(items),
    ])
  }

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct AnalyzeDocumentArgs: Decodable {
    let sample_limit: Int?
  }

  private func handleAnalyzeDocument(_ data: Data) throws -> JSONValue {
    let args = try decodeArgs(AnalyzeDocumentArgs.self, from: data)
    let sampleLimit = min(20, max(1, args.sample_limit ?? 5))
    let report = DocumentAnalysis.analyze(book.text, sampleLimit: sampleLimit)

    func encodeDetailed(_ finding: DocumentAnalysis.DetailedFinding) -> JSONValue {
      var obj: [String: JSONValue] = ["count": .int(finding.count)]
      if finding.count > 0 {
        obj["codepoints"] = .array(finding.codepoints.map(JSONValue.string))
        if finding.codepointsTruncated {
          obj["codepoints_truncated"] = .bool(true)
        }
        obj["samples"] = .array(
          finding.samples.map { sample in
            var sampleObj: [String: JSONValue] = [
              "line": .int(sample.line),
              "utf8_start": .int(sample.utf8Start),
              "utf8_end": .int(sample.utf8End),
              "codepoints": .array(sample.codepoints.map(JSONValue.string)),
              "text": .string(sample.text),
            ]
            if sample.codepointsTruncated {
              sampleObj["codepoints_truncated"] = .bool(true)
            }
            if sample.spansWholeCluster {
              sampleObj["span"] = .string("cluster")
            }
            return .object(sampleObj)
          })
        if finding.truncated {
          obj["truncated"] = .bool(true)
        }
      }
      return .object(obj)
    }

    func encodeLines(_ finding: DocumentAnalysis.LineFinding) -> JSONValue {
      var obj: [String: JSONValue] = ["count": .int(finding.count)]
      if finding.count > 0 {
        obj["sample_lines"] = .array(finding.sampleLines.map(JSONValue.int))
        if finding.truncated {
          obj["truncated"] = .bool(true)
        }
      }
      return .object(obj)
    }

    func encodeInteriorSpaces(_ finding: DocumentAnalysis.InteriorSpacesFinding) -> JSONValue {
      var obj: [String: JSONValue] = ["count": .int(finding.count)]
      if finding.count > 0 {
        obj["line_count"] = .int(finding.lineCount)
        obj["sample_lines"] = .array(finding.sampleLines.map(JSONValue.int))
        if finding.truncated {
          obj["truncated"] = .bool(true)
        }
      }
      return .object(obj)
    }

    return .object([
      "revision_id": .string(book.head.uuidString),
      "sample_limit": .int(sampleLimit),
      "counts": .object([
        "utf8_bytes": .int(report.counts.utf8Bytes),
        "characters": .int(report.counts.characters),
        "unicode_scalars": .int(report.counts.unicodeScalars),
        "words": .int(report.counts.words),
        "lines": .int(report.counts.lines),
        "paragraphs": .int(report.counts.paragraphs),
      ]),
      "unicode": .object([
        "is_nfc": .bool(report.unicode.isNFC),
        "non_nfc_sequences": encodeDetailed(report.unicode.nonNFCSequences),
        "combining_marks_after_nfc": encodeDetailed(report.unicode.combiningMarksAfterNFC),
        "invisible_or_control_chars": encodeDetailed(report.unicode.invisibleOrControlChars),
      ]),
      "whitespace": .object([
        "has_leading_whitespace": .bool(report.whitespace.hasLeadingWhitespace),
        "has_trailing_whitespace": .bool(report.whitespace.hasTrailingWhitespace),
        "trailing_newlines": .int(report.whitespace.trailingNewlines),
        "ends_with_horizontal_whitespace": .bool(report.whitespace.endsWithHorizontalWhitespace),
        "line_endings": .object([
          "lf": .int(report.whitespace.lineEndings.lf),
          "crlf": .int(report.whitespace.lineEndings.crlf),
          "cr": .int(report.whitespace.lineEndings.cr),
          "unicode_separators": .int(report.whitespace.lineEndings.unicodeSeparators),
        ]),
        "trailing_whitespace_lines": encodeLines(report.whitespace.trailingWhitespaceLines),
        "interior_multiple_spaces": encodeInteriorSpaces(report.whitespace.interiorMultipleSpaces),
        "multiple_blank_lines": encodeLines(report.whitespace.multipleBlankLines),
        "unusual_spaces": encodeDetailed(report.whitespace.unusualSpaces),
      ]),
      "typography": .object([
        "straight_single_quotes": .int(report.typography.straightSingleQuotes),
        "left_curly_single_quotes": .int(report.typography.leftCurlySingleQuotes),
        "right_curly_single_quotes": .int(report.typography.rightCurlySingleQuotes),
        "straight_double_quotes": .int(report.typography.straightDoubleQuotes),
        "left_curly_double_quotes": .int(report.typography.leftCurlyDoubleQuotes),
        "right_curly_double_quotes": .int(report.typography.rightCurlyDoubleQuotes),
        "en_dashes": .int(report.typography.enDashes),
        "em_dashes": .int(report.typography.emDashes),
        "double_hyphens": .int(report.typography.doubleHyphens),
        "triple_hyphens": .int(report.typography.tripleHyphens),
        "composed_ellipses": .int(report.typography.composedEllipses),
        "three_dot_ellipses": .int(report.typography.threeDotEllipses),
        "unusual_hyphens": encodeDetailed(report.typography.unusualHyphens),
      ]),
    ])
  }

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct ListDocumentsArgs: Decodable {
    let limit: Int?
    let offset: Int?
  }

  private func handleListDocuments(_ data: Data) async throws -> JSONValue {
    let library = try requireLibrary()
    let args = try decodeArgs(ListDocumentsArgs.self, from: data)
    let limit = min(100, max(1, args.limit ?? 30))
    let offset = args.offset ?? 0
    guard offset >= 0 else {
      throw ToolArgumentError("offset must not be negative.")
    }

    let page = try await library.listSummaries(limit, offset)
    let summaries: [LibraryDocumentSummary] = page.summaries.map { summary in
      guard summary.id == library.currentDocumentID else { return summary }
      return LibraryDocumentSummary(
        id: summary.id,
        customTitle: titleContext.customTitle,
        text: book.text,
        createdAt: summary.createdAt,
        updatedAt: summary.updatedAt)
    }

    let items: [JSONValue] = summaries.map { summary in
      .object([
        "document_id": .string(summary.id.uuidString),
        "title": .string(summary.displayTitle),
        "custom_title": summary.normalizedCustomTitle.map(JSONValue.string) ?? .null,
        "has_custom_title": .bool(summary.normalizedCustomTitle != nil),
        "preview": .string(summary.subtitlePreview),
        "is_empty": .bool(summary.isTextEmpty),
        "utf8_bytes": .int(summary.utf8Bytes),
        "line_count": .int(summary.lineCount),
        "created_at": .string(summary.createdAt.ISO8601Format()),
        "updated_at": .string(summary.updatedAt.ISO8601Format()),
        "is_current": .bool(summary.id == library.currentDocumentID),
      ])
    }

    return .object([
      "current_document_id": library.currentDocumentID.map { .string($0.uuidString) } ?? .null,
      "total_documents": .int(page.totalCount),
      "offset": .int(offset),
      "returned_count": .int(items.count),
      "has_more": .bool(offset + items.count < page.totalCount),
      "documents": .array(items),
    ])
  }

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct SearchDocumentsArgs: Decodable {
    let query: String
    let case_sensitive: Bool?
    let whole_word: Bool?
    let context_lines: Int?
    let limit: Int?
    let offset: Int?
    let matches_per_document: Int?
  }

  private func handleSearchDocuments(_ data: Data) async throws -> JSONValue {
    let library = try requireLibrary()
    let args = try decodeArgs(SearchDocumentsArgs.self, from: data)
    guard !args.query.isEmpty else {
      throw ToolArgumentError("query must not be empty.")
    }
    let caseSensitive = args.case_sensitive ?? false
    let wholeWord = args.whole_word ?? false
    let contextLines = min(5, max(0, args.context_lines ?? 0))
    let limit = min(25, max(1, args.limit ?? 10))
    let offset = args.offset ?? 0
    guard offset >= 0 else {
      throw ToolArgumentError("offset must not be negative.")
    }
    let matchesPerDocument = min(5, max(1, args.matches_per_document ?? 3))

    try Task.checkCancellation()
    var searchedDocumentCount = 0
    var matchingDocumentCount = 0
    var items: [JSONValue] = []
    items.reserveCapacity(limit)

    try await library.forEachDocument { rawDoc in
      try Task.checkCancellation()
      searchedDocumentCount += 1
      let isCurrent = rawDoc.id == library.currentDocumentID
      let doc =
        isCurrent
        ? LibraryDocument(
          id: rawDoc.id,
          customTitle: titleContext.customTitle,
          text: book.text,
          createdAt: rawDoc.createdAt,
          updatedAt: rawDoc.updatedAt)
        : rawDoc

      let titleMatched =
        doc.searchableTitle.map { searchable in
          HistorySearch.containsDocumentMatch(
            query: args.query,
            in: searchable.text,
            caseSensitive: caseSensitive,
            wholeWord: wholeWord,
            maxMatchUTF8End: searchable.visibleUTF8End)
        } ?? false

      if matchingDocumentCount >= offset && items.count < limit {
        let bodyResult = HistorySearch.searchDocument(
          query: args.query,
          in: doc.text,
          caseSensitive: caseSensitive,
          wholeWord: wholeWord,
          contextLines: contextLines,
          limit: matchesPerDocument,
          offset: 0,
          includeEditOccurrences: false)

        guard titleMatched || bodyResult.totalCount > 0 else { return }
        matchingDocumentCount += 1

        let matchItems: [JSONValue] = bodyResult.matches.map { match in
          .object([
            "matched_text": .string(match.matchedText),
            "utf8_start": .int(match.utf8Start),
            "utf8_end": .int(match.utf8End),
            "start_line": .int(match.startLine),
            "end_line": .int(match.endLine),
            "context_start_line": .int(match.contextStartLine),
            "context_end_line": .int(match.contextEndLine),
            "text": .string(match.text),
            "text_truncated": .bool(match.textTruncated),
          ])
        }

        items.append(
          .object([
            "document_id": .string(doc.id.uuidString),
            "title": .string(doc.displayTitle),
            "custom_title": doc.normalizedCustomTitle.map(JSONValue.string) ?? .null,
            "has_custom_title": .bool(doc.normalizedCustomTitle != nil),
            "is_current": .bool(isCurrent),
            "updated_at": .string(doc.updatedAt.ISO8601Format()),
            "utf8_bytes": .int(doc.text.utf8.count),
            "line_count": .int(HistorySearch.lineCount(in: doc.text)),
            "matched_in_title": .bool(titleMatched),
            "total_content_matches": .int(bodyResult.totalCount),
            "returned_match_count": .int(matchItems.count),
            "has_more_matches": .bool(bodyResult.hasMore),
            "matches": .array(matchItems),
          ]))
      } else {
        let matched =
          titleMatched
          || HistorySearch.containsDocumentMatch(
            query: args.query,
            in: doc.text,
            caseSensitive: caseSensitive,
            wholeWord: wholeWord)
        if matched {
          matchingDocumentCount += 1
        }
      }
    }

    try Task.checkCancellation()
    return .object([
      "query": .string(args.query),
      "case_sensitive": .bool(caseSensitive),
      "whole_word": .bool(wholeWord),
      "context_lines": .int(contextLines),
      "matches_per_document": .int(matchesPerDocument),
      "searched_document_count": .int(searchedDocumentCount),
      "total_matching_documents": .int(matchingDocumentCount),
      "offset": .int(offset),
      "returned_document_count": .int(items.count),
      "has_more": .bool(offset + items.count < matchingDocumentCount),
      "documents": .array(items),
    ])
  }

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct ReadDocumentArgs: Decodable {
    let document_id: String
    let start_line: Int?
    let end_line: Int?
  }

  private func handleReadDocument(_ data: Data) async throws -> JSONValue {
    let library = try requireLibrary()
    let args = try decodeArgs(ReadDocumentArgs.self, from: data)
    let docID = try parseUUID(args.document_id, field: "document_id")
    guard let loaded = try await library.loadDocument(docID) else {
      throw ToolArgumentError("Document '\(args.document_id)' was not found.")
    }

    let isCurrent = docID == library.currentDocumentID
    let doc =
      isCurrent
      ? LibraryDocument(
        id: loaded.id,
        customTitle: titleContext.customTitle,
        text: book.text,
        createdAt: loaded.createdAt,
        updatedAt: loaded.updatedAt)
      : loaded

    let sliced = try sliceText(doc.text, startLine: args.start_line, endLine: args.end_line)
    return .object([
      "document_id": .string(doc.id.uuidString),
      "title": .string(doc.displayTitle),
      "custom_title": doc.normalizedCustomTitle.map(JSONValue.string) ?? .null,
      "has_custom_title": .bool(doc.normalizedCustomTitle != nil),
      "is_current": .bool(isCurrent),
      "created_at": .string(doc.createdAt.ISO8601Format()),
      "updated_at": .string(doc.updatedAt.ISO8601Format()),
      "text": .string(sliced.text),
      "utf8_bytes": .int(doc.text.utf8.count),
      "line_count": .int(sliced.totalLines),
      "sliced": .bool(sliced.sliced),
      "start_line": sliced.startLine.map(JSONValue.int) ?? .null,
      "end_line": sliced.endLine.map(JSONValue.int) ?? .null,
    ])
  }

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct ListRevisionsArgs: Decodable {
    let limit: Int?
    let offset: Int?
    let include_abandoned_branches: Bool?
  }

  private func handleListRevisions(_ data: Data) throws -> JSONValue {
    let args = try decodeArgs(ListRevisionsArgs.self, from: data)
    let limit = min(100, max(1, args.limit ?? 30))
    let offset = args.offset ?? 0
    guard offset >= 0 else {
      throw ToolArgumentError("offset must not be negative.")
    }
    let includeAbandoned = args.include_abandoned_branches ?? true

    let filtered = book.revisions.reversed().filter { rev in
      includeAbandoned || branchIDs.contains(rev.id)
    }
    let slice: [Revision]
    let hasMore: Bool
    if offset >= filtered.count {
      slice = []
      hasMore = false
    } else {
      let available = filtered.count - offset
      let pageSize = min(limit, available)
      slice = Array(filtered[offset..<(offset + pageSize)])
      hasMore = pageSize < available
    }

    let items: [JSONValue] = slice.map { rev in
      let removedBytes = rev.edits.reduce(0) { $0 + $1.removed.utf8.count }
      let insertedBytes = rev.edits.reduce(0) { $0 + $1.inserted.utf8.count }
      return .object([
        "id": .string(rev.id.uuidString),
        "parent_id": rev.parent.map { .string($0.uuidString) } ?? .null,
        "timestamp": .string(rev.date.ISO8601Format()),
        "origin": .string(rev.origin.rawValue),
        "edit_count": .int(rev.edits.count),
        "bytes_removed": .int(removedBytes),
        "bytes_inserted": .int(insertedBytes),
        "is_head": .bool(rev.id == book.head),
        "on_current_branch": .bool(branchIDs.contains(rev.id)),
        "children_count": .int(childCounts[rev.id] ?? 0),
        "snippet": .string(revisionSnippet(rev)),
      ])
    }

    return .object([
      "head_revision_id": .string(book.head.uuidString),
      "total_revisions": .int(filtered.count),
      "offset": .int(offset),
      "returned_count": .int(items.count),
      "has_more": .bool(hasMore),
      "revisions": .array(items),
    ])
  }

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct GetRevisionArgs: Decodable {
    let revision_id: String
    let start_line: Int?
    let end_line: Int?
  }

  private func handleGetRevision(_ data: Data) throws -> JSONValue {
    let args = try decodeArgs(GetRevisionArgs.self, from: data)
    let id = try parseUUID(args.revision_id, field: "revision_id")
    guard let revision = book.revisions.first(where: { $0.id == id }) else {
      throw ToolArgumentError("Revision '\(args.revision_id)' was not found.")
    }
    let fullText = try book.content(at: id)
    let sliced = try sliceText(fullText, startLine: args.start_line, endLine: args.end_line)
    return .object([
      "revision_id": .string(revision.id.uuidString),
      "parent_id": revision.parent.map { .string($0.uuidString) } ?? .null,
      "timestamp": .string(revision.date.ISO8601Format()),
      "origin": .string(revision.origin.rawValue),
      "on_current_branch": .bool(branchIDs.contains(revision.id)),
      "text": .string(sliced.text),
      "utf8_bytes": .int(fullText.utf8.count),
      "line_count": .int(sliced.totalLines),
      "sliced": .bool(sliced.sliced),
    ])
  }

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct DiffRevisionsArgs: Decodable {
    let from_revision_id: String
    let to_revision_id: String?
    let context_lines: Int?
  }

  private func handleDiffRevisions(_ data: Data) throws -> JSONValue {
    let args = try decodeArgs(DiffRevisionsArgs.self, from: data)
    let fromID = try parseUUID(args.from_revision_id, field: "from_revision_id")
    let toID: UUID
    if let toString = args.to_revision_id, !toString.isEmpty {
      toID = try parseUUID(toString, field: "to_revision_id")
    } else {
      toID = book.head
    }

    let fromText: String
    do { fromText = try book.content(at: fromID) } catch {
      throw ToolArgumentError("Revision '\(fromID.uuidString)' was not found.")
    }
    let toText: String
    do { toText = try book.content(at: toID) } catch {
      throw ToolArgumentError("Revision '\(toID.uuidString)' was not found.")
    }

    let context = min(10, max(0, args.context_lines ?? 3))
    let diff = HistorySearch.diff(from: fromText, to: toText, contextLines: context)
    return .object([
      "from_revision_id": .string(fromID.uuidString),
      "to_revision_id": .string(toID.uuidString),
      "identical": .bool(diff.identical),
      "lines_added": .int(diff.linesAdded),
      "lines_removed": .int(diff.linesRemoved),
      "unified_diff": .string(diff.unified),
    ])
  }

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct SearchHistoryArgs: Decodable {
    let query: String
    let case_sensitive: Bool?
    let limit: Int?
    let offset: Int?
  }

  private func handleSearchHistory(_ data: Data) throws -> JSONValue {
    let args = try decodeArgs(SearchHistoryArgs.self, from: data)
    guard !args.query.isEmpty else {
      throw ToolArgumentError("query must not be empty.")
    }
    let limit = min(50, max(1, args.limit ?? 20))
    let offset = args.offset ?? 0
    guard offset >= 0 else {
      throw ToolArgumentError("offset must not be negative.")
    }
    let result = try HistorySearch.search(
      query: args.query,
      in: book,
      caseSensitive: args.case_sensitive ?? false,
      limit: limit,
      offset: offset)

    let items: [JSONValue] = result.matches.map { match in
      .object([
        "text": .string(match.text),
        "first_revision_id": .string(match.firstRevisionID.uuidString),
        "first_timestamp": .string(match.firstDate.ISO8601Format()),
        "last_present_revision_id": .string(match.lastPresentRevisionID.uuidString),
        "last_present_timestamp": .string(match.lastPresentDate.ISO8601Format()),
        "start_line": .int(match.startLine),
        "end_line": .int(match.endLine),
        "deleted_in_revision_id": match.deletedInRevisionID.map { .string($0.uuidString) } ?? .null,
        "deleted_timestamp": match.deletedDate.map { .string($0.ISO8601Format()) } ?? .null,
        "in_current_document": .bool(match.inCurrentDocument),
        "on_current_branch": .bool(match.onCurrentBranch),
      ])
    }

    return .object([
      "query": .string(args.query),
      "total_matches": .int(result.totalCount),
      "offset": .int(offset),
      "match_count": .int(items.count),
      "has_more": .bool(result.hasMore),
      "truncated": .bool(result.truncated),
      "matches": .array(items),
    ])
  }

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct ProposeEditsArgs: Decodable {
    struct Source: Decodable {
      let document_id: JSONValue?
      let revision_id: String
      let start_line: Int?
      let end_line: Int?
      let utf8_start: Int?
      let utf8_end: Int?
    }

    struct Spec: Decodable {
      enum Target: String, Decodable {
        case selection
      }

      let document_id: JSONValue?
      let target: Target?
      let old_text: String
      let new_text: String?
      let source: Source?
      let occurrence: Int?
      let insert_at: String?
    }

    let target: JSONValue?
    let base_revision_id: String?
    let replace_existing: Bool?
    let edits: [Spec]
  }

  private mutating func handleProposeEdits(_ data: Data) throws -> JSONValue {
    let args = try decodeArgs(ProposeEditsArgs.self, from: data)
    if let topLevelTarget = args.target, topLevelTarget != .null {
      throw ToolArgumentError(
        "Specify 'target' inside each item of 'edits' (edits[].target), not at the top level.")
    }
    try checkExistingProposal(replaceExisting: args.replace_existing ?? false)
    try validateBaseRevision(args.base_revision_id)
    guard !args.edits.isEmpty else {
      throw ToolArgumentError("edits must contain at least one edit.")
    }

    var working = book.text
    var selStart = selectionContext?.utf8Start
    var selEnd = selectionContext?.utf8End
    var canTargetSelection =
      if let selStart, let selEnd { selStart < selEnd } else { false }
    var resolvedEdits: [Edit] = []
    resolvedEdits.reserveCapacity(args.edits.count)

    for (index, spec) in args.edits.enumerated() {
      if let editDocID = spec.document_id, editDocID != .null {
        throw ToolArgumentError(
          "Edit at index \(index): 'propose_edits' only applies to the current document and does not accept 'document_id'; other documents are read-only."
        )
      }
      if let sourceDocID = spec.source?.document_id, sourceDocID != .null {
        throw ToolArgumentError(
          "Edit at index \(index): source only copies from historical revisions of the current document and does not accept 'document_id'."
        )
      }
      let insertedText = try resolveInsertedText(spec: spec, index: index)
      guard !spec.old_text.utf8.elementsEqual(insertedText.utf8) else {
        throw ToolArgumentError("Edit at index \(index) makes no change.")
      }

      let edit: Edit
      if spec.target == .selection {
        guard spec.occurrence == nil, spec.insert_at == nil else {
          throw ToolArgumentError(
            "Edit at index \(index): target 'selection' cannot be combined with occurrence or insert_at."
          )
        }
        guard canTargetSelection, let selStart, let selEnd, selStart < selEnd else {
          throw ToolArgumentError(
            "Edit at index \(index): target 'selection' requires a non-empty current selection.")
        }
        let selected = working.utf8.dropFirst(selStart).prefix(selEnd - selStart)
        guard selected.elementsEqual(spec.old_text.utf8) else {
          throw ToolArgumentError(
            "Edit at index \(index): old_text must match the entire current selection byte for byte."
          )
        }
        edit = Edit(offset: selStart, removed: spec.old_text, inserted: insertedText)
      } else if spec.old_text.isEmpty {
        let offset: Int
        switch spec.insert_at {
        case "start": offset = 0
        case "end": offset = working.utf8.count
        case "before_selection":
          guard let selStart else {
            throw ToolArgumentError(
              "Edit at index \(index): no current selection or caret position is available. Use insert_at 'start' or 'end', or provide old_text context."
            )
          }
          offset = selStart
        case "after_selection":
          guard let selEnd else {
            throw ToolArgumentError(
              "Edit at index \(index): no current selection or caret position is available. Use insert_at 'start' or 'end', or provide old_text context."
            )
          }
          offset = selEnd
        case nil:
          throw ToolArgumentError(
            "Edit at index \(index): insert_at is required when old_text is empty (start, end, before_selection, or after_selection)."
          )
        case let other?:
          throw ToolArgumentError("Edit at index \(index): unsupported insert_at '\(other)'.")
        }
        edit = Edit(offset: offset, removed: "", inserted: insertedText)
      } else {
        let offsets = HistorySearch.literalUTF8Offsets(of: spec.old_text, in: working)
        guard !offsets.isEmpty else {
          throw ToolArgumentError(
            "Edit at index \(index): old_text was not found in the current document.")
        }

        let offset: Int
        if let occ = spec.occurrence {
          guard occ >= 1 && occ <= offsets.count else {
            throw ToolArgumentError(
              "Edit at index \(index): occurrence \(occ) is out of range (1...\(offsets.count)).")
          }
          offset = offsets[occ - 1]
        } else if offsets.count == 1 {
          offset = offsets[0]
        } else {
          throw ToolArgumentError(
            "Edit at index \(index): old_text matched \(offsets.count) locations. Include more surrounding context or pass occurrence (1...\(offsets.count))."
          )
        }

        edit = Edit(offset: offset, removed: spec.old_text, inserted: insertedText)
      }

      working = try edit.apply(to: working)
      resolvedEdits.append(edit)

      // Keep tracked selection offsets on valid UTF-8 scalar boundaries across sequential edits.
      if let currentStart = selStart, let currentEnd = selEnd {
        let editStart = edit.offset
        let editOldEnd = edit.offset + edit.removed.utf8.count
        let editNewEnd = edit.offset + edit.inserted.utf8.count
        let delta = edit.inserted.utf8.count - edit.removed.utf8.count
        let nextStart = adjustOffset(
          currentStart, editStart: editStart, editOldEnd: editOldEnd,
          interiorTarget: editStart, delta: delta)
        let nextEnd = adjustOffset(
          currentEnd, editStart: editStart, editOldEnd: editOldEnd,
          interiorTarget: editNewEnd, delta: delta)
        if currentStart < currentEnd && edit.removed.isEmpty && editStart == currentStart {
          // Keep a leading insertion outside the selected span.
          selStart = editNewEnd
          selEnd = max(editNewEnd, nextEnd)
        } else {
          selStart = nextStart
          selEnd = max(nextStart, nextEnd)
        }
        if let updatedStart = selStart, let updatedEnd = selEnd, updatedStart >= updatedEnd {
          canTargetSelection = false
        }
      }
    }

    guard working.utf8.count != book.text.utf8.count || !working.utf8.elementsEqual(book.text.utf8)
    else {
      throw ToolArgumentError("The proposed edits produce no net change to the document.")
    }

    let verified = try resolvedEdits.reduce(book.text) { try $1.apply(to: $0) }
    guard verified.utf8.count == working.utf8.count && verified.utf8.elementsEqual(working.utf8)
    else {
      throw ToolArgumentError("Failed to verify proposed edits.")
    }

    let replaced = stagedProposal != nil
    stagedProposal = Proposal(base: book.head, edits: resolvedEdits)
    let diff = HistorySearch.diff(from: book.text, to: working)
    return .object([
      "status": .string("staged"),
      "replaced_previous_proposal": .bool(replaced),
      "base_revision_id": .string(book.head.uuidString),
      "edit_count": .int(resolvedEdits.count),
      "lines_added": .int(diff.linesAdded),
      "lines_removed": .int(diff.linesRemoved),
      "unified_diff": .string(diff.unified),
    ])
  }

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct ProposeRestoreArgs: Decodable {
    let revision_id: String
    let base_revision_id: String?
    let replace_existing: Bool?
  }

  private mutating func handleProposeRestoreRevision(_ data: Data) throws -> JSONValue {
    let args = try decodeArgs(ProposeRestoreArgs.self, from: data)
    try checkExistingProposal(replaceExisting: args.replace_existing ?? false)
    try validateBaseRevision(args.base_revision_id)
    let targetID = try parseUUID(args.revision_id, field: "revision_id")
    let targetText: String
    do { targetText = try book.content(at: targetID) } catch {
      throw ToolArgumentError("Revision '\(args.revision_id)' was not found.")
    }

    guard
      targetText.utf8.count != book.text.utf8.count
        || !targetText.utf8.elementsEqual(book.text.utf8)
    else {
      throw ToolArgumentError("Revision '\(args.revision_id)' is identical to the current document.")
    }

    let replaced = stagedProposal != nil
    let edit = Edit.between(book.text, targetText)
    stagedProposal = Proposal(base: book.head, edits: [edit])
    let diff = HistorySearch.diff(from: book.text, to: targetText)
    return .object([
      "status": .string("staged"),
      "replaced_previous_proposal": .bool(replaced),
      "base_revision_id": .string(book.head.uuidString),
      "restored_revision_id": .string(targetID.uuidString),
      "lines_added": .int(diff.linesAdded),
      "lines_removed": .int(diff.linesRemoved),
      "unified_diff": .string(diff.unified),
    ])
  }

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct ProposeRenameArgs: Decodable {
    let title: String
    let replace_existing: Bool?
  }

  private mutating func handleProposeRename(_ data: Data) throws -> JSONValue {
    let args = try decodeArgs(ProposeRenameArgs.self, from: data)
    if stagedRenameProposal != nil && !(args.replace_existing ?? false) {
      throw ToolArgumentError(
        "A rename proposal is already staged for this response. Pass replace_existing: true to intentionally replace it."
      )
    }
    let normalized = DocumentSummary.normalizedTitle(args.title)
    if let normalized, normalized.count > Self.maxProposedTitleCharacters {
      throw ToolArgumentError(
        "Proposed title is too long (\(normalized.count) characters; maximum is \(Self.maxProposedTitleCharacters))."
      )
    }
    if normalized == titleContext.customTitle {
      if let normalized {
        throw ToolArgumentError("The document is already titled '\(normalized)'.")
      }
      throw ToolArgumentError(
        "The document already uses an auto-derived title (\(titleContext.displayTitle)).")
    }

    let replaced = stagedRenameProposal != nil
    stagedRenameProposal = RenameProposal(title: normalized)
    let resultingDisplayTitle =
      normalized ?? DocumentSummary.derivedTitle(from: book.text) ?? "Untitled"
    return .object([
      "status": .string("staged"),
      "replaced_previous_proposal": .bool(replaced),
      "previous_title": .string(titleContext.displayTitle),
      "proposed_title": normalized.map(JSONValue.string) ?? .null,
      "resulting_display_title": .string(resultingDisplayTitle),
      "clears_custom_title": .bool(normalized == nil),
    ])
  }

  // MARK: - Helpers

  private struct ToolArgumentError: Error {
    let message: String
    init(_ message: String) { self.message = message }
  }

  private func checkExistingProposal(replaceExisting: Bool) throws {
    if stagedProposal != nil && !replaceExisting {
      throw ToolArgumentError(
        "A proposal is already staged for this response. Combine multiple changes into a single propose_edits call, or pass replace_existing: true to intentionally replace it."
      )
    }
  }

  private func resolveInsertedText(spec: ProposeEditsArgs.Spec, index: Int) throws -> String {
    switch (spec.new_text, spec.source) {
    case (let text?, nil):
      return text
    case (nil, let source?):
      return try extractSourceText(source, editIndex: index)
    case (_?, _?):
      throw ToolArgumentError(
        "Edit at index \(index): specify either new_text or source, not both.")
    case (nil, nil):
      throw ToolArgumentError(
        "Edit at index \(index): specify either new_text or source.")
    }
  }

  private func extractSourceText(_ source: ProposeEditsArgs.Source, editIndex: Int) throws -> String {
    let revID = try parseUUID(source.revision_id, field: "source.revision_id")
    let historicalText: String
    do { historicalText = try book.content(at: revID) } catch {
      throw ToolArgumentError(
        "Edit at index \(editIndex): source revision '\(source.revision_id)' was not found.")
    }

    let hasLines = source.start_line != nil || source.end_line != nil
    let hasBytes = source.utf8_start != nil || source.utf8_end != nil
    if hasLines && hasBytes {
      throw ToolArgumentError(
        "Edit at index \(editIndex): source cannot specify both line and UTF-8 byte ranges.")
    }

    if hasBytes {
      let bytes = Array(historicalText.utf8)
      let start = source.utf8_start ?? 0
      let end = source.utf8_end ?? bytes.count
      func isBoundary(_ i: Int) -> Bool { i == bytes.count || (bytes[i] & 0xC0) != 0x80 }
      guard start >= 0, end >= start, end <= bytes.count, isBoundary(start), isBoundary(end) else {
        throw ToolArgumentError(
          "Edit at index \(editIndex): invalid source UTF-8 range \(start)..<\(end) for \(bytes.count)-byte revision."
        )
      }
      return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    if hasLines {
      return try sliceExactLines(
        historicalText,
        startLine: source.start_line,
        endLine: source.end_line,
        editIndex: editIndex)
    }

    return historicalText
  }

  private func decodeArgs<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    do {
      return try JSONDecoder().decode(T.self, from: data)
    } catch {
      throw ToolArgumentError("Invalid tool arguments: \(error.localizedDescription)")
    }
  }

  private func parseUUID(_ value: String, field: String) throws -> UUID {
    guard let id = UUID(uuidString: value) else {
      throw ToolArgumentError("'\(field)' must be a valid UUID.")
    }
    return id
  }

  private func validateBaseRevision(_ baseRevisionID: String?) throws {
    guard let baseRevisionID, !baseRevisionID.isEmpty else { return }
    let parsed = try parseUUID(baseRevisionID, field: "base_revision_id")
    guard parsed == book.head else {
      throw ToolArgumentError(
        "Stale base_revision_id: current head is \(book.head.uuidString).")
    }
  }

  private enum DocumentIDRejectionScope {
    case currentRead
    case currentProposal
    case libraryList
    case librarySearch
  }

  // swift-format-ignore: AlwaysUseLowerCamelCase
  private struct UnexpectedDocumentIDArgs: Decodable {
    let document_id: JSONValue?
  }

  private func rejectUnexpectedDocumentID(
    in data: Data,
    toolName: String,
    scope: DocumentIDRejectionScope
  ) throws {
    let args = try decodeArgs(UnexpectedDocumentIDArgs.self, from: data)
    guard let rawDocumentID = args.document_id, rawDocumentID != .null else {
      return
    }
    switch scope {
    case .currentRead:
      throw ToolArgumentError(
        "'\(toolName)' only operates on the current document and does not accept 'document_id'. Use 'read_document' or 'search_documents' to inspect other active documents."
      )
    case .currentProposal:
      throw ToolArgumentError(
        "'\(toolName)' only applies to the current document and does not accept 'document_id'; other documents are read-only."
      )
    case .libraryList:
      throw ToolArgumentError(
        "'\(toolName)' lists all active documents and does not accept 'document_id'. Use 'read_document' to inspect a specific document."
      )
    case .librarySearch:
      throw ToolArgumentError(
        "'\(toolName)' searches all active documents and does not accept 'document_id'. Use 'search_document' to search the current document or 'read_document' to inspect a specific document."
      )
    }
  }

  private func requireLibrary() throws -> DocumentLibrary {
    guard let library else {
      throw ToolArgumentError("Document library is unavailable.")
    }
    return library
  }

  private func sliceText(
    _ text: String, startLine: Int?, endLine: Int?
  ) throws -> (text: String, totalLines: Int, startLine: Int?, endLine: Int?, sliced: Bool) {
    let lines = HistorySearch.splitLines(text)
    let total = lines.count
    guard startLine != nil || endLine != nil else {
      return (text, total, total > 0 ? 1 : nil, total > 0 ? total : nil, false)
    }
    guard total > 0 else {
      return ("", 0, nil, nil, true)
    }
    let start = max(1, startLine ?? 1)
    let end = min(total, endLine ?? total)
    guard start <= end else {
      throw ToolArgumentError("Invalid line range \(start)...\(end) for \(total)-line document.")
    }
    return (lines[(start - 1)..<end].joined(separator: "\n"), total, start, end, true)
  }

  private func sliceExactLines(
    _ text: String, startLine: Int?, endLine: Int?, editIndex: Int
  ) throws -> String {
    let lines = HistorySearch.splitLines(text)
    let total = lines.count
    guard total > 0 else {
      throw ToolArgumentError(
        "Edit at index \(editIndex): source revision is empty and has no lines to slice.")
    }
    let start = startLine ?? 1
    let end = endLine ?? total
    guard start >= 1, end <= total, start <= end else {
      throw ToolArgumentError(
        "Edit at index \(editIndex): invalid source line range \(start)...\(end) for \(total)-line revision."
      )
    }
    return lines[(start - 1)..<end].joined(separator: "\n")
  }

  private func adjustOffset(
    _ offset: Int, editStart: Int, editOldEnd: Int, interiorTarget: Int, delta: Int
  ) -> Int {
    if offset <= editStart { return offset }
    if offset >= editOldEnd { return offset + delta }
    return interiorTarget
  }

  private func revisionSnippet(_ revision: Revision) -> String {
    guard let first = revision.edits.first else { return "" }
    let removed = first.removed.replacingOccurrences(of: "\n", with: "↵")
    let inserted = first.inserted.replacingOccurrences(of: "\n", with: "↵")
    let raw: String
    if removed.isEmpty {
      raw = "+\(inserted)"
    } else if inserted.isEmpty {
      raw = "-\(removed)"
    } else {
      raw = "-\(removed) → +\(inserted)"
    }
    if raw.count <= 120 { return raw }
    return String(raw.prefix(117)) + "..."
  }

  private func encodeJSON(_ value: JSONValue) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(value),
      let text = String(data: data, encoding: .utf8)
    else {
      return "{\"error\":\"Failed to encode tool output.\"}"
    }
    return text
  }
}
