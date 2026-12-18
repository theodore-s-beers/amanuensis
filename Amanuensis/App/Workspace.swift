import SwiftUI

struct Workspace: View {
  @ObservedObject var store: EditorStore
  @AppStorage("provider") private var provider = Provider.openAI.rawValue
  @State private var draft = ""
  @State private var page: Page = .split
  @State private var selectedPassage: (revision: UUID, range: NSRange)?
  @State private var pendingCursor: (token: UUID, range: NSRange)?
  @StateObject private var editorController = DocumentEditorController()
  @State private var documentFocused = false
  @State private var settings = false
  @State private var history = false
  @State private var deleting = false
  @State private var sending = false
  @FocusState private var assistantFocused: Bool

  private enum Page: String, CaseIterable {
    case document = "Document"
    case split = "Split view"
    case assistant = "Assistant"
  }

  var body: some View {
    NavigationStack {
      GeometryReader { area in
        let width = area.size.width
        let height = area.size.height
        let splitHeight = (height * 0.6).rounded(.down)
        // Keep one instance of each input mounted across page changes.
        ZStack(alignment: .topLeading) {
          document
            .frame(width: width, height: page == .split ? splitHeight : height)
            .offset(x: page == .assistant ? -width : 0)
            .accessibilityHidden(page == .assistant)
            .allowsHitTesting(page != .assistant)
          conversation
            .frame(width: width, height: page == .split ? height - splitHeight : height)
            .background(.background)
            .overlay(alignment: .top) { if page == .split { Divider() } }
            .offset(x: page == .document ? width : 0, y: page == .split ? splitHeight : 0)
            .accessibilityHidden(page == .document)
            .allowsHitTesting(page != .document)
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .clipped()
        .contentShape(Rectangle())
        .gesture(
          PageSwipe(direction: .right) {
            if page == .assistant { show(.split) } else if page == .split { show(.document) }
          }
        )
        .gesture(
          PageSwipe(direction: .left) {
            if page == .document { show(.split) } else if page == .split { show(.assistant) }
          })
      }
      .navigationTitle(page == .split ? "Amanuensis" : page.rawValue)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItemGroup(placement: .topBarLeading) {
          Button("Undo", systemImage: "arrow.uturn.backward") {
            performUndo()
          }.disabled(!store.canUndo)
          Button("Redo", systemImage: "arrow.uturn.forward") {
            performRedo()
          }.disabled(!store.canRedo)
        }
        ToolbarItem(placement: .topBarTrailing) {
          Menu {
            Picker("Workspace view", selection: Binding(get: { page }, set: show)) {
              ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Divider()
            Button("Revision history", systemImage: "clock") {
              guard editorController.commitCompositionIfNeeded() else { return }
              history = true
            }
            Button("Assistant settings", systemImage: "key") { settings = true }
            Button("Delete document and history", role: .destructive) { deleting = true }
              .disabled(sending)
          } label: {
            Image(systemName: "ellipsis.circle").accessibilityLabel("Document options")
          }
        }
        ToolbarItemGroup(placement: .keyboard) {
          Spacer()
          Button("Done") {
            documentFocused = false
            assistantFocused = false
          }
        }
      }
      .disabled(store.locked)
      .sheet(isPresented: $settings) {
        SettingsView(provider: Provider(rawValue: provider) ?? .openAI)
      }
      .sheet(isPresented: $history) { HistoryView(store: store) }
      .confirmationDialog(
        "Permanently delete this document, every revision, and its conversation?",
        isPresented: $deleting, titleVisibility: .visible
      ) {
        Button("Delete permanently", role: .destructive) {
          let previousHead = store.book.head
          store.reset()
          if store.book.head != previousHead {
            let zero = NSRange(location: 0, length: 0)
            selectedPassage = (store.book.head, zero)
            pendingCursor = (UUID(), zero)
            draft = ""
          }
        }
      }
      .alert(
        "Amanuensis",
        isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })
      ) {
        Button("OK") { store.error = nil }
      } message: {
        Text(store.error ?? "")
      }
    }
  }

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private func show(_ next: Page) {
    if next == .document {
      assistantFocused = false
    } else if next == .assistant {
      documentFocused = false
    }
    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { page = next }
  }

  private var document: some View {
    DocumentTextView(
      text: store.book.text,
      revision: store.book.head,
      isEditable: !store.locked,
      isFocused: $documentFocused,
      controller: editorController,
      pendingCursor: pendingCursor,
      onCommit: { base, editHint, resultingText, postCaretUTF8, preCaretUTF8 in
        guard base == store.book.head else { return nil }
        let edit =
          editHint
          ?? Edit.between(store.book.text, resultingText, preferredEndUTF8: postCaretUTF8)
        guard
          store.commit(
            [edit],
            base: base,
            origin: .writer,
            preEditCursorUTF8: preCaretUTF8,
            postEditCursorUTF8: postCaretUTF8)
        else {
          return nil
        }
        return store.book.head
      },
      onSelectionChange: { revision, range in
        if revision == store.book.head {
          selectedPassage = (revision, range)
        }
      },
      onUndo: { performUndo() },
      onRedo: { performRedo() }
    )
    .onChange(of: documentFocused) { _, focused in
      if focused { assistantFocused = false }
    }
  }

  private var conversation: some View {
    VStack(alignment: .leading, spacing: 8) {
      if page == .split { Text("Assistant").font(.headline) }
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 12) {
            if store.book.messages.isEmpty {
              Text("Ask about your draft or recover an earlier passage.").foregroundStyle(
                .secondary)
            }
            ForEach(store.book.messages) { message in
              VStack(alignment: .leading, spacing: 4) {
                Text(message.fromWriter ? "You" : "Assistant").font(.caption.bold())
                Text(message.text).textSelection(.enabled)
                if let proposal = message.proposal {
                  ForEach(Array(proposal.edits.enumerated()), id: \.offset) { _, edit in
                    VStack(alignment: .leading, spacing: 2) {
                      if !edit.removed.isEmpty {
                        Text(edit.removed).strikethrough().foregroundStyle(.secondary)
                      }
                      if !edit.inserted.isEmpty {
                        Text(edit.inserted).foregroundStyle(.tint)
                      }
                    }
                  }
                  Button(
                    proposal.base == store.book.head
                      ? (proposal.edits.count == 1 ? "Apply edit" : "Apply edits")
                      : "Earlier proposal"
                  ) {
                    guard editorController.commitCompositionIfNeeded() else { return }
                    if store.commit(proposal.edits, base: proposal.base, origin: .assistant),
                      let lastEdit = proposal.edits.last
                    {
                      let cursor = UndoGrouping.utf16CursorRange(
                        forUTF8Offset: lastEdit.offset + lastEdit.inserted.utf8.count,
                        in: store.book.text)
                      selectedPassage = (store.book.head, cursor)
                      pendingCursor = (UUID(), cursor)
                    }
                  }.disabled(proposal.base != store.book.head)
                }
              }.id(message.id)
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }.onChange(of: store.book.messages.last?.id) { _, id in
          if let id { proxy.scrollTo(id, anchor: .bottom) }
        }
      }
      if let selectedText = activeSelectedText {
        HStack(spacing: 6) {
          Image(systemName: "selection.pin.in.out").foregroundStyle(.secondary)
          Text("Selection in context (\(selectedText.count) chars)")
            .font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button {
            selectedPassage = nil
          } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
          }.accessibilityLabel("Clear selection context")
        }
      }
      HStack {
        TextField("Message the assistant", text: $draft, axis: .vertical)
          .lineLimit(1...3).textFieldStyle(.roundedBorder).focused($assistantFocused)
        if sending {
          ProgressView()
        } else {
          Button("Send", systemImage: "arrow.up.circle.fill") { Task { await send() } }
            .labelStyle(.iconOnly).font(.title2)
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }.padding(.horizontal).padding(.vertical, 8)
  }

  private var activeSelectedText: String? {
    guard
      let passage = selectedPassage,
      passage.revision == store.book.head,
      passage.range.length > 0,
      let range = Range(passage.range, in: store.book.text)
    else {
      return nil
    }
    return String(store.book.text[range])
  }

  private func performUndo() {
    guard editorController.commitCompositionIfNeeded() else { return }
    if let cursor = store.undo() {
      selectedPassage = (store.book.head, cursor)
      pendingCursor = (UUID(), cursor)
    }
  }

  private func performRedo() {
    guard editorController.commitCompositionIfNeeded() else { return }
    if let cursor = store.redo() {
      selectedPassage = (store.book.head, cursor)
      pendingCursor = (UUID(), cursor)
    }
  }

  @MainActor private func send() async {
    guard !sending else { return }
    guard editorController.commitCompositionIfNeeded() else { return }
    let provider = Provider(rawValue: self.provider) ?? .openAI
    do {
      let key = try Credentials.read(provider)
      let model = UserDefaults.standard.string(forKey: "model." + provider.rawValue) ?? ""
      guard !key.isEmpty, !model.isEmpty else {
        settings = true
        return
      }
      let prompt = draft
      let range =
        selectedPassage.flatMap { $0.revision == store.book.head ? $0.range : nil }
        ?? NSRange(location: 0, length: 0)
      guard store.appendMessage(Message(fromWriter: true, text: prompt)) else {
        return
      }
      draft = ""
      sending = true
      defer { sending = false }
      let reply = try await AssistantClient(provider: provider, model: model, key: key)
        .reply(in: store.book, selection: range)
      store.appendMessage(reply)
    } catch { store.error = error.localizedDescription }
  }
}

// A directional recognizer lets vertical scrolling and ordinary taps stay native.
private struct PageSwipe: UIGestureRecognizerRepresentable {
  let direction: UISwipeGestureRecognizer.Direction
  let action: () -> Void

  func makeUIGestureRecognizer(context: Context) -> UISwipeGestureRecognizer {
    let swipe = UISwipeGestureRecognizer()
    swipe.direction = direction
    swipe.cancelsTouchesInView = false
    swipe.delegate = context.coordinator
    return swipe
  }

  func handleUIGestureRecognizerAction(_ recognizer: UISwipeGestureRecognizer, context: Context) {
    if recognizer.state == .ended { action() }
  }

  func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
      true
    }
  }
}
