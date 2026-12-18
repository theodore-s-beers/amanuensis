import SwiftUI

@main
struct AmanuensisApp: App {
  @StateObject private var store = EditorStore()

  var body: some Scene {
    WindowGroup { Workspace(store: store) }
  }
}

@MainActor
final class EditorStore: ObservableObject {
  @Published private(set) var book = Notebook()
  @Published var error: String?
  @Published var locked = false

  private var database: NotebookDatabase?
  private var redoTrail: [UUID: UUID] = [:]
  private var preEditCursorUTF8: [UUID: Int] = [:]
  private var postEditCursorUTF8: [UUID: Int] = [:]

  var canUndo: Bool { book.current.parent != nil }
  var canRedo: Bool { !book.children.isEmpty }

  init(directory: URL = URL.applicationSupportDirectory) {
    let databaseURL = directory.appending(path: "notebook.sqlite")
    let legacyJSONURL = directory.appending(path: "notebook.json")
    do {
      let (database, loaded) = try NotebookDatabase.open(
        url: databaseURL, migratingLegacyJSON: legacyJSONURL)
      self.database = database
      book = loaded
    } catch {
      self.error = error.localizedDescription
      locked = true
    }
  }

  func close() {
    database = nil
  }

  @discardableResult
  func commit(
    _ edits: [Edit],
    base: UUID,
    origin: Origin,
    preEditCursorUTF8: Int? = nil,
    postEditCursorUTF8: Int? = nil
  ) -> Bool {
    let previousHead = book.head
    let ok = mutate { database, book in
      try database.commit(edits, base: base, origin: origin, in: &book)
    }
    if ok && book.head != previousHead {
      redoTrail[previousHead] = book.head
      if let preEditCursorUTF8 {
        self.preEditCursorUTF8[book.head] = preEditCursorUTF8
      }
      if let postEditCursorUTF8 {
        self.postEditCursorUTF8[book.head] = postEditCursorUTF8
      }
    }
    return ok
  }

  @discardableResult
  func checkout(_ id: UUID) -> Bool {
    mutate { database, book in
      try database.checkout(id, in: &book)
      return true
    }
  }

  func undo() -> NSRange? {
    guard let step = UndoGrouping.undoStep(in: book) else { return nil }
    guard checkout(step.target) else { return nil }
    for edge in step.traversedEdges {
      redoTrail[edge.parent] = edge.child
    }
    let offset = preEditCursorUTF8[step.firstRevisionID] ?? step.cursorUTF8Offset
    return offset.map {
      UndoGrouping.utf16CursorRange(forUTF8Offset: $0, in: book.text)
    }
  }

  func redo() -> NSRange? {
    guard let step = UndoGrouping.redoStep(in: book, preferredChild: redoTrail) else { return nil }
    guard checkout(step.target) else { return nil }
    for edge in step.traversedEdges {
      redoTrail[edge.parent] = edge.child
    }
    let offset = postEditCursorUTF8[step.target] ?? step.cursorUTF8Offset
    return offset.map {
      UndoGrouping.utf16CursorRange(forUTF8Offset: $0, in: book.text)
    }
  }

  @discardableResult
  func restore(_ id: UUID) -> Bool {
    let previousHead = book.head
    let ok = mutate { database, book in
      try database.restore(id, in: &book)
    }
    if ok && book.head != previousHead {
      redoTrail[previousHead] = book.head
    }
    return ok
  }

  @discardableResult
  func appendMessage(_ message: Message) -> Bool {
    mutate { database, book in
      try database.appendMessage(message, in: &book)
      return true
    }
  }

  @discardableResult
  func reset() -> Bool {
    guard !locked, let database else { return false }
    let previousHead = book.head
    var next = book
    do {
      try database.reset(in: &next)
      book = next
      redoTrail.removeAll()
      preEditCursorUTF8.removeAll()
      postEditCursorUTF8.removeAll()
      return true
    } catch {
      if next.head != previousHead {
        book = next
        redoTrail.removeAll()
        preEditCursorUTF8.removeAll()
        postEditCursorUTF8.removeAll()
      }
      self.error = error.localizedDescription
      return false
    }
  }

  private func mutate(_ change: (NotebookDatabase, inout Notebook) throws -> Bool) -> Bool {
    guard !locked, let database else { return false }
    do {
      var next = book
      if try change(database, &next) {
        book = next
      }
      return true
    } catch {
      self.error = error.localizedDescription
      return false
    }
  }
}
