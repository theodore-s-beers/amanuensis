import SwiftUI
import UIKit

@MainActor
final class DocumentEditorController: ObservableObject {
  struct AppliedHighlight: Equatable {
    let token: UUID
    let revision: UUID
    let ranges: [NSRange]
  }

  @Published var selectedPassage: (revision: UUID, range: NSRange)?
  @Published var pendingCursor: (token: UUID, range: NSRange)?
  @Published var appliedHighlight: AppliedHighlight?
  @Published var documentFocused = false
  @Published var hasMarkedText = false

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
    appliedHighlight = nil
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
      appliedHighlight = nil
      selectedPassage = (store.book.head, cursor)
      pendingCursor = (UUID(), cursor)
    }
  }

  func performRedo(in store: EditorStore) {
    guard commitCompositionIfNeeded() else { return }
    if let cursor = store.redo() {
      appliedHighlight = nil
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
    let highlightRanges = ProposalPreview.appliedUTF8Ranges(for: proposal.edits).map {
      UndoGrouping.utf16Range(forUTF8Range: $0, in: store.book.text)
    }
    appliedHighlight = AppliedHighlight(
      token: UUID(), revision: store.book.head, ranges: highlightRanges)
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
    appliedHighlight = nil
    selectedPassage = (head, zero)
    pendingCursor = (UUID(), zero)
  }
}

