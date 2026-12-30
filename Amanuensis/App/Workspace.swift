import SwiftUI
import UIKit

struct Workspace: View {
  @ObservedObject var store: EditorStore
  @StateObject private var editor: DocumentEditorController
  @AppStorage("provider") private var provider = Provider.openAI.rawValue
  @State private var page: Page = .split
  @State private var dragOffsetX: CGFloat = 0
  @State private var documents = false
  @State private var settingsSheet: SettingsSheet?
  @State private var history = false
  @State private var renamingTarget: DocumentActionTarget?
  @State private var renameText = ""
  @State private var clearingConversationTarget: DocumentActionTarget?
  @State private var trashingTarget: DocumentActionTarget?
  @State private var previewedProposal: PreviewedProposal?
  @State private var conversationAtBottom = true
  @FocusState private var assistantFocused: Bool

  private var sending: Bool { store.isSendingAssistantRequest }
  private var activeDraft: String { store.unsentAssistantDraft(for: store.activeDocumentID) }
  private var draftBinding: Binding<String> {
    let id = store.activeDocumentID
    return Binding(
      get: { store.unsentAssistantDraft(for: id) },
      set: { store.setUnsentAssistantDraft($0, for: id) }
    )
  }

  init(store: EditorStore, editor: DocumentEditorController? = nil) {
    self.store = store
    _editor = StateObject(wrappedValue: editor ?? DocumentEditorController())
  }

  private struct SettingsSheet: Identifiable {
    let id = UUID()
    let provider: Provider
    let notice: String?
  }

  private struct DocumentActionTarget: Identifiable, Equatable {
    let id: UUID
    let title: String
  }

  private enum Page: String, CaseIterable {
    case document = "Document"
    case split = "Split view"
    case assistant = "Assistant"
  }

  private enum SplitFocus: Equatable {
    case none
    case document
    case assistant
  }

  private static let conversationBottomAnchor = "conversation-bottom-anchor"

  private struct ConversationScrollState: Equatable {
    let distanceFromBottom: CGFloat
    let visibleHeight: CGFloat
    let contentHeight: CGFloat
  }

  private var splitFocus: SplitFocus {
    guard page == .split else { return .none }
    if editor.documentFocused && !assistantFocused { return .document }
    if assistantFocused && !editor.documentFocused { return .assistant }
    return .none
  }

