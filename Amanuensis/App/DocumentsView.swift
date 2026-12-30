import SwiftUI

struct DocumentsView: View {
  @Environment(\.dismiss) private var dismiss
  @ObservedObject var store: EditorStore
  @AppStorage("provider") private var provider = Provider.openAI.rawValue

  @State private var searchQuery = ""
  @State private var searchMatchIDs: Set<UUID>?
  @State private var showingSettings = false
  @State private var renamingDocument: DocumentSummary?
  @State private var renameText = ""

  private var trimmedQuery: String {
    searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var isSearching: Bool { !trimmedQuery.isEmpty }

  private struct ActiveDocumentSnapshot: Equatable {
    let documentID: UUID?
    let head: UUID
    let messageCount: Int
  }

  private var activeDocumentSnapshot: ActiveDocumentSnapshot {
    ActiveDocumentSnapshot(
      documentID: store.activeDocumentID,
      head: store.book.head,
      messageCount: store.book.messages.count)
  }

  private var displayedDocuments: [DocumentSummary] {
    guard let searchMatchIDs else { return store.activeDocuments }
    return store.activeDocuments.filter { searchMatchIDs.contains($0.id) }
  }

  var body: some View {
    NavigationStack {
      List {
        if displayedDocuments.isEmpty {
          if isSearching {
            ContentUnavailableView.search(text: trimmedQuery)
              .listRowBackground(Color.clear)
              .listRowSeparator(.hidden)
          } else {
            ContentUnavailableView(
              "No documents",
              systemImage: "doc.text",
              description: Text("Create a new document from the workspace.")
            )
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
          }
        } else {
          Section {
            ForEach(displayedDocuments) { doc in
              documentRow(doc)
                .listRowBackground(Theme.surface)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                  Button(role: .destructive) {
                    store.moveDocumentToTrash(doc.id)
                  } label: {
                    Label("Trash", systemImage: "trash")
                  }
                  Button {
                    beginRename(doc)
                  } label: {
                    Label("Rename", systemImage: "pencil")
                  }
                  .tint(Theme.accent)
                }
                .contextMenu {
                  Button("Rename", systemImage: "pencil") {
                    beginRename(doc)
                  }
                  Button("Move to Trash", systemImage: "trash", role: .destructive) {
                    store.moveDocumentToTrash(doc.id)
                  }
                }
            }
          }
        }

        if !isSearching && (!store.trashedDocuments.isEmpty || store.needsDataPurge) {
          Section {
            if !store.trashedDocuments.isEmpty {
              NavigationLink {
                TrashView(store: store)
              } label: {
                HStack {
                  Label("Trash", systemImage: "trash")
                    .foregroundStyle(Theme.primaryText)
                  Spacer()
                  Text("\(store.trashedDocuments.count)")
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText)
                }
              }
              .listRowBackground(Theme.surface)
            }
            if store.needsDataPurge && store.trashedDocuments.isEmpty {
              Button {
                store.finishPendingPurge()
              } label: {
                Label("Finish purging deleted data", systemImage: "eraser")
                  .foregroundStyle(Theme.accent)
              }
              .listRowBackground(Theme.surface)
            }
          }
        }
      }
      .listStyle(.insetGrouped)
      .scrollContentBackground(.hidden)
      .background(Theme.background.ignoresSafeArea())
      .solarizedNavigationBar(title: "Documents")
      .searchable(
        text: $searchQuery,
        placement: .navigationBarDrawer(displayMode: .always),
        prompt: "Search documents"
      )
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button {
            showingSettings = true
          } label: {
            Image(systemName: "gearshape")
              .accessibilityLabel("Assistant settings")
          }
          .tint(Theme.navBarTint)
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button("Done") { dismiss() }
            .tint(Theme.navBarTint)
        }
      }
      .sheet(isPresented: $showingSettings) {
        SettingsView(
          provider: Provider(rawValue: provider) ?? .openAI,
          cancelRequest: store.cancelAssistantRequest)
      }
      .alert(
        "Rename document",
        isPresented: Binding(
          get: { renamingDocument != nil },
          set: { if !$0 { renamingDocument = nil } })
      ) {
        TextField(renamingDocument?.autoTitle ?? "Untitled", text: $renameText)
        Button("Cancel", role: .cancel) {
          renamingDocument = nil
        }
        Button("Save") {
          if let doc = renamingDocument {
            store.renameDocument(doc.id, title: renameText)
          }
          renamingDocument = nil
        }
      } message: {
        Text("Leave blank to derive the title from the document.")
      }
      .onAppear {
        store.refreshLibraryPurgingExpiredTrash()
        updateSearchMatches()
      }
      .onChange(of: searchQuery) { _, _ in
        updateSearchMatches()
      }
      .onChange(of: store.activeDocuments) { _, docs in
        if let renaming = renamingDocument, !docs.contains(where: { $0.id == renaming.id }) {
          renamingDocument = nil
        }
        updateSearchMatches()
      }
      .onChange(of: activeDocumentSnapshot) { oldValue, newValue in
        if oldValue.documentID == newValue.documentID {
          store.refreshActiveDocumentSummary()
        }
      }
    }
    .alert(
      "Amanuensis",
      isPresented: Binding(
        get: { store.error != nil },
        set: { if !$0 { store.error = nil } })
    ) {
      Button("OK") { store.error = nil }
    } message: {
      Text(store.error ?? "")
    }
    .solarizedSheet()
  }

  private func documentRow(_ doc: DocumentSummary) -> some View {
    let isCurrent = doc.id == store.activeDocumentID
    return Button {
      if store.openDocument(doc.id) {
        dismiss()
      }
    } label: {
      HStack(alignment: .top, spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          Text(doc.displayTitle)
            .font(.body.weight(.medium))
            .foregroundStyle(Theme.primaryText)
            .lineLimit(1)

          if !doc.subtitlePreview.isEmpty {
            Text(doc.subtitlePreview)
              .font(.subheadline)
              .foregroundStyle(Theme.secondaryText)
              .lineLimit(2)
          }

          Text(metadataLine(for: doc))
            .font(.caption)
            .foregroundStyle(Theme.tertiaryText)
            .lineLimit(1)
        }
        Spacer(minLength: 0)
        if isCurrent {
          Image(systemName: "checkmark")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.accent)
            .padding(.top, 2)
            .accessibilityLabel("Current document")
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func metadataLine(for doc: DocumentSummary) -> String {
    var parts: [String] = [
      doc.updatedAt.formatted(date: .abbreviated, time: .shortened)
    ]
    if doc.revisionCount > 1 {
      parts.append(
        doc.revisionCount == 1 ? "1 revision" : "\(doc.revisionCount) revisions")
    }
    if doc.messageCount > 0 {
      parts.append(
        doc.messageCount == 1 ? "1 message" : "\(doc.messageCount) messages")
    }
    return parts.joined(separator: " · ")
  }

  private func beginRename(_ doc: DocumentSummary) {
    renameText = doc.customTitle ?? ""
    renamingDocument = doc
  }

  private func updateSearchMatches() {
    searchMatchIDs = store.searchActiveDocumentIDs(query: searchQuery)
  }
}

struct TrashView: View {
  @ObservedObject var store: EditorStore

  @State private var selectedDocument: DocumentSummary?
  @State private var deletingDocument: DocumentSummary?
  @State private var emptyTrashTargetIDs: [UUID]?

  var body: some View {
    List {
      if store.trashedDocuments.isEmpty {
        ContentUnavailableView(
          "Trash is empty",
          systemImage: "trash",
          description: Text(
            "Documents moved to Trash are permanently deleted after \(NotebookDatabase.trashRetentionDays) days."
          )
        )
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
      } else {
        Section {
          ForEach(store.trashedDocuments) { doc in
            trashedRow(doc)
              .listRowBackground(Theme.surface)
              .swipeActions(edge: .leading, allowsFullSwipe: true) {
                Button {
                  store.restoreDocumentFromTrash(doc.id)
                } label: {
                  Label("Restore", systemImage: "arrow.uturn.backward")
                }
                .tint(Theme.green)
              }
              .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) {
                  deletingDocument = doc
                } label: {
                  Label("Delete", systemImage: "trash.slash")
                }
              }
              .contextMenu {
                Button("Restore", systemImage: "arrow.uturn.backward") {
                  store.restoreDocumentFromTrash(doc.id)
                }
                Button("Delete permanently", systemImage: "trash.slash", role: .destructive) {
                  deletingDocument = doc
                }
              }
          }
        } footer: {
          Text(
            "Documents in Trash are permanently deleted after \(NotebookDatabase.trashRetentionDays) days."
          )
          .foregroundStyle(Theme.secondaryText)
        }
      }

      if store.needsDataPurge {
        Section {
          Button {
            store.finishPendingPurge()
          } label: {
            Label("Finish purging deleted data", systemImage: "eraser")
              .foregroundStyle(Theme.accent)
          }
          .listRowBackground(Theme.surface)
        }
      }
    }
    .listStyle(.insetGrouped)
    .scrollContentBackground(.hidden)
    .background(Theme.background.ignoresSafeArea())
    .solarizedNavigationBar(title: "Trash")
    .toolbar {
      if !store.trashedDocuments.isEmpty {
        ToolbarItem(placement: .topBarTrailing) {
          Button("Empty Trash", role: .destructive) {
            emptyTrashTargetIDs = store.trashedDocuments.map(\.id)
          }
          .foregroundStyle(Theme.navBarTint)
        }
      }
    }
    .confirmationDialog(
      selectedDocument?.displayTitle ?? "Trashed document",
      isPresented: Binding(
        get: { selectedDocument != nil },
        set: { if !$0 { selectedDocument = nil } }),
      titleVisibility: .visible
    ) {
      if let doc = selectedDocument {
        Button("Restore") {
          store.restoreDocumentFromTrash(doc.id)
          selectedDocument = nil
        }
        Button("Delete permanently", role: .destructive) {
          store.permanentlyDeleteTrashedDocument(doc.id)
          selectedDocument = nil
        }
      }
    } message: {
      Text(
        "Restore this document to your library, or permanently delete every revision and assistant message. Permanent deletion cannot be undone."
      )
    }
    .confirmationDialog(
      "Permanently delete “\(deletingDocument?.displayTitle ?? "this document")”?",
      isPresented: Binding(
        get: { deletingDocument != nil },
        set: { if !$0 { deletingDocument = nil } }),
      titleVisibility: .visible
    ) {
      Button("Delete permanently", role: .destructive) {
        if let doc = deletingDocument {
          store.permanentlyDeleteTrashedDocument(doc.id)
        }
        deletingDocument = nil
      }
    } message: {
      Text("Every revision and assistant message for this document will be permanently removed.")
    }
    .confirmationDialog(
      emptyTrashTitle,
      isPresented: Binding(
        get: { emptyTrashTargetIDs != nil },
        set: { if !$0 { emptyTrashTargetIDs = nil } }),
      titleVisibility: .visible
    ) {
      Button("Empty Trash", role: .destructive) {
        if let targetIDs = emptyTrashTargetIDs {
          store.emptyTrash(documentIDs: targetIDs)
        }
        emptyTrashTargetIDs = nil
      }
    } message: {
      Text("Every revision and assistant message in Trash will be permanently removed.")
    }
    .onChange(of: store.trashedDocuments.map(\.id)) { _, ids in
      let idSet = Set(ids)
      if let doc = selectedDocument, !idSet.contains(doc.id) {
        selectedDocument = nil
      }
      if let doc = deletingDocument, !idSet.contains(doc.id) {
        deletingDocument = nil
      }
      if let targets = emptyTrashTargetIDs, targets != ids {
        emptyTrashTargetIDs = nil
      }
    }
    .onAppear {
      store.purgeExpiredTrashIfNeeded()
    }
  }

  private var emptyTrashTitle: String {
    let count = emptyTrashTargetIDs?.count ?? store.trashedDocuments.count
    return count == 1
      ? "Permanently delete 1 document in Trash?"
      : "Permanently delete all \(count) documents in Trash?"
  }

  private func trashedRow(_ doc: DocumentSummary) -> some View {
    Button {
      selectedDocument = doc
    } label: {
      VStack(alignment: .leading, spacing: 4) {
        Text(doc.displayTitle)
          .font(.body.weight(.medium))
          .foregroundStyle(Theme.primaryText)
          .lineLimit(1)

        if !doc.subtitlePreview.isEmpty {
          Text(doc.subtitlePreview)
            .font(.subheadline)
            .foregroundStyle(Theme.secondaryText)
            .lineLimit(2)
        }

        if let remainingText = retentionLabel(for: doc) {
          Text(remainingText)
            .font(.caption)
            .foregroundStyle(Theme.orange)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func retentionLabel(for doc: DocumentSummary) -> String? {
    guard let days = doc.daysUntilPermanentDeletion() else { return nil }
    switch days {
    case ..<1:
      return "Deletes today"
    case 1:
      return "1 day left"
    default:
      return "\(days) days left"
    }
  }
}