struct DocumentTextView: UIViewRepresentable {
  let text: String
  let revision: UUID
  let liveRevision: () -> UUID
  let isEditable: Bool
  @Binding var isFocused: Bool
  let controller: DocumentEditorController
  let pendingCursor: (token: UUID, range: NSRange)?
  let appliedHighlight: DocumentEditorController.AppliedHighlight?
  let isVisible: Bool
  let onCommit:
    (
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
    view.textColor = Theme.uiPrimaryText
    view.tintColor = Theme.uiAccent
    view.keyboardAppearance = .light
    view.overrideUserInterfaceStyle = .light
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
          textView.didAcquireFocusForHighlights()
        } else if textView.isFirstResponder {
          textView.resignFirstResponder()
        }
      }
    }

    // A queued SwiftUI update may predate a keystroke UIKit has already committed.
    guard liveRevision() == revision else { return }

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
      coordinator.syncMarkedTextState(from: textView, async: true)
      textView.clearHighlights()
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
        let expectedCursorToken = pendingCursor?.token
        DispatchQueue.main.async {
          guard self.controller.pendingCursor?.token == expectedCursorToken else { return }
          self.onSelectionChange(targetRevision, clamped)
        }
      }
    }

    let willScrollForHighlight =
      appliedHighlight.map {
        $0.token != coordinator.lastAppliedHighlightToken
          && $0.revision == revision
          && !$0.ranges.isEmpty
      } ?? false

    if let pendingCursor, pendingCursor.token != coordinator.lastAppliedCursorToken {
      coordinator.lastAppliedCursorToken = pendingCursor.token
      coordinator.isSyncingFromModel = true
      defer { coordinator.isSyncingFromModel = false }
      let viewText = textView.text ?? ""
      let clamped = UndoGrouping.clampedUTF16Range(pendingCursor.range, in: viewText)
      textView.selectedRange = clamped
      if !willScrollForHighlight {
        textView.scrollRangeToVisible(clamped)
      }
      coordinator.lastKnownSelection = clamped
      coordinator.lastKnownPreEditCaretUTF8 = UndoGrouping.utf8Offset(
        forUTF16Location: clamped.location, in: viewText)
    }

    if let appliedHighlight,
      appliedHighlight.token != coordinator.lastAppliedHighlightToken
    {
      if appliedHighlight.revision != revision || appliedHighlight.ranges.isEmpty {
        coordinator.lastAppliedHighlightToken = appliedHighlight.token
      } else if isVisible {
        let viewText = textView.text ?? ""
        let clampedRanges = appliedHighlight.ranges.map {
          UndoGrouping.clampedUTF16Range($0, in: viewText)
        }
        coordinator.lastAppliedHighlightToken = appliedHighlight.token
        let anchor =
          (isFocused || textView.isFirstResponder)
          ? (clampedRanges.last ?? clampedRanges[0])
          : clampedRanges[0]
        let awaitingFocus =
          isFocused && isEditable && !textView.isFirstResponder && textView.window != nil
        textView.showHighlights(
          clampedRanges,
          anchor: anchor,
          awaitingFirstResponder: awaitingFocus,
          reduceMotion: context.environment.accessibilityReduceMotion)
      }
    }
  }

  final class AmanuensisTextView: UITextView {
    private final class HighlightOverlayView: UIView {
      private let shapeLayer = CAShapeLayer()

      override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.addSublayer(shapeLayer)
      }

      required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
      }

      func setRects(_ rects: [CGRect], color: UIColor) {
        let path = CGMutablePath()
        for rect in rects {
          let radius: CGFloat = rect.width <= 6 ? 2 : 4
          path.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
        }
        shapeLayer.path = path
        shapeLayer.fillColor = color.cgColor
      }
    }

    private struct ActiveHighlight {
      let generation: Int
      let ranges: [NSRange]
      var anchor: NSRange
      var awaitingFirstResponder: Bool
      let reduceMotion: Bool
      var fadeStarted: Bool
    }

    var onUndoCommand: (() -> Void)?
    var onRedoCommand: (() -> Void)?
    private var highlightOverlay: HighlightOverlayView?
    private var activeHighlight: ActiveHighlight?
    private var highlightRenderedRegion: CGRect = .null
    private var highlightBoundsWidth: CGFloat = 0
    private var fadeScheduleWorkItem: DispatchWorkItem?
    private var lastScheduledFadeBounds: CGRect = .null
    private(set) var activeHighlightRectCount = 0
    private var highlightGeneration = 0

    var activeHighlightCount: Int { activeHighlightRectCount }
    var activeHighlightOverlayCount: Int {
      (highlightOverlay != nil && activeHighlightRectCount > 0) ? 1 : 0
    }
    var activeHighlightFrame: CGRect? {
      activeHighlightRectCount > 0 ? highlightOverlay?.frame : nil
    }

    func scrollRangeToVisibleImmediately(_ range: NSRange) {
      layoutIfNeeded()
      let clamped = UndoGrouping.clampedUTF16Range(range, in: text ?? "")
      guard let start = position(from: beginningOfDocument, offset: clamped.location) else {
        return
      }
      let targetRect: CGRect
      if clamped.length > 0,
        let end = position(from: start, offset: clamped.length),
        let textRange = textRange(from: start, to: end),
        let firstRect = selectionRects(for: textRange).first(where: {
          !$0.rect.isNull && !$0.rect.isInfinite && !$0.rect.isEmpty && $0.rect.height > 0
        })?.rect
      {
        targetRect = firstRect.insetBy(dx: 0, dy: -24)
      } else {
        let caret = caretRect(for: start)
        guard !caret.isNull, !caret.isInfinite, caret.height > 0 else { return }
        targetRect = caret.insetBy(dx: 0, dy: -24)
      }
      scrollRectToVisible(targetRect, animated: false)
      layoutIfNeeded()
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      refreshHighlightOverlay()
    }

    func clearHighlights() {
      highlightGeneration += 1
      fadeScheduleWorkItem?.cancel()
      fadeScheduleWorkItem = nil
      lastScheduledFadeBounds = .null
      activeHighlight = nil
      highlightOverlay?.removeFromSuperview()
      highlightOverlay = nil
      highlightRenderedRegion = .null
      activeHighlightRectCount = 0
    }

    func showHighlights(
      _ ranges: [NSRange],
      anchor: NSRange,
      awaitingFirstResponder: Bool,
      reduceMotion: Bool
    ) {
      clearHighlights()
      guard !ranges.isEmpty else { return }
      let generation = highlightGeneration
      activeHighlight = ActiveHighlight(
        generation: generation,
        ranges: ranges,
        anchor: anchor,
        awaitingFirstResponder: awaitingFirstResponder,
        reduceMotion: reduceMotion,
        fadeStarted: false)
      if !awaitingFirstResponder {
        scrollRangeToVisibleImmediately(anchor)
      }
      refreshHighlightOverlay(force: true)
      DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
        guard let self, let active = self.activeHighlight, active.generation == generation else {
          return
        }
        if !active.fadeStarted {
          self.clearHighlights()
        }
      }
    }

    func didAcquireFocusForHighlights() {
      guard var active = activeHighlight else { return }
      active.awaitingFirstResponder = false
      active.anchor = selectedRange
      activeHighlight = active
      scrollRangeToVisibleImmediately(selectedRange)
      refreshHighlightOverlay(force: true)
    }

    func refreshHighlightOverlay(force: Bool = false) {
      guard let active = activeHighlight, bounds.width > 0, bounds.height > 0 else { return }
      let widthChanged = abs(bounds.width - highlightBoundsWidth) > 0.5
      let viewportEscaped =
        highlightRenderedRegion.isNull || !highlightRenderedRegion.contains(bounds)
      guard force || widthChanged || viewportEscaped || !active.fadeStarted else { return }

      let currentText = text ?? ""
      let visibleRegion = bounds.insetBy(dx: 0, dy: -max(bounds.height, 400))
      let color = tintColor.withAlphaComponent(0.24)
      var rects: [CGRect] = []

      for range in active.ranges {
        let clamped = UndoGrouping.clampedUTF16Range(range, in: currentText)
        guard let start = position(from: beginningOfDocument, offset: clamped.location) else {
          continue
        }
        if clamped.length > 0,
          let end = position(from: start, offset: clamped.length),
          let textRange = textRange(from: start, to: end)
        {
          for item in selectionRects(for: textRange) {
            let rect = item.rect
            guard !rect.isNull, !rect.isInfinite, !rect.isEmpty,
              rect.width > 0, rect.height > 0
            else {
              continue
            }
            let padded = rect.insetBy(dx: -2, dy: -1)
            if padded.intersects(visibleRegion) {
              rects.append(padded)
            }
          }
        } else {
          let caret = caretRect(for: start)
          if !caret.isNull, !caret.isInfinite, caret.height > 0 {
            let indicator = CGRect(
              x: caret.midX - 2, y: caret.minY, width: 4, height: caret.height)
            if indicator.intersects(visibleRegion) {
              rects.append(indicator)
            }
          }
        }
      }

      highlightBoundsWidth = bounds.width
      highlightRenderedRegion = visibleRegion

      if rects.isEmpty {
        fadeScheduleWorkItem?.cancel()
        fadeScheduleWorkItem = nil
        lastScheduledFadeBounds = .null
        highlightOverlay?.setRects([], color: color)
        highlightOverlay?.isHidden = true
        activeHighlightRectCount = 0
        return
      }

      let unionRect = rects.reduce(CGRect.null) { $0.union($1) }
      guard !unionRect.isNull, !unionRect.isEmpty else { return }
      let localRects = rects.map {
        $0.offsetBy(dx: -unionRect.origin.x, dy: -unionRect.origin.y)
      }

      let overlay: HighlightOverlayView
      if let existing = highlightOverlay {
        overlay = existing
        overlay.frame = unionRect
        overlay.isHidden = false
      } else {
        overlay = HighlightOverlayView(frame: unionRect)
        addSubview(overlay)
        highlightOverlay = overlay
      }
      overlay.setRects(localRects, color: color)
      activeHighlightRectCount = rects.count

      if !active.fadeStarted {
        if !active.awaitingFirstResponder, isRangeVisible(active.anchor) {
          scheduleFadeWhenViewportSettles(for: active)
        } else {
          fadeScheduleWorkItem?.cancel()
          fadeScheduleWorkItem = nil
          lastScheduledFadeBounds = .null
        }
      }
    }

    private func scheduleFadeWhenViewportSettles(for active: ActiveHighlight) {
      let currentBounds = bounds
      if fadeScheduleWorkItem != nil, lastScheduledFadeBounds == currentBounds {
        return
      }
      fadeScheduleWorkItem?.cancel()
      lastScheduledFadeBounds = currentBounds
      let generation = active.generation
      let work = DispatchWorkItem { [weak self] in
        guard let self else { return }
        self.fadeScheduleWorkItem = nil
        guard
          var current = self.activeHighlight,
          current.generation == generation,
          !current.fadeStarted,
          !current.awaitingFirstResponder,
          self.bounds == currentBounds,
          self.isRangeVisible(current.anchor)
        else {
          return
        }
        current.fadeStarted = true
        self.activeHighlight = current
        let delay: TimeInterval = current.reduceMotion ? 0.65 : 0.25
        let duration: TimeInterval = current.reduceMotion ? 0.15 : 1.0
        UIView.animate(
          withDuration: duration,
          delay: delay,
          options: [.allowUserInteraction, .curveEaseOut]
        ) { [weak self] in
          self?.highlightOverlay?.alpha = 0
        } completion: { [weak self] _ in
          guard let self, self.highlightGeneration == generation else { return }
          self.clearHighlights()
        }
      }
      fadeScheduleWorkItem = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func isRangeVisible(_ range: NSRange) -> Bool {
      let clamped = UndoGrouping.clampedUTF16Range(range, in: text ?? "")
      guard let start = position(from: beginningOfDocument, offset: clamped.location) else {
        return false
      }
      if clamped.length > 0,
        let end = position(from: start, offset: clamped.length),
        let textRange = textRange(from: start, to: end)
      {
        for item in selectionRects(for: textRange) {
          let rect = item.rect
          if !rect.isNull, !rect.isInfinite, !rect.isEmpty, rect.intersects(bounds) {
            return true
          }
        }
      }
      let caret = caretRect(for: start)
      return !caret.isNull && !caret.isInfinite && caret.height > 0 && caret.intersects(bounds)
    }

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
    var lastAppliedHighlightToken: UUID?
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

    func syncMarkedTextState(from textView: UITextView, async: Bool = false) {
      let active = textView.markedTextRange != nil && !(textView.text ?? "").isEmpty
      guard parent.controller.hasMarkedText != active else { return }
      if async {
        let controller = parent.controller
        DispatchQueue.main.async { [weak textView] in
          let currentActive =
            textView.map { $0.markedTextRange != nil && !($0.text ?? "").isEmpty } ?? false
          if controller.hasMarkedText != currentActive {
            controller.hasMarkedText = currentActive
          }
        }
      } else {
        parent.controller.hasMarkedText = active
      }
    }

    func textViewDidChange(_ textView: UITextView) {
      guard !isSyncingFromModel else { return }
      (textView as? AmanuensisTextView)?.clearHighlights()
      syncMarkedTextState(from: textView)
      // Wait for IME or dictation composition to commit before recording a revision.
      guard textView.markedTextRange == nil else { return }
      flushCommittedText(from: textView)
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
      guard !isSyncingFromModel else { return }
      syncMarkedTextState(from: textView)
      guard textView.markedTextRange == nil else { return }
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
      (textView as? AmanuensisTextView)?.didAcquireFocusForHighlights()
      if !parent.isFocused {
        DispatchQueue.main.async { self.parent.isFocused = true }
      }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      (scrollView as? AmanuensisTextView)?.refreshHighlightOverlay()
    }

    @discardableResult
    func commitCompositionIfNeeded(in textView: UITextView) -> Bool {
      guard !isSyncingFromModel else { return true }
      if textView.markedTextRange != nil {
        lastFlushSucceeded = nil
        textView.unmarkText()
        syncMarkedTextState(from: textView)
        // If unmarkText synchronously flushed via textViewDidChange and failed,
        // the buffer was already reverted to lastCommittedText; propagate that failure.
        if lastFlushSucceeded == false {
          return false
        }
      }
      let committed = flushCommittedText(from: textView)
      syncMarkedTextState(from: textView)
      return committed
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
