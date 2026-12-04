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
  private let file = NotebookFile(
    url: URL.applicationSupportDirectory.appending(path: "notebook.json"))

  init() {
    do { book = try file.load() } catch {
      self.error = error.localizedDescription
      locked = true
    }
  }

  @discardableResult
  func update(_ change: (inout Notebook) throws -> Void) -> Bool {
    guard !locked else { return false }
    do {
      var next = book
      try change(&next)
      try file.save(next)
      book = next
      return true
    } catch {
      self.error = error.localizedDescription
      return false
    }
  }
}
