import SwiftUI
import UIKit

@MainActor
final class DocumentEditorController: ObservableObject {
  @Published var selectedPassage: (revision: UUID, range: NSRange)?
  @Published var pendingCursor: (token: UUID, range: NSRange)?
  @Published var documentFocused = false

  fileprivate var commitAction: (() -> Bool)?

  @discardableResult
  func commitCompositionIfNeeded() -> Bool {
    commitAction?() ?? true
  }

  func assistantSelectionRange(in store: EditorStore) -> NSRange {
    selectedPassage.flatMap { $0.revision == store.book.head ? $0.range : nil }
      ?? NSRange(location: 0, length: 0)
  }

  func activeSelectedText(in store: EditorStore) -> String? {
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

  func commitEditorChange(
    in store: EditorStore,
    base: UUID,
    editHint: Edit?,
    resultingText: String,
    postCaretUTF8: Int?,
    preCaretUTF8: Int?
  ) -> UUID? {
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
  }

  func updateSelection(in store: EditorStore, revision: UUID, range: NSRange) {
    if revision == store.book.head {
      selectedPassage = (revision, range)
    }
  }

  func performUndo(in store: EditorStore) {
    guard commitCompositionIfNeeded() else { return }
    if let cursor = store.undo() {
      selectedPassage = (store.book.head, cursor)
      pendingCursor = (UUID(), cursor)
    }
  }

  func performRedo(in store: EditorStore) {
    guard commitCompositionIfNeeded() else { return }
    if let cursor = store.redo() {
      selectedPassage = (store.book.head, cursor)
      pendingCursor = (UUID(), cursor)
    }
  }

  @discardableResult
  func applyProposal(
    _ proposal: Proposal,
    messageID: UUID? = nil,
    in store: EditorStore
  ) -> Bool {
    if let messageID, !store.book.messages.contains(where: { $0.id == messageID }) {
      return false
    }
    guard commitCompositionIfNeeded() else { return false }
    if let messageID, !store.book.messages.contains(where: { $0.id == messageID }) {
      return false
    }
    guard store.commit(proposal.edits, base: proposal.base, origin: .assistant) else {
      return false
    }
    if let lastEdit = proposal.edits.last {
      let cursor = UndoGrouping.utf16CursorRange(
        forUTF8Offset: lastEdit.offset + lastEdit.inserted.utf8.count,
        in: store.book.text)
      selectedPassage = (store.book.head, cursor)
      pendingCursor = (UUID(), cursor)
    }
    return true
  }

  func resetCursor(for head: UUID) {
    let zero = NSRange(location: 0, length: 0)
    selectedPassage = (head, zero)
    pendingCursor = (UUID(), zero)
  }
}

struct DocumentTextView: UIViewRepresentable {
  let text: String
  let revision: UUID
  let isEditable: Bool
  @Binding var isFocused: Bool
  let controller: DocumentEditorController
  let pendingCursor: (token: UUID, range: NSRange)?
  let onCommit: (
    _ base: UUID, _ edit: Edit?, _ resultingText: String, _ postCaretUTF8: Int?, _ preCaretUTF8: Int?
  ) -> UUID?
  let onSelectionChange: (_ revision: UUID, _ range: NSRange) -> Void
  let onUndo: () -> Void
  let onRedo: () -> Void

  func makeCoordinator() -> Coordinator {
    Coordinator(parent: self)
  }

  func makeUIView(context: Context) -> AmanuensisTextView {
    let view = AmanuensisTextView()
    view.delegate = context.coordinator
    view.font = .preferredFont(forTextStyle: .body)
    view.adjustsFontForContentSizeCategory = true
    view.backgroundColor = .clear
    view.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
    view.keyboardDismissMode = .interactive
    view.alwaysBounceVertical = true
    view.isEditable = isEditable
    view.isSelectable = true
    view.accessibilityLabel = "Document"
    view.text = text
    view.onUndoCommand = onUndo
    view.onRedoCommand = onRedo
    context.coordinator.lastCommittedText = text
    context.coordinator.lastSyncedRevision = revision
    context.coordinator.lastSeenBoundFocus = isFocused
    context.coordinator.lastKnownSelection = view.selectedRange
    context.coordinator.lastKnownPreEditCaretUTF8 = UndoGrouping.utf8Offset(
      forUTF16Location: view.selectedRange.location, in: text)
    let coordinator = context.coordinator
    controller.commitAction = { [weak view, weak coordinator] in
      guard let view, let coordinator else { return true }
      return coordinator.commitCompositionIfNeeded(in: view)
    }
    return view
  }

