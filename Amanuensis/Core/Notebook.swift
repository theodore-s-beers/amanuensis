import Foundation

enum NotebookError: LocalizedError {
  case invalidRange, staleRevision, invalidHistory

  var errorDescription: String? {
    switch self {
    case .invalidRange: return "The replacement no longer matches the selected text."
    case .staleRevision: return "The document has changed. Prepare a fresh proposal."
    case .invalidHistory: return "The saved document history could not be read."
    }
  }
}

// All offsets are UTF-8 byte offsets at Unicode scalar boundaries.
struct Edit: Codable, Sendable, Equatable {
  let offset: Int
  let removed: String
  let inserted: String

  var inverse: Self { Self(offset: offset, removed: inserted, inserted: removed) }

  func apply(to bytes: inout [UInt8]) throws {
    guard offset >= 0, offset <= bytes.count, removed.utf8.count <= bytes.count - offset else {
      throw NotebookError.invalidRange
    }
    let end = offset + removed.utf8.count
    func boundary(_ i: Int) -> Bool { i == bytes.count || bytes[i] & 0xC0 != 0x80 }
    guard boundary(offset), boundary(end), bytes[offset..<end].elementsEqual(removed.utf8) else {
      throw NotebookError.invalidRange
    }
    bytes.replaceSubrange(offset..<end, with: inserted.utf8)
  }

  func apply(to text: String) throws -> String {
    var bytes = Array(text.utf8)
    try apply(to: &bytes)
    return String(decoding: bytes, as: UTF8.self)
  }

  static func between(_ old: String, _ new: String, preferredEndUTF8: Int? = nil) -> Self {
    let a = Array(old.unicodeScalars)
    let b = Array(new.unicodeScalars)
    var maxPrefix = 0
    while maxPrefix < min(a.count, b.count), a[maxPrefix] == b[maxPrefix] {
      maxPrefix += 1
    }
    var maxSuffix = 0
    while maxSuffix < min(a.count, b.count),
      a[a.count - 1 - maxSuffix] == b[b.count - 1 - maxSuffix]
    {
      maxSuffix += 1
    }

    let first: Int
    let lastA: Int
    let lastB: Int
    let minLen = min(a.count, b.count)
    if maxPrefix + maxSuffix > minLen {
      // Pure insertion or deletion inside repeated scalars: disambiguate using post-edit caret.
      let minFirst = minLen - maxSuffix
      let insertedScalars = max(0, b.count - a.count)
      let removedScalars = max(0, a.count - b.count)
      if let preferredEndUTF8 {
        var bytesSeen = 0
        var targetEndScalar = 0
        while targetEndScalar < b.count && bytesSeen < preferredEndUTF8 {
          bytesSeen += b[targetEndScalar].utf8.count
          targetEndScalar += 1
        }
        first = max(minFirst, min(maxPrefix, targetEndScalar - insertedScalars))
      } else {
        first = maxPrefix
      }
      lastA = first + removedScalars
      lastB = first + insertedScalars
    } else {
      first = maxPrefix
      lastA = a.count - maxSuffix
      lastB = b.count - maxSuffix
    }

    func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
      String(String.UnicodeScalarView(scalars))
    }
    return Self(
      offset: string(a[..<first]).utf8.count,
      removed: string(a[first..<lastA]), inserted: string(b[first..<lastB]))
  }
}

enum Origin: String, Codable, Sendable { case writer, assistant, restoration }

struct Revision: Identifiable, Codable, Sendable {
  let id: UUID
  let parent: UUID?
  let date: Date
  let origin: Origin
  let edits: [Edit]
}

struct Proposal: Codable, Sendable {
  let base: UUID
  let edits: [Edit]

  init(base: UUID, edits: [Edit]) {
    self.base = base
    self.edits = edits
  }

  init(base: UUID, edit: Edit) {
    self.base = base
    self.edits = [edit]
  }

  private enum CodingKeys: String, CodingKey { case base, edits, edit }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    base = try container.decode(UUID.self, forKey: .base)
    if let edits = try container.decodeIfPresent([Edit].self, forKey: .edits) {
      self.edits = edits
    } else {
      self.edits = [try container.decode(Edit.self, forKey: .edit)]
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(base, forKey: .base)
    try container.encode(edits, forKey: .edits)
  }
}

struct RenameProposal: Codable, Sendable, Equatable {
  /// Explicit title to set, or `nil` to clear the custom title and revert to auto-derived.
  let title: String?
}

struct Message: Identifiable, Codable, Sendable {
  var id = UUID()
  let fromWriter: Bool
  let text: String
  var proposal: Proposal?
  var renameProposal: RenameProposal? = nil
}

struct DocumentStats: Sendable, Equatable {
  static let empty = Self(words: 0, characters: 0)

  let words: Int
  let characters: Int

  init(words: Int, characters: Int) {
    self.words = words
    self.characters = characters
  }