  var body: some View {
    NavigationStack {
      GeometryReader { area in
        let width = area.size.width
        let height = area.size.height
        let defaultSplit = (height * 0.6).rounded(.down)
        let peekHeight = min(44, max(0, (height * 0.25).rounded(.down)))
        let focus = splitFocus
        let isDocumentPeek = focus == .assistant
        let isAssistantPeek = focus == .document
        let docHeight: CGFloat =
          switch focus {
          case .none: defaultSplit
          case .document: max(0, height - peekHeight)
          case .assistant: peekHeight
          }
        let assistantHeight = max(0, height - docHeight)
        let baseProgress: CGFloat =
          switch page {
          case .document: 0
          case .split: 1
          case .assistant: 2
          }
        let safeWidth = max(width, 1)
        let effectiveDragX = reduceMotion ? 0 : dragOffsetX
        let rawDelta = max(-1, min(1, -effectiveDragX / safeWidth))
        let unclampedProgress = baseProgress + rawDelta
        let progress = max(0, min(2, unclampedProgress))
        let edgeBounce: CGFloat =
          if unclampedProgress < 0 {
            -unclampedProgress * safeWidth * 0.18
          } else if unclampedProgress > 2 {
            -(unclampedProgress - 2) * safeWidth * 0.18
          } else {
            0
          }
        let docFraction = min(progress, 1)
        let assistFraction = max(0, progress - 1)
        let splitWeight = 1 - abs(progress - 1)
        let docOuterHeight = height + (docHeight - height) * splitWeight
        let convOuterHeight = height + (assistantHeight - height) * splitWeight
        // Keep inner pane heights stable during a drag so UIKit never clamps scroll offsets,
        // while preserving the existing peek heights so focusing/dismissing doesn't perturb scroll.
        let settledDocHeight = page == .split ? (isDocumentPeek ? defaultSplit : docHeight) : height
        let settledConvHeight =
          page == .split
          ? (isAssistantPeek ? max(height - defaultSplit, 160) : assistantHeight)
          : height
        let docReveal = max(0, 1 - docFraction)
        let docContentOpacity: Double = isDocumentPeek ? min(1, docReveal * 2) : 1
        let docPeekOpacity: Double = isDocumentPeek ? max(0, 1 - docReveal * 2.5) : 0
        let convContentOpacity: Double = isAssistantPeek ? min(1, assistFraction * 2) : 1
        let convPeekOpacity: Double = isAssistantPeek ? max(0, 1 - assistFraction * 2.5) : 0
        // Keep 1pt of each offscreen pane inside the viewport so UIKit doesn't suspend rendering
        // and return swipes from either side reveal live content immediately.
        let docX = -assistFraction * max(0, width - 1) + edgeBounce
        let docOpacity = 1 - 0.3 * assistFraction
        let convX = (1 - docFraction) * max(0, width - 1) + edgeBounce
        let convY = docHeight * splitWeight
        let convOpacity = 0.7 + 0.3 * docFraction

        // Keep one instance of each input mounted across page and focus transitions.
        ZStack(alignment: .topLeading) {
          ZStack(alignment: .topLeading) {
            documentPane(
              isActive: focus == .document,
              isVisible: page != .assistant && !isDocumentPeek
            )
            .frame(
              width: width,
              height: settledDocHeight,
              alignment: .topLeading
            )
            .opacity(docContentOpacity)
            .allowsHitTesting(!isDocumentPeek)
            .accessibilityHidden(page == .assistant || isDocumentPeek)

            if isDocumentPeek {
              documentPeekStrip(height: peekHeight)
                .frame(width: width, height: peekHeight, alignment: .leading)
                .opacity(docPeekOpacity)
            }
          }
          .frame(
            width: width,
            height: docOuterHeight,
            alignment: .topLeading
          )
          .clipped()
          .offset(x: docX)
          .opacity(docOpacity)
          .accessibilityHidden(page == .assistant)
          .allowsHitTesting(page != .assistant)

          ZStack(alignment: .bottomLeading) {
            conversationPane(
              isActive: focus == .assistant,
              isVisible: page != .document && !isAssistantPeek
            )
            .frame(
              width: width,
              height: settledConvHeight,
              alignment: .topLeading
            )
            .opacity(convContentOpacity)
            .allowsHitTesting(!isAssistantPeek)
            .accessibilityHidden(page == .document || isAssistantPeek)
          }
          .frame(
            width: width,
            height: convOuterHeight,
            alignment: .bottomLeading
          )
          .overlay(alignment: .topLeading) {
            if isAssistantPeek {
              assistantPeekStrip(height: peekHeight)
                .frame(width: width, height: peekHeight, alignment: .leading)
                .opacity(convPeekOpacity)
            }
          }
          .background(Theme.background)
          .overlay(alignment: .top) {
            if splitWeight > 0.01 && !isAssistantPeek && focus != .assistant {
              Rectangle()
                .fill(Theme.border)
                .frame(height: 1)
                .opacity(splitWeight)
            }
          }
          .clipped()
          .offset(x: convX, y: convY)
          .opacity(convOpacity)
          .accessibilityHidden(page == .document)
          .allowsHitTesting(page != .document)
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .background(Theme.background)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: focus)
        .clipped()
        .contentShape(Rectangle())
        .gesture(
          PagePan(
            onChanged: { translationX in
              dragOffsetX = translationX
            },
            onEnded: { translationX, velocityX in
              finishPagePan(translationX: translationX, velocityX: velocityX, width: width)
            }
          )
        )
        .sensoryFeedback(.selection, trigger: page)
      }
      .background(Theme.background.ignoresSafeArea())
      .solarizedNavigationBar()
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button {
            guard editor.commitCompositionIfNeeded() else { return }
            dismissFocus()
            documents = true
          } label: {
            Label("Documents", systemImage: "folder")
          }
          .tint(Theme.navBarTint)
        }
        if #available(iOS 26.0, *) {
          ToolbarSpacer(.fixed, placement: .topBarLeading)
        }
        ToolbarItem(placement: .topBarLeading) {
          Button {
            guard editor.commitCompositionIfNeeded() else { return }
            dismissFocus()
            store.createNewDocument()
          } label: {
            Label("New document", systemImage: "plus")
          }
          .tint(Theme.navBarTint)
          .disabled(store.isActiveDocumentPristineBlank && !editor.hasMarkedText)
        }
        if page != .assistant {
          ToolbarItem(placement: .topBarTrailing) {
            copyDocumentButton
          }
          if #available(iOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
          }
        }
        ToolbarItem(placement: .topBarTrailing) {
          documentOptionsMenu
            .tint(Theme.navBarTint)
        }
        if editor.documentFocused || assistantFocused {
          if #available(iOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
          }
          ToolbarItem(placement: .topBarTrailing) {
            doneKeyboardButton
              .tint(Theme.navBarTint)
          }
        }
      }
      .disabled(store.locked)
      .sheet(isPresented: $documents) {
        DocumentsView(store: store)
      }
      .sheet(item: $settingsSheet) { sheet in
        SettingsView(
          provider: sheet.provider,
          notice: sheet.notice,
          cancelRequest: store.cancelAssistantRequest)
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
      .onChange(of: store.documentSwitchGeneration) { _, _ in
        page = .split
        dragOffsetX = 0
        editor.resetCursor(for: store.book.head)
        editor.documentFocused = false
        assistantFocused = false
        previewedProposal = nil
        renamingTarget = nil
        clearingConversationTarget = nil
        trashingTarget = nil
        conversationAtBottom = true
      }
      .alert(
        "Rename document",
        isPresented: Binding(
          get: { renamingTarget != nil },
          set: { if !$0 { renamingTarget = nil } })
      ) {
        TextField(renamingTarget?.title ?? "Untitled", text: $renameText)
        Button("Cancel", role: .cancel) {
          renamingTarget = nil
        }
        Button("Save") {
          if let target = renamingTarget {
            store.renameDocument(target.id, title: renameText)
          }
          renamingTarget = nil
        }
      } message: {
        Text("Leave blank to derive the title from the document.")
      }
      .confirmationDialog(
        "Clear the assistant chat for “\(clearingConversationTarget?.title ?? "this document")”? Your document and revision history will not be affected.",
        isPresented: Binding(
          get: { clearingConversationTarget != nil },
          set: { if !$0 { clearingConversationTarget = nil } }),
        titleVisibility: .visible
      ) {
        Button("Clear chat", role: .destructive) {
          if let target = clearingConversationTarget {
            store.clearConversation(for: target.id)
          }
          clearingConversationTarget = nil
        }
      }
      .confirmationDialog(
        "Move “\(trashingTarget?.title ?? "this document")” to Trash?",
        isPresented: Binding(
          get: { trashingTarget != nil },
          set: { if !$0 { trashingTarget = nil } }),
        titleVisibility: .visible
      ) {
        Button("Move to Trash", role: .destructive) {
          if let target = trashingTarget, target.id == store.activeDocumentID {
            store.moveDocumentToTrash(target.id)
          }
          trashingTarget = nil
        }
      } message: {
        Text(
          "You can restore it from Trash for \(NotebookDatabase.trashRetentionDays) days before it is permanently deleted."
        )
      }
      .alert(
        "Amanuensis",
        isPresented: Binding(
          get: { store.error != nil && previewedProposal == nil && !documents },
          set: { if !$0 { store.error = nil } })
      ) {
        Button("OK") { store.error = nil }
      } message: {
        Text(store.error ?? "")
      }
    }
  }

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.verticalSizeClass) private var verticalSizeClass

  private var copyDocumentButton: some View {
    CopyDocumentToolbarButton(isEmpty: store.book.text.isEmpty && !editor.hasMarkedText) {
      guard editor.commitCompositionIfNeeded() else { return false }
      guard !store.book.text.isEmpty else { return false }
      UIPasteboard.general.string = store.book.text
      return true
    }
  }

  private var documentOptionsMenu: some View {
    Menu {
      Picker("Workspace view", selection: Binding(get: { page }, set: show)) {
        ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }
      Divider()
      Button("Undo", systemImage: "arrow.uturn.backward") {
        editor.performUndo(in: store)
      }
      .disabled(!store.canUndo)
      Button("Redo", systemImage: "arrow.uturn.forward") {
        editor.performRedo(in: store)
      }
      .disabled(!store.canRedo)
      Button("Revision history", systemImage: "clock") {
        guard editor.commitCompositionIfNeeded() else { return }
        history = true
      }
      Button("Rename", systemImage: "pencil") {
        guard editor.commitCompositionIfNeeded(), let id = store.activeDocumentID else { return }
        renameText = store.activeDocumentCustomTitle ?? ""
        renamingTarget = DocumentActionTarget(id: id, title: store.activeDocumentAutoTitle)
      }
      Divider()
      if store.needsDataPurge {
        Button("Finish purging deleted data", systemImage: "eraser") {
          store.finishPendingPurge()
        }
        .disabled(sending)
      }
      Button("Clear chat", systemImage: "eraser", role: .destructive) {
        guard let id = store.activeDocumentID else { return }
        clearingConversationTarget = DocumentActionTarget(
          id: id, title: store.activeDocumentDisplayTitle)
      }
      .disabled(sending || store.book.messages.isEmpty)
      Button("Move to Trash", systemImage: "trash", role: .destructive) {
        guard editor.commitCompositionIfNeeded(), let id = store.activeDocumentID else { return }
        dismissFocus()
        trashingTarget = DocumentActionTarget(id: id, title: store.activeDocumentDisplayTitle)
      }
    } label: {
      Image(systemName: "ellipsis.circle").accessibilityLabel("Document options")
    }
  }

  private var doneKeyboardButton: some View {
    Button("Done") {
      dismissFocus()
    }
    .fontWeight(.semibold)
  }

  private func dismissFocus() {
    editor.documentFocused = false
    assistantFocused = false
    UIApplication.shared.sendAction(
      #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
  }

  private func show(_ next: Page) {
    guard next != page else {
      withAnimation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.06)) {
        dragOffsetX = 0
      }
      return
    }
    guard editor.commitCompositionIfNeeded() else {
      withAnimation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.06)) {
        dragOffsetX = 0
      }
      return
    }
    dismissFocus()
    withAnimation(reduceMotion ? nil : .spring(duration: 0.36, bounce: 0.06)) {
      page = next
      dragOffsetX = 0
    }
  }

  private func finishPagePan(translationX: CGFloat, velocityX: CGFloat, width: CGFloat) {
    let threshold = max(width * 0.28, 60)
    let projected = translationX + velocityX * 0.18
    var target = page
    if projected > threshold {
      if page == .assistant {
        target = .split
      } else if page == .split {
        target = .document
      }
    } else if projected < -threshold {
      if page == .document {
        target = .split
      } else if page == .split {
        target = .assistant
      }
    }
    show(target)
  }

  @ViewBuilder
  private func paneHeader<Trailing: View>(
    title: String,
    isActive: Bool,
    @ViewBuilder trailing: () -> Trailing = { EmptyView() }
  ) -> some View {
    VStack(spacing: 0) {
      Rectangle()
        .fill(isActive ? Theme.accent : Color.clear)
        .frame(height: isActive ? 2 : 0)
      HStack(spacing: 6) {
        if isActive {
          Circle()
            .fill(Theme.accent)
            .frame(width: 6, height: 6)
        }
        Text(title)
          .font(.caption.weight(.semibold))
          .foregroundStyle(isActive ? Theme.accent : Theme.secondaryText)
          .lineLimit(1)
          .minimumScaleFactor(0.5)
        Spacer(minLength: 8)
        trailing()
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 6)
      .background(isActive ? Theme.accent.opacity(0.08) : Theme.background)
      Divider()
        .overlay(isActive ? Theme.accent.opacity(0.35) : Theme.border)
    }
  }

  @ViewBuilder
  private func paneHeaderSlot<Trailing: View>(
    title: String,
    isActive: Bool,
    isFocused: Bool,
    @ViewBuilder trailing: () -> Trailing = { EmptyView() }
  ) -> some View {
    Group {
      if isFocused && verticalSizeClass == .compact {
        if isActive {
          Rectangle().fill(Theme.accent).frame(height: 2)
        }
      } else {
        paneHeader(title: title, isActive: isActive, trailing: trailing)
      }
    }
    .transition(.opacity)
  }

  private var documentStatsLabel: some View {
    let stats = store.documentStats
    return ViewThatFits(in: .horizontal) {
      Text(stats.compactSummary)
      Text(stats.shortSummary)
        .minimumScaleFactor(0.5)
    }
    .font(.caption.monospacedDigit())
    .foregroundStyle(Theme.secondaryText)
    .lineLimit(1)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(stats.accessibilitySummary)
  }

  private func documentPane(isActive: Bool, isVisible: Bool) -> some View {
    VStack(spacing: 0) {
      paneHeaderSlot(title: "Document", isActive: isActive, isFocused: editor.documentFocused) {
        documentStatsLabel
      }
      DocumentTextView(
        text: store.book.text,
        revision: store.book.head,
        liveRevision: { store.book.head },
        isEditable: !store.locked,
        isFocused: $editor.documentFocused,
        controller: editor,
        pendingCursor: editor.pendingCursor,
        appliedHighlight: editor.appliedHighlight,
        isVisible: isVisible,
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
    }
    .onChange(of: editor.documentFocused) { _, focused in
      if focused { assistantFocused = false }
    }
  }

  private func conversationPane(isActive: Bool, isVisible: Bool) -> some View {
    VStack(spacing: 0) {
      paneHeaderSlot(title: "Assistant", isActive: isActive, isFocused: assistantFocused)
      VStack(alignment: .leading, spacing: 8) {
        ScrollViewReader { proxy in
          ScrollView {
            VStack(alignment: .leading, spacing: 0) {
              VStack(alignment: .leading, spacing: 16) {
                ForEach(store.book.messages) { message in
                  Group {
                    if message.fromWriter {
                      HStack(spacing: 0) {
                        Spacer(minLength: 44)
                        Text(message.text)
                          .foregroundStyle(Theme.primaryText)
                          .textSelection(.enabled)
                          .padding(.horizontal, 12)
                          .padding(.vertical, 8)
                          .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
                          .overlay(
                            RoundedRectangle(cornerRadius: 14)
                              .strokeBorder(Theme.border, lineWidth: 1)
                          )
                      }
                      .accessibilityElement(children: .contain)
                      .accessibilityLabel("You")
                    } else {
                      VStack(alignment: .leading, spacing: 6) {
                        MarkdownMessageView(text: message.text).equatable()
                        if let proposal = message.proposal {
                          ProposalCard(
                            store: store,
                            messageID: message.id,
                            proposal: proposal,
                            isVisible: isVisible,
                            onPreview: {
                              guard store.book.messages.contains(where: { $0.id == message.id })
                              else {
                                return
                              }
                              guard editor.commitCompositionIfNeeded() else { return }
                              guard store.book.messages.contains(where: { $0.id == message.id })
                              else {
                                return
                              }
                              previewedProposal = PreviewedProposal(
                                id: message.id, proposal: proposal)
                            },
                            onApply: {
                              editor.applyProposal(proposal, messageID: message.id, in: store)
                            })
                        }
                        if let renameProposal = message.renameProposal {
                          RenameProposalCard(
                            store: store,
                            messageID: message.id,
                            renameProposal: renameProposal,
                            onApply: {
                              store.applyRenameProposal(renameProposal, messageID: message.id)
                            })
                        }
                      }
                      .frame(maxWidth: .infinity, alignment: .leading)
                      .accessibilityElement(children: .contain)
                      .accessibilityLabel("Assistant")
                    }
                  }
                  .id(message.id)
                }
              }
              .padding(.vertical, 4)
              .frame(maxWidth: .infinity, alignment: .leading)

              Color.clear
                .frame(height: 1)
                .id(Self.conversationBottomAnchor)
            }
          }
          .scrollDismissesKeyboard(.interactively)
          .defaultScrollAnchor(.bottom, for: .initialOffset)
          .defaultScrollAnchor(.bottom, for: .sizeChanges)
          .onScrollGeometryChange(for: ConversationScrollState.self) { geometry in
            let contentBottom = geometry.contentSize.height + geometry.contentInsets.bottom
            let distance = max(0, contentBottom - geometry.visibleRect.maxY).rounded()
            return ConversationScrollState(
              distanceFromBottom: distance,
              visibleHeight: geometry.visibleRect.height.rounded(),
              contentHeight: geometry.contentSize.height.rounded())
          } action: { oldValue, newValue in
            let viewportShrank = newValue.visibleHeight < oldValue.visibleHeight - 0.5
            let contentGrew = newValue.contentHeight > oldValue.contentHeight + 0.5
            if viewportShrank || contentGrew {
              if conversationAtBottom && newValue.distanceFromBottom > 1 {
                proxy.scrollTo(Self.conversationBottomAnchor, anchor: .bottom)
              }
            } else if newValue.distanceFromBottom <= 24 {
              conversationAtBottom = true
            } else if newValue.distanceFromBottom > oldValue.distanceFromBottom {
              // Only unpin when the user actively scrolls upward away from the bottom.
              conversationAtBottom = false
            }
          }
          .onChange(of: store.book.messages.last?.id) { _, id in
            if id != nil {
              conversationAtBottom = true
              proxy.scrollTo(Self.conversationBottomAnchor, anchor: .bottom)
            }
          }
          .onChange(of: store.documentSwitchGeneration) { _, _ in
            conversationAtBottom = true
            proxy.scrollTo(Self.conversationBottomAnchor, anchor: .bottom)
          }
          .onChange(of: assistantFocused) { _, focused in
            if focused {
              editor.documentFocused = false
              conversationAtBottom = true
              proxy.scrollTo(Self.conversationBottomAnchor, anchor: .bottom)
            } else if conversationAtBottom {
              proxy.scrollTo(Self.conversationBottomAnchor, anchor: .bottom)
            }
          }
          .onChange(of: page) { _, _ in
            if conversationAtBottom {
              proxy.scrollTo(Self.conversationBottomAnchor, anchor: .bottom)
            }
          }
          .onChange(of: isVisible) { _, visible in
            if visible && conversationAtBottom {
              proxy.scrollTo(Self.conversationBottomAnchor, anchor: .bottom)
            }
          }
        }
        let compactHorizontalComposer = verticalSizeClass == .compact
        let composerLayout =
          compactHorizontalComposer
          ? AnyLayout(HStackLayout(alignment: .center, spacing: 10))
          : AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        composerLayout {
          if let selectedText = editor.activeSelectedText(in: store) {
            HStack(spacing: 6) {
              Image(systemName: "selection.pin.in.out").foregroundStyle(Theme.secondaryText)
              Text(
                compactHorizontalComposer
                  ? "\(selectedText.count) chars"
                  : "Selection in context (\(selectedText.count) chars)"
              )
              .font(.caption)
              .foregroundStyle(Theme.secondaryText)
              .lineLimit(1)
              if !compactHorizontalComposer {
                Spacer()
              }
              Button {
                editor.selectedPassage = nil
              } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.secondaryText)
              }.accessibilityLabel("Clear selection context")
            }
            .fixedSize(horizontal: compactHorizontalComposer, vertical: false)
          }
          if sending {
            HStack(spacing: 6) {
              ProgressView().controlSize(.small)
              Text(store.assistantStatus ?? AssistantClient.Progress.thinking.displayText)
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
              if !compactHorizontalComposer {
                Spacer()
              }
            }
            .frame(maxWidth: compactHorizontalComposer ? 160 : nil, alignment: .leading)
          }
          let composerActionIconSize: CGFloat = compactHorizontalComposer ? 30 : 34
          let composerActionTargetSize: CGFloat = compactHorizontalComposer ? 36 : 40
          HStack(alignment: .bottom, spacing: 8) {
            TextField("Ask…", text: draftBinding, axis: .vertical)
              .accessibilityLabel("Message the assistant")
              .lineLimit(compactHorizontalComposer ? 1...2 : 1...3)
              .foregroundStyle(Theme.primaryText)
              .padding(.horizontal, 10)
              .padding(.vertical, 8)
              .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
              .overlay(
                RoundedRectangle(cornerRadius: 10)
                  .strokeBorder(
                    assistantFocused ? Theme.accent.opacity(0.6) : Theme.border,
                    lineWidth: 1)
              )
              .focused($assistantFocused)
            if sending {
              Button {
                store.cancelAssistantRequest()
              } label: {
                Image(systemName: "stop.circle.fill")
                  .font(.system(size: composerActionIconSize))
                  .frame(minWidth: composerActionTargetSize, minHeight: composerActionTargetSize)
                  .contentShape(Rectangle())
              }
              .tint(Theme.red)
              .accessibilityLabel("Cancel assistant request")
            } else {
              Button {
                startSend()
              } label: {
                Image(systemName: "arrow.up.circle.fill")
                  .font(.system(size: composerActionIconSize))
                  .frame(minWidth: composerActionTargetSize, minHeight: composerActionTargetSize)
                  .contentShape(Rectangle())
              }
              .disabled(activeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
              .accessibilityLabel("Send")
            }
          }
        }
      }
      .padding(.horizontal)
      .padding(.vertical, 8)
    }
  }

  private func documentPeekStrip(height: CGFloat) -> some View {
    Button {
      assistantFocused = false
      editor.documentFocused = true
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "doc.text")
          .font(.caption.weight(.semibold))
          .foregroundStyle(Theme.secondaryText)
        Text("Document")
          .font(.caption.weight(.semibold))
          .foregroundStyle(Theme.primaryText)
        if let preview = Self.compactPreview(store.book.text) {
          Text(preview)
            .font(.caption)
            .foregroundStyle(Theme.secondaryText)
            .lineLimit(1)
        }
        Spacer(minLength: 4)
        Image(systemName: "chevron.down")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(Theme.tertiaryText)
      }
      .padding(.horizontal, 16)
      .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .leading)
      .background(Theme.surface, ignoresSafeAreaEdges: [])
      .overlay(alignment: .bottom) {
        Rectangle().fill(Theme.border).frame(height: 1)
      }
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Switch to Document")
    .accessibilityHint("Focuses the document editor")
  }

  private func assistantPeekStrip(height: CGFloat) -> some View {
    let lastMessage = store.book.messages.last
    let hasReadyEditProposal = lastMessage?.proposal?.base == store.book.head
    let hasReadyRenameProposal: Bool = {
      guard let renameProposal = lastMessage?.renameProposal,
        let summary = store.activeDocumentSummary,
        summary.id == store.activeDocumentID
      else { return false }
      return DocumentSummary.normalizedTitle(summary.customTitle)
        != DocumentSummary.normalizedTitle(renameProposal.title)
    }()
    let hasReadyProposal = hasReadyEditProposal || hasReadyRenameProposal
    return Button {
      guard editor.commitCompositionIfNeeded() else { return }
      editor.documentFocused = false
      assistantFocused = true
    } label: {
      HStack(spacing: 8) {
        if sending {
          ProgressView().controlSize(.small)
          Text(store.assistantStatus ?? AssistantClient.Progress.thinking.displayText)
            .font(.caption)
            .foregroundStyle(Theme.secondaryText)
            .lineLimit(1)
        } else {
          Image(systemName: "bubble.left")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.secondaryText)
          Text("Assistant")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.primaryText)
          if hasReadyProposal {
            HistoryBadge(title: "Proposal ready", color: Theme.accent)
          } else if let lastMessage {
            let preview: String? =
              lastMessage.fromWriter
              ? Self.compactPreview(lastMessage.text)
              : {
                let plain = MarkdownBlocks.plainTextPreview(lastMessage.text, maxCharacters: 80)
                return plain.isEmpty ? nil : plain
              }()
            if let preview {
              Text(preview)
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
            }
          }
        }
        Spacer(minLength: 4)
        Image(systemName: "chevron.up")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(Theme.tertiaryText)
      }
      .padding(.horizontal, 16)
      .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .leading)
      .background(Theme.surface)
      .overlay(alignment: .top) {
        Rectangle().fill(Theme.border).frame(height: 1)
      }
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Switch to Assistant")
    .accessibilityHint("Focuses the assistant input")
  }

  private static func compactPreview(_ text: String) -> String? {
    var result = ""
    result.reserveCapacity(80)
    var sawSpace = false
    for ch in text.prefix(120) {
      if ch.isNewline || ch.isWhitespace {
        if !result.isEmpty { sawSpace = true }
      } else {
        if sawSpace {
          result.append(" ")
          sawSpace = false
        }
        result.append(ch)
        if result.count >= 80 { break }
      }
    }
    return result.isEmpty ? nil : result
  }

  @MainActor private func startSend() {
    guard !sending else { return }
    guard editor.commitCompositionIfNeeded() else { return }
    let provider = Provider(rawValue: self.provider) ?? .openAI
    do {
      let key = try Credentials.read(provider)
      let model = UserDefaults.standard.string(forKey: "model." + provider.rawValue) ?? ""
      let hasCredentials = !key.isEmpty && !model.isEmpty
      guard hasCredentials, AssistantConsent.allows(provider) else {
        settingsSheet = SettingsSheet(
          provider: provider,
          notice: hasCredentials
            ? "Allow document sharing below and tap Save to send messages."
            : nil)
        return
      }
      let prompt = activeDraft
      let range = editor.assistantSelectionRange(in: store)
      if store.sendAssistantMessage(
        prompt: prompt, selection: range, provider: provider, model: model, key: key)
      {
        store.setUnsentAssistantDraft("", for: store.activeDocumentID)
      }
    } catch { store.error = error.localizedDescription }
  }
}

