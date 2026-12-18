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

  init() {
    let dbURL = URL.applicationSupportDirectory.appending(path: "notebook.sqlite")
    let legacyURL = URL.applicationSupportDirectory.appending(path: "notebook.json")
    do {
      let (database, loaded) = try NotebookDatabase.open(
        url: dbURL, migratingLegacyJSON: legacyURL)
      self.database = database
      book = loaded
    } catch {
      self.error = error.localizedDescription
      locked = true
    }
  }

  @discardableResult
  func commit(_ edits: [Edit], base: UUID, origin: Origin) -> Bool {
    mutate { database, book in
      try database.commit(edits, base: base, origin: origin, in: &book)
    }
  }

  @discardableResult
  func checkout(_ id: UUID) -> Bool {
    mutate { database, book in
      try database.checkout(id, in: &book)
      return true
    }
  }

  @discardableResult
  func restore(_ id: UUID) -> Bool {
    mutate { database, book in
      try database.restore(id, in: &book)
    }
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
      return true
    } catch {
      if next.head != previousHead {
        book = next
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
