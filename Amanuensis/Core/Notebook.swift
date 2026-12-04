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
struct Edit: Codable {
  let offset: Int
  let removed: String
  let inserted: String

  var inverse: Self { Self(offset: offset, removed: inserted, inserted: removed) }

  func apply(to text: String) throws -> String {
    let bytes = Array(text.utf8)
    guard offset >= 0, offset <= bytes.count, removed.utf8.count <= bytes.count - offset else {
      throw NotebookError.invalidRange
    }
    let end = offset + removed.utf8.count
    func boundary(_ i: Int) -> Bool { i == bytes.count || bytes[i] & 0xC0 != 0x80 }
    guard boundary(offset), boundary(end), bytes[offset..<end].elementsEqual(removed.utf8) else {
      throw NotebookError.invalidRange
    }
    var result = bytes
    result.replaceSubrange(offset..<end, with: inserted.utf8)
    return String(decoding: result, as: UTF8.self)
  }

  static func between(_ old: String, _ new: String) -> Self {
    let a = Array(old.unicodeScalars)
    let b = Array(new.unicodeScalars)
    var first = 0
    var lastA = a.count
    var lastB = b.count
    while first < min(lastA, lastB), a[first] == b[first] { first += 1 }
    while lastA > first, lastB > first, a[lastA - 1] == b[lastB - 1] {
      lastA -= 1
      lastB -= 1
    }
    func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
      String(String.UnicodeScalarView(scalars))
    }
    return Self(
      offset: string(a[..<first]).utf8.count,
      removed: string(a[first..<lastA]), inserted: string(b[first..<lastB]))
  }
}

enum Origin: String, Codable { case writer, assistant, restoration }

struct Revision: Identifiable, Codable {
  let id: UUID
  let parent: UUID?
  let date: Date
  let origin: Origin
  let edits: [Edit]
}

struct Proposal: Codable {
  let base: UUID
  let edit: Edit
}

struct Message: Identifiable, Codable {
  var id = UUID()
  let fromWriter: Bool
  let text: String
  var proposal: Proposal?
}

struct Notebook: Codable {
  private(set) var revisions: [Revision]
  private(set) var head: UUID
  private(set) var text = ""
  var messages: [Message] = []

  init() {
    let root = Revision(id: UUID(), parent: nil, date: Date(), origin: .writer, edits: [])
    revisions = [root]
    head = root.id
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

  mutating func commit(_ edits: [Edit], base: UUID, origin: Origin) throws {
    guard base == head else { throw NotebookError.staleRevision }
    let result = try edits.reduce(text) { try $1.apply(to: $0) }
    guard !result.utf8.elementsEqual(text.utf8) else { return }
    let revision = Revision(id: UUID(), parent: head, date: Date(), origin: origin, edits: edits)
    revisions.append(revision)
    head = revision.id
    text = result
  }

  mutating func checkout(_ id: UUID) throws {
    text = try content(at: id)
    head = id
  }

  mutating func restore(_ id: UUID) throws {
    try commit([.between(text, try content(at: id))], base: head, origin: .restoration)
  }
}

struct NotebookFile {
  let url: URL

  func load() throws -> Notebook {
    do {
      let book = try JSONDecoder().decode(Notebook.self, from: Data(contentsOf: url))
      guard try book.content(at: book.head).utf8.elementsEqual(book.text.utf8) else {
        throw NotebookError.invalidHistory
      }
      return book
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return Notebook()
    }
  }

  func save(_ book: Notebook) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(book).write(to: url, options: .atomic)
  }
}