  init(text: String) {
    guard !text.isEmpty else {
      self = .empty
      return
    }
    var wordCount = 0
    text.enumerateSubstrings(
      in: text.startIndex..<text.endIndex,
      options: [.byWords, .substringNotRequired]
    ) { _, _, _, _ in
      wordCount += 1
    }
    self.words = wordCount
    self.characters = text.count
  }

  var compactSummary: String {
    "\(words.formatted(.number)) w · \(characters.formatted(.number)) ch"
  }

  var shortSummary: String {
    "\(words.formatted(.number)) w"
  }

  var accessibilitySummary: String {
    let wordCount = words.formatted(.number)
    let charCount = characters.formatted(.number)
    let w = words == 1 ? "\(wordCount) word" : "\(wordCount) words"
    let c = characters == 1 ? "\(charCount) character" : "\(charCount) characters"
    return "\(w), \(c)"
  }
}

struct Notebook: Codable, Sendable {
  private(set) var revisions: [Revision]
  private(set) var head: UUID
  private(set) var text = ""
  var messages: [Message] = []

  init() {
    let root = Revision(id: UUID(), parent: nil, date: Date(), origin: .writer, edits: [])
    revisions = [root]
    head = root.id
  }

  init(revisions: [Revision], head: UUID, text: String, messages: [Message]) throws {
    self.revisions = revisions
    self.head = head
    self.text = text
    self.messages = messages

    var remainingChildren: [UUID: Int] = [:]
    for revision in revisions {
      if let parent = revision.parent {
        remainingChildren[parent, default: 0] += 1
      }
    }

    var knownIDs: Set<UUID> = []
    knownIDs.reserveCapacity(revisions.count)
    var activeText: [UUID: String] = [:]
    var headText: String?
    var sawRoot = false

    for revision in revisions {
      guard knownIDs.insert(revision.id).inserted else { throw NotebookError.invalidHistory }

      let currentText: String
      if let parent = revision.parent {
        guard let parentText = activeText[parent], !revision.edits.isEmpty else {
          throw NotebookError.invalidHistory
        }
        let nextText: String
        do {
          nextText = try revision.edits.reduce(parentText) { try $1.apply(to: $0) }
        } catch {
          throw NotebookError.invalidHistory
        }
        guard !Self.utf8Equal(nextText, parentText) else {
          throw NotebookError.invalidHistory
        }
        let remaining = (remainingChildren[parent] ?? 1) - 1
        if remaining == 0 {
          remainingChildren.removeValue(forKey: parent)
          activeText.removeValue(forKey: parent)
        } else {
          remainingChildren[parent] = remaining
        }
        currentText = nextText
      } else {
        guard !sawRoot, revision.edits.isEmpty else { throw NotebookError.invalidHistory }
        sawRoot = true
        currentText = ""
      }

      if revision.id == head {
        headText = currentText
      }
      if remainingChildren[revision.id] != nil {
        activeText[revision.id] = currentText
      }
    }

    guard let headText, Self.utf8Equal(headText, text) else {
      throw NotebookError.invalidHistory
    }
    for message in messages {
      if let proposal = message.proposal {
        guard knownIDs.contains(proposal.base), !proposal.edits.isEmpty else {
          throw NotebookError.invalidHistory
        }
      }
      if let renameProposal = message.renameProposal {
        guard !message.fromWriter else { throw NotebookError.invalidHistory }
        if let title = renameProposal.title {
          guard DocumentSummary.normalizedTitle(title) == title else {
            throw NotebookError.invalidHistory
          }
        }
      }
    }
  }

  var current: Revision { revisions.first { $0.id == head }! }
  var children: [Revision] { revisions.filter { $0.parent == head } }

  func content(at id: UUID) throws -> String {
    var path: [Revision] = []
    var next: UUID? = id
    for item in revisions.reversed() where item.id == next {
      path.append(item)
      next = item.parent
    }
    guard !path.isEmpty, next == nil else { throw NotebookError.invalidHistory }
    return try path.reversed().flatMap(\.edits).reduce("") { try $1.apply(to: $0) }
  }

  @discardableResult
  mutating func commit(
    _ edits: [Edit], base: UUID, origin: Origin, date: Date = Date()
  ) throws -> Revision? {
    guard base == head else { throw NotebookError.staleRevision }
    let result = try edits.reduce(text) { try $1.apply(to: $0) }
    guard !Self.utf8Equal(result, text) else { return nil }
    let revision = Revision(id: UUID(), parent: head, date: date, origin: origin, edits: edits)
    revisions.append(revision)
    head = revision.id
    text = result
    return revision
  }

  private static func utf8Equal(_ lhs: String, _ rhs: String) -> Bool {
    lhs.utf8.count == rhs.utf8.count && lhs.utf8.elementsEqual(rhs.utf8)
  }

  mutating func checkout(_ id: UUID) throws {
    text = try content(at: id)
    head = id
  }

  @discardableResult
  mutating func restore(_ id: UUID, date: Date = Date()) throws -> Revision? {
    try commit([.between(text, try content(at: id))], base: head, origin: .restoration, date: date)
  }
}
