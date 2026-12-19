import SwiftUI

@main
struct AmanuensisApp: App {
  @StateObject private var store = EditorStore()

  init() {
    Theme.configureAppearance()
  }

  var body: some Scene {
    WindowGroup {
      Workspace(store: store)
        .tint(Theme.accent)
        .preferredColorScheme(.light)
    }
  }
}

@MainActor
final class EditorStore: ObservableObject {
  @Published private(set) var book = Notebook()
  @Published var error: String?
  @Published var locked = false
  @Published private(set) var assistantStatus: String?
  @Published private(set) var needsDataPurge = false
  @Published private(set) var conversationGeneration = 0

  private var database: NotebookDatabase?
  private var redoTrail: [UUID: UUID] = [:]
  private var preEditCursorUTF8: [UUID: Int] = [:]
  private var postEditCursorUTF8: [UUID: Int] = [:]
  private var activeRequest: Task<Void, Never>?
  private var activeRequestID: UUID?

  var canUndo: Bool { book.current.parent != nil }
  var canRedo: Bool { !book.children.isEmpty }
  var isSendingAssistantRequest: Bool { assistantStatus != nil }

  init(directory: URL = URL.applicationSupportDirectory) {
    let databaseURL = directory.appending(path: "notebook.sqlite")
    let legacyJSONURL = directory.appending(path: "notebook.json")
    do {
      let (database, loaded) = try NotebookDatabase.open(
        url: databaseURL, migratingLegacyJSON: legacyJSONURL)
      self.database = database
      book = loaded
      needsDataPurge = database.needsPurge
    } catch {
      self.error = error.localizedDescription
      locked = true
    }
  }

  func close() {
    abortActiveAssistantRequest()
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
  func sendAssistantMessage(
    prompt: String,
    selection: NSRange,
    provider: Provider,
    model: String,
    key: String,
    transport: @escaping AssistantClient.Transport = { try await URLSession.shared.data(for: $0) }
  ) -> Bool {
    guard !isSendingAssistantRequest else { return false }
    guard appendMessage(Message(fromWriter: true, text: prompt)) else { return false }
    let requestBook = book
    let generation = conversationGeneration
    let requestID = UUID()
    activeRequestID = requestID
    assistantStatus = AssistantClient.Progress.thinking.displayText
    activeRequest = Task { @MainActor [weak self] in
      defer {
        if let self, self.activeRequestID == requestID {
          self.activeRequest = nil
          self.activeRequestID = nil
          self.assistantStatus = nil
        }
      }
      do {
        let reply = try await AssistantClient(
          provider: provider, model: model, key: key, transport: transport
        ).reply(
          in: requestBook,
          selection: selection,
          onProgress: { [weak self] progress in
            Task { @MainActor in
              if let self, self.activeRequestID == requestID {
                self.assistantStatus = progress.displayText
              }
            }
          })
        try Task.checkCancellation()
        guard let self, self.conversationGeneration == generation else { return }
        self.appendMessage(reply)
      } catch {
        guard let self, self.conversationGeneration == generation else { return }
        if error is CancellationError || Task.isCancelled {
          self.appendMessage(Message(fromWriter: false, text: "Request canceled."))
        } else {
          self.error = error.localizedDescription
        }
      }
    }
    return true
  }

  func cancelAssistantRequest() {
    activeRequest?.cancel()
  }

  private func abortActiveAssistantRequest() {
    conversationGeneration += 1
    activeRequest?.cancel()
    activeRequest = nil
    activeRequestID = nil
    assistantStatus = nil
  }

  @discardableResult
  func clearConversation() -> Bool {
    guard !locked, let database else { return false }
    abortActiveAssistantRequest()
    var next = book
    do {
      try database.clearMessages(in: &next)
      book = next
      needsDataPurge = database.needsPurge
      return true
    } catch {
      if next.messages.isEmpty {
        book = next
      }
      needsDataPurge = database.needsPurge
      self.error = error.localizedDescription
      return false
    }
  }

  @discardableResult
  func finishPendingPurge() -> Bool {
    guard !locked, let database else { return false }
    do {
      try database.purgePendingDeletedData()
      needsDataPurge = database.needsPurge
      return true
    } catch {
      needsDataPurge = database.needsPurge
      self.error = error.localizedDescription
      return false
    }
  }

  @discardableResult
  func reset() -> Bool {
    guard !locked, let database else { return false }
    abortActiveAssistantRequest()
    let previousHead = book.head
    var next = book
    do {
      try database.reset(in: &next)
      book = next
      needsDataPurge = database.needsPurge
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
      needsDataPurge = database.needsPurge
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
