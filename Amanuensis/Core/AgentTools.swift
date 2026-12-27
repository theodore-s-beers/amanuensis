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

struct AgentToolRunner: Sendable {
  static let maxProposedTitleCharacters = 200

  let book: Notebook
  let selection: NSRange
  let titleContext: DocumentTitleContext
  private(set) var stagedProposal: Proposal?
  private(set) var stagedRenameProposal: RenameProposal?

  private let branchIDs: Set<UUID>
  private let childCounts: [UUID: Int]

  init(book: Notebook, selection: NSRange, customTitle: String? = nil) {
    self.book = book
    self.selection = selection
    self.titleContext = DocumentTitleContext(customTitle: customTitle, documentText: book.text)
    self.branchIDs = HistorySearch.currentBranchIDs(in: book)
    self.childCounts = HistorySearch.childCounts(in: book)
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
      name: "get_selection",
      description:
        "Retrieve the user's current text selection and UTF-8 byte offsets in the current document.",
      parameters: .object([
        "type": .string("object"),
        "properties": .object([:]),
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

  mutating func execute(name: String, argumentsJSON: String) -> String {
    do {
      let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
      let normalized = (trimmed.isEmpty || trimmed == "null") ? "{}" : trimmed
      let data = Data(normalized.utf8)
      let payload: JSONValue
      switch name {
      case "get_document":
        payload = try handleGetDocument(data)
      case "get_selection":
        payload = handleGetSelection()
      case "list_revisions":
        payload = try handleListRevisions(data)
      case "get_revision":
        payload = try handleGetRevision(data)
      case "diff_revisions":
        payload = try handleDiffRevisions(data)
      case "search_history":
        payload = try handleSearchHistory(data)
      case "propose_edits":
        payload = try handleProposeEdits(data)
      case "propose_restore_revision":
        payload = try handleProposeRestoreRevision(data)
      case "propose_rename":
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

  private func handleGetSelection() -> JSONValue {
    let resolved = resolveSelectionUTF8(in: book.text)
    return .object([
      "revision_id": .string(book.head.uuidString),
      "text": .string(resolved.text),
      "utf8_start": .int(resolved.start),
      "utf8_end": .int(resolved.end),
      "is_empty": .bool(resolved.start == resolved.end),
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
      let revision_id: String
      let start_line: Int?
      let end_line: Int?
      let utf8_start: Int?
      let utf8_end: Int?
    }

    struct Spec: Decodable {
      let old_text: String
      let new_text: String?
      let source: Source?
      let occurrence: Int?
      let insert_at: String?
    }

    let base_revision_id: String?
    let replace_existing: Bool?
    let edits: [Spec]
  }

  private mutating func handleProposeEdits(_ data: Data) throws -> JSONValue {
    let args = try decodeArgs(ProposeEditsArgs.self, from: data)
    try checkExistingProposal(replaceExisting: args.replace_existing ?? false)
    try validateBaseRevision(args.base_revision_id)
    guard !args.edits.isEmpty else {
      throw ToolArgumentError("edits must contain at least one edit.")
    }

    var working = book.text
    let initialSelection = resolveSelectionUTF8(in: book.text)
    var selStart = initialSelection.start
    var selEnd = initialSelection.end
    var resolvedEdits: [Edit] = []
    resolvedEdits.reserveCapacity(args.edits.count)

    for (index, spec) in args.edits.enumerated() {
      let insertedText = try resolveInsertedText(spec: spec, index: index)

      let edit: Edit
      if spec.old_text.isEmpty {
        guard !insertedText.isEmpty else {
          throw ToolArgumentError("Edit at index \(index) makes no change.")
        }
        let offset: Int
        switch spec.insert_at {
        case "start": offset = 0
        case "end": offset = working.utf8.count
        case "before_selection": offset = selStart
        case "after_selection": offset = selEnd
        case nil:
          throw ToolArgumentError(
            "Edit at index \(index): insert_at is required when old_text is empty (start, end, before_selection, or after_selection)."
          )
        case let other?:
          throw ToolArgumentError("Edit at index \(index): unsupported insert_at '\(other)'.")
        }
        edit = Edit(offset: offset, removed: "", inserted: insertedText)
      } else {
        guard
          spec.old_text.utf8.count != insertedText.utf8.count
            || !spec.old_text.utf8.elementsEqual(insertedText.utf8)
        else {
          throw ToolArgumentError("Edit at index \(index) makes no change.")
        }

        let offsets = literalUTF8Offsets(of: spec.old_text, in: working)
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
      let editStart = edit.offset
      let editOldEnd = edit.offset + edit.removed.utf8.count
      let editNewEnd = edit.offset + edit.inserted.utf8.count
      let delta = edit.inserted.utf8.count - edit.removed.utf8.count
      selStart = adjustOffset(
        selStart, editStart: editStart, editOldEnd: editOldEnd,
        interiorTarget: editStart, delta: delta)
      selEnd = adjustOffset(
        selEnd, editStart: editStart, editOldEnd: editOldEnd,
        interiorTarget: editNewEnd, delta: delta)
      if selEnd < selStart { selEnd = selStart }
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

  private func resolveSelectionUTF8(in text: String) -> (start: Int, end: Int, text: String) {
    guard let range = Range(selection, in: text) else {
      return (0, 0, "")
    }
    let start = text.utf8.distance(from: text.startIndex, to: range.lowerBound)
    let end = text.utf8.distance(from: text.startIndex, to: range.upperBound)
    return (start, end, String(text[range]))
  }

  private func sliceText(
    _ text: String, startLine: Int?, endLine: Int?
  ) throws -> (text: String, totalLines: Int, sliced: Bool) {
    let lines = HistorySearch.splitLines(text)
    let total = lines.count
    guard startLine != nil || endLine != nil else {
      return (text, total, false)
    }
    guard total > 0 else {
      return ("", 0, true)
    }
    let start = max(1, startLine ?? 1)
    let end = min(total, endLine ?? total)
    guard start <= end else {
      throw ToolArgumentError("Invalid line range \(start)...\(end) for \(total)-line document.")
    }
    return (lines[(start - 1)..<end].joined(separator: "\n"), total, true)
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

  private func literalUTF8Offsets(of needle: String, in haystack: String) -> [Int] {
    let hay = Array(haystack.utf8)
    let ndl = Array(needle.utf8)
    guard !ndl.isEmpty, ndl.count <= hay.count else { return [] }
    func isBoundary(_ i: Int) -> Bool { i == hay.count || (hay[i] & 0xC0) != 0x80 }

    var offsets: [Int] = []
    var i = 0
    let limit = hay.count - ndl.count
    while i <= limit {
      if isBoundary(i), isBoundary(i + ndl.count), hay[i..<(i + ndl.count)].elementsEqual(ndl) {
        offsets.append(i)
      }
      i += 1
    }
    return offsets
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
