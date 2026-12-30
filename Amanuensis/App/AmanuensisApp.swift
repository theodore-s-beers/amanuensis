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
  @Published private(set) var book = Notebook() {
    didSet { refreshDocumentStatsIfNeeded() }
  }
  private(set) var documentStats = DocumentStats.empty
  @Published private(set) var activeDocumentID: UUID?
  @Published private(set) var activeDocumentSummary: DocumentSummary?
  @Published private(set) var activeDocuments: [DocumentSummary] = []
  @Published private(set) var trashedDocuments: [DocumentSummary] = []
  @Published var error: String?
  @Published var locked = false
  @Published private(set) var assistantStatus: String?
  @Published private(set) var needsDataPurge = false
  @Published private(set) var conversationGeneration = 0
  @Published private(set) var documentSwitchGeneration = 0

  private var database: NotebookDatabase?
  private var cachedStatsHead: UUID?
  private var redoTrail: [UUID: UUID] = [:]
  private var preEditCursorUTF8: [UUID: Int] = [:]
  private var postEditCursorUTF8: [UUID: Int] = [:]
  @Published private var unsentAssistantDrafts: [UUID: String] = [:]
  private var activeRequest: Task<Void, Never>?
  private var activeRequestID: UUID?

  var canUndo: Bool { book.current.parent != nil }
  var canRedo: Bool { !book.children.isEmpty }
  var isSendingAssistantRequest: Bool { assistantStatus != nil }

  var activeDocumentCustomTitle: String? {
    guard let summary = activeDocumentSummary, summary.id == activeDocumentID else { return nil }
    return summary.customTitle
  }
  var activeDocumentAutoTitle: String {
    DocumentSummary.derivedTitle(from: book.text) ?? "Untitled"
  }
  var activeDocumentDisplayTitle: String {
    DocumentSummary.normalizedTitle(activeDocumentCustomTitle)
      ?? activeDocumentAutoTitle
  }
  var isActiveDocumentPristineBlank: Bool {
    DocumentSummary.normalizedTitle(activeDocumentCustomTitle) == nil
      && book.text.isEmpty
      && book.revisions.count <= 1
      && book.messages.isEmpty
      && !(activeDocumentID.map(hasUnsentAssistantDraft(for:)) ?? false)
  }

  func unsentAssistantDraft(for documentID: UUID?) -> String {
    guard let documentID else { return "" }
    return unsentAssistantDrafts[documentID] ?? ""
  }

  func hasUnsentAssistantDraft(for documentID: UUID) -> Bool {
    !(unsentAssistantDrafts[documentID]?.isEmpty ?? true)
  }

  func setUnsentAssistantDraft(_ text: String, for documentID: UUID?) {
    guard let documentID else { return }
    if text.isEmpty {
      if unsentAssistantDrafts[documentID] != nil {
        unsentAssistantDrafts.removeValue(forKey: documentID)
      }
    } else {
      let exists =
        documentID == activeDocumentID
        || activeDocuments.contains(where: { $0.id == documentID })
        || trashedDocuments.contains(where: { $0.id == documentID })
      guard exists else { return }
      if unsentAssistantDrafts[documentID] != text {
        unsentAssistantDrafts[documentID] = text
      }
    }
  }

  init(directory: URL = URL.applicationSupportDirectory) {
    let databaseURL = directory.appending(path: "notebook.sqlite")
    let legacyJSONURL = directory.appending(path: "notebook.json")
    do {
      let (database, loaded) = try NotebookDatabase.open(
        url: databaseURL, migratingLegacyJSON: legacyJSONURL)
      self.database = database
      book = loaded
      refreshDocumentStatsIfNeeded()
      activeDocumentID = database.activeDocumentID
      needsDataPurge = database.needsPurge
      refreshLibrary()
    } catch {
      self.error = error.localizedDescription
      locked = true
    }
  }

  func close() {
    abortActiveAssistantRequest()
    database = nil
  }

  func refreshLibrary() {
    guard !locked, let database else { return }
    do {
      activeDocuments = try database.listDocuments(trashed: false)
      trashedDocuments = try database.listDocuments(trashed: true)
      if let activeDocumentID {
        activeDocumentSummary =
          activeDocuments.first { $0.id == activeDocumentID }
          ?? (try? database.documentSummary(for: activeDocumentID))
      } else {
        activeDocumentSummary = nil
      }
      needsDataPurge = database.needsPurge
      pruneUnsentAssistantDrafts()
    } catch {
      activeDocumentSummary = activeDocumentID.flatMap {
        try? database.documentSummary(for: $0)
      }
      self.error = error.localizedDescription
    }
  }

  private func pruneUnsentAssistantDrafts() {
    guard !unsentAssistantDrafts.isEmpty else { return }
    var survivingIDs = Set(activeDocuments.map(\.id))
    survivingIDs.formUnion(trashedDocuments.map(\.id))
    if let activeDocumentID {
      survivingIDs.insert(activeDocumentID)
    }
    let filtered = unsentAssistantDrafts.filter { survivingIDs.contains($0.key) }
    if filtered.count != unsentAssistantDrafts.count {
      unsentAssistantDrafts = filtered
    }
  }

  func refreshActiveDocumentSummary() {
    guard !locked, let database, let activeDocumentID else { return }
    do {
      let updated = try database.documentSummary(for: activeDocumentID)
      activeDocumentSummary = updated
      if let index = activeDocuments.firstIndex(where: { $0.id == activeDocumentID }) {
        activeDocuments[index] = updated
        activeDocuments.sort {
          if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
          return $0.createdAt > $1.createdAt
        }
      }
      needsDataPurge = database.needsPurge
    } catch {
      self.error = error.localizedDescription
    }
  }

  func refreshLibraryPurgingExpiredTrash(now: Date = Date()) {
    guard !locked, let database else { return }
    _ = try? database.purgeExpiredTrash(now: now)
    refreshLibrary()
  }

  func searchActiveDocumentIDs(query: String) -> Set<UUID>? {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard !locked, let database else { return [] }
    do {
      return try database.searchActiveDocumentIDs(query: trimmed)
    } catch {
      self.error = error.localizedDescription
      return []
    }
  }

  @discardableResult
  func createNewDocument() -> Bool {
    guard !locked, let database else { return false }
    guard !isActiveDocumentPristineBlank else { return false }
    let cancellation =
      activeRequest != nil
      ? Message(fromWriter: false, text: AssistantClient.requestCanceledText)
      : nil
    do {
      let (docID, fresh) = try database.createDocument(
        title: nil, activate: true, cancellationMessage: cancellation)
      abortActiveAssistantRequest()
      book = fresh
      activeDocumentID = docID
      resetPerDocumentEditorState()
      refreshLibrary()
      return true
    } catch {
      self.error = error.localizedDescription
      return false
    }
  }

  @discardableResult
  func openDocument(_ id: UUID) -> Bool {
    guard !locked, let database else { return false }
    if id == activeDocumentID { return true }
    let cancellation =
      activeRequest != nil
      ? Message(fromWriter: false, text: AssistantClient.requestCanceledText)
      : nil
    let discardPristinePrevious =
      activeDocumentID.map { !hasUnsentAssistantDraft(for: $0) } ?? true
    do {
      let loaded = try database.openDocument(
        id,
        cancellationMessage: cancellation,
        discardPristinePrevious: discardPristinePrevious)
      abortActiveAssistantRequest()
      book = loaded
      activeDocumentID = id
      resetPerDocumentEditorState()
      refreshLibrary()
      return true
    } catch {
      self.error = error.localizedDescription
      return false
    }
  }

  @discardableResult
  func renameDocument(_ id: UUID, title: String?) -> Bool {
    guard !locked, let database else { return false }
    do {
      try database.renameDocument(id, title: title)
      refreshLibrary()
      return true
    } catch {
      self.error = error.localizedDescription
      return false
    }
  }

  @discardableResult
  func applyRenameProposal(_ proposal: RenameProposal, messageID: UUID) -> Bool {
    guard !locked, let activeDocumentID else { return false }
    guard book.messages.contains(where: { $0.id == messageID && $0.renameProposal == proposal })
    else {
      return false
    }
    return renameDocument(activeDocumentID, title: proposal.title)
  }

  @discardableResult
  func moveDocumentToTrash(_ id: UUID) -> Bool {
    guard !locked, let database else { return false }
    let trashingActive = (id == activeDocumentID)
    let cancellation =
      (trashingActive && activeRequest != nil)
      ? Message(fromWriter: false, text: AssistantClient.requestCanceledText)
      : nil
    do {
      let switched = try database.trashDocument(id, cancellationMessage: cancellation)
      if let switched {
        abortActiveAssistantRequest()
        book = switched.activeBook
        activeDocumentID = switched.activeID
        resetPerDocumentEditorState()
      }
      refreshLibrary()
      return true
    } catch {
      self.error = error.localizedDescription
      return false
    }
  }

  @discardableResult
  func restoreDocumentFromTrash(_ id: UUID) -> Bool {
    guard !locked, let database else { return false }
    do {
      try database.restoreDocumentFromTrash(id)
      refreshLibrary()
      return true
    } catch {
      self.error = error.localizedDescription
      return false
    }
  }

  @discardableResult
  func permanentlyDeleteTrashedDocument(_ id: UUID) -> Bool {
    guard !locked, let database else { return false }
    do {
      try database.permanentlyDeleteTrashedDocument(id)
      needsDataPurge = database.needsPurge
      refreshLibrary()
      return true
    } catch {
      needsDataPurge = database.needsPurge
      refreshLibrary()
      self.error = error.localizedDescription
      return false
    }
  }

  @discardableResult
  func emptyTrash(documentIDs: [UUID]? = nil) -> Bool {
    guard !locked, let database else { return false }
    do {
      _ = try database.emptyTrash(documentIDs: documentIDs)
      needsDataPurge = database.needsPurge
      refreshLibrary()
      return true
    } catch {
      needsDataPurge = database.needsPurge
      refreshLibrary()
      self.error = error.localizedDescription
      return false
    }
  }

  func purgeExpiredTrashIfNeeded(now: Date = Date()) {
    guard !locked, let database else { return }
    do {
      let purged = try database.purgeExpiredTrash(now: now)
      needsDataPurge = database.needsPurge
      if purged > 0 {
        refreshLibrary()
      }
    } catch {
      needsDataPurge = database.needsPurge
      refreshLibrary()
    }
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
    selection: NSRange?,
    provider: Provider,
    model: String,
    key: String,
    hasConsent: @escaping AssistantClient.ConsentCheck = { AssistantConsent.allows($0) },
    transport: @escaping AssistantClient.Transport = { try await URLSession.shared.data(for: $0) }
  ) -> Bool {
    guard !isSendingAssistantRequest, hasConsent(provider) else { return false }
    guard appendMessage(Message(fromWriter: true, text: prompt)) else { return false }
    let requestBook = book
    let requestCustomTitle = activeDocumentCustomTitle
    let targetDocumentID = activeDocumentID
    let generation = conversationGeneration
    let library = makeAssistantDocumentLibrary(
      currentDocumentID: targetDocumentID,
      expectedGeneration: generation)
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
          provider: provider, model: model, key: key, hasConsent: hasConsent, transport: transport
        ).reply(
          in: requestBook,
          selection: selection,
          customTitle: requestCustomTitle,
          library: library,
          onProgress: { [weak self] progress in
            Task { @MainActor in
              if let self, self.activeRequestID == requestID {
                self.assistantStatus = progress.displayText
              }
            }
          })
        try Task.checkCancellation()
        guard
          let self,
          self.conversationGeneration == generation,
          self.activeDocumentID == targetDocumentID
        else { return }
        self.appendMessage(reply)
      } catch {
        guard
          let self,
          self.conversationGeneration == generation,
          self.activeDocumentID == targetDocumentID
        else { return }
        if error is CancellationError || Task.isCancelled {
          self.appendMessage(Message(fromWriter: false, text: AssistantClient.requestCanceledText))
        } else {
          self.error = error.localizedDescription
        }
      }
    }
    return true
  }

  private func assistantLibraryDatabase(
    expectedDocumentID: UUID?,
    expectedGeneration: Int
  ) -> NotebookDatabase? {
    guard
      !locked,
      let database,
      conversationGeneration == expectedGeneration,
      activeDocumentID == expectedDocumentID
    else {
      return nil
    }
    return database
  }

  private func makeAssistantDocumentLibrary(
    currentDocumentID: UUID?,
    expectedGeneration: Int
  ) -> DocumentLibrary {
    DocumentLibrary.batched(
      currentDocumentID: currentDocumentID,
      listSummaries: { [weak self] limit, offset in
        try Task.checkCancellation()
        return try await MainActor.run {
          guard
            let self,
            let database = self.assistantLibraryDatabase(
              expectedDocumentID: currentDocumentID, expectedGeneration: expectedGeneration)
          else {
            throw AssistantClient.Failure(message: "Document library is no longer available.")
          }
          return try database.activeLibraryDocumentSummaries(limit: limit, offset: offset)
        }
      },
      loadDocumentIDs: { [weak self] in
        try Task.checkCancellation()
        return try await MainActor.run {
          guard
            let self,
            let database = self.assistantLibraryDatabase(
              expectedDocumentID: currentDocumentID, expectedGeneration: expectedGeneration)
          else {
            throw AssistantClient.Failure(message: "Document library is no longer available.")
          }
          return try database.activeLibraryDocumentIDs()
        }
      },
      loadDocuments: { [weak self] ids in
        try Task.checkCancellation()
        return try await MainActor.run {
          guard
            let self,
            let database = self.assistantLibraryDatabase(
              expectedDocumentID: currentDocumentID, expectedGeneration: expectedGeneration)
          else {
            throw AssistantClient.Failure(message: "Document library is no longer available.")
          }
          return try database.activeLibraryDocuments(ids: ids)
        }
      },
      loadDocument: { [weak self] documentID in
        try Task.checkCancellation()
        return try await MainActor.run {
          guard
            let self,
            let database = self.assistantLibraryDatabase(
              expectedDocumentID: currentDocumentID, expectedGeneration: expectedGeneration)
          else {
            throw AssistantClient.Failure(message: "Document library is no longer available.")
          }
          return try database.activeLibraryDocument(id: documentID)
        }
      })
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

  private func resetPerDocumentEditorState() {
    redoTrail.removeAll()
    preEditCursorUTF8.removeAll()
    postEditCursorUTF8.removeAll()
    documentSwitchGeneration += 1
  }

  @discardableResult
  func clearConversation(for expectedDocumentID: UUID? = nil) -> Bool {
    guard !locked, let database else { return false }
    if let expectedDocumentID, expectedDocumentID != activeDocumentID {
      return false
    }
    abortActiveAssistantRequest()
    var next = book
    do {
      try database.clearMessages(in: &next)
      book = next
      needsDataPurge = database.needsPurge
      refreshLibrary()
      return true
    } catch {
      if next.messages.isEmpty {
        book = next
      }
      needsDataPurge = database.needsPurge
      refreshLibrary()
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
      activeDocumentID = database.activeDocumentID
      needsDataPurge = database.needsPurge
      resetPerDocumentEditorState()
      refreshLibrary()
      return true
    } catch {
      if next.head != previousHead {
        book = next
        activeDocumentID = database.activeDocumentID
        resetPerDocumentEditorState()
      }
      needsDataPurge = database.needsPurge
      refreshLibrary()
      self.error = error.localizedDescription
      return false
    }
  }

  private func refreshDocumentStatsIfNeeded() {
    guard book.head != cachedStatsHead else { return }
    cachedStatsHead = book.head
    documentStats = DocumentStats(text: book.text)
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