  func updateUIView(_ textView: AmanuensisTextView, context: Context) {
    let coordinator = context.coordinator
    coordinator.parent = self
    controller.commitAction = { [weak textView, weak coordinator] in
      guard let textView, let coordinator else { return true }
      return coordinator.commitCompositionIfNeeded(in: textView)
    }
    textView.onUndoCommand = onUndo
    textView.onRedoCommand = onRedo
    if textView.isEditable != isEditable {
      textView.isEditable = isEditable
    }

    // Drive first responder only when SwiftUI explicitly changes the bound focus value.
    // Dispatch asynchronously so UIKit's delegate callbacks (composition commit, selection,
    // focus) never publish ObservableObject changes synchronously inside updateUIView.
    if isFocused != coordinator.lastSeenBoundFocus {
      coordinator.lastSeenBoundFocus = isFocused
      let targetFocus = isFocused
      DispatchQueue.main.async { [weak textView, weak coordinator] in
        guard let textView, let coordinator, coordinator.parent.isFocused == targetFocus else {
          return
        }
        if targetFocus {
          if coordinator.parent.isEditable && !textView.isFirstResponder && textView.window != nil {
            textView.becomeFirstResponder()
          }
        } else if textView.isFirstResponder {
          textView.resignFirstResponder()
        }
      }
    }

    let externalRevisionChanged = revision != coordinator.lastSyncedRevision
    let currentViewText = textView.text ?? ""
    let textDiffers =
      currentViewText.utf8.count != text.utf8.count
      || !currentViewText.utf8.elementsEqual(text.utf8)
    let hasNewPendingCursor =
      pendingCursor.map { $0.token != coordinator.lastAppliedCursorToken } ?? false

    if externalRevisionChanged || (textView.markedTextRange == nil && textDiffers) {
      coordinator.isSyncingFromModel = true
      defer { coordinator.isSyncingFromModel = false }

      if textView.markedTextRange != nil {
        textView.unmarkText()
      }
      let previousSelection = textView.selectedRange
      if textDiffers {
        textView.text = text
      }
      let clamped = UndoGrouping.clampedUTF16Range(previousSelection, in: text)
      if textDiffers || textView.selectedRange != clamped {
        textView.selectedRange = clamped
      }
      coordinator.lastCommittedText = text
      coordinator.lastSyncedRevision = revision
      coordinator.pendingEditHint = nil
      coordinator.pendingPreEditCaretUTF8 = nil
      coordinator.pendingPreEditSelection = nil
      coordinator.lastKnownSelection = clamped
      coordinator.lastKnownPreEditCaretUTF8 = UndoGrouping.utf8Offset(
        forUTF16Location: clamped.location, in: text)
      coordinator.clearNativeUndoStack(textView)

      if externalRevisionChanged && !hasNewPendingCursor {
        let targetRevision = revision
        DispatchQueue.main.async {
          self.onSelectionChange(targetRevision, clamped)
        }
      }
    }

    if let pendingCursor, pendingCursor.token != coordinator.lastAppliedCursorToken {
      coordinator.lastAppliedCursorToken = pendingCursor.token
      coordinator.isSyncingFromModel = true
      defer { coordinator.isSyncingFromModel = false }
      let viewText = textView.text ?? ""
      let clamped = UndoGrouping.clampedUTF16Range(pendingCursor.range, in: viewText)
      textView.selectedRange = clamped
      textView.scrollRangeToVisible(clamped)
      coordinator.lastKnownSelection = clamped
      coordinator.lastKnownPreEditCaretUTF8 = UndoGrouping.utf8Offset(
        forUTF16Location: clamped.location, in: viewText)
    }
  }

  final class AmanuensisTextView: UITextView {
    var onUndoCommand: (() -> Void)?
    var onRedoCommand: (() -> Void)?