// Standalone toolbar button so its brief checkmark state never re-renders `Workspace`.
private struct CopyDocumentToolbarButton: View {
  let isEmpty: Bool
  let onCopy: () -> Bool

  @State private var copied = false
  @State private var resetTask: Task<Void, Never>?

  var body: some View {
    Button {
      guard onCopy() else { return }
      copied = true
      resetTask?.cancel()
      resetTask = Task { @MainActor in
        try? await Task.sleep(for: .seconds(1.5))
        guard !Task.isCancelled else { return }
        copied = false
      }
    } label: {
      Image(systemName: copied ? "checkmark" : "doc.on.doc")
        .accessibilityLabel(copied ? "Copied document" : "Copy document")
    }
    .tint(Theme.navBarTint)
    .disabled(isEmpty)
    .onChange(of: isEmpty) { _, empty in
      if empty {
        resetTask?.cancel()
        copied = false
      }
    }
    .onDisappear {
      resetTask?.cancel()
    }
  }
}

// A horizontal pan recognizer claims horizontal drags immediately (canceling UITextView taps)
// while yielding to vertical scrolling, ordinary taps, long-press selection, and wide tables.
private struct PagePan: UIGestureRecognizerRepresentable {
  let onChanged: (CGFloat) -> Void
  let onEnded: (CGFloat, CGFloat) -> Void

