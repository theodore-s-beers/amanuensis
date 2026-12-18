import SwiftUI

struct Workspace: View {
  @ObservedObject var store: EditorStore
  @StateObject private var editor: DocumentEditorController
  @AppStorage("provider") private var provider = Provider.openAI.rawValue
  @State private var draft = ""
  @State private var page: Page = .split
  @State private var settings = false
  @State private var history = false
  @State private var clearingConversation = false
  @State private var deleting = false
  @State private var previewedProposal: PreviewedProposal?
  @FocusState private var assistantFocused: Bool

  private var sending: Bool { store.isSendingAssistantRequest }

  init(store: EditorStore, editor: DocumentEditorController? = nil) {
    self.store = store
    _editor = StateObject(wrappedValue: editor ?? DocumentEditorController())
  }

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
            editor.performUndo(in: store)
          }.disabled(!store.canUndo)
          Button("Redo", systemImage: "arrow.uturn.forward") {
            editor.performRedo(in: store)
          }.disabled(!store.canRedo)
        }
        ToolbarItem(placement: .topBarTrailing) {
          Menu {
            Picker("Workspace view", selection: Binding(get: { page }, set: show)) {
              ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Divider()
            Button("Revision history", systemImage: "clock") {
              guard editor.commitCompositionIfNeeded() else { return }
              history = true
            }
            Button("Assistant settings", systemImage: "key") { settings = true }
            Divider()
            if store.needsDataPurge {
              Button("Finish purging deleted data", systemImage: "eraser") {
                store.finishPendingPurge()
              }
              .disabled(sending)
            }
            Button("Clear conversation", systemImage: "eraser", role: .destructive) {
              clearingConversation = true
            }
            .disabled(sending || store.book.messages.isEmpty)
            Button("Delete document and history", role: .destructive) { deleting = true }
              .disabled(sending)
          } label: {
            Image(systemName: "ellipsis.circle").accessibilityLabel("Document options")
          }
        }
        ToolbarItemGroup(placement: .keyboard) {
          Spacer()
          Button("Done") {
            editor.documentFocused = false
            assistantFocused = false
          }
        }
      }
      .disabled(store.locked)
      .sheet(isPresented: $settings) {
        SettingsView(provider: Provider(rawValue: provider) ?? .openAI)
      }
      .sheet(isPresented: $history) { HistoryView(store: store) }
      .sheet(item: $previewedProposal) { item in
        ProposalPreviewSheet(
          store: store, editor: editor, messageID: item.id, proposal: item.proposal)
      }
      .onChange(of: store.conversationGeneration) { _, _ in
        if let item = previewedProposal,
          !store.book.messages.contains(where: { $0.id == item.id })
        {
          previewedProposal = nil
        }
      }
      .confirmationDialog(
        "Clear the assistant conversation? Your document and revision history will not be affected.",
        isPresented: $clearingConversation, titleVisibility: .visible
      ) {
        Button("Clear conversation", role: .destructive) {
          store.clearConversation()
        }
      }
      .confirmationDialog(
        "Permanently delete this document, every revision, and its conversation?",
        isPresented: $deleting, titleVisibility: .visible
      ) {
        Button("Delete permanently", role: .destructive) {
          let previousHead = store.book.head
          store.reset()
          if store.book.head != previousHead {
            editor.resetCursor(for: store.book.head)
            draft = ""
          }
        }
      }
      .alert(
        "Amanuensis",
        isPresented: Binding(
          get: { store.error != nil && previewedProposal == nil },
          set: { if !$0 { store.error = nil } })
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
      editor.documentFocused = false
    }
    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { page = next }
  }

  private var document: some View {
    DocumentTextView(
      text: store.book.text,
      revision: store.book.head,
      isEditable: !store.locked,
      isFocused: $editor.documentFocused,
      controller: editor,
      pendingCursor: editor.pendingCursor,
      onCommit: { base, editHint, resultingText, postCaretUTF8, preCaretUTF8 in
        editor.commitEditorChange(
          in: store,
          base: base,
          editHint: editHint,
          resultingText: resultingText,
          postCaretUTF8: postCaretUTF8,
          preCaretUTF8: preCaretUTF8)
      },
      onSelectionChange: { revision, range in
        editor.updateSelection(in: store, revision: revision, range: range)
      },
      onUndo: { editor.performUndo(in: store) },
      onRedo: { editor.performRedo(in: store) }
    )
    .onChange(of: editor.documentFocused) { _, focused in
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
                  ProposalCard(
                    store: store,
                    messageID: message.id,
                    proposal: proposal,
                    onPreview: {
                      guard store.book.messages.contains(where: { $0.id == message.id }) else {
                        return
                      }
                      guard editor.commitCompositionIfNeeded() else { return }
                      guard store.book.messages.contains(where: { $0.id == message.id }) else {
                        return
                      }
                      previewedProposal = PreviewedProposal(id: message.id, proposal: proposal)
                    },
                    onApply: {
                      editor.applyProposal(proposal, messageID: message.id, in: store)
                    })
                }
              }.id(message.id)
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }.onChange(of: store.book.messages.last?.id) { _, id in
          if let id { proxy.scrollTo(id, anchor: .bottom) }
        }
      }
      if let selectedText = editor.activeSelectedText(in: store) {
        HStack(spacing: 6) {
          Image(systemName: "selection.pin.in.out").foregroundStyle(.secondary)
          Text("Selection in context (\(selectedText.count) chars)")
            .font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button {
            editor.selectedPassage = nil
          } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
          }.accessibilityLabel("Clear selection context")
        }
      }
      if sending {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text(store.assistantStatus ?? AssistantClient.Progress.thinking.displayText)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
          Spacer()
        }
      }
      HStack {
        TextField("Message the assistant", text: $draft, axis: .vertical)
          .lineLimit(1...3).textFieldStyle(.roundedBorder).focused($assistantFocused)
        if sending {
          Button("Cancel", systemImage: "stop.circle.fill") { store.cancelAssistantRequest() }
            .labelStyle(.iconOnly).font(.title2)
            .tint(.red)
            .accessibilityLabel("Cancel assistant request")
        } else {
          Button("Send", systemImage: "arrow.up.circle.fill") { startSend() }
            .labelStyle(.iconOnly).font(.title2)
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }.padding(.horizontal).padding(.vertical, 8)
  }

  @MainActor private func startSend() {
    guard !sending else { return }
    guard editor.commitCompositionIfNeeded() else { return }
    let provider = Provider(rawValue: self.provider) ?? .openAI
    do {
      let key = try Credentials.read(provider)
      let model = UserDefaults.standard.string(forKey: "model." + provider.rawValue) ?? ""
      guard !key.isEmpty, !model.isEmpty else {
        settings = true
        return
      }
      let prompt = draft
      let range = editor.assistantSelectionRange(in: store)
      if store.sendAssistantMessage(
        prompt: prompt, selection: range, provider: provider, model: model, key: key)
      {
        draft = ""
      }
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