    override var keyCommands: [UIKeyCommand]? {
      let undo = UIKeyCommand(
        input: "z", modifierFlags: .command, action: #selector(handleUndoCommand))
      undo.discoverabilityTitle = "Undo"
      let redo = UIKeyCommand(
        input: "z", modifierFlags: [.command, .shift], action: #selector(handleRedoCommand))
      redo.discoverabilityTitle = "Redo"
      return [undo, redo] + (super.keyCommands ?? [])
    }

    @objc private func handleUndoCommand() {
      onUndoCommand?()
    }

    @objc private func handleRedoCommand() {
      onRedoCommand?()
    }
  }

  final class Coordinator: NSObject, UITextViewDelegate {
    var parent: DocumentTextView
    var isSyncingFromModel = false
    var pendingEditHint: Edit?
    var pendingPreEditCaretUTF8: Int?
    var pendingPreEditSelection: NSRange?
    var lastKnownPreEditCaretUTF8: Int?
    var lastKnownSelection = NSRange(location: 0, length: 0)
    var lastCommittedText = ""
    var lastSyncedRevision = UUID()
    var lastSeenBoundFocus = false
    var lastAppliedCursorToken: UUID?
    private var lastFlushSucceeded: Bool?

    init(parent: DocumentTextView) {
      self.parent = parent
    }

    func textView(
      _ textView: UITextView,
      shouldChangeTextIn range: NSRange,
      replacementText text: String
    ) -> Bool {
      guard !isSyncingFromModel else { return true }
      if textView.markedTextRange == nil {
        pendingEditHint = Edit.replacingUTF16(range, with: text, in: lastCommittedText)
        pendingPreEditSelection = textView.selectedRange
        pendingPreEditCaretUTF8 = UndoGrouping.utf8Offset(
          forUTF16Location: textView.selectedRange.location, in: lastCommittedText)
      } else {
        pendingEditHint = nil
        pendingPreEditSelection = nil
        pendingPreEditCaretUTF8 = nil
      }
      return true
    }

    func textViewDidChange(_ textView: UITextView) {
      guard !isSyncingFromModel else { return }
      // Wait for IME or dictation composition to commit before recording a revision.
      guard textView.markedTextRange == nil else { return }
      flushCommittedText(from: textView)
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
      guard !isSyncingFromModel, textView.markedTextRange == nil else { return }
      let current = textView.text ?? ""
      guard
        current.utf8.count == lastCommittedText.utf8.count
          && current.utf8.elementsEqual(lastCommittedText.utf8)
      else {
        return
      }
      let range = textView.selectedRange
      lastKnownSelection = range
      lastKnownPreEditCaretUTF8 = UndoGrouping.utf8Offset(
        forUTF16Location: range.location, in: lastCommittedText)
      if textView.isFirstResponder || range.length > 0 {
        parent.onSelectionChange(lastSyncedRevision, range)
      }
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
      if !parent.isFocused {
        DispatchQueue.main.async { self.parent.isFocused = true }
      }
    }

    @discardableResult
    func commitCompositionIfNeeded(in textView: UITextView) -> Bool {
      guard !isSyncingFromModel else { return true }
      if textView.markedTextRange != nil {
        lastFlushSucceeded = nil
        textView.unmarkText()
        // If unmarkText synchronously flushed via textViewDidChange and failed,
        // the buffer was already reverted to lastCommittedText; propagate that failure.
        if lastFlushSucceeded == false {
          return false
        }
      }
      return flushCommittedText(from: textView)
    }

    func textViewDidEndEditing(_ textView: UITextView) {
      commitCompositionIfNeeded(in: textView)
      if parent.isFocused {
        DispatchQueue.main.async { self.parent.isFocused = false }
      }
    }

    func clearNativeUndoStack(_ textView: UITextView) {
      guard let undoManager = textView.undoManager else { return }
      if undoManager.groupingLevel == 0 {
        undoManager.removeAllActions()
      } else {
        DispatchQueue.main.async { [weak textView] in
          guard let um = textView?.undoManager, um.groupingLevel == 0 else { return }
          um.removeAllActions()
        }
      }
    }

    @discardableResult
    private func flushCommittedText(from textView: UITextView) -> Bool {
      let current = textView.text ?? ""
      let hint = pendingEditHint
      let preCaret = pendingPreEditCaretUTF8 ?? lastKnownPreEditCaretUTF8
      let preSelection = pendingPreEditSelection ?? lastKnownSelection
      let expectedBase = lastSyncedRevision
      pendingEditHint = nil
      pendingPreEditCaretUTF8 = nil
      pendingPreEditSelection = nil
      clearNativeUndoStack(textView)

      guard
        current.utf8.count != lastCommittedText.utf8.count
          || !current.utf8.elementsEqual(lastCommittedText.utf8)
      else {
        lastFlushSucceeded = true
        return true
      }

      var verifiedHint: Edit?
      if let hint, let applied = try? hint.apply(to: lastCommittedText),
        applied.utf8.count == current.utf8.count && applied.utf8.elementsEqual(current.utf8)
      {
        verifiedHint = hint
      }

      let postCaret = UndoGrouping.utf8Offset(
        forUTF16Location: textView.selectedRange.location, in: current)

      if let newRevision = parent.onCommit(expectedBase, verifiedHint, current, postCaret, preCaret) {
        lastCommittedText = current
        lastSyncedRevision = newRevision
        lastKnownSelection = textView.selectedRange
        lastKnownPreEditCaretUTF8 = postCaret
        lastFlushSucceeded = true
        parent.onSelectionChange(newRevision, textView.selectedRange)
        return true
      } else {
        // Resync UIKit buffer back to committed store text if stale or persistence failed.
        isSyncingFromModel = true
        defer { isSyncingFromModel = false }
        textView.text = lastCommittedText
        let clamped = UndoGrouping.clampedUTF16Range(preSelection, in: lastCommittedText)
        textView.selectedRange = clamped
        lastKnownSelection = clamped
        lastKnownPreEditCaretUTF8 = UndoGrouping.utf8Offset(
          forUTF16Location: clamped.location, in: lastCommittedText)
        lastFlushSucceeded = false
        let targetRevision = lastSyncedRevision
        DispatchQueue.main.async {
          self.parent.onSelectionChange(targetRevision, clamped)
        }
        return false
      }
    }
  }
}