  func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
    let pan = UIPanGestureRecognizer()
    pan.maximumNumberOfTouches = 1
    pan.cancelsTouchesInView = true
    pan.delaysTouchesBegan = false
    pan.delegate = context.coordinator
    return pan
  }

  func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
    let translationX = recognizer.translation(in: recognizer.view).x
    let now = CACurrentMediaTime()
    switch recognizer.state {
    case .began:
      context.coordinator.lastMovementTime = now
      context.coordinator.lastTranslationX = translationX
      onChanged(translationX)
    case .changed:
      if abs(translationX - context.coordinator.lastTranslationX) > 0.5 {
        context.coordinator.lastMovementTime = now
        context.coordinator.lastTranslationX = translationX
      }
      onChanged(translationX)
    case .ended:
      let pauseDuration = now - context.coordinator.lastMovementTime
      let velocityX = pauseDuration > 0.08 ? 0 : recognizer.velocity(in: recognizer.view).x
      onEnded(translationX, velocityX)
    case .cancelled, .failed:
      onEnded(0, 0)
    default:
      break
    }
  }

  func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    var lastMovementTime: TimeInterval = 0
    var lastTranslationX: CGFloat = 0
    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldReceive touch: UITouch
    ) -> Bool {
      var current: UIView? = touch.view
      while let view = current {
        if view is UIControl { return false }
        if let scroll = view as? UIScrollView,
          scroll.isScrollEnabled,
          scroll.contentSize.width > scroll.bounds.width + 1
        {
          return false
        }
        let name = NSStringFromClass(type(of: view))
        if name.contains("Grabber") || name.contains("Handle") || name.contains("Loupe") {
          return false
        }
        current = view.superview
      }
      return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
      let translation = pan.translation(in: pan.view)
      if abs(translation.x) > 0.5 || abs(translation.y) > 0.5 {
        return abs(translation.x) > abs(translation.y) * 1.15
      }
      let velocity = pan.velocity(in: pan.view)
      return abs(velocity.x) > 1 && abs(velocity.x) > abs(velocity.y) * 1.15
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
      false
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
      if otherGestureRecognizer is UILongPressGestureRecognizer {
        return false
      }
      if let scroll = otherGestureRecognizer.view as? UIScrollView,
        otherGestureRecognizer === scroll.panGestureRecognizer
      {
        return scroll.contentSize.width <= scroll.bounds.width + 1
      }
      if let view = otherGestureRecognizer.view, Self.isInsideTextView(view) {
        return true
      }
      return false
    }

    private static func isInsideTextView(_ view: UIView) -> Bool {
      var current: UIView? = view
      while let node = current {
        if node is UITextView { return true }
        current = node.superview
      }
      return false
    }
  }
}
